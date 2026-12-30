//! C entry points for Swift (`app/ios/Runner/VaultNative.swift`), declared in
//! `app/ios/Runner/VaultNative.h`. What `android.rs` is for Kotlin: keys and
//! content go straight between Swift and Rust, never through Dart.
//!
//! There are no `unsafe` blocks here. Swift passes buffers of fixed sizes, so
//! each parameter is a plain reference to an array. What the compiler can't
//! check is Swift's side of that: the header marks which pointers may be null,
//! and `VaultNative.swift` is the only file that makes them, with the sizes
//! given here. Both must be changed together.
//!
//! Text is UTF-8 in a [`Text`], filled up with zeros. Errors become a status
//! code and are never described or logged. No panic gets out.

use std::ffi::c_void;
use std::io::{self, Read, Write};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::Path;
use std::sync::Arc;

use vault_core::backup::{Needs, Remote, RemoteError, RemoteFile};
use vault_core::media::mp4::{AudioTrack, Mp4Info, TrackKind, VideoTrack};
use vault_core::store::{ImportRequest, ItemType};
use vault_core::{DeviceKey, DeviceKeyError, PlatformKey};
use zeroize::{Zeroize, Zeroizing};

use crate::api::vault::{parse_album, VaultError};
use crate::documents::Session;
use crate::platform::{self, backup_status, remote_result, BACKUP_FAILED};
use crate::safe_copy;

/// Bytes copied between Swift and Rust at a time.
const BUFFER_LEN: usize = 64 * 1024;
const KEY_LEN: usize = 32;
/// An item's or album's id, as hexadecimal digits.
const ID_LEN: usize = 32;
/// The longest text, such as a file name. iOS allows 255 bytes for one.
const TEXT_LEN: usize = 1024;
/// A thumbnail that Swift made is far smaller.
const MAX_THUMBNAIL: u64 = 4 * 1024 * 1024;
/// So is a page of a document, which it makes no larger than 3000 pixels.
const MAX_PAGE: u64 = 64 * 1024 * 1024;
/// And one encoded video frame.
const MAX_FRAME: u64 = 16 * 1024 * 1024;

type Buffer = [u8; BUFFER_LEN];
type Id = [u8; ID_LEN];
type Text = [u8; TEXT_LEN];

const STATUS_OK: i32 = 0;
const STATUS_WRONG_KEY: i32 = 1;
const STATUS_LOCKED: i32 = 2;
const STATUS_ERROR: i32 = 3;

fn status(error: &VaultError) -> i32 {
    match error {
        VaultError::WrongSecretOrCorrupted | VaultError::InvalidInput => STATUS_WRONG_KEY,
        VaultError::Locked => STATUS_LOCKED,
        _ => STATUS_ERROR,
    }
}

/// Runs `f`, which may not unwind into Swift.
fn guarded<T>(f: impl FnOnce() -> Result<T, VaultError>) -> Result<T, i32> {
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(result) => result.map_err(|e| status(&e)),
        Err(_) => Err(STATUS_ERROR),
    }
}

fn to_status(result: Result<(), i32>) -> i32 {
    result.err().unwrap_or(STATUS_OK)
}

fn text(bytes: &[u8]) -> Result<&str, VaultError> {
    let end = bytes.iter().position(|b| *b == 0).unwrap_or(bytes.len());
    let used = bytes.get(..end).unwrap_or_default();
    std::str::from_utf8(used).map_err(|_| VaultError::InvalidInput)
}

/// Where Swift's bytes come from. `read` fills the start of a buffer and
/// returns how many bytes it wrote: 0 at the end, negative if it failed.
#[repr(C)]
pub struct VaultInput {
    context: *mut c_void,
    read: extern "C" fn(*mut c_void, &mut Buffer) -> i32,
}

/// [`VaultInput`] as a [`Read`].
struct SwiftInput<'a> {
    source: &'a VaultInput,
    buffer: Box<Zeroizing<Buffer>>,
    start: usize,
    end: usize,
}

impl<'a> SwiftInput<'a> {
    fn new(source: &'a VaultInput) -> Self {
        Self {
            source,
            buffer: Box::new(Zeroizing::new([0; BUFFER_LEN])),
            start: 0,
            end: 0,
        }
    }
}

