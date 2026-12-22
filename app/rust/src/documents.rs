//! Documents on their way into the open vault, and reading their text.
//!
//! Scanned photos and pages rendered from a PDF wait here, in memory, until
//! the user saves them. Locking wipes them. Preparing a photo, saving and
//! reading text each take seconds, and locking must not wait for that
//! (threat model R5), so none of them holds the vault while it computes.
//! Instead each checks its [`Session`] before it keeps or stores anything.

use std::io::Read;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use vault_core::store::{ImportRequest, ItemId};
use vault_core::CoreError;
use vault_scan::{joined_text, render_page, write_pdf, Corners, ScanError, Source, TextReader};
use zeroize::Zeroizing;

use crate::api::vault::VaultError;
use crate::shared::SharedStore;

/// Most pages a scan can have. They are all in memory until it is saved.
pub(crate) const MAX_SCAN_PAGES: usize = 30;
/// Most pages of a PDF that can be imported as a document.
pub(crate) const MAX_PDF_PAGES: usize = 100;

/// The time from one lock to the next. Work that started in one must not
/// end in another: that could be a different vault.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Session(usize);

#[cfg_attr(not(target_os = "android"), allow(dead_code))] // used by crate::android
impl Session {
    /// For Kotlin, which passes it back.
    pub(crate) fn to_raw(self) -> i64 {
        i64::try_from(self.0).unwrap_or(i64::MAX)
    }

    /// The opposite. A number that makes no sense is never the current one.
    pub(crate) fn from_raw(raw: i64) -> Self {
        Self(usize::try_from(raw).unwrap_or(usize::MAX))
    }
}

/// What is waiting to be saved, and the text models while in use.
#[derive(Default)]
pub(crate) struct Documents {
    /// Counts locks.
    session: AtomicUsize,
    waiting: Mutex<Waiting>,
    /// Held while reading, so that one page is read at a time.
    reader: Mutex<Option<TextReader>>,
}

#[derive(Default)]
struct Waiting {
    scan: Vec<ScanPage>,
    /// Counts up, so that a removed page's id isn't used again.
    next_id: u32,
    pdf: Vec<Zeroizing<Vec<u8>>>,
}

/// A photographed page and how to cut it out.
#[derive(Clone)]
pub(crate) struct ScanPage {
    pub(crate) id: u32,
    pub(crate) source: Arc<Source>,
    pub(crate) corners: Corners,
    pub(crate) quarter_turns: u8,
}

impl ScanPage {
    /// The page cut out, at most `max_side` pixels long.
    pub(crate) fn render(&self, max_side: u32) -> Result<Zeroizing<Vec<u8>>, VaultError> {
        Ok(render_page(
            &self.source.jpeg,
            self.corners,
            self.quarter_turns,
            max_side,
        )?)
    }
}

impl From<ScanError> for VaultError {
    fn from(e: ScanError) -> Self {
        match e {
            ScanError::Image | ScanError::Corners | ScanError::NoPages => Self::InvalidInput,
            ScanError::Model => Self::Internal,
            ScanError::Stopped => Self::Locked,
        }
    }
}

impl Documents {
    /// Wipes everything and ends the session. Call once the vault is locked.
    pub(crate) fn lock(&self) {
        let mut waiting = self.waiting();
        self.session.fetch_add(1, Ordering::SeqCst);
        waiting.scan.clear();
        waiting.pdf.clear();
        drop(waiting);
        // If it is in use, whoever uses it drops it.
        if let Ok(mut reader) = self.reader.try_lock() {
            *reader = None;
        }
    }

    fn waiting(&self) -> MutexGuard<'_, Waiting> {
        self.waiting.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn is_current(&self, session: Session) -> bool {
        self.session.load(Ordering::SeqCst) == session.0
    }

    /// What is waiting, if `session` hasn't ended.
    fn waiting_in(&self, session: Session) -> Result<MutexGuard<'_, Waiting>, VaultError> {
        let waiting = self.waiting();
        self.check(session)?;
        Ok(waiting)
    }

    fn check(&self, session: Session) -> Result<(), VaultError> {
        if self.is_current(session) {
            Ok(())
        } else {
            Err(VaultError::Locked)
        }
    }
}

