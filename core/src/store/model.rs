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
    /// Kind of document, e.g. "passport" or "insurance".
    pub doc_type: String,
    /// Whose document it is.
    #[serde(default)]
    pub holder: Option<String>,
    /// The full document number. Lists and the search index only get
    /// [`DocumentFields::masked_number`].
    #[serde(default)]
    pub number: Option<String>,
    /// Day of issue as Unix seconds (midnight UTC), if known.
    #[serde(default)]
    pub issue_date: Option<i64>,
    /// Day of expiry as Unix seconds (midnight UTC), if known.
    pub expiry_date: Option<i64>,
    /// Masked number such as "•••• 1234". Kept in step with `number`; see
    /// [`mask_number`].
    pub masked_number: Option<String>,
    /// The holder's nationality.
    #[serde(default)]
    pub nationality: Option<String>,
    /// The holder's date of birth as Unix seconds (midnight UTC), if known.
    #[serde(default)]
    pub birth_date: Option<i64>,
    /// Dates that could be read in two ways. Those fields are empty until the
    /// user decides.
    #[serde(default)]
    pub date_questions: Vec<DateQuestion>,
    /// Whether some of this was filled in by text recognition and the user
    /// hasn't looked at it yet.
    #[serde(default)]
    pub unchecked: bool,
}

/// What a date on a document is about.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Zeroize)]
#[serde(rename_all = "snake_case")]
pub enum DateField {
    /// When its holder was born.
    Birth,
    /// When it was issued.
    Issue,
    /// When it expires.
    Expiry,
}

/// A date such as 03/04/2032, which is in April or in March. Both days are
/// Unix seconds (midnight UTC).
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize, Zeroize)]
pub struct DateQuestion {
    /// Which field it belongs in.
    pub field: DateField,
    /// The date if the day comes first.
    pub day_first: i64,
    /// The date if the month comes first.
    pub month_first: i64,
}

impl core::fmt::Debug for DateQuestion {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("DateQuestion([REDACTED])")
    }
}

impl DocumentFields {
    /// Trims the texts, drops empty ones and masks the number.
    pub(crate) fn tidy(&mut self) {
        fn trim(text: &mut String) {
            let trimmed = text.trim().to_string();
            text.zeroize();
            *text = trimmed;
        }
        trim(&mut self.doc_type);
        for field in [&mut self.holder, &mut self.number, &mut self.nationality] {
            if let Some(text) = field {
                trim(text);
                if text.is_empty() {
                    *field = None;
                }
            }
        }
        if let Some(number) = &self.number {
            self.masked_number = Some(mask_number(number));
        }
        let (birth, issue, expiry) = (self.birth_date, self.issue_date, self.expiry_date);
        self.date_questions.retain(|question| {
            let answer = match question.field {
                DateField::Birth => birth,
                DateField::Issue => issue,
                DateField::Expiry => expiry,
            };
            answer.is_none()
        });
    }

    /// Fills in what is still empty with what was recognised. Nothing that
    /// the user entered changes.
    fn fill(&mut self, found: &Self) {
        fn fill<T: Clone>(field: &mut Option<T>, found: &Option<T>) -> bool {
            let is_new = field.is_none() && found.is_some();
            if is_new {
                field.clone_from(found);
            }
            is_new
        }
        if self.doc_type.is_empty() {
            self.doc_type.clone_from(&found.doc_type);
        }
        self.date_questions.clone_from(&found.date_questions);
        let filled = [
            fill(&mut self.holder, &found.holder),
            fill(&mut self.number, &found.number),
            fill(&mut self.nationality, &found.nationality),
            fill(&mut self.birth_date, &found.birth_date),
            fill(&mut self.issue_date, &found.issue_date),
            fill(&mut self.expiry_date, &found.expiry_date),
        ];
        self.tidy();
        self.unchecked |= filled.contains(&true) || !self.date_questions.is_empty();
    }
}

impl core::fmt::Debug for DocumentFields {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("DocumentFields([REDACTED])")
    }
}

/// Name of a document that the user hasn't named. It gets a better one once it
/// is recognised.
pub const UNNAMED_DOCUMENT: &str = "Document";

/// What text recognition found out about a document. Zeroized on drop.
#[derive(Clone, Default, Zeroize, ZeroizeOnDrop)]
pub struct Recognition {
    /// A name for it, if the user hasn't given it one.
    pub name: Option<String>,
    /// Its fields.
    pub fields: DocumentFields,
}

impl core::fmt::Debug for Recognition {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("Recognition([REDACTED])")
    }
}

/// Text recognised on a page. Zeroized on drop.
#[derive(Clone, Default, PartialEq, Eq, Zeroize, ZeroizeOnDrop)]
pub struct PageText {
    /// All of it: lines, with a space between those side by side and a line
    /// break between others.
    pub text: String,
    /// Where each line is.
    pub boxes: Vec<LineBox>,
}

impl From<&str> for PageText {
    /// Text that could be anywhere on the page.
    fn from(text: &str) -> Self {
        Self {
            text: text.into(),
            boxes: Vec::new(),
        }
    }
}

impl core::fmt::Debug for PageText {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("PageText([REDACTED])")
    }
}

/// Where a line of text is on its page: how many bytes of the text it takes,
/// and x and y of its corners, clockwise from where the text starts, from 0
/// to 65535 of the page's width and height.
#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Zeroize)]
pub struct LineBox(pub u32, pub [u16; 8]);

impl core::fmt::Debug for LineBox {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("LineBox([REDACTED])")
    }
}

