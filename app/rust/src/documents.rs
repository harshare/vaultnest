//! Documents on their way into the open vault, reading their text and
//! recognising them by it.
//!
//! Scanned photos and pages rendered from a PDF wait here, in memory, until
//! the user saves them. Locking wipes them. Preparing a photo, saving and
//! reading text each take seconds, and locking must not wait for that
//! (threat model R5), so none of them holds the vault while it computes.
//! Instead each checks its [`Session`] before it keeps or stores anything.

use std::io::Read;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{SystemTime, UNIX_EPOCH};

use vault_core::store::{
    DateField, DateQuestion, DocumentFields, ImportRequest, ItemId, ItemMeta, LineBox, PageMeta,
    PageText, Recognition,
};
use vault_core::CoreError;
use vault_scan::{
    joined_text, recognise, render_page, write_pdf, Corners, Day, DocumentKind, Rules, ScanError,
    Source, TextLine, TextReader,
};
use zeroize::Zeroizing;

use crate::api::vault::VaultError;
use crate::safe_copy::SafeCopy;
use crate::shared::SharedStore;

/// Most pages a scan can have. They are all in memory until it is saved.
pub(crate) const MAX_SCAN_PAGES: usize = 30;
/// Most pages of a PDF that can be imported as a document.
pub(crate) const MAX_PDF_PAGES: usize = 100;

/// The time from one lock to the next. Work that started in one must not
/// end in another: that could be a different vault.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Session(usize);

#[cfg_attr(not(target_os = "android"), allow(dead_code))] // used by crate::android and crate::ios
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
pub(crate) struct Waiting {
    scan: Vec<ScanPage>,
    /// Counts up, so that a removed page's id isn't used again.
    next_id: u32,
    pdf: Vec<Zeroizing<Vec<u8>>>,
    /// The copy of a document that is about to be shared.
    pub(crate) copy: Option<SafeCopy>,
}

impl Waiting {
    /// An id for a page of the scan or a copy, never used before.
    pub(crate) fn new_id(&mut self) -> u32 {
        let id = self.next_id;
        self.next_id = id.wrapping_add(1) & i32::MAX as u32;
        id
    }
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
            ScanError::Image
            | ScanError::Corners
            | ScanError::Area
            | ScanError::NoPages
            | ScanError::Office => Self::InvalidInput,
            ScanError::Model => Self::Internal,
            ScanError::Stopped => Self::Locked,
        }
    }
}

impl Documents {
    /// Wipes everything and ends the session. Call while nobody
    /// else can use the vault, which is locked with it.
    pub(crate) fn lock(&self) {
        let mut waiting = self.waiting();
        self.session.fetch_add(1, Ordering::SeqCst);
        waiting.scan.clear();
        waiting.pdf.clear();
        waiting.copy = None;
        drop(waiting);
        // If it is in use, whoever uses it drops it.
        if let Ok(mut reader) = self.reader.try_lock() {
            *reader = None;
        }
    }

    pub(crate) fn waiting(&self) -> MutexGuard<'_, Waiting> {
        self.waiting.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn is_current(&self, session: Session) -> bool {
        self.session.load(Ordering::SeqCst) == session.0
    }

