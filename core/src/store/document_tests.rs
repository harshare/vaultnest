//! Documents: pages, recognised text and fields.

use std::fs;
use std::path::PathBuf;

use tempfile::TempDir;

use super::thumbnail::tests::png;
use super::*;

const REAL: &[u8] = b"real vault passphrase";
const DECOY: &[u8] = b"decoy vault passphrase";

struct Fixture {
    _dir: TempDir,
    store: VaultStore,
}

/// A store with one open vault.
fn fixture() -> Fixture {
    let dir = tempfile::tempdir().expect("tempdir");
    let mut store = VaultStore::open(dir.path()).expect("open");
    store.create_vault(REAL, KdfParams::TEST).expect("create");
    store.unlock(REAL).expect("unlock");
    Fixture { _dir: dir, store }
}

fn passport() -> DocumentFields {
    DocumentFields {
        doc_type: "passport".into(),
        holder: Some("Zoë Example".into()),
        number: Some("X4471882".into()),
        issue_date: Some(1_600_000_000),
        expiry_date: Some(1_900_000_000),
        masked_number: None,
        nationality: Some("Atlantean".into()),
        birth_date: Some(-86_400),
        date_questions: Vec::new(),
        unchecked: false,
    }
}

/// Imports a document with these pages.
fn scan(store: &mut VaultStore, name: &str, pages: &[&[u8]]) -> ItemId {
    let mut request = ImportRequest::new(name, ItemType::Document, 1_700_000_000);
    request.document = Some(passport());
    request.pages = pages.iter().map(|p| p.to_vec()).collect();
    store
        .import(&b"%PDF-1.4 pages"[..], request)
        .expect("import")
}

fn found(store: &VaultStore, query: &str) -> Vec<ItemId> {
    let items = store.search(query).expect("search");
    items.iter().map(|m| m.id).collect()
}

fn blob_files(store: &VaultStore) -> Vec<PathBuf> {
    let blobs = store.session().expect("open").dir.join(BLOBS_DIR);
    let entries = fs::read_dir(blobs).expect("blobs");
    entries.map(|e| e.expect("entry").path()).collect()
}

fn page_path(store: &VaultStore, id: ItemId, page: usize) -> PathBuf {
    let blob = store.get(id).expect("get").pages[page].blob;
    store.session().expect("open").blob_path(blob)
}

#[test]
fn pages_read_back_after_a_restart_and_make_the_thumbnail() {
    let mut f = fixture();
    let first = png(600, 300);
    let id = scan(&mut f.store, "Passport", &[&first, b"second", b""]);
    f.store.lock();
    f.store.unlock(REAL).expect("unlock");

    assert_eq!(*f.store.read_page(id, 0).expect("page"), first);
    assert_eq!(*f.store.read_page(id, 1).expect("page"), b"second");
    assert!(f.store.read_page(id, 2).expect("page").is_empty());
    assert_eq!(f.store.read_page(id, 3), Err(CoreError::NotFound));
    let thumbnail = f.store.read_thumbnail(id).expect("read").expect("made");
    let thumbnail = image::load_from_memory(&thumbnail).expect("decode");
    assert_eq!((thumbnail.width(), thumbnail.height()), (256, 128));
}

#[test]
fn nothing_readable_reaches_the_disk() {
    let mut f = fixture();
    let page: &[u8] = b"picture of the first page";
    let id = scan(&mut f.store, "Passport", &[page]);
    let text = "SPECIMEN REPUBLIC";
    f.store
        .set_page_text(id, 0, text.into(), None)
        .expect("text");
    let records = f.store.session().expect("open").dir.join(RECORDS_DIR);
    let mut files = blob_files(&f.store);
    files.extend(
        fs::read_dir(records)
            .expect("records")
            .map(|e| e.expect("entry").path()),
    );
    assert!(files.len() >= 4);
    for file in files {
        let bytes = fs::read(file).expect("read");
        for secret in [page, text.as_bytes(), b"X4471882", b"Example", b"passport"] {
            assert!(!bytes.windows(secret.len()).any(|w| w == secret));
        }
    }
}