impl SharedStore {
    /// The current session, if a vault is open.
    pub(crate) fn session(&self) -> Result<Session, VaultError> {
        // In this order: a lock in between makes it an old session.
        let session = Session(self.documents.session.load(Ordering::SeqCst));
        if self.read()?.is_unlocked() {
            Ok(session)
        } else {
            Err(VaultError::Locked)
        }
    }

    /// Adds a photo (JPEG or PNG) to the scan, with the page found in it, and
    /// returns the new page's id.
    pub(crate) fn add_scan_page(&self, session: Session, photo: &[u8]) -> Result<u32, VaultError> {
        if self.documents.waiting_in(session)?.scan.len() >= MAX_SCAN_PAGES {
            return Err(VaultError::InvalidInput);
        }
        let source = Source::new(photo)?;
        let mut waiting = self.documents.waiting_in(session)?;
        let id = waiting.next_id;
        waiting.next_id = id.wrapping_add(1) & i32::MAX as u32;
        waiting.scan.push(ScanPage {
            id,
            corners: source.corners,
            source: Arc::new(source),
            quarter_turns: 0,
        });
        Ok(id)
    }

    /// The scan's pages, in order.
    pub(crate) fn scan_pages(&self) -> Vec<ScanPage> {
        self.documents.waiting().scan.clone()
    }

    /// One of them.
    pub(crate) fn scan_page(&self, id: u32) -> Result<ScanPage, VaultError> {
        let waiting = self.documents.waiting();
        let page = waiting.scan.iter().find(|p| p.id == id);
        page.cloned().ok_or(VaultError::NotFound)
    }

    /// Changes how a page is cut out.
    pub(crate) fn adjust_scan_page(
        &self,
        id: u32,
        corners: Corners,
        quarter_turns: u8,
    ) -> Result<(), VaultError> {
        if !corners.is_valid() {
            return Err(VaultError::InvalidInput);
        }
        let mut waiting = self.documents.waiting();
        let page = waiting.scan.iter_mut().find(|p| p.id == id);
        let page = page.ok_or(VaultError::NotFound)?;
        page.corners = corners;
        page.quarter_turns = quarter_turns % 4;
        Ok(())
    }

    /// Takes a page out of the scan.
    pub(crate) fn remove_scan_page(&self, id: u32) {
        self.documents.waiting().scan.retain(|p| p.id != id);
    }

    /// Drops the scan.
    pub(crate) fn clear_scan(&self) {
        self.documents.waiting().scan.clear();
    }

    /// Saves the scan as one document: a PDF, and a picture of each page.
    /// The scan stays if that fails.
    pub(crate) fn save_scan(&self, mut request: ImportRequest) -> Result<ItemId, VaultError> {
        let session = self.session()?;
        let mut pages = Vec::new();
        for page in self.scan_pages() {
            self.documents.check(session)?;
            pages.push(page.render(vault_scan::MAX_SIDE)?);
        }
        let pdf = write_pdf(&pages)?;
        // The request zeroizes them.
        request.pages = pages.iter_mut().map(|p| std::mem::take(&mut **p)).collect();
        self.documents.check(session)?;
        let id = self.import(&pdf[..], request)?;
        if let Ok(mut waiting) = self.documents.waiting_in(session) {
            waiting.scan.clear();
        }
        Ok(id)
    }

    /// Adds the picture (JPEG) of the next page of a PDF that is being
    /// imported.
    pub(crate) fn add_pdf_page(&self, session: Session, jpeg: &[u8]) -> Result<(), VaultError> {
        let mut waiting = self.documents.waiting_in(session)?;
        if waiting.pdf.len() >= MAX_PDF_PAGES {
            return Err(VaultError::InvalidInput);
        }
        waiting.pdf.push(Zeroizing::new(jpeg.to_vec()));
        Ok(())
    }

    /// Drops them.
    pub(crate) fn clear_pdf(&self) {
        self.documents.waiting().pdf.clear();
    }

    /// Imports the PDF itself, with the pictures of its pages.
    pub(crate) fn import_pdf(
        &self,
        session: Session,
        input: impl Read,
        mut request: ImportRequest,
    ) -> Result<ItemId, VaultError> {
        let mut pages = std::mem::take(&mut self.documents.waiting_in(session)?.pdf);
        if pages.is_empty() {
            return Err(VaultError::InvalidInput);
        }
        request.pages = pages.iter_mut().map(|p| std::mem::take(&mut **p)).collect();
        self.import(input, request)
    }

