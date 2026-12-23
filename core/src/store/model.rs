//! Identifiers and metadata types for the vault store.
//!
//! Everything here lives in memory only while a vault is unlocked, and on
//! disk only inside sealed records. Types holding user data zeroize on drop
//! and never print names, OCR text or document numbers in `Debug`.

use serde::{Deserialize, Deserializer, Serialize, Serializer};
use zeroize::{Zeroize, ZeroizeOnDrop};

use crate::aead::random_array;
use crate::error::{CoreError, Result};

const ID_LEN: usize = 16;

macro_rules! id_type {
    ($(#[$meta:meta])* $name:ident) => {
        $(#[$meta])*
        #[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
        pub struct $name([u8; ID_LEN]);

        impl $name {
            pub(crate) fn random() -> Self {
                Self(random_array::<ID_LEN>())
            }

            /// Lower-case hex form (32 characters), used for file names.
            pub fn to_hex(&self) -> String {
                self.0.iter().map(|b| format!("{b:02x}")).collect()
            }

            /// Parses the form produced by `to_hex`.
            pub fn from_hex(hex: &str) -> Result<Self> {
                if hex.len() != ID_LEN * 2 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
                    return Err(CoreError::InvalidInput);
                }
                let mut out = [0u8; ID_LEN];
                for (i, byte) in out.iter_mut().enumerate() {
                    *byte = u8::from_str_radix(&hex[2 * i..2 * i + 2], 16)
                        .map_err(|_| CoreError::InvalidInput)?;
                }
                Ok(Self(out))
            }

            pub(crate) fn as_bytes(&self) -> &[u8; ID_LEN] {
                &self.0
            }
        }

        impl core::fmt::Debug for $name {
            fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                write!(f, concat!(stringify!($name), "({})"), self.to_hex())
            }
        }

        impl Serialize for $name {
            fn serialize<S: Serializer>(&self, s: S) -> std::result::Result<S::Ok, S::Error> {
                s.serialize_str(&self.to_hex())
            }
        }

        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
                let hex = String::deserialize(d)?;
                Self::from_hex(&hex).map_err(serde::de::Error::custom)
            }
        }
    };
}

id_type!(
    /// Identifies one vault in an install (also its directory name).
    VaultId
);
id_type!(
    /// Identifies an item (photo, video, document or file).
    ItemId
);
id_type!(
    /// Identifies an album.
    AlbumId
);
id_type!(
    /// Identifies an encrypted blob on disk (content or thumbnail).
    BlobId
);

/// Kind of item.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ItemType {
    /// A photo.
    Photo,
    /// A video.
    Video,
    /// A scanned or imported document.
    Document,
    /// Any other file.
    File,
}

/// Extra fields for documents (IDs, cards, certificates).
#[derive(Clone, Default, PartialEq, Eq, Serialize, Deserialize, Zeroize, ZeroizeOnDrop)]
pub struct DocumentFields {
    /// Kind of document, e.g. "passport" or "insurance card".
    pub doc_type: String,
    /// Expiry as Unix seconds, if known.
    pub expiry_date: Option<i64>,
    /// Masked number such as "•••• 1234". Store only the masked form; see
    /// [`mask_number`].
    pub masked_number: Option<String>,
}

impl core::fmt::Debug for DocumentFields {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("DocumentFields([REDACTED])")
    }
}

/// Metadata for one item. Stored only inside a sealed record.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize, Zeroize, ZeroizeOnDrop)]
pub struct ItemMeta {
    /// Item id.
    #[zeroize(skip)]
    pub id: ItemId,
    /// Kind of item.
    #[zeroize(skip)]
    pub item_type: ItemType,
    /// Original file name.
    pub name: String,
    /// Album, if any.
    #[zeroize(skip)]
    pub album: Option<AlbumId>,
    /// Creation time as Unix seconds (taken from the original, not import time).
    pub created_at: i64,
    /// Plaintext size in bytes.
    pub size: u64,
    /// Blob holding the encrypted content.
    #[zeroize(skip)]
    pub content_blob: BlobId,
    /// Blob holding the encrypted thumbnail, if one was made.
    #[zeroize(skip)]
    pub thumbnail_blob: Option<BlobId>,
    /// Plaintext size of the thumbnail. Missing in records written before
    /// thumbnails were padded.
    #[serde(default)]
    pub thumbnail_size: Option<u64>,
    /// Document fields, for documents.
    pub document: Option<DocumentFields>,
    /// Text recognised in the item (OCR), searchable.
    pub ocr_text: Option<String>,
}

