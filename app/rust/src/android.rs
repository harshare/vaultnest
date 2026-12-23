//! JNI entry points for `com.example.vault.VaultNative` (Android only).
//!
//! The Android Keystore releases the 32-byte platform key to Kotlin after a
//! biometric prompt. Kotlin passes it here directly, so it never enters Dart.
//!
//! Imports, exports, video playback and the camera also skip Dart: Rust
//! pulls from a Java `InputStream` or pushes to an `OutputStream` 64 KiB at
//! a time, the player asks for ranges, and the video encoder hands over one
//! frame at a time. A Java exception is cleared and becomes a
//! status; it is never described or logged, since it could name a file.
//!
//! The Keystore also holds a key that every guess at a passphrase needs.
//! Rust asks for it through a `HardwareKey`, on the thread that unlocks.
//!
//! Backups run without Dart too: Rust decides what to transfer and calls a
//! `BackupRemote` for each file.
//!
//! Status codes must match `VaultNative.kt`.
//!
//! `#[unsafe(no_mangle)]` is required for the JVM to find these symbols and
//! is the only reason `unsafe_code` is allowed on them. There are no
//! `unsafe` blocks in this module.

use std::any::Any;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use jni::errors::ErrorPolicy;
use jni::objects::{Global, JByteArray, JClass, JObject, JString, JValue};
use jni::sys::{jboolean, jint, jlong};
use jni::{jni_sig, jni_str, Env, EnvUnowned, JavaVM};
use vault_core::backup::{Needs, Remote, RemoteError, RemoteFile};
use vault_core::media::mp4::{AudioTrack, Mp4Info, TrackKind, VideoTrack};
use vault_core::store::{ImportRequest, ItemType};
use vault_core::{CoreError, DeviceKey, DeviceKeyError, PlatformKey};
use zeroize::Zeroizing;

use crate::api::vault::{parse_album, VaultError};
use crate::documents::Session;
use crate::panics;
use crate::platform;
use crate::safe_copy;

const KEY_LEN: usize = 32;

const STATUS_OK: jint = 0;
const STATUS_WRONG_KEY: jint = 1;
const STATUS_LOCKED: jint = 2;
const STATUS_ERROR: jint = 3;

fn status(result: Result<(), VaultError>) -> jint {
    match result {
        Ok(()) => STATUS_OK,
        Err(VaultError::WrongSecretOrCorrupted | VaultError::InvalidInput) => STATUS_WRONG_KEY,
        Err(VaultError::Locked) => STATUS_LOCKED,
        Err(_) => STATUS_ERROR,
    }
}

/// Turns an error or panic in a native method into a Java exception that
/// doesn't say what happened. `jni`'s own policy passes on the text, which can
/// quote what was being worked on, and Android logs uncaught exceptions.
struct ThrowPlainly;

impl<T: Default, E> ErrorPolicy<T, E> for ThrowPlainly {
    type Captures<'local: 'method, 'method> = ();

    fn on_error<'local: 'method, 'method>(
        env: &mut Env<'local>,
        _: &mut Self::Captures<'local, 'method>,
        _: E,
    ) -> jni::errors::Result<T> {
        env.exception_clear();
        // `Err` only says that an exception is pending now.
        let _ = env.throw("native method failed");
        Ok(T::default())
    }

    fn on_panic<'local: 'method, 'method>(
        env: &mut Env<'local>,
        captures: &mut Self::Captures<'local, 'method>,
        _: Box<dyn Any + Send + 'static>,
    ) -> jni::errors::Result<T> {
        Self::on_error(env, captures, ())
    }
}

/// Copies the Java array into a zeroizing buffer and runs `f` on it.
fn with_key(
    env: &Env,
    key: &JByteArray,
    f: impl FnOnce(&PlatformKey) -> Result<(), VaultError>,
) -> jni::errors::Result<jint> {
    if key.len(env)? != KEY_LEN {
        return Ok(STATUS_WRONG_KEY);
    }
    let mut raw = Zeroizing::new([0i8; KEY_LEN]);
    key.get_region(env, 0, &mut raw[..])?;
    let mut bytes = Zeroizing::new([0u8; KEY_LEN]);
    for (dst, src) in bytes.iter_mut().zip(raw.iter()) {
        *dst = src.to_ne_bytes()[0];
    }
    let result = PlatformKey::from_slice(&bytes[..])
        .map_err(VaultError::from)
        .and_then(|key| f(&key));
    Ok(status(result))
}