impl Read for SwiftInput<'_> {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        if out.is_empty() {
            return Ok(0);
        }
        if self.start == self.end {
            let read = (self.source.read)(self.source.context, &mut self.buffer);
            self.start = 0;
            self.end = 0;
            self.end = usize::try_from(read)
                .ok()
                .filter(|n| *n <= BUFFER_LEN)
                .ok_or(io::ErrorKind::Other)?;
        }
        let waiting = self.buffer.get(self.start..self.end).unwrap_or_default();
        let n = waiting.len().min(out.len());
        for (dst, src) in out.iter_mut().zip(waiting) {
            *dst = *src;
        }
        self.start += n;
        Ok(n)
    }
}

/// Where decrypted bytes go. `write` gets a buffer and how much of it to use,
/// and returns 0, or anything else if it failed.
#[repr(C)]
pub struct VaultOutput {
    context: *mut c_void,
    write: extern "C" fn(*mut c_void, &Buffer, i32) -> i32,
}

/// [`VaultOutput`] as a [`Write`].
struct SwiftOutput<'a> {
    target: &'a VaultOutput,
    buffer: Box<Zeroizing<Buffer>>,
}

impl Write for SwiftOutput<'_> {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        let n = bytes.len().min(BUFFER_LEN);
        for (dst, src) in self.buffer.iter_mut().zip(bytes) {
            *dst = *src;
        }
        let len = i32::try_from(n).map_err(|_| io::ErrorKind::Other)?;
        match (self.target.write)(self.target.context, &self.buffer, len) {
            0 => Ok(n),
            _ => Err(io::ErrorKind::Other.into()),
        }
    }

    /// Swift closes its file itself.
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

// Results of a `HardwareKey`. They must match `HardwareKey.swift`.
const KEY_OK: i32 = 0;
const KEY_LOST: i32 = 1;

/// `HardwareKey.swift` as a [`DeviceKey`].
struct SwiftKey {
    ensure: extern "C" fn() -> i32,
    mac: extern "C" fn(&mut [u8; KEY_LEN]) -> i32,
}

fn key_result(status: i32) -> Result<(), DeviceKeyError> {
    match status {
        KEY_OK => Ok(()),
        KEY_LOST => Err(DeviceKeyError::Lost),
        _ => Err(DeviceKeyError::Unavailable),
    }
}

impl DeviceKey for SwiftKey {
    fn ensure(&self) -> Result<(), DeviceKeyError> {
        key_result((self.ensure)())
    }

    fn mac(&self, input: &[u8; KEY_LEN]) -> Result<Zeroizing<[u8; KEY_LEN]>, DeviceKeyError> {
        let mut data = Zeroizing::new(*input);
        key_result((self.mac)(&mut data))?;
        Ok(data)
    }
}

/// Makes vaults opened from now on use the key in the Secure Enclave.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_set_hardware_key(
    ensure: extern "C" fn() -> i32,
    mac: extern "C" fn(&mut [u8; KEY_LEN]) -> i32,
) {
    platform::set_device_key(Arc::new(SwiftKey { ensure, mac }));
}

/// Unlocks the vault that has this platform key. Returns a status code.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_unlock_with_platform_key(key: &[u8; KEY_LEN]) -> i32 {
    to_status(guarded(|| {
        platform::unlock_with_platform_key(&PlatformKey::from_slice(key)?)
    }))
}

/// Enrols this platform key for the open vault. Returns a status code.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_enroll_platform_key(key: &[u8; KEY_LEN]) -> i32 {
    to_status(guarded(|| {
        platform::enroll_platform_key(&PlatformKey::from_slice(key)?)
    }))
}

/// What the functions that add something need, or a negated status code.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_session() -> i64 {
    match guarded(platform::session) {
        Ok(session) => session.to_raw(),
        Err(status) => -i64::from(status),
    }
}

/// Encrypts everything from `input` into the open vault, writes the new item's
/// id to `id` and returns a status code. `kind` is 0 photo, 1 video, 2 file.
#[allow(unsafe_code, clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_import(
    session: i64,
    input: &VaultInput,
    name: &Text,
    kind: i32,
    created_at: i64,
    album: Option<&Id>,
    thumbnail: Option<&VaultInput>,
    without_location: bool,
    id: &mut Id,
) -> i32 {
    to_status(guarded(|| {
        let kind = match kind {
            0 => ItemType::Photo,
            1 => ItemType::Video,
            _ => ItemType::File,
        };
        let mut request = ImportRequest::new(text(name)?, kind, created_at);
        if let Some(album) = album {
            request.album = Some(parse_album(text(album)?)?);
        }
        if let Some(thumbnail) = thumbnail {
            request.thumbnail = read_thumbnail(SwiftInput::new(thumbnail));
        }
        let session = Session::from_raw(session);
        let input = SwiftInput::new(input);
        let new = if without_location {
            platform::import_without_location(session, input, request)?
        } else {
            platform::import(session, input, request)?
        };
        for (dst, src) in id.iter_mut().zip(new.bytes()) {
            *dst = src;
        }
        Ok(())
    }))
}

