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
use std::sync::Arc;

use vault_core::store::{ImportRequest, ItemType};
use vault_core::{DeviceKey, DeviceKeyError, PlatformKey};
use zeroize::{Zeroize, Zeroizing};

use crate::api::vault::{parse_album, VaultError};
use crate::documents::Session;
use crate::platform;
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
        let new = platform::import(session, SwiftInput::new(input), request)?;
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
    if len > MAX_PAGE {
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
}