    /// Reads the text of one page that hasn't been read yet and makes it
    /// searchable. Returns its document, or `None` if every page is done.
    pub(crate) fn read_next_text(&self) -> Result<Option<ItemId>, VaultError> {
        let session = self.session()?;
        let mut slot = self
            .documents
            .reader
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let result = self.read_text_with(&mut slot, session);
        // Nothing left to read, locked meanwhile, or the models failed.
        if !matches!(result, Ok(Some(_))) || !self.documents.is_current(session) {
            *slot = None;
        }
        result
    }

    fn read_text_with(
        &self,
        slot: &mut Option<TextReader>,
        session: Session,
    ) -> Result<Option<ItemId>, VaultError> {
        let Some((id, page)) = self.read()?.next_unread_page()? else {
            return Ok(None);
        };
        let picture = self.read()?.read_page(id, page);
        let text = match picture {
            Ok(picture) => {
                let reader = match slot {
                    Some(reader) => reader,
                    None => slot.insert(TextReader::new()?),
                };
                match reader.read(&picture, &|| !self.documents.is_current(session)) {
                    Ok(lines) => joined_text(&lines),
                    // Trying again wouldn't help.
                    Err(ScanError::Image) => String::new(),
                    Err(e) => return Err(e.into()),
                }
            }
            // A damaged page must not keep the others from being read.
            Err(CoreError::Decrypt | CoreError::Malformed) => String::new(),
            Err(e) => return Err(e.into()),
        };
        let mut store = self.write()?;
        // The lock that ends a session needs the store first, so this can't
        // change any more.
        if !self.documents.is_current(session) || !store.is_unlocked() {
            return Err(VaultError::Locked);
        }
        match store.set_page_text(id, page, text) {
            // Deleted meanwhile.
            Ok(()) | Err(CoreError::NotFound) => Ok(Some(id)),
            Err(e) => Err(e.into()),
        }
    }
}

#[cfg(test)]
mod tests {
    use vault_core::store::{DocumentFields, ItemType};
    use vault_core::{KdfParams, VaultStore};

    use super::*;

    const PHOTO: &[u8] = include_bytes!("../../../scan/tests/page.jpg");

    fn unlocked() -> (tempfile::TempDir, SharedStore) {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut store = VaultStore::open(dir.path()).expect("open");
        store
            .create_vault(b"correct horse", KdfParams::MOBILE)
            .expect("create");
        store.unlock(b"correct horse").expect("unlock");
        (dir, SharedStore::new(store))
    }

    fn request() -> ImportRequest {
        let mut request = ImportRequest::new("Passport", ItemType::Document, 5);
        request.document = Some(DocumentFields::default());
        request
    }

    #[test]
    fn a_scan_becomes_a_pdf_with_searchable_pages() {
        let (_dir, shared) = unlocked();
        let session = shared.session().expect("session");
        let first = shared.add_scan_page(session, PHOTO).expect("add");
        let second = shared.add_scan_page(session, PHOTO).expect("add");
        assert_ne!(first, second);
        shared.remove_scan_page(second);
        assert!(shared.scan_page(second).is_err());

        let inset = Corners([(0.01, 0.01), (0.99, 0.01), (0.99, 0.99), (0.01, 0.99)]);
        let folded = Corners([(0.0, 0.0), (1.0, 1.0), (1.0, 0.0), (0.0, 1.0)]);
        assert_eq!(
            shared.adjust_scan_page(first, folded, 0),
            Err(VaultError::InvalidInput)
        );
        shared.adjust_scan_page(first, inset, 4).expect("adjust");
        let page = shared.scan_page(first).expect("page");
        assert_eq!((page.corners, page.quarter_turns), (inset, 0));

        let id = shared.save_scan(request()).expect("save");
        assert!(shared.scan_pages().is_empty());
        let mut pdf = Vec::new();
        shared.read_to(id, &mut pdf).expect("read");
        assert!(pdf.starts_with(b"%PDF-"));
        let item = shared.read().expect("read").get(id).expect("item");
        assert_eq!(item.pages.len(), 1);
        assert!(item.pages[0].text.is_none());

        assert_eq!(shared.read_next_text(), Ok(Some(id)));
        assert_eq!(shared.read_next_text(), Ok(None));
        assert!(shared.documents.reader.lock().expect("reader").is_none());
        let item = shared.read().expect("read").get(id).expect("item");
        assert!(item.pages[0].text.as_ref().is_some_and(|t| !t.is_empty()));
    }

