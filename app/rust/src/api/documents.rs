//! Documents API for Dart: the scan that is being made, saved documents and
//! their text. Photos and PDFs get here from Kotlin (`crate::platform`).

use flutter_rust_bridge::frb;
use vault_core::store::{self, DocumentFields, ImportRequest, ItemType, UNNAMED_DOCUMENT};
use vault_scan::Corners;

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
}