/// `static native int unlockWithPlatformKey(byte[] key)`
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_unlockWithPlatformKey<'caller>(
    mut env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
    key: JByteArray<'caller>,
) -> jint {
    env.with_env(|env| with_key(env, &key, platform::unlock_with_platform_key))
        .resolve::<ThrowPlainly>()
}

/// `static native int enrollPlatformKey(byte[] key)`
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_enrollPlatformKey<'caller>(
    mut env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
    key: JByteArray<'caller>,
) -> jint {
    env.with_env(|env| with_key(env, &key, platform::enroll_platform_key))
        .resolve::<ThrowPlainly>()
}

// Results of a `HardwareKey`. They must match `HardwareKey.kt`.
const KEY_OK: jint = 0;
const KEY_LOST: jint = 1;

/// `com.example.vault.HardwareKey` as a [`DeviceKey`].
struct JavaKey(Global<JObject<'static>>);

impl JavaKey {
    fn call(
        &self,
        f: impl FnOnce(&mut Env, &JObject<'static>) -> jni::errors::Result<jint>,
    ) -> Result<(), DeviceKeyError> {
        let status = JavaVM::singleton().and_then(|vm| {
            vm.attach_current_thread(|env| {
                let result = f(env, &self.0);
                if result.is_err() {
                    env.exception_clear();
                }
                result
            })
        });
        match status {
            Ok(KEY_OK) => Ok(()),
            Ok(KEY_LOST) => Err(DeviceKeyError::Lost),
            _ => Err(DeviceKeyError::Unavailable),
        }
    }
}

impl DeviceKey for JavaKey {
    fn ensure(&self) -> Result<(), DeviceKeyError> {
        self.call(|env, key| {
            env.call_method(key, jni_str!("ensure"), jni_sig!("()I"), &[])?
                .i()
        })
    }

    fn mac(&self, input: &[u8; KEY_LEN]) -> Result<Zeroizing<[u8; KEY_LEN]>, DeviceKeyError> {
        let mut out = Zeroizing::new([0u8; KEY_LEN]);
        self.call(|env, key| {
            let array = env.new_byte_array(KEY_LEN)?;
            let mut signed = Zeroizing::new([0i8; KEY_LEN]);
            to_signed(input, &mut signed[..]);
            array.set_region(env, 0, &signed[..])?;
            // Replaces the input in the array.
            let status = env
                .call_method(
                    key,
                    jni_str!("mac"),
                    jni_sig!("([B)I"),
                    &[JValue::Object(&array)],
                )
                .and_then(|value| value.i());
            if status.is_err() {
                // The array can't be wiped while one is pending.
                env.exception_clear();
            }
            let read = array.get_region(env, 0, &mut signed[..]);
            to_unsigned(&signed[..], &mut out[..]);
            array.set_region(env, 0, &[0i8; KEY_LEN])?;
            read?;
            status
        })?;
        Ok(out)
    }
}

/// `static native void setHardwareKey(HardwareKey key)`
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_setHardwareKey<'caller>(
    mut env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
    key: JObject<'caller>,
) {
    env.with_env(|env| -> jni::errors::Result<()> {
        platform::set_device_key(Arc::new(JavaKey(env.new_global_ref(key)?)));
        Ok(())
    })
    .resolve::<ThrowPlainly>()
}

/// Bytes copied between Java and Rust at a time.
const BUFFER_LEN: usize = 64 * 1024;

/// A Java array and its Rust copy. Both are zeroed when done with: they hold
/// plaintext.
struct Buffer<'local> {
    java: JByteArray<'local>,
    rust: Zeroizing<Vec<i8>>,
}

impl<'local> Buffer<'local> {
    fn new(env: &mut Env<'local>) -> jni::errors::Result<Self> {
        Ok(Self {
            java: env.new_byte_array(BUFFER_LEN)?,
            rust: Zeroizing::new(vec![0; BUFFER_LEN]),
        })
    }