    /// What is waiting, if `session` hasn't ended.
    pub(crate) fn waiting_in(
        &self,
        session: Session,
    ) -> Result<MutexGuard<'_, Waiting>, VaultError> {
        let waiting = self.waiting();
        self.check(session)?;
        Ok(waiting)
    }

    /// Fails if `session` has ended.
    pub(crate) fn check(&self, session: Session) -> Result<(), VaultError> {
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
        let id = waiting.new_id();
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
        let id = self.import(session, &pdf[..], request)?;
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
        self.import(session, input, request)
    }

    /// Reads the text of one page that hasn't been read yet and makes it
    /// searchable. After a document's last page, also stores what the pages
    /// say about it. Returns the document, or `None` if every page is done.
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
        let lines = match picture {
            Ok(picture) => {
                let reader = match slot {
                    Some(reader) => reader,
                    None => slot.insert(TextReader::new()?),
                };
                match reader.read(&picture, &|| !self.documents.is_current(session)) {
                    Ok(lines) => lines,
                    // Trying again wouldn't help.
                    Err(ScanError::Image) => Vec::new(),
                    Err(e) => return Err(e.into()),
                }
            }
            // A damaged page must not keep the others from being read.
            Err(CoreError::Decrypt | CoreError::Malformed) => Vec::new(),
            Err(e) => return Err(e.into()),
        };
        let item = match self.read()?.get(id) {
            Ok(item) => item,
            // Deleted meanwhile.
            Err(CoreError::NotFound) => return Ok(Some(id)),
            Err(e) => return Err(e.into()),
        };
        let text = to_page_text(&lines);
        let found = recognise_item(&item, page, lines);
        let mut store = self.write()?;
        // The lock that ends a session needs the store first, so this can't
        // change any more.
        if !self.documents.is_current(session) || !store.is_unlocked() {
            return Err(VaultError::Locked);
        }
        match store.set_page_text(id, page, text, found.as_ref()) {
            // Deleted meanwhile.
            Ok(()) | Err(CoreError::NotFound) => Ok(Some(id)),
            Err(e) => Err(e.into()),
        }
    }
}

/// Lines as they are stored with their page. [`to_lines`] is the opposite.
fn to_page_text(lines: &[TextLine]) -> PageText {
    let coordinate = |value: f32| (value.clamp(0.0, 1.0) * f32::from(u16::MAX)).round() as u16;
    // It zeroizes itself, so it can't be made from parts.
    let mut out = PageText::default();
    out.text = joined_text(lines);
    out.boxes = lines
        .iter()
        .map(|line| {
            let [a, b, c, d] = line.corners;
            let corners = [a.0, a.1, b.0, b.1, c.0, c.1, d.0, d.1];
            LineBox(line.text.len() as u32, corners.map(coordinate))
        })
        .collect();
    out
}

/// The lines of a page that was read before.
pub(crate) fn to_lines(text: &str, boxes: &[LineBox]) -> Vec<TextLine> {
    let (mut at, mut row) = (0, 0);
    let mut lines = Vec::with_capacity(boxes.len());
    for LineBox(length, corners) in boxes {
        let end = at + *length as usize;
        let Some(line) = text.get(at..end) else {
            break;
        };
        let [ax, ay, bx, by, cx, cy, dx, dy] =
            corners.map(|value| f32::from(value) / f32::from(u16::MAX));
        lines.push(TextLine {
            text: line.into(),
            corners: [(ax, ay), (bx, by), (cx, cy), (dx, dy)],
            row,
        });
        // One character divides them.
        if text.as_bytes().get(end) == Some(&b'\n') {
            row += 1;
        }
        at = end + 1;
    }
    lines
}

/// What the pages of a document say about it, if `page`, whose text is
/// `lines`, was the last one to be read.
fn recognise_item(item: &ItemMeta, page: usize, lines: Vec<TextLine>) -> Option<Recognition> {
    let mut others = item.pages.iter().enumerate().filter(|(i, _)| *i != page);
    if others.any(|(_, other)| other.is_unread()) {
        return None;
    }
    let known = |page: &PageMeta| {
        let boxes = page.boxes.as_deref().unwrap_or_default();
        to_lines(page.text.as_deref().unwrap_or_default(), boxes)
    };
    let mut pages: Vec<_> = item.pages.iter().map(known).collect();
    *pages.get_mut(page)? = lines;
    let chosen = item
        .document
        .as_ref()
        .and_then(|fields| DocumentKind::from_stored(&fields.doc_type));
    let found = recognise(&pages, chosen, &Rules, today());

    let mut fields = DocumentFields::default();
    fields.doc_type = found.kind.stored().into();
    fields.holder = found.holder.clone();
    fields.number = found.number.clone();
    fields.nationality = found.nationality.clone();
    fields.birth_date = found.birth.map(Day::to_unix_seconds);
    fields.issue_date = found.issue.map(Day::to_unix_seconds);
    fields.expiry_date = found.expiry.map(Day::to_unix_seconds);
    fields.date_questions = found
        .questions
        .iter()
        .map(|question| DateQuestion {
            field: match question.field {
                vault_scan::DateField::Birth => DateField::Birth,
                vault_scan::DateField::Issue => DateField::Issue,
                vault_scan::DateField::Expiry => DateField::Expiry,
            },
            day_first: question.day_first.to_unix_seconds(),
            month_first: question.month_first.to_unix_seconds(),
        })
        .collect();
    let mut out = Recognition::default();
    out.name = (found.kind != DocumentKind::Other).then(|| found.kind.label().into());
    out.fields = fields;
    Some(out)
}