/// None if it can't be read. The item is worth more than its thumbnail.
fn read_thumbnail(input: impl Read) -> Option<Vec<u8>> {
    // Room for all of it from the start: growing would leave copies behind.
    let mut jpeg = Vec::with_capacity(usize::try_from(MAX_THUMBNAIL).ok()?);
    if input.take(MAX_THUMBNAIL).read_to_end(&mut jpeg).is_err() || jpeg.is_empty() {
        jpeg.zeroize();
        return None;
    }
    Some(jpeg) // the request zeroizes it
}

/// Reads the `len` bytes of a page's picture.
fn read_page(input: &VaultInput, len: u64) -> Result<Zeroizing<Vec<u8>>, VaultError> {
    read_all(input, len, MAX_PAGE)
}

/// Reads exactly `len` bytes, if that is no more than `max`.
fn read_all(input: &VaultInput, len: u64, max: u64) -> Result<Zeroizing<Vec<u8>>, VaultError> {
    if len > max {
        return Err(VaultError::InvalidInput);
    }
    let len = usize::try_from(len).map_err(|_| VaultError::InvalidInput)?;
    // Not `read_to_end`: growing would leave copies behind.
    let mut page = Zeroizing::new(vec![0; len]);
    SwiftInput::new(input)
        .read_exact(&mut page)
        .map_err(|_| VaultError::InvalidInput)?;
    Ok(page)
}

/// How the phone's encoder describes the picture and the sound of a video.
#[repr(C)]
pub struct VideoFormat {
    width: i32,
    height: i32,
    /// Clockwise degrees to turn it for viewing.
    rotation: i32,
    /// How many bytes of the parameter sets below are used.
    sps_len: i32,
    pps_len: i32,
    /// 0 for no sound.
    sample_rate: i32,
    channels: i32,
    sps: [u8; PARAMETERS_LEN],
    pps: [u8; PARAMETERS_LEN],
    /// The AAC `AudioSpecificConfig`.
    audio_config: [u8; 2],
}

/// Room for a parameter set. The encoder's take a few dozen bytes.
const PARAMETERS_LEN: usize = 256;

fn mp4_info(
    format: &VideoFormat,
    created_at: i64,
    location: Option<&Text>,
) -> Result<Mp4Info, VaultError> {
    let invalid = |_| VaultError::InvalidInput;
    let part = |bytes: &[u8], len: i32| {
        let len = usize::try_from(len).map_err(invalid)?;
        let part = bytes.get(..len).ok_or(VaultError::InvalidInput)?;
        Ok::<_, VaultError>(part.to_vec())
    };
    Ok(Mp4Info {
        created_at,
        rotation: format.rotation.try_into().map_err(invalid)?,
        location: location
            .map(|l| text(l).map(|l| Zeroizing::new(l.to_owned())))
            .transpose()?,
        video: VideoTrack {
            width: format.width.try_into().map_err(invalid)?,
            height: format.height.try_into().map_err(invalid)?,
            sps: part(&format.sps, format.sps_len)?,
            pps: part(&format.pps, format.pps_len)?,
        },
        audio: if format.sample_rate == 0 {
            None
        } else {
            Some(AudioTrack {
                sample_rate: format.sample_rate.try_into().map_err(invalid)?,
                channels: format.channels.try_into().map_err(invalid)?,
                config: format.audio_config.to_vec(),
            })
        },
    })
}

/// Starts a video in the open vault. `location` is ISO 6709. Returns a status
/// code.
#[allow(unsafe_code, clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_start_recording(
    session: i64,
    name: &Text,
    created_at: i64,
    album: Option<&Id>,
    location: Option<&Text>,
    thumbnail: Option<&VaultInput>,
    format: &VideoFormat,
) -> i32 {
    to_status(guarded(|| {
        let mut request = ImportRequest::new(text(name)?, ItemType::Video, created_at);
        if let Some(album) = album {
            request.album = Some(parse_album(text(album)?)?);
        }
        if let Some(thumbnail) = thumbnail {
            request.thumbnail = read_thumbnail(SwiftInput::new(thumbnail));
        }
        let info = mp4_info(format, created_at, location)?;
        platform::start_recording(Session::from_raw(session), request, info)
    }))
}