#[test]
fn text_is_searchable_once_read_and_after_a_restart() {
    let mut f = fixture();
    let a = scan(&mut f.store, "one", &[b"1", b"2"]);
    assert_eq!(f.store.next_unread_page(), Ok(Some((a, 0))));
    f.store
        .set_page_text(a, 0, "Nationality UTOPIAN".into(), None)
        .expect("text");
    assert_eq!(f.store.next_unread_page(), Ok(Some((a, 1))));
    // A page without text counts as read.
    f.store
        .set_page_text(a, 1, PageText::default(), None)
        .expect("text");
    assert_eq!(f.store.next_unread_page(), Ok(None));

    assert_eq!(found(&f.store, "utopian nationality"), [a]);
    f.store.lock();
    f.store.unlock(REAL).expect("unlock");
    assert_eq!(found(&f.store, "utopian"), [a]);
    assert_eq!(f.store.next_unread_page(), Ok(None));

    f.store
        .set_page_text(a, 0, "something else".into(), None)
        .expect("text");
    assert!(found(&f.store, "utopian").is_empty());
    let missing = f.store.set_page_text(a, 2, PageText::default(), None);
    assert_eq!(missing, Err(CoreError::NotFound));
}

#[test]
fn fields_can_be_changed_and_the_number_stays_out_of_the_index() {
    let mut f = fixture();
    let id = scan(&mut f.store, "scan", &[b"1"]);
    let fields = |store: &VaultStore| store.get(id).expect("get").document.clone().expect("doc");
    assert_eq!(fields(&f.store).masked_number.as_deref(), Some("•••• 1882"));
    assert_eq!(found(&f.store, "passport zoe"), [id]);
    assert!(found(&f.store, "X4471882").is_empty());

    let mut changed = passport();
    changed.doc_type = " visa ".into();
    changed.number = Some(" AB 99 1234 ".into());
    changed.holder = Some("  ".into());
    changed.expiry_date = None;
    f.store
        .update_document(id, " Visa ", changed)
        .expect("update");
    f.store.lock();
    f.store.unlock(REAL).expect("unlock");
    assert_eq!(f.store.get(id).expect("get").name, "Visa");
    let now = fields(&f.store);
    assert_eq!(now.doc_type, "visa");
    assert_eq!(now.number.as_deref(), Some("AB 99 1234"));
    assert_eq!(now.masked_number.as_deref(), Some("•••• 1234"));
    assert_eq!((now.holder.as_ref(), now.expiry_date), (None, None));
    assert_eq!(found(&f.store, "visa"), [id]);
    assert!(found(&f.store, "zoe").is_empty());
    assert!(found(&f.store, "passport").is_empty());

    // Without a number, there is nothing to mask.
    let mut without = passport();
    without.number = None;
    f.store
        .update_document(id, "Visa", without)
        .expect("update");
    assert_eq!(fields(&f.store).masked_number, None);

    let empty = f.store.update_document(id, " ", passport());
    assert_eq!(empty, Err(CoreError::InvalidInput));
    let photo = ImportRequest::new("photo", ItemType::Photo, 0);
    let photo = f.store.import(&b"x"[..], photo).expect("import");
    let not_a_document = f.store.update_document(photo, "x", passport());
    assert_eq!(not_a_document, Err(CoreError::InvalidInput));
}

#[test]
fn deleting_a_document_leaves_no_page_behind() {
    let mut f = fixture();
    let kept = scan(&mut f.store, "kept", &[b"1", b"2"]);
    let before = blob_files(&f.store).len();
    let id = scan(&mut f.store, "gone", &[&png(20, 20), b"2", b"3"]);
    assert_eq!(blob_files(&f.store).len(), before + 5);
    f.store
        .set_page_text(id, 0, "secret".into(), None)
        .expect("text");
    f.store.delete(id).expect("delete");
    assert_eq!(blob_files(&f.store).len(), before);
    assert!(found(&f.store, "secret").is_empty());

    // The clean-up at unlock knows that pages belong to something, and
    // removes what an interrupted import left.
    let orphan = f.store.session().expect("open").blob_path(BlobId::random());
    fs::write(&orphan, b"left over").expect("write");
    f.store.lock();
    f.store.unlock(REAL).expect("unlock");
    assert!(!orphan.exists());
    assert_eq!(*f.store.read_page(kept, 1).expect("page"), b"2");
}

