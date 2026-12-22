//! Documents API for Dart: the scan that is being made, saved documents and
//! their text. Photos and PDFs get here from Kotlin (`crate::platform`).

use flutter_rust_bridge::frb;
use vault_core::store::{DocumentFields, ImportRequest, ItemType};
use vault_scan::Corners;

use crate::api::vault::{parse_item, to_item, VaultApi, VaultError, VaultItem};
use crate::documents::{ScanPage, MAX_SCAN_PAGES};

/// A document's fields as the user edits them. Days are Unix seconds at
/// midnight UTC.
#[derive(Clone, PartialEq, Eq)]
pub struct DocumentDetails {
    pub doc_type: String,
    pub holder: Option<String>,
    /// In full. Lists only get the masked one.
    pub number: Option<String>,
    pub issue_date: Option<i64>,
    pub expiry_date: Option<i64>,
}

impl From<DocumentDetails> for DocumentFields {
    fn from(d: DocumentDetails) -> Self {
        // It zeroizes itself, so it can't be made from parts.
        let mut fields = Self::default();
        fields.doc_type = d.doc_type;
        fields.holder = d.holder;
        fields.number = d.number;
        fields.issue_date = d.issue_date;
        fields.expiry_date = d.expiry_date;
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
    /// pages. The scan stays if that fails.
    pub fn save_scan(
        &self,
        name: String,
        created_at: i64,
        details: DocumentDetails,
    ) -> Result<VaultItem, VaultError> {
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
            issue_date: fields.issue_date,
            expiry_date: fields.expiry_date,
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
    /// seconds, and makes it searchable. Returns its document's id, or `None`
    /// if every page is done. Locking stops it.
    pub fn read_next_text(&self) -> Result<Option<String>, VaultError> {
        Ok(self.store.read_next_text()?.map(|id| id.to_hex()))
    }
}