    fn wipe(&mut self, env: &Env) {
        self.rust.fill(0);
        // Can't fail: the array exists and has this length.
        let _ = self.java.set_region(env, 0, &self.rust);
    }
}

/// Clears a pending Java exception and forgets what it said.
fn java_failed(env: &Env) -> io::Error {
    env.exception_clear();
    io::ErrorKind::Other.into()
}

fn to_signed(bytes: &[u8], out: &mut [i8]) {
    for (dst, src) in out.iter_mut().zip(bytes) {
        *dst = i8::from_ne_bytes([*src]);
    }
}

fn to_unsigned(bytes: &[i8], out: &mut [u8]) {
    for (dst, src) in out.iter_mut().zip(bytes) {
        *dst = src.to_ne_bytes()[0];
    }
}

/// The first `len` bytes of a Java array.
fn copy_array(
    env: &Env,
    array: &JByteArray,
    len: usize,
) -> jni::errors::Result<Zeroizing<Vec<u8>>> {
    let mut signed = Zeroizing::new(vec![0i8; len]);
    array.get_region(env, 0, &mut signed)?;
    let mut bytes = Zeroizing::new(vec![0u8; len]);
    to_unsigned(&signed, &mut bytes);
    Ok(bytes)
}

/// `Err` if the album id makes no sense.
fn import_request(
    env: &Env,
    name: &JString,
    kind: ItemType,
    created_at: jlong,
    album_id: &JString,
) -> jni::errors::Result<Result<ImportRequest, VaultError>> {
    let mut request = ImportRequest::new(name.try_to_string(env)?, kind, created_at);
    if !album_id.is_null() {
        match parse_album(&album_id.try_to_string(env)?) {
            Ok(album) => request.album = Some(album),
            Err(e) => return Ok(Err(e)),
        }
    }
    Ok(Ok(request))
}

/// `java.io.InputStream` as a [`Read`].
struct JavaInput<'a, 'local> {
    env: &'a mut Env<'local>,
    stream: &'a JObject<'local>,
    buffer: &'a mut Buffer<'local>,
}

impl Read for JavaInput<'_, '_> {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        let want = out.len().min(BUFFER_LEN);
        if want == 0 {
            return Ok(0);
        }
        let array = JValue::Object(&self.buffer.java);
        let read = self
            .env
            .call_method(
                self.stream,
                jni_str!("read"),
                jni_sig!("([BII)I"),
                &[array, JValue::Int(0), JValue::Int(want as jint)],
            )
            .and_then(|value| value.i())
            .map_err(|_| java_failed(self.env))?;
        // -1 is the end of the stream.
        let n = usize::try_from(read).unwrap_or(0).min(want);
        let part = &mut self.buffer.rust[..n];
        self.buffer
            .java
            .get_region(self.env, 0, part)
            .map_err(|_| java_failed(self.env))?;
        to_unsigned(part, out);
        Ok(n)
    }
}

/// `java.io.OutputStream` as a [`Write`].
struct JavaOutput<'a, 'local> {
    env: &'a mut Env<'local>,
    stream: &'a JObject<'local>,
    buffer: &'a mut Buffer<'local>,
}

impl Write for JavaOutput<'_, '_> {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        let n = bytes.len().min(BUFFER_LEN);
        let part = &mut self.buffer.rust[..n];
        to_signed(&bytes[..n], part);
        self.buffer
            .java
            .set_region(self.env, 0, part)
            .map_err(|_| java_failed(self.env))?;
        let array = JValue::Object(&self.buffer.java);
        self.env
            .call_method(
                self.stream,
                jni_str!("write"),
                jni_sig!("([BII)V"),
                &[array, JValue::Int(0), JValue::Int(n as jint)],
            )
            .map_err(|_| java_failed(self.env))?;
        Ok(n)
    }

    /// The Kotlin caller closes, and so flushes, its stream.
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// `static native long session()`
///
/// Returns what the functions that add something need, or a negated status
/// code.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_session<'caller>(
    _env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
) -> jlong {
    match platform::session() {
        Ok(session) => session.to_raw(),
        Err(e) => -jlong::from(status(Err(e))),
    }
}