#[test]
fn a_failed_import_leaves_no_pages() {
    struct Broken;
    impl Read for Broken {
        fn read(&mut self, _: &mut [u8]) -> std::io::Result<usize> {
            Err(std::io::ErrorKind::Other.into())
        }
    }
    let mut f = fixture();
    let mut request = ImportRequest::new("x", ItemType::Document, 0);
    request.pages = vec![vec![1; 10]; 3];
    assert!(f.store.import(Broken, request).is_err());
    assert!(blob_files(&f.store).is_empty());
}

#[test]
fn damaged_and_exchanged_pages_fail() {
    let mut f = fixture();
    let id = scan(&mut f.store, "x", &[&[1; 100], &[2; 100]]);
    let (one, two) = (page_path(&f.store, id, 0), page_path(&f.store, id, 1));
    let good = fs::read(&one).expect("read");

    let mut tampered = good.clone();
    tampered[200] ^= 1;
    for bad in [&tampered[..], &good[..good.len() - 1], &good[..50], b""] {
        fs::write(&one, bad).expect("write");
        assert!(f.store.read_page(id, 0).is_err());
    }
    // Genuine, but another page.
    fs::copy(&two, &one).expect("copy");
    assert_eq!(f.store.read_page(id, 0), Err(CoreError::Decrypt));

    // Genuine and in its place, but shorter than the record says.
    let session = f.store.session().expect("open");
    let blob = session.items[&id].pages[0].blob;
    let short = crate::encrypt_bytes(&session.master_key, &session.blob_file_id(blob), &[1; 99]);
    fs::write(&one, short.expect("seal")).expect("write");
    assert_eq!(f.store.read_page(id, 0), Err(CoreError::Decrypt));
    fs::write(&one, good).expect("write");
    assert_eq!(*f.store.read_page(id, 0).expect("page"), [1; 100]);
}

#[test]
fn a_locked_vault_and_the_decoy_know_nothing_of_a_document() {
    let mut f = fixture();
    let id = scan(&mut f.store, "Passport", &[b"1"]);
    f.store
        .set_page_text(id, 0, "UTOPIAN".into(), None)
        .expect("text");
    f.store.verify_passphrase(REAL).expect("verify");
    f.store.create_decoy(DECOY, KdfParams::TEST).expect("decoy");

    f.store.lock();
    assert_eq!(f.store.read_page(id, 0), Err(CoreError::Locked));
    assert_eq!(f.store.next_unread_page(), Err(CoreError::Locked));
    let text = f.store.set_page_text(id, 0, PageText::default(), None);
    assert_eq!(text, Err(CoreError::Locked));
    let fields = f.store.update_document(id, "x", passport());
    assert_eq!(fields, Err(CoreError::Locked));

    f.store.unlock(DECOY).expect("decoy");
    assert_eq!(f.store.read_page(id, 0), Err(CoreError::NotFound));
    let text = f.store.set_page_text(id, 0, PageText::default(), None);
    assert_eq!(text, Err(CoreError::NotFound));
    let fields = f.store.update_document(id, "x", passport());
    assert_eq!(fields, Err(CoreError::NotFound));
    assert_eq!(f.store.next_unread_page(), Ok(None));
    assert!(found(&f.store, "utopian").is_empty());
}

fn fields_of(store: &VaultStore, id: ItemId) -> DocumentFields {
    store.get(id).expect("get").document.clone().expect("doc")
}

fn question(field: DateField) -> DateQuestion {
    DateQuestion {
        field,
        day_first: 1_900_022_400,
        month_first: 1_897_430_400,
    }
}

/// What the pages of a document could say.
fn recognition() -> Recognition {
    let mut found = Recognition::default();
    found.name = Some("Passport".into());
    found.fields = passport();
    found.fields.expiry_date = None;
    found.fields.date_questions = vec![question(DateField::Expiry)];
    found
}