/// Adds an encoded frame of `len` bytes. Waits if encrypting can't keep up.
/// Returns a status code.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_record_sample(
    audio: bool,
    data: &VaultInput,
    len: u64,
    time_us: i64,
    keyframe: bool,
) -> i32 {
    to_status(guarded(|| {
        let data = read_all(data, len, MAX_FRAME)?;
        let track = if audio {
            TrackKind::Audio
        } else {
            TrackKind::Video
        };
        platform::record_sample(track, &data, time_us, keyframe)
    }))
}

/// Completes the video and writes the new item's id. Returns a status code.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_finish_recording(id: &mut Id) -> i32 {
    to_status(guarded(|| {
        let new = platform::finish_recording()?;
        for (dst, src) in id.iter_mut().zip(new.bytes()) {
            *dst = src;
        }
        Ok(())
    }))
}

/// Drops the video that is being recorded, if any.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_cancel_recording() {
    let _ = guarded(|| {
        platform::cancel_recording();
        Ok(())
    });
}

/// Adds a photo (JPEG or PNG) of `len` bytes to the scan. Returns the new
/// page's id, or a negated status code.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_add_scan_page(session: i64, photo: &VaultInput, len: u64) -> i32 {
    let page = guarded(|| {
        let photo = read_page(photo, len)?;
        let id = platform::add_scan_page(Session::from_raw(session), &photo)?;
        i32::try_from(id).map_err(|_| VaultError::Internal)
    });
    page.unwrap_or_else(|status| -status)
}

/// Adds the picture (JPEG) of the next page of a PDF, before
/// [`vaultnest_import_pdf`]. Returns a status code.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_add_pdf_page(session: i64, jpeg: &VaultInput, len: u64) -> i32 {
    to_status(guarded(|| {
        let jpeg = read_page(jpeg, len)?;
        platform::add_pdf_page(Session::from_raw(session), &jpeg)
    }))
}

/// Encrypts a PDF into the vault with those pictures, writes the new item's id
/// to `id` and returns a status code.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_import_pdf(
    session: i64,
    input: &VaultInput,
    name: &Text,
    created_at: i64,
    id: &mut Id,
) -> i32 {
    to_status(guarded(|| {
        let request = ImportRequest::new(text(name)?, ItemType::Document, created_at);
        let session = Session::from_raw(session);
        let new = platform::import_pdf(session, SwiftInput::new(input), request)?;
        for (dst, src) in id.iter_mut().zip(new.bytes()) {
            *dst = src;
        }
        Ok(())
    }))
}

/// Drops the pictures added so far.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_clear_pdf() {
    // A panic has nothing to report here, but may not get out.
    let _ = guarded(|| {
        platform::clear_pdf();
        Ok(())
    });
}

/// Finishes the copy that Dart made and keeps it for other apps, under a
/// `token` that Swift chose at random. Returns its size, or a negated status
/// code.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_share_copy(copy: u32, token: i64, pdf: bool) -> i64 {
    let size = guarded(|| {
        let size = platform::share_copy(copy, token, pdf)?;
        i64::try_from(size).map_err(|_| VaultError::Internal)
    });
    size.unwrap_or_else(|status| -i64::from(status))
}

/// Copies that file from `position` on. Returns how many bytes, 0 at the end,
/// or a negated status code.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_read_shared(token: i64, position: u64, buffer: &mut Buffer) -> i32 {
    let read = guarded(|| {
        let n = safe_copy::read_shared(token, position, buffer)?;
        i32::try_from(n).map_err(|_| VaultError::Internal)
    });
    read.unwrap_or_else(|status| -status)
}

/// Wipes that file, unless another one took its place.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_withdraw_copy(token: i64) {
    // A panic has nothing to report here, but may not get out.
    let _ = guarded(|| {
        safe_copy::withdraw(token);
        Ok(())
    });
}

/// Decrypts an item to `output` and returns a status code. Unless it is 0,
/// discard what was written.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_export(id: &Id, output: &VaultOutput) -> i32 {
    to_status(guarded(|| {
        let output = SwiftOutput {
            target: output,
            buffer: Box::new(Zeroizing::new([0; BUFFER_LEN])),
        };
        platform::export(text(id)?, output)
    }))
}