/// `static native String importStream(long session, InputStream input,
/// String name, int kind, long createdAt, String albumId, byte[] thumbnail,
/// boolean stripLocation)`
///
/// `kind` is 0 photo, 1 video, 2 file. `albumId` and `thumbnail` may be
/// null. `stripLocation` is for JPEG only. Returns the new item's id, or a status code as a decimal string.
#[allow(unsafe_code, clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_importStream<'caller>(
    mut env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
    session: jlong,
    input: JObject<'caller>,
    name: JString<'caller>,
    kind: jint,
    created_at: jlong,
    album_id: JString<'caller>,
    thumbnail: JByteArray<'caller>,
    strip_location: jboolean,
) -> JString<'caller> {
    env.with_env(|env| -> jni::errors::Result<JString<'caller>> {
        let kind = match kind {
            0 => ItemType::Photo,
            1 => ItemType::Video,
            _ => ItemType::File,
        };
        let Ok(mut request) = import_request(env, &name, kind, created_at, &album_id)? else {
            return env.new_string(STATUS_ERROR.to_string());
        };
        if !thumbnail.is_null() {
            let len = thumbnail.len(env)?;
            // The request zeroizes it.
            request.thumbnail = Some(std::mem::take(&mut *copy_array(env, &thumbnail, len)?));
        }
        let mut buffer = Buffer::new(env)?;
        let input = JavaInput {
            env,
            stream: &input,
            buffer: &mut buffer,
        };
        let session = Session::from_raw(session);
        let result = if strip_location {
            platform::import_without_location(session, input, request)
        } else {
            platform::import(session, input, request)
        };
        buffer.wipe(env);
        match result {
            Ok(id) => env.new_string(id),
            Err(e) => env.new_string(status(Err(e)).to_string()),
        }
    })
    .resolve::<ThrowPlainly>()
}

/// `static native int exportStream(String id, OutputStream output)`
///
/// Returns a status code. Unless it is 0, discard what was written.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_exportStream<'caller>(
    mut env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
    id: JString<'caller>,
    output: JObject<'caller>,
) -> jint {
    env.with_env(|env| -> jni::errors::Result<jint> {
        let id = id.try_to_string(env)?;
        let mut buffer = Buffer::new(env)?;
        let result = platform::export(
            &id,
            JavaOutput {
                env,
                stream: &output,
                buffer: &mut buffer,
            },
        );
        buffer.wipe(env);
        Ok(status(result))
    })
    .resolve::<ThrowPlainly>()
}

/// `static native int readAt(String id, long position, byte[] buffer,
/// int offset, int size)`
///
/// Returns the number of bytes copied (0 at the end), or a negated status
/// code.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_readAt<'caller>(
    mut env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
    id: JString<'caller>,
    position: jlong,
    buffer: JByteArray<'caller>,
    offset: jint,
    size: jint,
) -> jint {
    env.with_env(|env| -> jni::errors::Result<jint> {
        let id = id.try_to_string(env)?;
        let (Ok(position), Ok(size)) = (u64::try_from(position), usize::try_from(size)) else {
            return Ok(-STATUS_ERROR);
        };
        // A short read is allowed, so memory use doesn't depend on the player.
        let mut bytes = Zeroizing::new(vec![0u8; size.min(BUFFER_LEN)]);
        let n = match platform::read_at(&id, position, &mut bytes) {
            Ok(n) => n,
            Err(e) => return Ok(-status(Err(e))),
        };
        let mut signed = Zeroizing::new(vec![0i8; n]);
        to_signed(&bytes, &mut signed);
        buffer.set_region(env, offset, &signed)?;
        Ok(n as jint)
    })
    .resolve::<ThrowPlainly>()
}