pub(crate) fn today() -> Day {
    let now = SystemTime::now().duration_since(UNIX_EPOCH);
    let seconds = now.map_or(0, |now| now.as_secs());
    Day::from_unix_seconds(i64::try_from(seconds).unwrap_or(i64::MAX))
}

#[cfg(test)]
mod tests {
    use vault_core::store::{ItemType, UNNAMED_DOCUMENT};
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
    fn a_document_is_recognised_once_all_its_pages_are_read() {
        let (_dir, shared) = unlocked();
        let session = shared.session().expect("session");
        shared.add_pdf_page(session, PHOTO).expect("add");
        shared.add_pdf_page(session, b"broken").expect("add");
        let mut request = request();
        request.name = UNNAMED_DOCUMENT.into();
        let id = shared
            .import_pdf(session, &b"%PDF-"[..], request)
            .expect("import");
        let get = || shared.read().expect("read").get(id).expect("item");
        assert_eq!(shared.read_next_text(), Ok(Some(id)));
        assert_eq!(get().name, UNNAMED_DOCUMENT);
        assert_eq!(shared.read_next_text(), Ok(Some(id)));

        let item = get();
        assert_eq!(item.name, "Passport");
        let fields = item.document.clone().expect("fields");
        assert_eq!(fields.doc_type, "passport");
        assert_eq!(fields.holder.as_deref(), Some("Zoë François Müller-Łukasz"));
        assert_eq!(fields.number.as_deref(), Some("X4471882"));
        let expiry = Day::new(2032, 4, 15).map(Day::to_unix_seconds);
        assert_eq!(fields.expiry_date, expiry);
        assert!(fields.unchecked && fields.date_questions.is_empty());
        let found = |query| shared.read().expect("read").search(query).expect("search");
        assert!(found("X4471882").is_empty());
        assert_eq!(found("1882 utopia").len(), 1);
    }

    #[test]
    fn stored_lines_come_back_as_they_were() {
        let line = |text: &str, row, x: f32| TextLine {
            text: text.into(),
            corners: [(x, 0.0), (1.0, 0.25), (1.0, 1.0), (x, 0.5)],
            row,
        };
        let lines = vec![line("Zoë a", 0, 0.0), line("b", 0, 0.5), line("c", 1, 1.0)];
        let stored = to_page_text(&lines);
        assert_eq!(stored.text, "Zoë a b\nc");
        let back = to_lines(&stored.text, &stored.boxes);
        assert_eq!(back.len(), 3);
        for (a, b) in lines.iter().zip(&back) {
            assert_eq!((&a.text, a.row), (&b.text, b.row));
            for (a, b) in a.corners.iter().zip(&b.corners) {
                assert!((a.0 - b.0).abs() < 1e-4 && (a.1 - b.1).abs() < 1e-4);
            }
        }
        // Boxes that don't fit the text are ignored.
        let wrong = [LineBox(3, [0; 8]), LineBox(99, [0; 8])];
        assert!(to_lines(&stored.text, &wrong).is_empty());
        assert!(to_lines(&stored.text, &wrong[1..]).is_empty());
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
        shared.lock();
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
            shared.lock();
            assert_eq!(reading.join().expect("join"), Err(VaultError::Locked));
        });
        assert!(shared.documents.reader.lock().expect("reader").is_none());
        let mut store = shared.write().expect("write");
        store.unlock(b"correct horse").expect("unlock");
        // It is read next time.
        assert_eq!(store.next_unread_page().expect("next"), Some((id, 0)));
    }
}
