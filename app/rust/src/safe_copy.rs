//! Copies of documents that the user hands out: parts of the pages black, and
//! a text across them that says what the copy is for.
//!
//! A copy is made page by page and waits with the unsaved scans, so locking
//! wipes it. Once the user shares it, the finished file is kept here, outside
//! the vault: the app that receives it reads it when the vault has locked
//! already, because this app is in the background then. It is never written
//! to a file. Kotlin withdraws it after a while (`SafeCopy.kt`), and the next
//! one replaces it.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use vault_core::store::ItemId;
use vault_scan::{safe_page, sensitive_areas, write_pdf, Area, Day, SensitiveArea, Stamp};
use zeroize::Zeroizing;

use crate::api::vault::VaultError;
use crate::documents::{to_lines, today, MAX_PDF_PAGES};
use crate::shared::SharedStore;

/// A copy that is being made. It only has pages that are finished.
pub(crate) struct SafeCopy {
    pub(crate) id: u32,
    pages: Vec<Arc<Zeroizing<Vec<u8>>>>,
}

impl SharedStore {
    /// Starts a new copy in place of the last one and returns its id.
    pub(crate) fn start_safe_copy(&self) -> Result<u32, VaultError> {
        let session = self.session()?;
        let mut waiting = self.documents.waiting_in(session)?;
        let id = waiting.new_id();
        waiting.copy = Some(SafeCopy {
            id,
            pages: Vec::new(),
        });
        Ok(id)
    }

    /// Adds a page of a document to it, with `black` parts and the stamp.
    ///
    /// Fails if that copy was dropped meanwhile. So a page that took long
    /// can't end up in the next one.
    pub(crate) fn add_safe_page(
        &self,
        copy: u32,
        id: ItemId,
        page: usize,
        black: &[Area],
        stamp: Option<&Stamp>,
    ) -> Result<(), VaultError> {
        if self.safe_pages(copy)?.len() >= MAX_PDF_PAGES {
            return Err(VaultError::InvalidInput);
        }
        let picture = self.read()?.read_page(id, page)?;
        let picture = safe_page(&picture, black, stamp)?;
        let mut waiting = self.documents.waiting();
        let current = waiting.copy.as_mut().filter(|c| c.id == copy);
        let current = current.ok_or(VaultError::Locked)?;
        current.pages.push(Arc::new(picture));
        Ok(())
    }

    /// Its finished pages (JPEG), in order.
    pub(crate) fn safe_pages(&self, copy: u32) -> Result<Vec<Arc<Zeroizing<Vec<u8>>>>, VaultError> {
        let waiting = self.documents.waiting();
        let current = waiting.copy.as_ref().filter(|c| c.id == copy);
        Ok(current.ok_or(VaultError::Locked)?.pages.clone())
    }

    /// Drops it. What was shared already stays until it is withdrawn.
    pub(crate) fn clear_safe_copy(&self) {
        self.documents.waiting().copy = None;
    }

    /// Where a document's pages show what people often hide. Finds nothing
    /// on pages whose text hasn't been read.
    pub(crate) fn sensitive_areas(&self, id: ItemId) -> Result<Vec<SensitiveArea>, VaultError> {
        let item = self.read()?.get(id)?;
        let pages: Vec<_> = item
            .pages
            .iter()
            .map(|page| {
                let boxes = page.boxes.as_deref().unwrap_or_default();
                to_lines(page.text.as_deref().unwrap_or_default(), boxes)
            })
            .collect();
        let fields = item.document.clone().unwrap_or_default();
        let mut births: Vec<i64> = fields.birth_date.into_iter().collect();
        for question in &fields.date_questions {
            if question.field == vault_core::store::DateField::Birth {
                births.extend([question.day_first, question.month_first]);
            }
        }
        let births: Vec<Day> = births.into_iter().map(Day::from_unix_seconds).collect();
        Ok(sensitive_areas(
            &pages,
            fields.number.as_deref(),
            &births,
            today(),
        ))
    }
}

