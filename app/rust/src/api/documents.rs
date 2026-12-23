//! Documents API for Dart: the scan that is being made, saved documents and
//! their text. Photos and PDFs get here from Kotlin (`crate::platform`).

use flutter_rust_bridge::frb;
use vault_core::store::{self, DocumentFields, ImportRequest, ItemType, UNNAMED_DOCUMENT};
use vault_scan::{Area, Corners, Stamp};

use crate::api::vault::{parse_item, to_item, VaultApi, VaultError, VaultItem};
use crate::documents::{ScanPage, MAX_SCAN_PAGES};

/// What a date on a document is about.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DateField {
    Birth,
    Issue,
    Expiry,
}

/// A date such as 03/04/2032, which is in April or in March. The user has to
/// say which. Days are Unix seconds at midnight UTC.
#[derive(Clone, PartialEq, Eq)]
pub struct DateQuestion {
    pub field: DateField,
    /// The date if the day comes first.
    pub day_first: i64,
    /// The date if the month comes first.
    pub month_first: i64,
}

impl From<&store::DateQuestion> for DateQuestion {
    fn from(q: &store::DateQuestion) -> Self {
        Self {
            field: match q.field {
                store::DateField::Birth => DateField::Birth,
                store::DateField::Issue => DateField::Issue,
                store::DateField::Expiry => DateField::Expiry,
            },
            day_first: q.day_first,
            month_first: q.month_first,
        }
    }
}

impl From<DateQuestion> for store::DateQuestion {
    fn from(q: DateQuestion) -> Self {
        Self {
            field: match q.field {
                DateField::Birth => store::DateField::Birth,
                DateField::Issue => store::DateField::Issue,
                DateField::Expiry => store::DateField::Expiry,
            },
            day_first: q.day_first,
            month_first: q.month_first,
        }
    }
}

/// A document's fields as the user edits them. Days are Unix seconds at
/// midnight UTC.
#[frb]
#[derive(Clone, PartialEq, Eq)]
pub struct DocumentDetails {
    /// Empty until it is known: then text recognition fills it in.
    pub doc_type: String,
    pub holder: Option<String>,
    /// In full. Lists only get the masked one.
    pub number: Option<String>,
    pub nationality: Option<String>,
    pub birth_date: Option<i64>,
    pub issue_date: Option<i64>,
    pub expiry_date: Option<i64>,
    /// Dates that could be read in two ways. Those fields are empty.
    #[frb(default = "const []")]
    pub date_questions: Vec<DateQuestion>,
    /// Whether some of this was read from the pages and the user hasn't
    /// looked at it yet.
    #[frb(default = false)]
    pub unchecked: bool,
}

impl From<DocumentDetails> for DocumentFields {
    fn from(d: DocumentDetails) -> Self {
        // It zeroizes itself, so it can't be made from parts.
        let mut fields = Self::default();
        fields.doc_type = d.doc_type;
        fields.holder = d.holder;
        fields.number = d.number;
        fields.nationality = d.nationality;
        fields.birth_date = d.birth_date;
        fields.issue_date = d.issue_date;
        fields.expiry_date = d.expiry_date;
        fields.date_questions = d.date_questions.into_iter().map(Into::into).collect();
        fields.unchecked = d.unchecked;
        fields
    }
}

/// A page of the scan that is being made.
#[derive(Debug, Clone, PartialEq)]
pub struct ScannedPage {
    pub id: u32,
    /// Size of the photo in pixels.
    pub width: u32,
    pub height: u32,
    /// Where the page is: x and y of the top left, top right, bottom right
    /// and bottom left corner, from 0 to 1 of the photo.
    pub corners: Vec<f64>,
    /// Clockwise.
    pub quarter_turns: u8,
}

impl From<&ScanPage> for ScannedPage {
    fn from(p: &ScanPage) -> Self {
        let corners = p.corners.0.iter();
        Self {
            id: p.id,
            width: p.source.width,
            height: p.source.height,
            corners: corners
                .flat_map(|(x, y)| [f64::from(*x), f64::from(*y)])
                .collect(),
            quarter_turns: p.quarter_turns,
        }
    }
}

