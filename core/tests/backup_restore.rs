//! The release test for backup: back up, lose the phone, restore, and
//! compare every file byte for byte. It uses only the public API, the real
//! key derivation parameters and a fake storage backend that keeps files in
//! a directory. **It must pass before every release.**

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use vault_core::backup::{self, Remote, RemoteError, RemoteFile, RestoreSecret};
use vault_core::store::{
    AlbumId, DocumentFields, ImportRequest, ItemId, ItemMeta, ItemType, ListFilter,
};
use vault_core::{KdfParams, RecoveryPhrase, VaultStore};

/// Storage in a directory, like a Drive folder that also survives the test's
/// "lost phone".
struct Folder(PathBuf);

impl Remote for Folder {
    fn list(&mut self) -> Result<Vec<RemoteFile>, RemoteError> {
        let entries = fs::read_dir(&self.0).map_err(|_| RemoteError::Failed)?;
        Ok(entries
            .map(|e| {
                let e = e.expect("entry");
                let name = e.file_name().into_string().expect("name");
                RemoteFile {
                    id: name.clone(),
                    name,
                    size: e.metadata().expect("metadata").len(),
                }
            })
            .collect())
    }

    fn upload(&mut self, name: &str, path: &Path) -> Result<(), RemoteError> {
        fs::copy(path, self.0.join(name))
            .map(|_| ())
            .map_err(|_| RemoteError::Failed)
    }

    fn download(&mut self, id: &str, path: &Path, _max: u64) -> Result<(), RemoteError> {
        fs::copy(self.0.join(id), path)
            .map(|_| ())
            .map_err(|_| RemoteError::Failed)
    }

    fn delete(&mut self, id: &str) -> Result<(), RemoteError> {
        fs::remove_file(self.0.join(id)).map_err(|_| RemoteError::Failed)
    }
}

/// Content that differs in every chunk and every file.
fn content(seed: u64, len: usize) -> Vec<u8> {
    let mut x = seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1;
    (0..len)
        .map(|_| {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            x as u8
        })
        .collect()
}

type Everything = (
    BTreeMap<ItemId, (ItemMeta, Vec<u8>)>,
    Vec<(AlbumId, String)>,
);

fn everything(store: &VaultStore) -> Everything {
    let items = store.list(ListFilter::default()).expect("list");
    let items = items
        .into_iter()
        .map(|meta| {
            let mut data = Vec::new();
            store.read_stream(meta.id, &mut data).expect("read");
            for page in 0..meta.pages.len() {
                data.extend_from_slice(&store.read_page(meta.id, page).expect("page"));
            }
            (meta.id, (meta, data))
        })
        .collect();
    let albums = store.list_albums().expect("albums");
    (
        items,
        albums.iter().map(|a| (a.id, a.name.clone())).collect(),
    )
}