/// The file that was shared last.
struct Shared {
    /// Chosen by Kotlin at random, and part of the address that the other
    /// app gets. So an old address never leads to a new file.
    token: i64,
    file: Arc<Zeroizing<Vec<u8>>>,
}

static SHARED: Mutex<Option<Shared>> = Mutex::new(None);

fn shared() -> MutexGuard<'static, Option<Shared>> {
    SHARED.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Finishes a copy as a PDF, or as a JPEG if it has only one page, and keeps
/// it for other apps to read. Returns its size.
#[cfg_attr(not(target_os = "android"), allow(dead_code))] // used by crate::android and crate::ios
pub(crate) fn share(
    store: &SharedStore,
    copy: u32,
    token: i64,
    as_pdf: bool,
) -> Result<u64, VaultError> {
    let pages = store.safe_pages(copy)?;
    let file = if as_pdf {
        let pages: Vec<&[u8]> = pages.iter().map(|page| page.as_slice()).collect();
        Arc::new(write_pdf(&pages)?)
    } else {
        let [page] = &pages[..] else {
            return Err(VaultError::InvalidInput);
        };
        Arc::clone(page)
    };
    let size = file.len() as u64;
    *shared() = Some(Shared { token, file });
    Ok(size)
}

/// Copies part of the shared file to `out` and returns how much; less than
/// asked for only at the end. Fails once it is withdrawn.
#[cfg_attr(not(target_os = "android"), allow(dead_code))] // used by crate::android and crate::ios
pub(crate) fn read_shared(token: i64, offset: u64, out: &mut [u8]) -> Result<usize, VaultError> {
    let shared = shared();
    let current = shared.as_ref().filter(|s| s.token == token);
    let file = &current.ok_or(VaultError::NotFound)?.file;
    let start = usize::try_from(offset).unwrap_or(usize::MAX);
    let rest = file.get(start..).unwrap_or_default();
    let n = rest.len().min(out.len());
    out[..n].copy_from_slice(&rest[..n]);
    Ok(n)
}

/// Wipes the shared file, unless another one took its place.
#[cfg_attr(not(target_os = "android"), allow(dead_code))] // used by crate::android and crate::ios
pub(crate) fn withdraw(token: i64) {
    let mut shared = shared();
    if shared.as_ref().is_some_and(|s| s.token == token) {
        *shared = None;
    }
}

#[cfg(test)]
mod tests {
    use vault_core::store::{DocumentFields, ImportRequest, ItemType};
    use vault_core::{KdfParams, VaultStore};
    use vault_scan::{SensitiveKind, TextReader};

    use super::*;

    const PAGE: &[u8] = include_bytes!("../../../scan/tests/page.jpg");
    const NUMBER: &str = "X4471882";

    /// A vault with a document of two pages.
    fn with_document() -> (tempfile::TempDir, SharedStore, ItemId) {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut store = VaultStore::open(dir.path()).expect("open");
        store
            .create_vault(b"correct horse", KdfParams::MOBILE)
            .expect("create");
        store.unlock(b"correct horse").expect("unlock");
        let shared = SharedStore::new(store);
        let session = shared.session().expect("session");
        for _ in 0..2 {
            shared.add_pdf_page(session, PAGE).expect("add");
        }
        let mut request = ImportRequest::new("Passport", ItemType::Document, 5);
        request.document = Some(DocumentFields::default());
        let id = shared
            .import_pdf(session, &b"%PDF-original"[..], request)
            .expect("import");
        (dir, shared, id)
    }

    fn read_all(token: i64) -> Result<Vec<u8>, VaultError> {
        let mut out = Vec::new();
        let mut part = [0; 1000];
        loop {
            match read_shared(token, out.len() as u64, &mut part)? {
                0 => return Ok(out),
                n => out.extend_from_slice(&part[..n]),
            }
        }
    }