/// What a part of a page shows that people often hide.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SensitiveKind {
    Number,
    MachineReadable,
    Birth,
    Signature,
}

/// An upright part of a page, from 0 to 1 of its width and height.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PageArea {
    pub left: f64,
    pub top: f64,
    pub right: f64,
    pub bottom: f64,
}

impl From<&PageArea> for Area {
    fn from(a: &PageArea) -> Self {
        Self {
            left: a.left as f32,
            top: a.top as f32,
            right: a.right as f32,
            bottom: a.bottom as f32,
        }
    }
}

/// Part of a document that the user may want to black out.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct SensitiveArea {
    pub kind: SensitiveKind,
    /// Counted from 0.
    pub page: u32,
    pub area: PageArea,
}

impl From<vault_scan::SensitiveArea> for SensitiveArea {
    fn from(found: vault_scan::SensitiveArea) -> Self {
        let area = found.area;
        Self {
            kind: match found.kind {
                vault_scan::SensitiveKind::Number => SensitiveKind::Number,
                vault_scan::SensitiveKind::MachineReadable => SensitiveKind::MachineReadable,
                vault_scan::SensitiveKind::Birth => SensitiveKind::Birth,
                vault_scan::SensitiveKind::Signature => SensitiveKind::Signature,
            },
            page: found.page as u32,
            area: PageArea {
                left: f64::from(area.left),
                top: f64::from(area.top),
                right: f64::from(area.right),
                bottom: f64::from(area.bottom),
            },
        }
    }
}

/// A line of text as a picture, to print across the pages of a copy.
#[derive(Clone, PartialEq, Eq)]
pub struct StampPicture {
    pub width: u32,
    pub height: u32,
    /// How opaque each pixel is, row by row.
    pub opacity: Vec<u8>,
}

/// Most pages a scan can have.
#[frb(sync)]
pub fn max_scan_pages() -> u32 {
    MAX_SCAN_PAGES as u32
}

impl VaultApi {
    /// The pages of the scan that is being made, in order. It is only in
    /// memory, and locking wipes it.
    #[frb(sync)]
    pub fn scan_pages(&self) -> Vec<ScannedPage> {
        self.store.scan_pages().iter().map(Into::into).collect()
    }

    /// The photo a page is cut from (JPEG).
    pub fn scan_photo(&self, id: u32) -> Result<Vec<u8>, VaultError> {
        Ok(self.store.scan_page(id)?.source.jpeg.to_vec())
    }

    /// The page cut out and straightened (JPEG), at most `max_side` long.
    pub fn scan_preview(&self, id: u32, max_side: u32) -> Result<Vec<u8>, VaultError> {
        let mut page = self.store.scan_page(id)?.render(max_side)?;
        Ok(std::mem::take(&mut *page))
    }

    /// Changes how a page is cut out. Fails if the corners don't form one.
    #[frb(sync)]
    pub fn adjust_scan_page(
        &self,
        id: u32,
        corners: Vec<f64>,
        quarter_turns: u8,
    ) -> Result<(), VaultError> {
        let points: Vec<_> = corners
            .chunks_exact(2)
            .map(|p| (p[0] as f32, p[1] as f32))
            .collect();
        let corners = points.try_into().map_err(|_| VaultError::InvalidInput)?;
        self.store
            .adjust_scan_page(id, Corners(corners), quarter_turns)
    }

    /// Takes a page out of the scan.
    #[frb(sync)]
    pub fn remove_scan_page(&self, id: u32) {
        self.store.remove_scan_page(id);
    }

    /// Drops the scan.
    #[frb(sync)]
    pub fn clear_scan(&self) {
        self.store.clear_scan();
    }

    /// Saves the scan as a document: an encrypted PDF and pictures of its
    /// pages. The scan stays if that fails. Without a name, it gets one when
    /// it is recognised.
    pub fn save_scan(
        &self,
        name: String,
        created_at: i64,
        details: DocumentDetails,
    ) -> Result<VaultItem, VaultError> {
        let name = if name.trim().is_empty() {
            UNNAMED_DOCUMENT.to_string()
        } else {
            name
        };
        let mut request = ImportRequest::new(name, ItemType::Document, created_at);
        request.document = Some(details.into());
        let id = self.store.save_scan(request)?;
        Ok(to_item(&self.store.read()?.get(id)?))
    }