/// `static native int startRecording(long session, String name, long createdAt,
/// String albumId, int rotation, String location, int width, int height,
/// byte[] sps, byte[] pps, int sampleRate, int channels, byte[] audioConfig)`
///
/// `albumId`, `location` (ISO 6709) and `audioConfig` (no sound) may be null.
/// Returns a status code.
#[allow(unsafe_code, clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_startRecording<'caller>(
    mut env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
    session: jlong,
    name: JString<'caller>,
    created_at: jlong,
    album_id: JString<'caller>,
    rotation: jint,
    location: JString<'caller>,
    width: jint,
    height: jint,
    sps: JByteArray<'caller>,
    pps: JByteArray<'caller>,
    sample_rate: jint,
    channels: jint,
    audio_config: JByteArray<'caller>,
) -> jint {
    env.with_env(|env| -> jni::errors::Result<jint> {
        let request = import_request(env, &name, ItemType::Video, created_at, &album_id)?;
        let array = |array: &JByteArray| -> jni::errors::Result<Vec<u8>> {
            Ok(copy_array(env, array, array.len(env)?)?.to_vec())
        };
        let (Ok(request), Ok(rotation), Ok(width), Ok(height), Ok(sample_rate), Ok(channels)) = (
            request,
            rotation.try_into(),
            width.try_into(),
            height.try_into(),
            sample_rate.try_into(),
            channels.try_into(),
        ) else {
            return Ok(STATUS_ERROR);
        };
        let info = Mp4Info {
            created_at,
            rotation,
            location: if location.is_null() {
                None
            } else {
                Some(Zeroizing::new(location.try_to_string(env)?))
            },
            video: VideoTrack {
                width,
                height,
                sps: array(&sps)?,
                pps: array(&pps)?,
            },
            audio: if audio_config.is_null() {
                None
            } else {
                Some(AudioTrack {
                    sample_rate,
                    channels,
                    config: array(&audio_config)?,
                })
            },
        };
        Ok(status(platform::start_recording(
            Session::from_raw(session),
            request,
            info,
        )))
    })
    .resolve::<ThrowPlainly>()
}

/// `static native int recordSample(boolean audio, byte[] data, int size,
/// long timeUs, boolean keyframe)`
///
/// Returns a status code.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_recordSample<'caller>(
    mut env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
    audio: jboolean,
    data: JByteArray<'caller>,
    size: jint,
    time_us: jlong,
    keyframe: jboolean,
) -> jint {
    env.with_env(|env| -> jni::errors::Result<jint> {
        let track = if audio {
            TrackKind::Audio
        } else {
            TrackKind::Video
        };
        let bytes = copy_array(env, &data, usize::try_from(size).unwrap_or(0))?;
        Ok(status(platform::record_sample(
            track, &bytes, time_us, keyframe,
        )))
    })
    .resolve::<ThrowPlainly>()
}

/// `static native String finishRecording()`
///
/// Returns the new item's id, or a status code as a decimal string.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_finishRecording<'caller>(
    mut env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
) -> JString<'caller> {
    env.with_env(|env| -> jni::errors::Result<JString<'caller>> {
        match platform::finish_recording() {
            Ok(id) => env.new_string(id),
            Err(e) => env.new_string(status(Err(e)).to_string()),
        }
    })
    .resolve::<ThrowPlainly>()
}

/// `static native void cancelRecording()`
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_cancelRecording<'caller>(
    _env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
) {
    platform::cancel_recording();
}

/// `static native int addScanPage(long session, byte[] photo)`
///
/// Returns the new page's id, or a negated status code.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_addScanPage<'caller>(
    mut env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
    session: jlong,
    photo: JByteArray<'caller>,
) -> jint {
    env.with_env(|env| -> jni::errors::Result<jint> {
        let bytes = copy_array(env, &photo, photo.len(env)?)?;
        Ok(
            match platform::add_scan_page(Session::from_raw(session), &bytes) {
                Ok(id) => jint::try_from(id).unwrap_or(-STATUS_ERROR),
                Err(e) => -status(Err(e)),
            },
        )
    })
    .resolve::<ThrowPlainly>()
}

/// `static native int addPdfPage(long session, byte[] jpeg)`
///
/// Returns a status code.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_addPdfPage<'caller>(
    mut env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
    session: jlong,
    jpeg: JByteArray<'caller>,
) -> jint {
    env.with_env(|env| -> jni::errors::Result<jint> {
        let bytes = copy_array(env, &jpeg, jpeg.len(env)?)?;
        let result = platform::add_pdf_page(Session::from_raw(session), &bytes);
        Ok(status(result))
    })
    .resolve::<ThrowPlainly>()
}