    // The shared file is global, so all of this is one test.
    #[test]
    fn a_shared_copy_hides_what_was_suggested_and_outlives_a_lock() {
        let (_dir, shared, id) = with_document();
        assert_eq!(shared.sensitive_areas(id), Ok(vec![]));
        while shared.read_next_text().expect("read").is_some() {}
        let found = shared.sensitive_areas(id).expect("areas");
        let of = |kind, page| {
            let found = found
                .iter()
                .filter(move |f| (f.kind, f.page) == (kind, page));
            found.map(|f| f.area).collect::<Vec<_>>()
        };
        assert_eq!(of(SensitiveKind::Number, 1).len(), 1);
        assert_eq!(of(SensitiveKind::MachineReadable, 0).len(), 1);

        let copy = shared.start_safe_copy().expect("start");
        assert_eq!(
            share(&shared, copy, 1, true),
            Err(VaultError::InvalidInput),
            "no pages"
        );
        let black = of(SensitiveKind::Number, 0);
        shared
            .add_safe_page(copy, id, 0, &black, None)
            .expect("add");
        let picture = shared.safe_pages(copy).expect("pages")[0].to_vec();
        let lines = TextReader::new()
            .expect("models")
            .read(&picture, &|| false)
            .expect("read");
        assert!(lines.iter().all(|line| !line.text.contains(&NUMBER[1..])));

        // One page can be a picture.
        assert_eq!(share(&shared, copy, 1, false), Ok(picture.len() as u64));
        assert_eq!(read_all(1).as_deref(), Ok(&picture[..]));
        shared.add_safe_page(copy, id, 1, &[], None).expect("add");
        assert_eq!(
            share(&shared, copy, 2, false),
            Err(VaultError::InvalidInput)
        );
        assert!(read_all(1).is_ok());

        // Together they are a PDF, which replaces the picture.
        share(&shared, copy, 2, true).expect("share");
        assert_eq!(read_all(1), Err(VaultError::NotFound));
        let pdf = read_all(2).expect("read");
        assert!(pdf.starts_with(b"%PDF-1.4") && pdf.ends_with(b"%%EOF\n"));
        assert!(!pdf.windows(8).any(|w| w == NUMBER.as_bytes()));

        // The other app reads it while the vault is locked.
        shared.lock();
        assert!(shared.safe_pages(copy).is_err());
        assert_eq!(read_all(2).as_deref(), Ok(&pdf[..]));
        assert_eq!(share(&shared, copy, 3, true), Err(VaultError::Locked));
        withdraw(1);
        assert!(read_all(2).is_ok());
        withdraw(2);
        assert_eq!(read_all(2), Err(VaultError::NotFound));
    }

    #[test]
    fn a_copy_never_gets_pages_that_were_meant_for_another() {
        let (_dir, shared, id) = with_document();
        let old = shared.start_safe_copy().expect("start");
        let new = shared.start_safe_copy().expect("start");
        assert_ne!(old, new);
        let add = |copy| shared.add_safe_page(copy, id, 0, &[], None);
        assert_eq!(add(old), Err(VaultError::Locked));
        add(new).expect("add");
        assert_eq!(shared.safe_pages(new).expect("pages").len(), 1);

        // Nothing is added with a box that isn't on the page.
        let outside = Area {
            left: 2.0,
            top: 0.0,
            right: 3.0,
            bottom: 1.0,
        };
        assert_eq!(
            shared.add_safe_page(new, id, 0, &[outside], None),
            Err(VaultError::InvalidInput)
        );
        assert_eq!(shared.safe_pages(new).expect("pages").len(), 1);

        shared.clear_safe_copy();
        assert_eq!(add(new), Err(VaultError::Locked));
        let last = shared.start_safe_copy().expect("start");
        shared.lock();
        assert_eq!(add(last), Err(VaultError::Locked));
        assert_eq!(shared.start_safe_copy(), Err(VaultError::Locked));
        let unlock = |store: &SharedStore| {
            let mut store = store.write().expect("write");
            store.unlock(b"correct horse").expect("unlock");
        };
        unlock(&shared);
        assert_eq!(add(last), Err(VaultError::Locked));
        assert_ne!(shared.start_safe_copy(), Ok(last));
    }
}