impl core::fmt::Debug for ItemMeta {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("ItemMeta")
            .field("id", &self.id)
            .field("item_type", &self.item_type)
            .field("album", &self.album)
            .field("size", &self.size)
            .finish_non_exhaustive()
    }
}

/// An album. Stored only inside a sealed record.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize, Zeroize, ZeroizeOnDrop)]
pub struct Album {
    /// Album id.
    #[zeroize(skip)]
    pub id: AlbumId,
    /// Album name.
    pub name: String,
    /// Creation time as Unix seconds.
    pub created_at: i64,
}

impl core::fmt::Debug for Album {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("Album")
            .field("id", &self.id)
            .finish_non_exhaustive()
    }
}

/// What to import. Zeroized on drop.
#[derive(Clone, Zeroize, ZeroizeOnDrop)]
pub struct ImportRequest {
    /// Original file name.
    pub name: String,
    /// Kind of item.
    #[zeroize(skip)]
    pub item_type: ItemType,
    /// Creation time as Unix seconds.
    pub created_at: i64,
    /// Album to place the item in.
    #[zeroize(skip)]
    pub album: Option<AlbumId>,
    /// Document fields, for documents.
    pub document: Option<DocumentFields>,
    /// OCR text, if the app recognised any.
    pub ocr_text: Option<String>,
    /// A thumbnail image (JPEG or PNG) made by the app, for formats the core
    /// cannot decode (HEIC, video, PDF). It is re-encoded, which strips EXIF.
    /// If `None` and the item is a JPEG/PNG photo, the core makes one.
    pub thumbnail: Option<Vec<u8>>,
}

impl ImportRequest {
    /// A request with only the required fields set.
    pub fn new(name: impl Into<String>, item_type: ItemType, created_at: i64) -> Self {
        Self {
            name: name.into(),
            item_type,
            created_at,
            album: None,
            document: None,
            ocr_text: None,
            thumbnail: None,
        }
    }
}

impl core::fmt::Debug for ImportRequest {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("ImportRequest")
            .field("item_type", &self.item_type)
            .finish_non_exhaustive()
    }
}

/// Filter for [`crate::store::VaultStore::list`]. Empty means everything.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct ListFilter {
    /// Only items in this album.
    pub album: Option<AlbumId>,
    /// Only items of this type.
    pub item_type: Option<ItemType>,
}

/// Masks a document number, keeping only the last 4 letters or digits:
/// `"AB 1234 5678"` becomes `"•••• 5678"`. Numbers of 4 characters or fewer
/// are fully masked.
pub fn mask_number(number: &str) -> String {
    let chars: Vec<char> = number.chars().filter(|c| c.is_alphanumeric()).collect();
    if chars.len() <= 4 {
        return "••••".to_string();
    }
    let tail: String = chars[chars.len() - 4..].iter().collect();
    format!("•••• {tail}")
}

/// Contents of one sealed record file.
#[derive(Serialize, Deserialize)]
pub(crate) struct RecordFile {
    /// Record format version.
    pub v: u8,
    pub record: Record,
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub(crate) enum Record {
    Item(ItemMeta),
    Album(Album),
    Settings(VaultSettings),
}

/// Per-vault state that is not about any item. Sealed like every record.
#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct VaultSettings {
    /// Record id.
    pub id: ItemId,
    /// Whether the user confirmed they wrote down the current recovery
    /// phrase.
    pub recovery_confirmed: bool,
    /// Whether the in-vault camera notes where a photo or video was taken.
    /// Missing in records written before the camera existed.
    #[serde(default)]
    pub camera_keeps_location: bool,
    /// Whether the PIN, pattern or passphrase opens the vault's backup too,
    /// not just the recovery phrase. Missing in records written before
    /// backup existed.
    #[serde(default)]
    pub backup_passphrase: bool,
    /// The decoy made from this vault. A decoy itself has none, unless one
    /// was made from inside it.
    #[serde(default)]
    pub decoy: Option<VaultId>,
}

pub(crate) const RECORD_VERSION: u8 = 1;