    #[test]
    fn nothing_to_save_is_an_error() {
        let (_dir, shared) = unlocked();
        assert_eq!(shared.save_scan(request()), Err(VaultError::InvalidInput));
        let session = shared.session().expect("session");
        assert_eq!(
            shared.add_scan_page(session, b"not a photo"),
            Err(VaultError::InvalidInput)
        );
        assert_eq!(
            shared.import_pdf(session, &b"%PDF-"[..], request()),
            Err(VaultError::InvalidInput)
        );
    }

    #[test]
    fn a_pdf_keeps_its_bytes_and_gets_pages() {
        let (_dir, shared) = unlocked();
        let session = shared.session().expect("session");
        shared.add_pdf_page(session, b"dropped").expect("add");
        shared.clear_pdf();
        // The second one can't be decoded.
        shared.add_pdf_page(session, PHOTO).expect("add");
        shared.add_pdf_page(session, b"broken").expect("add");
        let id = shared
            .import_pdf(session, &b"%PDF-original"[..], request())
            .expect("import");
        let mut pdf = Vec::new();
        shared.read_to(id, &mut pdf).expect("read");
        assert_eq!(pdf, b"%PDF-original");
        assert_eq!(shared.read_next_text(), Ok(Some(id)));
        assert_eq!(shared.read_next_text(), Ok(Some(id)));
        assert_eq!(shared.read_next_text(), Ok(None));
        let item = shared.read().expect("read").get(id).expect("item");
        assert_eq!(item.pages[1].text.as_deref(), Some(""));
    }

    #[test]
    fn locking_wipes_the_scan_and_ends_work_that_was_running() {
        let (_dir, shared) = unlocked();
        let session = shared.session().expect("session");
        shared.add_scan_page(session, PHOTO).expect("add");
        shared.add_pdf_page(session, PHOTO).expect("add");
        shared.lock().expect("lock");
        assert!(shared.scan_pages().is_empty());
        assert!(shared.documents.waiting().pdf.is_empty());
        assert_eq!(shared.session(), Err(VaultError::Locked));
        assert_eq!(shared.read_next_text(), Err(VaultError::Locked));

        // Unlocking, perhaps another vault, doesn't bring the session back.
        shared
            .write()
            .expect("write")
            .unlock(b"correct horse")
            .expect("unlock");
        assert_eq!(
            shared.add_scan_page(session, PHOTO),
            Err(VaultError::Locked)
        );
        assert_eq!(shared.add_pdf_page(session, PHOTO), Err(VaultError::Locked));
        assert_eq!(
            shared.import_pdf(session, &b"%PDF-"[..], request()),
            Err(VaultError::Locked)
        );
        let session = shared.session().expect("session");
        assert_eq!(Session::from_raw(session.to_raw()), session);
        shared.add_scan_page(session, PHOTO).expect("add");
    }

    #[test]
    fn locking_does_not_wait_for_text_being_read() {
        let (_dir, shared) = unlocked();
        let session = shared.session().expect("session");
        shared.add_pdf_page(session, PHOTO).expect("add");
        let id = shared
            .import_pdf(session, &b"%PDF-"[..], request())
            .expect("import");
        std::thread::scope(|scope| {
            let reading = scope.spawn(|| shared.read_next_text());
            // Until it has the models.
            while shared.documents.reader.try_lock().is_ok() {
                std::thread::yield_now();
            }
            shared.lock().expect("lock");
            assert_eq!(reading.join().expect("join"), Err(VaultError::Locked));
        });
        assert!(shared.documents.reader.lock().expect("reader").is_none());
        let mut store = shared.write().expect("write");
        store.unlock(b"correct horse").expect("unlock");
        // It is read next time.
        assert_eq!(store.next_unread_page().expect("next"), Some((id, 0)));
    }
}