#[test]
fn what_was_recognised_is_stored_with_the_last_page() {
    let mut f = fixture();
    let mut request = ImportRequest::new(UNNAMED_DOCUMENT, ItemType::Document, 0);
    request.document = Some(DocumentFields::default());
    request.pages = vec![b"1".to_vec()];
    let id = f.store.import(&b"%PDF"[..], request).expect("import");
    let text = PageText {
        text: "No. X4471882\nUTOPIA".into(),
        boxes: vec![LineBox(12, [1; 8]), LineBox(6, [65_535; 8])],
    };
    let set = f
        .store
        .set_page_text(id, 0, text.clone(), Some(&recognition()));
    set.expect("text");
    f.store.lock();
    f.store.unlock(REAL).expect("unlock");

    let item = f.store.get(id).expect("get");
    assert_eq!(item.name, "Passport");
    assert_eq!(item.pages[0].text.as_ref(), Some(&text.text));
    assert_eq!(item.pages[0].boxes.as_ref(), Some(&text.boxes));
    let mut fields = fields_of(&f.store, id);
    assert!(fields.unchecked);
    assert_eq!(fields.doc_type, "passport");
    assert_eq!(fields.nationality.as_deref(), Some("Atlantean"));
    assert_eq!(fields.birth_date, Some(-86_400));
    assert_eq!(fields.masked_number.as_deref(), Some("•••• 1882"));
    assert_eq!(fields.expiry_date, None);
    assert_eq!(fields.date_questions, [question(DateField::Expiry)]);

    // Answering a question takes it away.
    fields.expiry_date = Some(1_900_022_400);
    fields.unchecked = false;
    f.store
        .update_document(id, "Passport", fields)
        .expect("update");
    let fields = fields_of(&f.store, id);
    assert_eq!(fields.expiry_date, Some(1_900_022_400));
    assert!(fields.date_questions.is_empty() && !fields.unchecked);
}

#[test]
fn what_the_user_entered_stays() {
    let mut f = fixture();
    let mut request = ImportRequest::new("Mine", ItemType::Document, 0);
    let mut fields = DocumentFields::default();
    fields.doc_type = "visa".into();
    fields.number = Some("MY-1".into());
    fields.expiry_date = Some(5);
    request.document = Some(fields);
    request.pages = vec![b"1".to_vec()];
    let id = f.store.import(&b"%PDF"[..], request).expect("import");
    let set = f
        .store
        .set_page_text(id, 0, "".into(), Some(&recognition()));
    set.expect("text");
    assert_eq!(f.store.get(id).expect("get").name, "Mine");
    let fields = fields_of(&f.store, id);
    assert_eq!(fields.doc_type, "visa");
    assert_eq!(fields.number.as_deref(), Some("MY-1"));
    assert_eq!(fields.expiry_date, Some(5));
    assert!(fields.date_questions.is_empty());
    // This was empty.
    assert_eq!(fields.holder.as_deref(), Some("Zoë Example"));
    assert!(fields.unchecked);

    // Nothing found, so nothing to check.
    let mut request = ImportRequest::new("Mine", ItemType::Document, 0);
    request.pages = vec![b"1".to_vec()];
    let id = f.store.import(&b"%PDF"[..], request).expect("import");
    let mut nothing = Recognition::default();
    nothing.fields.doc_type = "other".into();
    let set = f.store.set_page_text(id, 0, "".into(), Some(&nothing));
    set.expect("text");
    let fields = fields_of(&f.store, id);
    assert_eq!(
        (fields.doc_type.as_str(), fields.unchecked),
        ("other", false)
    );
}

#[test]
fn a_printed_number_is_only_found_by_its_end() {
    let mut f = fixture();
    let id = scan(&mut f.store, "scan", &[b"1", b"2"]);
    let pages = [
        "Passport No. X4471882 of UTOPIA 2031",
        "X447 1882\nP<UTOEXAMPLE<<ZOE<<<<<<\nX4471882<9UTO7408122F3204153<<<<<<<08",
    ];
    for (i, text) in pages.into_iter().enumerate() {
        f.store
            .set_page_text(id, i, text.into(), None)
            .expect("text");
    }
    for _ in 0..2 {
        for query in ["X4471882", "x447", "X4", "447", "utoexample"] {
            assert!(found(&f.store, query).is_empty(), "{query}");
        }
        for query in ["1882", "utopia", "2031", "passport no of"] {
            assert_eq!(found(&f.store, query), [id], "{query}");
        }
        f.store.lock();
        f.store.unlock(REAL).expect("unlock");
    }
    // With another number, the index changes along.
    let mut changed = passport();
    changed.number = Some("2031".into());
    f.store
        .update_document(id, "scan", changed)
        .expect("update");
    assert_eq!(found(&f.store, "X4471882"), [id]);
    assert!(found(&f.store, "2031").is_empty());
}