/// `static native String importPdf(long session, InputStream input,
/// String name, long createdAt)`
///
/// Returns the new item's id, or a status code as a decimal string.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_importPdf<'caller>(
    mut env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
    session: jlong,
    input: JObject<'caller>,
    name: JString<'caller>,
    created_at: jlong,
) -> JString<'caller> {
    env.with_env(|env| -> jni::errors::Result<JString<'caller>> {
        let name = name.try_to_string(env)?;
        let request = ImportRequest::new(name, ItemType::Document, created_at);
        let mut buffer = Buffer::new(env)?;
        let input = JavaInput {
            env,
            stream: &input,
            buffer: &mut buffer,
        };
        let result = platform::import_pdf(Session::from_raw(session), input, request);
        buffer.wipe(env);
        match result {
            Ok(id) => env.new_string(id),
            Err(e) => env.new_string(status(Err(e)).to_string()),
        }
    })
    .resolve::<ThrowPlainly>()
}

/// `static native void clearPdf()`
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_clearPdf<'caller>(
    _env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
) {
    platform::clear_pdf();
}

/// `static native long shareCopy(int copy, long token, boolean pdf)`
///
/// Returns the size of the finished file, or a negated status code.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_shareCopy<'caller>(
    _env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
    copy: jint,
    token: jlong,
    pdf: jboolean,
) -> jlong {
    // A negative one is no copy's id.
    let copy = u32::try_from(copy).unwrap_or(u32::MAX);
    match platform::share_copy(copy, token, pdf) {
        Ok(size) => jlong::try_from(size).unwrap_or(jlong::MAX),
        Err(e) => -jlong::from(status(Err(e))),
    }
}

/// `static native int readShared(long token, long position, byte[] buffer,
/// int offset, int size)`
///
/// Returns the number of bytes copied (0 at the end), or a negated status
/// code.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_readShared<'caller>(
    mut env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
    token: jlong,
    position: jlong,
    buffer: JByteArray<'caller>,
    offset: jint,
    size: jint,
) -> jint {
    env.with_env(|env| -> jni::errors::Result<jint> {
        let (Ok(position), Ok(size)) = (u64::try_from(position), usize::try_from(size)) else {
            return Ok(-STATUS_ERROR);
        };
        let mut bytes = Zeroizing::new(vec![0u8; size.min(BUFFER_LEN)]);
        let n = match safe_copy::read_shared(token, position, &mut bytes) {
            Ok(n) => n,
            Err(e) => return Ok(-status(Err(e))),
        };
        let mut signed = Zeroizing::new(vec![0i8; n]);
        to_signed(&bytes, &mut signed);
        buffer.set_region(env, offset, &signed)?;
        Ok(n as jint)
    })
    .resolve::<ThrowPlainly>()
}

/// `static native void withdrawCopy(long token)`
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_withdrawCopy<'caller>(
    _env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
    token: jlong,
) {
    safe_copy::withdraw(token);
}

/// `static native int setThumbnail(String id, byte[] jpeg)`
///
/// Returns a status code.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_setThumbnail<'caller>(
    mut env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
    id: JString<'caller>,
    jpeg: JByteArray<'caller>,
) -> jint {
    env.with_env(|env| -> jni::errors::Result<jint> {
        let bytes = copy_array(env, &jpeg, jpeg.len(env)?)?;
        let id = id.try_to_string(env)?;
        Ok(status(platform::set_thumbnail(&id, &bytes)))
    })
    .resolve::<ThrowPlainly>()
}

/// `static native long itemSize(String id)`
///
/// Returns the plaintext size, or a negated status code.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_itemSize<'caller>(
    mut env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
    id: JString<'caller>,
) -> jlong {
    env.with_env(|env| -> jni::errors::Result<jlong> {
        Ok(match platform::item_size(&id.try_to_string(env)?) {
            Ok(size) => jlong::try_from(size).unwrap_or(jlong::MAX),
            Err(e) => -jlong::from(status(Err(e))),
        })
    })
    .resolve::<ThrowPlainly>()
}

// Results of the backup functions. They must match `VaultNative.kt`.
const BACKUP_OK: jint = 0;
const BACKUP_UNAVAILABLE: jint = 1;
const BACKUP_STOPPED: jint = 2;
const BACKUP_SIGN_IN: jint = 3;
const BACKUP_FULL: jint = 4;
const BACKUP_FAILED: jint = 5;
const BACKUP_NOT_FOUND: jint = 6;

