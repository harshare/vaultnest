//! Chunked, streaming file encryption.
//!
//! Each file gets a random [`FileKey`], wrapped by the [`MasterKey`] and
//! stored in the file header. Content is split into chunks (64 KiB by
//! default) and encrypted with the STREAM construction (Hoang, Reyhanitabar,
//! Rogaway, Vizár 2015) over XChaCha20-Poly1305, as implemented by the
//! RustCrypto `aead::stream` module (`StreamBE32`):
//!
//! - nonce = 19-byte random prefix || 32-bit big-endian chunk index || last-chunk flag
//! - AAD   = the full file header || caller-supplied file id
//!
//! So every chunk is authenticated individually, and reordering, dropping,
//! duplicating or truncating chunks fails (index and last flag are in the
//! nonce). Swapping headers or whole files between items fails (header and
//! file id are in the AAD).
//!
//! Format v1:
//!
//! ```text
//! offset len  field
//! 0      4    magic "VNFL"
//! 4      1    version = 1
//! 5      4    chunk size in bytes (u32 BE), plaintext bytes per full chunk
//! 9      19   STREAM nonce prefix (random)
//! 28     73   file key wrapped by MK, AAD = "vaultnest/v1/file-key" || file id
//! 101    ..   chunks: chunk_size + 16 bytes each, last chunk 16..=chunk_size + 16
//! ```
//!
//! An empty file is one empty last chunk (16 bytes).

use std::io::{Read, Write};

use chacha20poly1305::aead::generic_array::GenericArray;
use chacha20poly1305::aead::stream::{DecryptorBE32, EncryptorBE32};
use chacha20poly1305::aead::Payload;
use chacha20poly1305::XChaCha20Poly1305;
use zeroize::Zeroizing;

use crate::aead::{random_array, TAG_LEN};
use crate::error::{CoreError, Result};
use crate::keys::{unwrap_key, wrap_key, FileKey, MasterKey, WRAPPED_KEY_LEN};

const MAGIC: &[u8; 4] = b"VNFL";
/// Current file format version.
pub const FILE_FORMAT_VERSION: u8 = 1;
/// Plaintext bytes per chunk for new files.
pub const DEFAULT_CHUNK_SIZE: u32 = 64 * 1024;
/// Largest chunk size accepted when reading (bounds memory use).
const MAX_CHUNK_SIZE: u32 = 1024 * 1024;
/// STREAM nonce prefix: 24-byte XChaCha nonce minus 5 bytes of counter and flag.
const NONCE_PREFIX_LEN: usize = 19;
/// Length of the file header.
pub const FILE_HEADER_LEN: usize = 4 + 1 + 4 + NONCE_PREFIX_LEN + WRAPPED_KEY_LEN;

const LABEL_FILE_KEY: &[u8] = b"vaultnest/v1/file-key";

/// Encrypts everything from `input` to `output` under a fresh file key.
/// `file_id` (e.g. the item's random storage id) is bound into the
/// ciphertext and must be given again to decrypt. Returns the number of
/// plaintext bytes.
pub fn encrypt_file<R: Read, W: Write>(
    master_key: &MasterKey,
    file_id: &[u8],
    input: R,
    output: W,
) -> Result<u64> {
    encrypt_with_chunk_size(master_key, file_id, input, output, DEFAULT_CHUNK_SIZE)
}

/// Decrypts a file written by [`encrypt_file`], streaming plaintext to
/// `output` chunk by chunk. Returns the number of plaintext bytes.
///
/// Each chunk is verified before it is written, but truncation is only
/// detected at the end. **If this returns an error, discard everything
/// written to `output`.**
pub fn decrypt_file<R: Read, W: Write>(
    master_key: &MasterKey,
    file_id: &[u8],
    mut input: R,
    mut output: W,
) -> Result<u64> {
    let mut header = [0u8; FILE_HEADER_LEN];
    if read_full(&mut input, &mut header)? != FILE_HEADER_LEN {
        return Err(CoreError::Malformed);
    }
    if &header[..4] != MAGIC {
        return Err(CoreError::Malformed);
    }
    if header[4] != FILE_FORMAT_VERSION {
        return Err(CoreError::UnsupportedVersion(header[4]));
    }
    let chunk_size = u32::from_be_bytes([header[5], header[6], header[7], header[8]]);
    if chunk_size == 0 || chunk_size > MAX_CHUNK_SIZE {
        return Err(CoreError::Malformed);
    }
    let nonce_prefix = &header[9..9 + NONCE_PREFIX_LEN];
    let wrapped = &header[9 + NONCE_PREFIX_LEN..];

    let file_key = FileKey::from_secret(unwrap_key(
        master_key.secret(),
        wrapped,
        &file_key_aad(file_id),
    )?);
    let aad = chunk_aad(&header, file_id);
    let mut decryptor: DecryptorBE32<XChaCha20Poly1305> = DecryptorBE32::from_aead(
        file_key.secret().cipher()?,
        GenericArray::from_slice(nonce_prefix),
    );

    let sealed_len = chunk_size as usize + TAG_LEN;
    let mut current = vec![0u8; sealed_len];
    let mut next = vec![0u8; sealed_len];
    let mut current_len = read_full(&mut input, &mut current)?;
    if current_len == 0 {
        return Err(CoreError::Malformed);
    }

    let mut total = 0u64;
    loop {
        let next_len = read_full(&mut input, &mut next)?;
        if next_len == 0 {
            let plain = Zeroizing::new(
                decryptor
                    .decrypt_last(payload(&current[..current_len], &aad))
                    .map_err(|_| CoreError::Decrypt)?,
            );
            output.write_all(&plain)?;
            total += plain.len() as u64;
            output.flush()?;
            return Ok(total);
        }
        // A chunk followed by more data must be full-sized.
        if current_len != sealed_len {
            return Err(CoreError::Malformed);
        }
        let plain = Zeroizing::new(
            decryptor
                .decrypt_next(payload(&current, &aad))
                .map_err(|_| CoreError::Decrypt)?,
        );
        output.write_all(&plain)?;
        total += plain.len() as u64;
        std::mem::swap(&mut current, &mut next);
        current_len = next_len;
    }
}