/// Decrypts up to `size` bytes of an item from `position` on. Returns how many
/// were copied, 0 at the end, or a negated status code.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_read_at(id: &Id, position: u64, buffer: &mut Buffer, size: i32) -> i32 {
    let read = guarded(|| {
        let size = usize::try_from(size).map_err(|_| VaultError::InvalidInput)?;
        let part = buffer.get_mut(..size).ok_or(VaultError::InvalidInput)?;
        let n = platform::read_at(text(id)?, position, part)?;
        i32::try_from(n).map_err(|_| VaultError::Internal)
    });
    read.unwrap_or_else(|status| -status)
}

/// An item's size in bytes, or a negated status code.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_item_size(id: &Id) -> i64 {
    let size = guarded(|| {
        let size = platform::item_size(text(id)?)?;
        i64::try_from(size).map_err(|_| VaultError::Internal)
    });
    size.unwrap_or_else(|status| -i64::from(status))
}

/// Backup storage, which Swift implements. Paths of encrypted files and random
/// names only. The functions return one of the `BACKUP_` results.
#[repr(C)]
pub struct VaultRemote {
    context: *mut c_void,
    /// Asks the storage what it has. `next` then gives it out.
    list: extern "C" fn(*mut c_void) -> i32,
    /// Writes a file's id, name and size. Returns 1, or 0 after the last one.
    next: extern "C" fn(*mut c_void, &mut Text, &mut Text, &mut u64) -> i32,
    /// Stores a file: name, path.
    upload: extern "C" fn(*mut c_void, &Text, &Text) -> i32,
    /// Writes one to a path: id, path, and how long it may be.
    download: extern "C" fn(*mut c_void, &Text, &Text, u64) -> i32,
    delete: extern "C" fn(*mut c_void, &Text) -> i32,
    progress: extern "C" fn(*mut c_void, u64, u64),
    cancelled: extern "C" fn(*mut c_void) -> bool,
}

struct SwiftRemote<'a>(&'a VaultRemote);

fn padded(value: &str) -> Result<Box<Text>, RemoteError> {
    let mut text = Box::new([0; TEXT_LEN]);
    text.get_mut(..value.len())
        .ok_or(RemoteError::Failed)?
        .copy_from_slice(value.as_bytes());
    Ok(text)
}

fn path_text(path: &Path) -> Result<Box<Text>, RemoteError> {
    padded(path.to_str().ok_or(RemoteError::Failed)?)
}

impl Remote for SwiftRemote<'_> {
    fn list(&mut self) -> Result<Vec<RemoteFile>, RemoteError> {
        remote_result((self.0.list)(self.0.context))?;
        let mut files = Vec::new();
        loop {
            let (mut id, mut name) = (Box::new([0; TEXT_LEN]), Box::new([0; TEXT_LEN]));
            let mut size = 0;
            match (self.0.next)(self.0.context, &mut id, &mut name, &mut size) {
                0 => return Ok(files),
                1 => {}
                _ => return Err(RemoteError::Failed),
            }
            let owned = |bytes: &Text| {
                let text = text(bytes).map_err(|_| RemoteError::Failed)?;
                Ok::<_, RemoteError>(text.to_owned())
            };
            files.push(RemoteFile {
                id: owned(&id)?,
                name: owned(&name)?,
                size,
            });
        }
    }

    fn upload(&mut self, name: &str, path: &Path) -> Result<(), RemoteError> {
        let (name, path) = (padded(name)?, path_text(path)?);
        remote_result((self.0.upload)(self.0.context, &name, &path))
    }

    fn download(&mut self, id: &str, path: &Path, max: u64) -> Result<(), RemoteError> {
        let (id, path) = (padded(id)?, path_text(path)?);
        remote_result((self.0.download)(self.0.context, &id, &path, max))
    }

    fn delete(&mut self, id: &str) -> Result<(), RemoteError> {
        remote_result((self.0.delete)(self.0.context, &*padded(id)?))
    }

    fn progress(&mut self, done: u64, total: u64) {
        (self.0.progress)(self.0.context, done, total);
    }

    fn cancelled(&self) -> bool {
        (self.0.cancelled)(self.0.context)
    }
}

/// Runs a step of a backup or restore, which may not unwind into Swift.
/// Returns a count, or a negated result.
fn backup_step(f: impl FnOnce() -> Result<usize, i32>) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(f)).unwrap_or(Err(BACKUP_FAILED));
    result.map_or_else(|e| -e, |n| i32::try_from(n).unwrap_or(i32::MAX))
}

fn root(bytes: &Text) -> Result<&Path, i32> {
    text(bytes).map(Path::new).map_err(|_| BACKUP_FAILED)
}