    /// A document's fields, with its full number.
    pub fn document_details(&self, id: String) -> Result<DocumentDetails, VaultError> {
        let item = self.store.read()?.get(parse_item(&id)?)?;
        let fields = item.document.clone().unwrap_or_default();
        Ok(DocumentDetails {
            doc_type: fields.doc_type.clone(),
            holder: fields.holder.clone(),
            number: fields.number.clone(),
            nationality: fields.nationality.clone(),
            birth_date: fields.birth_date,
            issue_date: fields.issue_date,
            expiry_date: fields.expiry_date,
            date_questions: fields.date_questions.iter().map(Into::into).collect(),
            unchecked: fields.unchecked,
        })
    }

    /// Changes a document's name and fields.
    pub fn update_document(
        &self,
        id: String,
        name: String,
        details: DocumentDetails,
    ) -> Result<(), VaultError> {
        let id = parse_item(&id)?;
        Ok(self
            .store
            .write()?
            .update_document(id, &name, details.into())?)
    }

    /// The picture (JPEG) of a document's page, counted from 0.
    pub fn read_page(&self, id: String, page: u32) -> Result<Vec<u8>, VaultError> {
        let id = parse_item(&id)?;
        let mut picture = self.store.read()?.read_page(id, page as usize)?;
        Ok(std::mem::take(&mut *picture))
    }

    /// Reads the text of one page that hasn't been read yet, which takes
    /// seconds, and makes it searchable. After a document's last page, its
    /// empty fields are filled in with what the pages say. Returns the
    /// document's id, or `None` if every page is done. Locking stops it.
    pub fn read_next_text(&self) -> Result<Option<String>, VaultError> {
        Ok(self.store.read_next_text()?.map(|id| id.to_hex()))
    }

    /// Where a document's pages show its number, its machine-readable zone,
    /// a date of birth or a signature. Pages whose text hasn't been read have
    /// none.
    pub fn sensitive_areas(&self, id: String) -> Result<Vec<SensitiveArea>, VaultError> {
        let found = self.store.sensitive_areas(parse_item(&id)?)?;
        Ok(found.into_iter().map(Into::into).collect())
    }

    /// Starts a copy of a document to hand out, in place of the last one, and
    /// returns its id. It is only in memory, and locking wipes it. Kotlin
    /// shares it (`crate::platform::share_copy`).
    pub fn start_safe_copy(&self) -> Result<u32, VaultError> {
        self.store.start_safe_copy()
    }

    /// Adds a page of a document to the copy. What is `black`, and the stamp,
    /// become part of the picture; nothing of what was under a black part is
    /// in it. Fails if that copy was dropped, or a black part isn't on the
    /// page.
    pub fn add_safe_page(
        &self,
        copy: u32,
        id: String,
        page: u32,
        black: Vec<PageArea>,
        stamp: Option<StampPicture>,
    ) -> Result<(), VaultError> {
        let black: Vec<Area> = black.iter().map(Into::into).collect();
        let stamp = stamp
            .map(|s| Stamp::new(s.width, s.height, s.opacity))
            .transpose()?;
        self.store.add_safe_page(
            copy,
            parse_item(&id)?,
            page as usize,
            &black,
            stamp.as_ref(),
        )
    }

    /// A finished page of the copy (JPEG), counted from 0: exactly what is
    /// shared.
    pub fn safe_page(&self, copy: u32, page: u32) -> Result<Vec<u8>, VaultError> {
        let pages = self.store.safe_pages(copy)?;
        let page = pages.get(page as usize).ok_or(VaultError::NotFound)?;
        Ok(page.to_vec())
    }

    /// Drops the copy. What was shared already isn't affected.
    #[frb(sync)]
    pub fn clear_safe_copy(&self) {
        self.store.clear_safe_copy();
    }
}