#[test]
fn back_up_wipe_restore_and_compare_every_byte() {
    let passphrase: &[u8] = b"correct horse battery staple";
    let cloud = tempfile::tempdir().expect("cloud");
    let mut remote = Folder(cloud.path().to_owned());

    let phone = tempfile::tempdir().expect("phone");
    let mut store = VaultStore::open(phone.path()).expect("open");
    let created = store
        .create_vault(passphrase, KdfParams::MOBILE)
        .expect("create");
    let words = created.recovery_phrase.to_words();
    store.unlock(passphrase).expect("unlock");
    store.enable_backup(true).expect("turn on");

    // Sizes around the 64 KiB chunk boundary, an empty file and a long one.
    let kib64 = 64 * 1024;
    let sizes = [
        0,
        1,
        kib64 - 1,
        kib64,
        kib64 + 1,
        3 * kib64,
        5_000_000,
        1234,
    ];
    let album = store.create_album("Reisen \u{1F3D6}").expect("album");
    let mut originals = BTreeMap::new();
    for (i, size) in sizes.into_iter().enumerate() {
        let data = content(i as u64, size);
        let kind = [ItemType::Photo, ItemType::Video, ItemType::File][i % 3];
        let mut request = ImportRequest::new(format!("file {i}"), kind, 1_700_000_000 + i as i64);
        request.album = (i % 2 == 0).then_some(album);
        let id = store.import(&data[..], request).expect("import");
        originals.insert(id, data);
    }
    // A document: its pages are files of their own.
    let mut request = ImportRequest::new("Passport", ItemType::Document, 1_750_000_000);
    request.document = Some(DocumentFields {
        doc_type: "passport".into(),
        holder: Some("Zo\u{EB} Example".into()),
        number: Some("X1234567".into()),
        issue_date: Some(1_600_000_000),
        expiry_date: Some(1_900_000_000),
        masked_number: None,
        nationality: Some("Utopian".into()),
        birth_date: Some(-86_400),
        date_questions: Vec::new(),
        unchecked: false,
    });
    request.pages = vec![content(50, 300_000), content(51, 10)];
    let mut data = content(52, 310_000);
    let id = store.import(&data[..], request.clone()).expect("import");
    store
        .set_page_text(id, 1, "Given names Zo\u{EB}".into(), None)
        .expect("text");
    request.pages.iter().for_each(|p| data.extend_from_slice(p));
    originals.insert(id, data);
    store.lock();
    let report = backup::run(phone.path(), false, &mut remote).expect("backup");
    assert_eq!(report.completed, 1);

    // A second, incremental backup: one more, one less, one moved.
    store.unlock(passphrase).expect("unlock");
    let mut plain = originals.keys().copied().filter(|other| *other != id);
    let gone = plain.next().expect("an item");
    let moved = plain.next().expect("an item");
    drop(plain);
    store.delete(gone).expect("delete");
    originals.remove(&gone);
    store.set_item_album(moved, None).expect("move");
    let data = content(99, 70_000);
    let request = ImportRequest::new("late.pdf", ItemType::File, 1_800_000_000);
    let id = store.import(&data[..], request).expect("import");
    originals.insert(id, data);
    let expected = everything(&store);
    store.lock();
    backup::run(phone.path(), false, &mut remote).expect("backup");

    // The phone is gone.
    drop(store);
    phone.close().expect("wipe");

    let phone = tempfile::tempdir().expect("new phone");
    let mut store = VaultStore::open(phone.path()).expect("open");
    backup::fetch_heads(phone.path(), &mut remote).expect("find backups");
    let typed = RecoveryPhrase::parse(&words).expect("words");
    let mut opened = store
        .open_backup(RestoreSecret::Recovery(&typed))
        .expect("open backup");
    assert_eq!(opened.summary().items, originals.len());
    let report = opened.download(&mut remote).expect("download");
    assert_eq!(report.damaged_items, 0);
    store
        .finish_restore(opened, false, true)
        .expect("finish restore");

    let restored = everything(&store);
    assert_eq!(restored.0.len(), originals.len());
    for (id, original) in &originals {
        // Not assert_eq: a failure must not print content.
        assert!(restored.0[id].1 == *original, "content differs");
    }
    assert!(restored == expected, "metadata differs");
    assert_eq!(store.skipped_records(), Ok(0));
    assert_eq!(store.search("passport zoe").expect("search").len(), 1);

    // It survives a restart, still opens with the words, and the new phone
    // carries on backing up.
    drop(store);
    let mut store = VaultStore::open(phone.path()).expect("open");
    store.unlock_with_recovery_phrase(&typed).expect("unlock");
    assert!(everything(&store) == expected, "differs after a restart");
    store
        .change_passphrase(passphrase, KdfParams::MOBILE)
        .expect("new passphrase");
    store.lock();
    let report = backup::run(phone.path(), false, &mut remote).expect("backup");
    assert_eq!(report.completed, 1);
}
