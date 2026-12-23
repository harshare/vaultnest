//! The backup head: a vault's key slots and its sealed manifest.
//!
//! Format v1 (integers big-endian):
//!
//! ```text
//! offset len  field
//! 0      4    magic "VNBK"
//! 4      1    version = 1
//! 5      16   vault id
//! 21     8    generation
//! 29     8    tag
//! 37     221  vault header v1, without a platform slot
//! 258    ..   manifest: encrypted file format v1 under MK,
//!             file id = "vaultnest/v1/backup" || bytes 0..258
//! ```
//!
//! Everything before the manifest is in its associated data, so a head can't
//! be passed off as another vault's or another generation's, and its key
//! slots can't be exchanged.

use serde::{Deserialize, Serialize};
use zeroize::Zeroizing;

use super::files::{BlobEntry, HeadName};
use crate::error::{CoreError, Result};
use crate::file::{decrypt_bytes, encrypt_bytes};
use crate::keys::MasterKey;
use crate::store::model::Record;
use crate::store::padding::{pad_json, padded_blob_len};
use crate::vault::{VaultHeader, FIXED_LEN};

const MAGIC: &[u8; 4] = b"VNBK";
const HEAD_FORMAT_VERSION: u8 = 1;
const PREFIX_LEN: usize = 4 + 1 + 16 + 8 + 8;
const CLEAR_LEN: usize = PREFIX_LEN + FIXED_LEN;
const LABEL_BACKUP: &[u8] = b"vaultnest/v1/backup";
const MANIFEST_VERSION: u8 = 1;
/// Largest head accepted when restoring (bounds memory use).
pub(crate) const MAX_HEAD_LEN: u64 = 256 * 1024 * 1024;

/// Everything about the vault but the blobs' content.
#[derive(Serialize, Deserialize)]
pub(crate) struct Manifest<R = Record> {
    pub v: u8,
    /// When it was made (Unix seconds).
    pub created_at: i64,
    pub blobs: Vec<BlobEntry>,
    pub records: Vec<R>,
}

impl<R> Manifest<R> {
    pub fn new(created_at: i64, blobs: Vec<BlobEntry>, records: Vec<R>) -> Self {
        Self {
            v: MANIFEST_VERSION,
            created_at,
            blobs,
            records,
        }
    }
}

/// Seals a head. `header` must come from [`VaultHeader::for_backup`].
pub(crate) fn seal_head<R: Serialize>(
    name: HeadName,
    header: &VaultHeader,
    master_key: &MasterKey,
    manifest: &Manifest<R>,
) -> Result<Vec<u8>> {
    let mut out = prefix(name).to_vec();
    out.extend_from_slice(&header.to_bytes());
    if out.len() != CLEAR_LEN {
        return Err(CoreError::Encrypt);
    }
    let json = Zeroizing::new(serde_json::to_vec(manifest).map_err(|_| CoreError::Encrypt)?);
    let plaintext = pad_json(&json, padded_blob_len);
    let sealed = encrypt_bytes(master_key, &file_id(&out), &plaintext)?;
    out.extend_from_slice(&sealed);
    Ok(out)
}

/// The key slots of the head stored as `name`. Not authenticated until
/// [`open_manifest`].
pub(crate) fn read_header(name: HeadName, head: &[u8]) -> Result<VaultHeader> {
    if head.len() < CLEAR_LEN || head[..4] != MAGIC[..] {
        return Err(CoreError::Malformed);
    }
    if head[4] != HEAD_FORMAT_VERSION {
        return Err(CoreError::UnsupportedVersion(head[4]));
    }
    // An old head stored under a newer name.
    if head[..PREFIX_LEN] != prefix(name) {
        return Err(CoreError::Decrypt);
    }
    VaultHeader::from_bytes(&head[PREFIX_LEN..CLEAR_LEN])
}

/// Authenticates the whole head and returns its manifest.
pub(crate) fn open_manifest(master_key: &MasterKey, head: &[u8]) -> Result<Manifest> {
    if head.len() < CLEAR_LEN {
        return Err(CoreError::Malformed);
    }
    let (clear, sealed) = head.split_at(CLEAR_LEN);
    let plaintext = decrypt_bytes(master_key, &file_id(clear), sealed)?;
    let manifest: Manifest =
        serde_json::from_slice(&plaintext).map_err(|_| CoreError::Malformed)?;
    if manifest.v != MANIFEST_VERSION {
        return Err(CoreError::UnsupportedVersion(manifest.v));
    }
    Ok(manifest)
}

fn prefix(name: HeadName) -> [u8; PREFIX_LEN] {
    let mut out = [0u8; PREFIX_LEN];
    out[..4].copy_from_slice(MAGIC);
    out[4] = HEAD_FORMAT_VERSION;
    out[5..21].copy_from_slice(name.vault.as_bytes());
    out[21..29].copy_from_slice(&name.generation.to_be_bytes());
    out[29..].copy_from_slice(&name.tag.to_be_bytes());
    out
}

fn file_id(clear: &[u8]) -> Vec<u8> {
    let mut id = LABEL_BACKUP.to_vec();
    id.extend_from_slice(clear);
    id
}