fn backup_status(error: CoreError) -> jint {
    match error {
        CoreError::Remote(RemoteError::Unavailable) | CoreError::BackupBusy => BACKUP_UNAVAILABLE,
        CoreError::Remote(RemoteError::Cancelled) | CoreError::Locked => BACKUP_STOPPED,
        CoreError::Remote(RemoteError::SignIn) => BACKUP_SIGN_IN,
        CoreError::Remote(RemoteError::Full) => BACKUP_FULL,
        CoreError::BackupNotFound => BACKUP_NOT_FOUND,
        _ => BACKUP_FAILED,
    }
}

fn remote_result(status: jint) -> Result<(), RemoteError> {
    Err(match status {
        BACKUP_OK => return Ok(()),
        BACKUP_UNAVAILABLE => RemoteError::Unavailable,
        BACKUP_STOPPED => RemoteError::Cancelled,
        BACKUP_SIGN_IN => RemoteError::SignIn,
        BACKUP_FULL => RemoteError::Full,
        _ => RemoteError::Failed,
    })
}

/// `com.example.vault.BackupRemote` as a [`Remote`]. Only paths of encrypted
/// files and random names pass through here.
struct JavaRemote<'a, 'local> {
    env: &'a Env<'local>,
    remote: &'a JObject<'local>,
}

impl JavaRemote<'_, '_> {
    /// Calls into Java in its own frame, since a backup of thousands of files
    /// would otherwise run out of local references.
    fn call<T>(
        &self,
        f: impl FnOnce(&mut Env, &JObject) -> jni::errors::Result<T>,
    ) -> Result<T, RemoteError> {
        self.env
            .with_local_frame(8, |env| f(env, self.remote))
            .map_err(|_: jni::errors::Error| {
                self.env.exception_clear();
                RemoteError::Failed
            })
    }
}

impl Remote for JavaRemote<'_, '_> {
    fn list(&mut self) -> Result<Vec<RemoteFile>, RemoteError> {
        let listing = self.call(|env, remote| {
            let reply = env
                .call_method(
                    remote,
                    jni_str!("list"),
                    jni_sig!("()Ljava/lang/String;"),
                    &[],
                )?
                .l()?;
            env.cast_local::<JString>(reply)?.try_to_string(env)
        })?;
        // "!" and a status, or a line of id, name and size for each file.
        if let Some(status) = listing.strip_prefix('!') {
            remote_result(status.parse().unwrap_or(BACKUP_FAILED))?;
        }
        listing
            .lines()
            .map(|line| {
                let mut parts = line.split('\t');
                let mut next = || parts.next().ok_or(RemoteError::Failed);
                Ok(RemoteFile {
                    id: next()?.to_owned(),
                    name: next()?.to_owned(),
                    size: next()?.parse().map_err(|_| RemoteError::Failed)?,
                })
            })
            .collect()
    }

    fn upload(&mut self, name: &str, path: &Path) -> Result<(), RemoteError> {
        let path = path.to_str().ok_or(RemoteError::Failed)?;
        remote_result(self.call(|env, remote| {
            let name = env.new_string(name)?;
            let path = env.new_string(path)?;
            env.call_method(
                remote,
                jni_str!("upload"),
                jni_sig!("(Ljava/lang/String;Ljava/lang/String;)I"),
                &[JValue::Object(&name), JValue::Object(&path)],
            )?
            .i()
        })?)
    }

    fn download(&mut self, id: &str, path: &Path, max: u64) -> Result<(), RemoteError> {
        let path = path.to_str().ok_or(RemoteError::Failed)?;
        let max = jlong::try_from(max).map_err(|_| RemoteError::Failed)?;
        remote_result(self.call(|env, remote| {
            let id = env.new_string(id)?;
            let path = env.new_string(path)?;
            env.call_method(
                remote,
                jni_str!("download"),
                jni_sig!("(Ljava/lang/String;Ljava/lang/String;J)I"),
                &[
                    JValue::Object(&id),
                    JValue::Object(&path),
                    JValue::Long(max),
                ],
            )?
            .i()
        })?)
    }