/// Encrypts a byte slice. Convenience wrapper over [`encrypt_file`].
pub fn encrypt_bytes(master_key: &MasterKey, file_id: &[u8], plaintext: &[u8]) -> Result<Vec<u8>> {
    let mut out = Vec::new();
    encrypt_file(master_key, file_id, plaintext, &mut out)?;
    Ok(out)
}

/// Decrypts a byte slice. Returns plaintext only if the whole file verified.
pub fn decrypt_bytes(
    master_key: &MasterKey,
    file_id: &[u8],
    sealed: &[u8],
) -> Result<Zeroizing<Vec<u8>>> {
    let mut out = Zeroizing::new(Vec::new());
    decrypt_file(master_key, file_id, sealed, &mut *out)?;
    Ok(out)
}

pub(crate) fn encrypt_with_chunk_size<R: Read, W: Write>(
    master_key: &MasterKey,
    file_id: &[u8],
    mut input: R,
    mut output: W,
    chunk_size: u32,
) -> Result<u64> {
    if chunk_size == 0 || chunk_size > MAX_CHUNK_SIZE {
        return Err(CoreError::Encrypt);
    }
    let file_key = FileKey::generate();
    let nonce_prefix = random_array::<NONCE_PREFIX_LEN>();
    let wrapped = wrap_key(
        master_key.secret(),
        file_key.secret(),
        &file_key_aad(file_id),
    )?;

    let mut header = [0u8; FILE_HEADER_LEN];
    header[..4].copy_from_slice(MAGIC);
    header[4] = FILE_FORMAT_VERSION;
    header[5..9].copy_from_slice(&chunk_size.to_be_bytes());
    header[9..9 + NONCE_PREFIX_LEN].copy_from_slice(&nonce_prefix);
    header[9 + NONCE_PREFIX_LEN..].copy_from_slice(&wrapped);
    output.write_all(&header)?;

    let aad = chunk_aad(&header, file_id);
    let mut encryptor: EncryptorBE32<XChaCha20Poly1305> = EncryptorBE32::from_aead(
        file_key.secret().cipher()?,
        GenericArray::from_slice(&nonce_prefix),
    );

    let size = chunk_size as usize;
    let mut current = Zeroizing::new(vec![0u8; size]);
    let mut next = Zeroizing::new(vec![0u8; size]);
    let mut current_len = read_full(&mut input, &mut current)?;

    let mut total = 0u64;
    loop {
        // Look ahead one chunk to know whether `current` is the last one.
        let next_len = if current_len == size {
            read_full(&mut input, &mut next)?
        } else {
            0
        };
        total += current_len as u64;
        if next_len == 0 {
            let sealed = encryptor
                .encrypt_last(payload(&current[..current_len], &aad))
                .map_err(|_| CoreError::Encrypt)?;
            output.write_all(&sealed)?;
            output.flush()?;
            return Ok(total);
        }
        let sealed = encryptor
            .encrypt_next(payload(&current, &aad))
            .map_err(|_| CoreError::Encrypt)?;
        output.write_all(&sealed)?;
        std::mem::swap(&mut current, &mut next);
        current_len = next_len;
    }
}

fn payload<'m, 'a>(msg: &'m [u8], aad: &'a [u8]) -> Payload<'m, 'a> {
    Payload { msg, aad }
}

fn file_key_aad(file_id: &[u8]) -> Vec<u8> {
    let mut aad = LABEL_FILE_KEY.to_vec();
    aad.extend_from_slice(file_id);
    aad
}

fn chunk_aad(header: &[u8; FILE_HEADER_LEN], file_id: &[u8]) -> Vec<u8> {
    let mut aad = header.to_vec();
    aad.extend_from_slice(file_id);
    aad
}

/// Reads until `buf` is full or the input ends. Returns bytes read.
fn read_full<R: Read>(input: &mut R, buf: &mut [u8]) -> Result<usize> {
    let mut filled = 0;
    while filled < buf.len() {
        match input.read(&mut buf[filled..]) {
            Ok(0) => break,
            Ok(n) => filled += n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
            Err(e) => return Err(e.into()),
        }
    }
    Ok(filled)
}

#[cfg(test)]
mod tests;