/// Returns 0 if no vault under `root` has backup on, 1 if only Wi-Fi will do,
/// 2 for any network; plus 4 if something is waiting to be uploaded.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_backup_needs(root_dir: &Text) -> i32 {
    let needs = backup_step(|| {
        let root = root(root_dir)?;
        let needs = match platform::backup_needs(root).map_err(backup_status)? {
            Needs::Nothing => return Ok(0),
            Needs::Wifi => 1,
            Needs::Network => 2,
        };
        let pending = platform::backup_pending(root).unwrap_or(true);
        Ok(needs + if pending { 4 } else { 0 })
    });
    needs.max(0)
}

/// Uploads what is new, for every vault under `root` with backup on. The
/// vaults may be locked. Returns 0, or a negated result.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_run_backup(
    root_dir: &Text,
    metered: bool,
    remote: &VaultRemote,
) -> i32 {
    backup_step(|| {
        platform::run_backup(root(root_dir)?, metered, &mut SwiftRemote(remote))
            .map(|_| 0)
            .map_err(backup_status)
    })
}

/// First step of a restore: downloads what is needed to try a secret. Returns
/// 0, or a negated result.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_fetch_backups(root_dir: &Text, remote: &VaultRemote) -> i32 {
    backup_step(|| {
        platform::fetch_backups(root(root_dir)?, &mut SwiftRemote(remote))
            .map(|()| 0)
            .map_err(backup_status)
    })
}