/// One page of a document. Stored only inside its item's sealed record.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize, Zeroize, ZeroizeOnDrop)]
pub struct PageMeta {
    /// Blob holding the encrypted picture of the page (JPEG).
    #[zeroize(skip)]
    pub blob: BlobId,
    /// Plaintext size of the picture in bytes.
    pub size: u64,
    /// Text recognised on the page, searchable. `None` until it was read;
    /// empty if there is none.
    pub text: Option<String>,
    /// Where each line of the text is. Missing in records written before
    /// documents were recognised; those pages are read again.
    #[serde(default)]
    pub boxes: Option<Vec<LineBox>>,
}

impl PageMeta {
    /// Whether its text still has to be read.
    pub fn is_unread(&self) -> bool {
        self.text.is_none() || self.boxes.is_none()
    }
}

impl core::fmt::Debug for PageMeta {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("PageMeta")
            .field("blob", &self.blob)
            .finish_non_exhaustive()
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
    /// Text recognised in the item (OCR), searchable. A document's text is in
    /// its pages instead.
    pub ocr_text: Option<String>,
    /// Pictures of a document's pages, in order. Missing in records written
    /// before documents existed.
    #[serde(default)]
    pub pages: Vec<PageMeta>,
}

impl ItemMeta {
    /// Every blob that belongs to the item.
    pub(crate) fn blobs(&self) -> impl Iterator<Item = BlobId> + '_ {
        [Some(self.content_blob), self.thumbnail_blob]
            .into_iter()
            .flatten()
            .chain(self.pages.iter().map(|p| p.blob))
    }

    /// Takes over what was recognised.
    pub(crate) fn recognise(&mut self, found: &Recognition) {
        if let (Some(name), true) = (&found.name, self.name == UNNAMED_DOCUMENT) {
            self.name.clone_from(name);
        }
        self.document
            .get_or_insert_with(DocumentFields::default)
            .fill(&found.fields);
    }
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
    /// Pictures of a document's pages (JPEG), in order. Without `thumbnail`,
    /// the first one is used to make it.
    pub pages: Vec<Vec<u8>>,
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
            pages: Vec::new(),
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

/// How many characters of a document's number are shown and searchable.
pub(crate) const MASKED_TAIL: usize = 4;

/// Masks a document number, keeping only the last 4 letters or digits:
/// `"AB 1234 5678"` becomes `"•••• 5678"`. Numbers of 4 characters or fewer
/// are fully masked.
pub fn mask_number(number: &str) -> String {
    let chars: Vec<char> = number.chars().filter(|c| c.is_alphanumeric()).collect();
    if chars.len() <= MASKED_TAIL {
        return "••••".to_string();
    }
    let tail: String = chars[chars.len() - MASKED_TAIL..].iter().collect();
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
// Nearly all of them are items, so boxing would save nothing.
#[allow(clippy::large_enum_variant)]
pub(crate) enum Record {
    Item(ItemMeta),
    Album(Album),
    Settings(VaultSettings),
}

/// What the vault's documents may show outside the vault, while it is locked:
/// reminders before they expire, and the widget on the home screen.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExpirySettings {
    /// Whether to remind the user.
    pub remind: bool,
    /// How many days before a document expires, latest first. 0 is the day
    /// itself.
    pub days_before: Vec<u16>,
    /// What the widget shows.
    pub widget: ExpiryWidget,
}

/// What the widget on the home screen shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ExpiryWidget {
    /// Nothing about the vault.
    Off,
    /// How many documents expire soon.
    Count,
    /// Their names too.
    Names,
}

impl Default for ExpirySettings {
    fn default() -> Self {
        Self {
            remind: false,
            days_before: vec![90, 30, 7, 0],
            widget: ExpiryWidget::Off,
        }
    }
}

impl ExpirySettings {
    /// Most reminders for one document.
    const MAX_REMINDERS: usize = 10;
    /// Earliest reminder.
    const MAX_DAYS: u16 = 366;

    /// Whether anything leaves the vault.
    pub fn is_on(&self) -> bool {
        self.remind || self.widget != ExpiryWidget::Off
    }

    /// Turns everything off and keeps the chosen days.
    pub(crate) fn turn_off(&mut self) {
        self.remind = false;
        self.widget = ExpiryWidget::Off;
    }

    /// Sorts the days. Fails if there are too many, one is too far ahead, or
    /// there are none to remind on.
    pub(crate) fn tidy(&mut self) -> Result<()> {
        self.days_before.sort_unstable_by(|a, b| b.cmp(a));
        self.days_before.dedup();
        if self.days_before.len() > Self::MAX_REMINDERS
            || self.days_before.iter().any(|d| *d > Self::MAX_DAYS)
            || (self.remind && self.days_before.is_empty())
        {
            return Err(CoreError::InvalidInput);
        }
        Ok(())
    }
}

/// Per-vault state that is not about any item. Sealed like every record.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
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
    /// The slot that goes in the backup for that
    /// (`VaultHeader::portable_slot`). Missing in records written before
    /// there was a device key, whose header has such a slot itself.
    #[serde(default)]
    pub backup_slot: Option<Vec<u8>>,
    /// The decoy made from this vault. A decoy itself has none, unless one
    /// was made from inside it.
    #[serde(default)]
    pub decoy: Option<VaultId>,
    /// Missing in records written before there were reminders.
    #[serde(default)]
    pub expiry: ExpirySettings,
}

pub(crate) const RECORD_VERSION: u8 = 1;