    fn delete(&mut self, id: &str) -> Result<(), RemoteError> {
        remote_result(self.call(|env, remote| {
            let id = env.new_string(id)?;
            env.call_method(
                remote,
                jni_str!("delete"),
                jni_sig!("(Ljava/lang/String;)I"),
                &[JValue::Object(&id)],
            )?
            .i()
        })?)
    }

    fn progress(&mut self, done: u64, total: u64) {
        let to_long = |n: u64| JValue::Long(jlong::try_from(n).unwrap_or(jlong::MAX));
        // Only for show.
        let _ = self.call(|env, remote| {
            env.call_method(
                remote,
                jni_str!("progress"),
                jni_sig!("(JJ)V"),
                &[to_long(done), to_long(total)],
            )?
            .v()
        });
    }

    fn cancelled(&self) -> bool {
        self.call(|env, remote| {
            env.call_method(remote, jni_str!("cancelled"), jni_sig!("()Z"), &[])?
                .z()
        })
        .unwrap_or(true)
    }
}

fn root_dir(env: &Env, root: &JString) -> jni::errors::Result<PathBuf> {
    Ok(PathBuf::from(root.try_to_string(env)?))
}

/// `static native int backupNeeds(String root)`
///
/// Returns 0 if no vault has backup on, 1 if only Wi-Fi will do, 2 for any
/// network; plus 4 if something is waiting to be uploaded.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_backupNeeds<'caller>(
    mut env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
    root: JString<'caller>,
) -> jint {
    env.with_env(|env| -> jni::errors::Result<jint> {
        let root = root_dir(env, &root)?;
        let needs = match platform::backup_needs(&root) {
            Ok(Needs::Nothing) | Err(_) => return Ok(0),
            Ok(Needs::Wifi) => 1,
            Ok(Needs::Network) => 2,
        };
        let pending = platform::backup_pending(&root).unwrap_or(true);
        Ok(needs + if pending { 4 } else { 0 })
    })
    .resolve::<ThrowPlainly>()
}

/// `static native int runBackup(String root, boolean metered,
/// BackupRemote remote)`
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_runBackup<'caller>(
    mut env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
    root: JString<'caller>,
    metered: jboolean,
    remote: JObject<'caller>,
) -> jint {
    env.with_env(|env| -> jni::errors::Result<jint> {
        let root = root_dir(env, &root)?;
        let mut remote = JavaRemote {
            env,
            remote: &remote,
        };
        Ok(match platform::run_backup(&root, metered, &mut remote) {
            Ok(_) => BACKUP_OK,
            Err(e) => backup_status(e),
        })
    })
    .resolve::<ThrowPlainly>()
}

/// `static native int fetchBackups(String root, BackupRemote remote)`
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_fetchBackups<'caller>(
    mut env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
    root: JString<'caller>,
    remote: JObject<'caller>,
) -> jint {
    env.with_env(|env| -> jni::errors::Result<jint> {
        let root = root_dir(env, &root)?;
        let mut remote = JavaRemote {
            env,
            remote: &remote,
        };
        Ok(match platform::fetch_backups(&root, &mut remote) {
            Ok(()) => BACKUP_OK,
            Err(e) => backup_status(e),
        })
    })
    .resolve::<ThrowPlainly>()
}

/// `static native int downloadBackup(BackupRemote remote)`
///
/// Returns the number of damaged items, or a negated status.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_downloadBackup<'caller>(
    mut env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
    remote: JObject<'caller>,
) -> jint {
    env.with_env(|env| -> jni::errors::Result<jint> {
        let mut remote = JavaRemote {
            env,
            remote: &remote,
        };
        Ok(match platform::download_backup(&mut remote) {
            Ok(damaged) => jint::try_from(damaged).unwrap_or(jint::MAX),
            Err(e) => -backup_status(e),
        })
    })
    .resolve::<ThrowPlainly>()
}

/// `static native long takePanic()`
///
/// Where Rust last panicked, for crash reports: a hash of the source file's
/// path in the upper 32 bits, the line in the lower. 0 if it hasn't since the
/// last call.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_example_vault_VaultNative_takePanic<'caller>(
    _env: EnvUnowned<'caller>,
    _class: JClass<'caller>,
) -> jlong {
    panics::take().cast_signed()
}