/// Third step, after Dart opened the backup. Returns how many items are
/// damaged, or a negated result.
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn vaultnest_download_backup(remote: &VaultRemote) -> i32 {
    backup_step(|| platform::download_backup(&mut SwiftRemote(remote)).map_err(backup_status))
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::ptr;

    use super::*;

    thread_local! {
        static SOURCE: RefCell<Vec<u8>> = const { RefCell::new(Vec::new()) };
        static WRITTEN: RefCell<Vec<u8>> = const { RefCell::new(Vec::new()) };
    }

    /// Hands out SOURCE, at most 7 bytes at a time.
    extern "C" fn read(_: *mut c_void, buffer: &mut Buffer) -> i32 {
        SOURCE.with_borrow_mut(|source| {
            let n = source.len().min(7);
            for (dst, src) in buffer.iter_mut().zip(source.drain(..n)) {
                *dst = src;
            }
            i32::try_from(n).expect("small")
        })
    }

    extern "C" fn fails(_: *mut c_void, _: &mut Buffer) -> i32 {
        -1
    }

    extern "C" fn claims_too_much(_: *mut c_void, _: &mut Buffer) -> i32 {
        i32::MAX
    }

    extern "C" fn write(_: *mut c_void, buffer: &Buffer, len: i32) -> i32 {
        let len = usize::try_from(len).expect("positive");
        WRITTEN.with_borrow_mut(|written| written.extend_from_slice(&buffer[..len]));
        0
    }

    extern "C" fn disk_full(_: *mut c_void, _: &Buffer, _: i32) -> i32 {
        1
    }

    fn input(read: extern "C" fn(*mut c_void, &mut Buffer) -> i32) -> VaultInput {
        VaultInput {
            context: ptr::null_mut(),
            read,
        }
    }

    #[test]
    fn reads_all_of_swifts_bytes() {
        let bytes: Vec<u8> = (0..100).collect();
        SOURCE.set(bytes.clone());
        let source = input(read);
        let mut out = Vec::new();
        SwiftInput::new(&source)
            .read_to_end(&mut out)
            .expect("read");
        assert_eq!(out, bytes);
    }

    #[test]
    fn a_failed_read_is_not_the_end() {
        for bad in [input(fails), input(claims_too_much)] {
            let mut out = Vec::new();
            assert!(SwiftInput::new(&bad).read_to_end(&mut out).is_err());
            assert!(out.is_empty());
            assert!(read_thumbnail(SwiftInput::new(&bad)).is_none());
        }
    }

    #[test]
    fn a_page_is_read_whole_or_not_at_all() {
        let bytes: Vec<u8> = (0..100).collect();
        SOURCE.set(bytes.clone());
        assert!(*read_page(&input(read), 100).expect("page") == bytes);
        // Less than promised, a failure, and more than any page has.
        SOURCE.set(bytes);
        assert!(read_page(&input(read), 101).is_err());
        assert!(read_page(&input(fails), 1).is_err());
        assert!(read_page(&input(read), MAX_PAGE + 1).is_err());
    }

    #[test]
    fn a_video_is_described_only_with_sizes_that_fit() {
        let format = || VideoFormat {
            width: 1920,
            height: 1080,
            rotation: 90,
            sps_len: 4,
            pps_len: 2,
            sample_rate: 48_000,
            channels: 1,
            sps: [1; PARAMETERS_LEN],
            pps: [2; PARAMETERS_LEN],
            audio_config: [0x11, 0x88],
        };
        let info = mp4_info(&format(), 5, None).expect("info");
        assert_eq!((info.video.width, info.rotation), (1920, 90));
        assert_eq!((info.video.sps, info.video.pps), (vec![1; 4], vec![2; 2]));
        assert_eq!(info.audio.expect("sound").config, [0x11, 0x88]);
        let silent = VideoFormat {
            sample_rate: 0,
            ..format()
        };
        assert!(mp4_info(&silent, 5, None).expect("info").audio.is_none());

        for bad in [
            VideoFormat {
                sps_len: 257,
                ..format()
            },
            VideoFormat {
                pps_len: -1,
                ..format()
            },
            VideoFormat {
                width: 70_000,
                ..format()
            },
            VideoFormat {
                rotation: -90,
                ..format()
            },
        ] {
            assert!(mp4_info(&bad, 5, None).is_err());
        }
    }

    #[test]
    fn writes_in_parts_and_reports_failure() {
        let buffer = || Box::new(Zeroizing::new([0; BUFFER_LEN]));
        let mut target = VaultOutput {
            context: ptr::null_mut(),
            write,
        };
        let bytes: Vec<u8> = (0..=250).cycle().take(BUFFER_LEN + 9).collect();
        WRITTEN.take();
        SwiftOutput {
            target: &target,
            buffer: buffer(),
        }
        .write_all(&bytes)
        .expect("write");
        assert!(WRITTEN.take() == bytes);

        target.write = disk_full;
        let mut full = SwiftOutput {
            target: &target,
            buffer: buffer(),
        };
        assert!(full.write_all(b"x").is_err());
    }

    #[test]
    fn text_ends_at_the_first_zero() {
        let mut name = [0; TEXT_LEN];
        name[..5].copy_from_slice(
            "ä.p"
                .as_bytes()
                .iter()
                .chain(b"d")
                .copied()
                .collect::<Vec<_>>()
                .as_slice(),
        );
        assert_eq!(text(&name), Ok("ä.pd"));
        assert_eq!(text(&[b'a'; 32]), Ok("a".repeat(32).as_str()));
        assert_eq!(text(&[0xff, 0]), Err(VaultError::InvalidInput));
    }

    #[test]
    fn a_panic_becomes_a_status() {
        assert_eq!(guarded::<()>(|| panic!("no")), Err(STATUS_ERROR));
    }

    #[test]
    fn sizes_that_make_no_sense_are_refused() {
        let mut buffer = Box::new([0; BUFFER_LEN]);
        let id = [b'0'; ID_LEN];
        assert_eq!(
            vaultnest_read_at(&id, 0, &mut buffer, -1),
            -STATUS_WRONG_KEY
        );
        let more = i32::try_from(BUFFER_LEN + 1).expect("small");
        assert_eq!(
            vaultnest_read_at(&id, 0, &mut buffer, more),
            -STATUS_WRONG_KEY
        );
    }

    #[test]
    fn swifts_key_answers_or_says_why_not() {
        extern "C" fn ok() -> i32 {
            KEY_OK
        }
        extern "C" fn lost() -> i32 {
            KEY_LOST
        }
        extern "C" fn invert(data: &mut [u8; KEY_LEN]) -> i32 {
            data.iter_mut().for_each(|b| *b = !*b);
            KEY_OK
        }
        // Writes something, but it must not be used.
        extern "C" fn no_key(data: &mut [u8; KEY_LEN]) -> i32 {
            *data = [1; KEY_LEN];
            KEY_LOST
        }
        extern "C" fn unknown(_: &mut [u8; KEY_LEN]) -> i32 {
            -7
        }

        let key = |ensure, mac| SwiftKey { ensure, mac };
        let input = [0x0f; KEY_LEN];
        assert_eq!(key(ok, invert).ensure(), Ok(()));
        assert!(*key(ok, invert).mac(&input).expect("mac") == [0xf0; KEY_LEN]);
        assert_eq!(key(lost, no_key).ensure(), Err(DeviceKeyError::Lost));
        assert_eq!(
            key(ok, no_key).mac(&input).err(),
            Some(DeviceKeyError::Lost)
        );
        assert_eq!(
            key(ok, unknown).mac(&input).err(),
            Some(DeviceKeyError::Unavailable)
        );
    }

    // A storage in memory, for one test: (id, name, content).
    thread_local! {
        static STORED: RefCell<Vec<(String, String, Vec<u8>)>> = const { RefCell::new(Vec::new()) };
        static LISTED: RefCell<usize> = const { RefCell::new(0) };
    }

    fn fake_remote() -> VaultRemote {
        fn read(bytes: &Text) -> &str {
            text(bytes).expect("text")
        }
        extern "C" fn list(_: *mut c_void) -> i32 {
            LISTED.set(0);
            platform::BACKUP_OK
        }
        extern "C" fn next(_: *mut c_void, id: &mut Text, name: &mut Text, size: &mut u64) -> i32 {
            STORED.with_borrow(|stored| {
                let Some(file) = stored.get(LISTED.take()) else {
                    return 0;
                };
                LISTED.set(stored.iter().position(|f| f == file).expect("there") + 1);
                *id = *padded(&file.0).expect("short");
                *name = *padded(&file.1).expect("short");
                *size = file.2.len() as u64;
                1
            })
        }
        extern "C" fn upload(_: *mut c_void, name: &Text, path: &Text) -> i32 {
            let content = std::fs::read(read(path)).expect("read");
            let name = read(name).to_owned();
            STORED.with_borrow_mut(|s| s.push((format!("id-{name}"), name, content)));
            platform::BACKUP_OK
        }
        extern "C" fn download(_: *mut c_void, id: &Text, path: &Text, max: u64) -> i32 {
            STORED.with_borrow(|stored| {
                let file = stored.iter().find(|f| f.0 == read(id)).expect("known");
                assert!(file.2.len() as u64 <= max);
                std::fs::write(read(path), &file.2).expect("write");
            });
            platform::BACKUP_OK
        }
        extern "C" fn delete(_: *mut c_void, id: &Text) -> i32 {
            STORED.with_borrow_mut(|s| s.retain(|f| f.0 != read(id)));
            platform::BACKUP_OK
        }
        extern "C" fn progress(_: *mut c_void, done: u64, total: u64) {
            assert!(done <= total);
        }
        extern "C" fn cancelled(_: *mut c_void) -> bool {
            false
        }
        VaultRemote {
            context: ptr::null_mut(),
            list,
            next,
            upload,
            download,
            delete,
            progress,
            cancelled,
        }
    }

    #[test]
    fn files_go_to_swift_and_come_back() {
        STORED.take();
        let dir = tempfile::tempdir().expect("tempdir");
        let (here, back) = (dir.path().join("here"), dir.path().join("back"));
        std::fs::write(&here, b"sealed").expect("write");
        let fake = fake_remote();
        let mut remote = SwiftRemote(&fake);
        for name in ["a", "b"] {
            remote.upload(name, &here).expect("upload");
        }
        let files = remote.list().expect("list");
        assert_eq!(files.len(), 2);
        assert_eq!((files[1].name.as_str(), files[1].size), ("b", 6));
        remote.download("id-b", &back, 6).expect("download");
        assert!(std::fs::read(&back).expect("read") == b"sealed");
        remote.delete("id-a").expect("delete");
        assert_eq!(remote.list().expect("list").len(), 1);
        // Never cut off: a shorter path would be another file.
        let long = "x".repeat(TEXT_LEN + 1);
        assert_eq!(remote.upload(&long, &here), Err(RemoteError::Failed));
    }

    #[test]
    fn why_a_backup_failed_reaches_rust() {
        extern "C" fn sign_in(_: *mut c_void) -> i32 {
            platform::BACKUP_SIGN_IN
        }
        let mut fake = fake_remote();
        fake.list = sign_in;
        assert_eq!(SwiftRemote(&fake).list(), Err(RemoteError::SignIn));

        let dir = tempfile::tempdir().expect("tempdir");
        let root = path_text(dir.path()).expect("short");
        assert_eq!(vaultnest_backup_needs(&root), 0);
        assert_eq!(vaultnest_run_backup(&root, false, &fake), 0);
        assert_eq!(
            vaultnest_fetch_backups(&root, &fake),
            -platform::BACKUP_SIGN_IN
        );
        STORED.take();
        assert_eq!(
            vaultnest_fetch_backups(&root, &fake_remote()),
            -platform::BACKUP_NOT_FOUND
        );
        assert_eq!(backup_step(|| panic!("no")), -BACKUP_FAILED);
    }
}
