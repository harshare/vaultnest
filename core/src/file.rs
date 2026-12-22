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

use std::io::{Read, Seek, SeekFrom, Write};

use chacha20poly1305::aead::generic_array::GenericArray;
use chacha20poly1305::aead::stream::{
    DecryptorBE32, EncryptorBE32, NewStream, StreamBE32, StreamPrimitive,
};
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
    let Header {
        chunk_size,
        nonce_prefix,
        file_key,
        aad,
    } = Header::read(master_key, file_id, &mut input)?;
    let mut decryptor: DecryptorBE32<XChaCha20Poly1305> = DecryptorBE32::from_aead(
        file_key.secret().cipher()?,
        GenericArray::from_slice(&nonce_prefix),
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

/// Random access to a file written by [`encrypt_file`], for video players
/// that seek. Same format and keys as [`decrypt_file`]; only the order in
/// which chunks are opened differs.
///
/// [`ChunkReader::open`] authenticates the last chunk under its final-chunk
/// flag, so the file's length is known to be genuine before anything is
/// read. Every chunk is authenticated before its bytes are returned. A
/// damaged chunk fails only the reads that touch it.
///
/// Holds the file key and one decrypted chunk; both are zeroized on drop.
pub struct ChunkReader<R> {
    input: R,
    stream: StreamBE32<XChaCha20Poly1305>,
    aad: Vec<u8>,
    chunk_size: u64,
    chunks: u32,
    len: u64,
    cached: Option<(u32, Zeroizing<Vec<u8>>)>,
}

impl<R> core::fmt::Debug for ChunkReader<R> {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("ChunkReader([REDACTED])")
    }
}

impl<R: Read + Seek> ChunkReader<R> {
    /// Checks the header and the last chunk.
    pub fn open(master_key: &MasterKey, file_id: &[u8], mut input: R) -> Result<Self> {
        let header = Header::read(master_key, file_id, &mut input)?;
        let sealed = input
            .seek(SeekFrom::End(0))?
            .checked_sub(FILE_HEADER_LEN as u64)
            .ok_or(CoreError::Malformed)?;
        let chunk_size = u64::from(header.chunk_size);
        let chunks = sealed.div_ceil(chunk_size + TAG_LEN as u64);
        // Also rejects a last chunk too short to hold its tag.
        let len = sealed
            .checked_sub(chunks * TAG_LEN as u64)
            .ok_or(CoreError::Malformed)?;
        let mut reader = Self {
            input,
            stream: StreamBE32::from_aead(
                header.file_key.secret().cipher()?,
                GenericArray::from_slice(&header.nonce_prefix),
            ),
            aad: header.aad,
            chunk_size,
            chunks: u32::try_from(chunks).map_err(|_| CoreError::Malformed)?,
            len,
            cached: None,
        };
        let last = reader.chunks.checked_sub(1).ok_or(CoreError::Malformed)?;
        reader.chunk(last)?;
        Ok(reader)
    }

    /// Plaintext length in bytes.
    pub fn len(&self) -> u64 {
        self.len
    }

    /// Whether the file is empty.
    pub fn is_empty(&self) -> bool {
        self.len == 0
    }

    /// Fills `buf` with plaintext starting at `offset`. Returns the number
    /// of bytes copied: less than `buf.len()` only at the end of the file,
    /// and 0 past it. On error, discard whatever is in `buf`.
    pub fn read_at(&mut self, offset: u64, buf: &mut [u8]) -> Result<usize> {
        let mut copied = 0;
        while copied < buf.len() {
            let position = offset.saturating_add(copied as u64);
            if position >= self.len {
                break;
            }
            let index =
                u32::try_from(position / self.chunk_size).map_err(|_| CoreError::Malformed)?;
            let start = (position % self.chunk_size) as usize;
            let chunk = self.chunk(index)?;
            let n = (chunk.len() - start).min(buf.len() - copied);
            buf[copied..copied + n].copy_from_slice(&chunk[start..start + n]);
            copied += n;
        }
        Ok(copied)
    }

    /// The decrypted chunk at `index`, from the cache if it is there.
    fn chunk(&mut self, index: u32) -> Result<&[u8]> {
        if self.cached.as_ref().is_none_or(|(i, _)| *i != index) {
            self.cached = None;
            let sealed_size = self.chunk_size + TAG_LEN as u64;
            self.input.seek(SeekFrom::Start(
                FILE_HEADER_LEN as u64 + u64::from(index) * sealed_size,
            ))?;
            let mut sealed = vec![0u8; sealed_size as usize];
            let n = read_full(&mut self.input, &mut sealed)?;
            let last = index + 1 == self.chunks;
            let plain = self
                .stream
                .decrypt(index, last, payload(&sealed[..n], &self.aad))
                .map_err(|_| CoreError::Decrypt)?;
            self.cached = Some((index, Zeroizing::new(plain)));
        }
        self.cached
            .as_ref()
            .map(|(_, plain)| plain.as_slice())
            .ok_or(CoreError::Decrypt)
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

/// A parsed file header with its file key unwrapped.
struct Header {
    chunk_size: u32,
    nonce_prefix: [u8; NONCE_PREFIX_LEN],
    file_key: FileKey,
    /// AAD for every chunk: the header bytes and the file id.
    aad: Vec<u8>,
}

impl Header {
    fn read<R: Read>(master_key: &MasterKey, file_id: &[u8], input: &mut R) -> Result<Self> {
        let mut header = [0u8; FILE_HEADER_LEN];
        if read_full(input, &mut header)? != FILE_HEADER_LEN {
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
        let mut nonce_prefix = [0u8; NONCE_PREFIX_LEN];
        nonce_prefix.copy_from_slice(&header[9..9 + NONCE_PREFIX_LEN]);
        let file_key = FileKey::from_secret(unwrap_key(
            master_key.secret(),
            &header[9 + NONCE_PREFIX_LEN..],
            &file_key_aad(file_id),
        )?);
        Ok(Self {
            chunk_size,
            nonce_prefix,
            file_key,
            aad: chunk_aad(&header, file_id),
        })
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
