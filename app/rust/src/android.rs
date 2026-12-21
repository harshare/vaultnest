//! JNI entry points for `com.example.vault.VaultNative` (Android only).
//!
//! The Android Keystore releases the 32-byte platform key to Kotlin after a
//! biometric prompt. Kotlin passes it here directly, so it never enters Dart.
//! Status codes must match `VaultNative.kt`.
//!
//! `#[unsafe(no_mangle)]` is required for the JVM to find these symbols and
//! is the only reason `unsafe_code` is allowed on them. There are no
//! `unsafe` blocks in this module.

use jni::objects::{JByteArray, JClass};
use jni::sys::jint;
use jni::{Env, EnvUnowned};
use vault_core::PlatformKey;
use zeroize::Zeroizing;

use crate::api::vault::VaultError;
use crate::platform;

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
        .resolve::<jni::errors::ThrowRuntimeExAndDefault>()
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
        .resolve::<jni::errors::ThrowRuntimeExAndDefault>()
}