#[test]
fn debug_output_shows_nothing() {
    let shown = [
        format!("{:?}", recognition()),
        format!("{:?}", PageText::from("secret")),
        format!("{:?}", question(DateField::Birth)),
        format!("{:?}", LineBox(3, [7; 8])),
    ];
    assert!(shown.iter().all(|s| s.ends_with("([REDACTED])")));
}

/// Records from before pages, holders and issue dates.
#[test]
fn older_records_still_load() {
    let id = ItemId::random().to_hex();
    let old = format!(
        r#"{{"id":"{id}","item_type":"document","name":"n","album":null,"created_at":1,"size":2,"content_blob":"{id}","thumbnail_blob":null,"document":{{"doc_type":"visa","expiry_date":5,"masked_number":"•••• 1"}},"ocr_text":"t"}}"#
    );
    let meta: ItemMeta = serde_json::from_str(&old).expect("parse");
    assert!(meta.pages.is_empty());
    let fields = meta.document.clone().expect("fields");
    assert_eq!((fields.expiry_date, fields.issue_date), (Some(5), None));
    assert_eq!((&fields.holder, &fields.number), (&None, &None));
    assert_eq!((&fields.nationality, fields.birth_date), (&None, None));
    assert!(fields.date_questions.is_empty() && !fields.unchecked);
}

/// Pages that were read before it was noted where each line is.
#[test]
fn pages_without_boxes_are_read_again() {
    let blob = BlobId::random().to_hex();
    let page = |more: &str| {
        let page = format!(r#"{{"blob":"{blob}","size":1,"text":"t"{more}}}"#);
        serde_json::from_str::<PageMeta>(&page).expect("parse")
    };
    assert!(page("").is_unread());
    assert!(!page(r#","boxes":[]"#).is_unread());
    assert!(!page(r#","boxes":[[1,[0,0,9,0,9,9,0,9]]]"#).is_unread());
}

#[test]
fn expiry_settings_are_checked_and_survive_a_lock() {
    let dir = tempfile::tempdir().expect("tempdir");
    let mut store = VaultStore::open(dir.path()).expect("open");
    store.create_vault(b"secret", KdfParams::TEST).expect("new");
    assert_eq!(store.expiry_settings().unwrap_err(), CoreError::Locked);
    assert_eq!(
        store.set_expiry_settings(ExpirySettings::default()),
        Err(CoreError::Locked)
    );
    store.unlock(b"secret").expect("unlock");
    let fresh = store.expiry_settings().expect("settings");
    assert!(!fresh.is_on());
    assert_eq!(fresh.days_before, [90, 30, 7, 0]);

    let with = |days: &[u16]| ExpirySettings {
        remind: true,
        days_before: days.to_vec(),
        widget: ExpiryWidget::Count,
    };
    for wrong in [&[][..], &[367], &[0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10]] {
        assert_eq!(
            store.set_expiry_settings(with(wrong)),
            Err(CoreError::InvalidInput)
        );
    }
    store
        .set_expiry_settings(with(&[0, 14, 180, 14]))
        .expect("set");
    store.lock();
    store.unlock(b"secret").expect("unlock again");
    assert_eq!(
        store.expiry_settings().expect("settings"),
        with(&[180, 14, 0])
    );
}

#[test]
fn settings_from_before_reminders_can_be_read() {
    let id = "00112233445566778899aabbccddeeff";
    let old = format!(r#"{{"kind":"settings","id":"{id}","recovery_confirmed":true}}"#);
    let Ok(Record::Settings(settings)) = serde_json::from_str(&old) else {
        panic!("not settings");
    };
    assert_eq!(settings.expiry, ExpirySettings::default());
}
