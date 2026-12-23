use proptest::prelude::*;

use super::*;
use crate::kdf::KdfParams;
use crate::vault::VaultHeader;

const ID: &[u8] = b"item-0001";

fn master_key() -> MasterKey {
    MasterKey::generate()
}

fn seal(mk: &MasterKey, data: &[u8], chunk: u32) -> Vec<u8> {
    let mut out = Vec::new();
    let n = encrypt_with_chunk_size(mk, ID, data, &mut out, chunk).expect("encrypt");
    assert_eq!(n, data.len() as u64);
    out
}

fn open(mk: &MasterKey, sealed: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
    decrypt_bytes(mk, ID, sealed)
}

/// Byte ranges of each sealed chunk after the header.
fn chunk_ranges(sealed: &[u8], chunk: u32) -> Vec<std::ops::Range<usize>> {
    let step = chunk as usize + TAG_LEN;
    let mut out = Vec::new();
    let mut start = FILE_HEADER_LEN;
    while start < sealed.len() {
        let end = (start + step).min(sealed.len());
        out.push(start..end);
        start = end;
    }
    out
}

fn pattern(len: usize) -> Vec<u8> {
    (0..len).map(|i| (i * 31 % 251) as u8).collect()
}

#[test]
fn round_trip_default_chunk_size() {
    let mk = master_key();
    // Spans several 64 KiB chunks with a partial last chunk.
    let data = pattern(3 * DEFAULT_CHUNK_SIZE as usize + 1234);
    let sealed = encrypt_bytes(&mk, ID, &data).expect("encrypt");
    assert_eq!(&*decrypt_bytes(&mk, ID, &sealed).expect("decrypt"), &data);
}

#[test]
fn empty_file_is_one_empty_last_chunk() {
    let mk = master_key();
    let sealed = encrypt_bytes(&mk, ID, b"").expect("encrypt");
    assert_eq!(sealed.len(), FILE_HEADER_LEN + TAG_LEN);
    assert!(open(&mk, &sealed).expect("decrypt").is_empty());
}

#[test]
fn exact_multiple_of_chunk_size_has_full_last_chunk() {
    let mk = master_key();
    let data = pattern(4 * 16);
    let sealed = seal(&mk, &data, 16);
    assert_eq!(sealed.len(), FILE_HEADER_LEN + 4 * (16 + TAG_LEN));
    assert_eq!(&*open(&mk, &sealed).expect("decrypt"), &data);
}

#[test]
fn header_layout() {
    let mk = master_key();
    let sealed = seal(&mk, b"abc", 16);
    assert_eq!(&sealed[..4], b"VNFL");
    assert_eq!(sealed[4], FILE_FORMAT_VERSION);
    assert_eq!(&sealed[5..9], &16u32.to_be_bytes());
}

#[test]
fn same_plaintext_encrypts_differently() {
    let mk = master_key();
    assert_ne!(seal(&mk, b"same", 16), seal(&mk, b"same", 16));
}

#[test]
fn wrong_master_key_fails() {
    let sealed = seal(&master_key(), b"secret", 16);
    assert_eq!(
        open(&master_key(), &sealed).unwrap_err(),
        CoreError::Decrypt
    );
}

#[test]
fn wrong_file_id_fails() {
    let mk = master_key();
    let sealed = seal(&mk, b"secret", 16);
    assert_eq!(
        decrypt_bytes(&mk, b"item-0002", &sealed).unwrap_err(),
        CoreError::Decrypt
    );
}

#[test]
fn tampered_chunk_fails() {
    let mk = master_key();
    let data = pattern(100);
    let sealed = seal(&mk, &data, 16);
    for range in chunk_ranges(&sealed, 16) {
        let mut t = sealed.clone();
        t[range.start + 3] ^= 0x01;
        assert_eq!(open(&mk, &t).unwrap_err(), CoreError::Decrypt);
    }
}

#[test]
fn tampered_header_fails() {
    let mk = master_key();
    let sealed = seal(&mk, &pattern(40), 16);
    for i in 0..FILE_HEADER_LEN {
        let mut t = sealed.clone();
        t[i] ^= 0x01;
        assert!(open(&mk, &t).is_err(), "header byte {i} not authenticated");
    }
}

#[test]
fn truncated_file_fails() {
    let mk = master_key();
    let data = pattern(5 * 16);
    let sealed = seal(&mk, &data, 16);
    let ranges = chunk_ranges(&sealed, 16);

    // Drop whole trailing chunks: the new last chunk lacks the last flag.
    for keep in 1..ranges.len() {
        let cut = ranges[keep - 1].end;
        assert_eq!(
            open(&mk, &sealed[..cut]).unwrap_err(),
            CoreError::Decrypt,
            "kept {keep}"
        );
    }
    // Cut inside the last chunk, header only, and inside the header.
    assert!(open(&mk, &sealed[..sealed.len() - 1]).is_err());
    assert_eq!(
        open(&mk, &sealed[..FILE_HEADER_LEN]).unwrap_err(),
        CoreError::Malformed
    );
    assert_eq!(open(&mk, &sealed[..10]).unwrap_err(), CoreError::Malformed);
    assert_eq!(open(&mk, &[]).unwrap_err(), CoreError::Malformed);
}

#[test]
fn reordered_chunks_fail() {
    let mk = master_key();
    let data = pattern(4 * 16);
    let sealed = seal(&mk, &data, 16);
    let r = chunk_ranges(&sealed, 16);

    let mut swapped = sealed[..FILE_HEADER_LEN].to_vec();
    swapped.extend_from_slice(&sealed[r[1].clone()]);
    swapped.extend_from_slice(&sealed[r[0].clone()]);
    swapped.extend_from_slice(&sealed[r[2].clone()]);
    swapped.extend_from_slice(&sealed[r[3].clone()]);
    assert_eq!(open(&mk, &swapped).unwrap_err(), CoreError::Decrypt);

    // Duplicating a chunk also fails.
    let mut duplicated = sealed.clone();
    duplicated.splice(r[1].start..r[1].start, sealed[r[0].clone()].iter().copied());
    assert_eq!(open(&mk, &duplicated).unwrap_err(), CoreError::Decrypt);
}

#[test]
fn chunks_cannot_move_between_files() {
    let mk = master_key();
    let a = seal(&mk, &pattern(48), 16);
    let b = seal(&mk, &pattern(48), 16);
    let mut mixed = a.clone();
    let r = chunk_ranges(&a, 16);
    mixed[r[1].clone()].copy_from_slice(&b[r[1].clone()]);
    assert_eq!(open(&mk, &mixed).unwrap_err(), CoreError::Decrypt);
}

#[test]
fn appended_data_fails() {
    let mk = master_key();
    let mut sealed = seal(&mk, &pattern(32), 16);
    sealed.extend_from_slice(&[0u8; 20]);
    assert!(open(&mk, &sealed).is_err());
}

#[test]
fn rejects_bad_version_magic_and_chunk_size() {
    let mk = master_key();
    let sealed = seal(&mk, b"x", 16);

    let mut v = sealed.clone();
    v[4] = 2;
    assert_eq!(open(&mk, &v).unwrap_err(), CoreError::UnsupportedVersion(2));

    let mut m = sealed.clone();
    m[0] = b'X';
    assert_eq!(open(&mk, &m).unwrap_err(), CoreError::Malformed);

    let mut c = sealed.clone();
    c[5..9].copy_from_slice(&0u32.to_be_bytes());
    assert_eq!(open(&mk, &c).unwrap_err(), CoreError::Malformed);
    c[5..9].copy_from_slice(&(MAX_CHUNK_SIZE + 1).to_be_bytes());
    assert_eq!(open(&mk, &c).unwrap_err(), CoreError::Malformed);

    let mut out = Vec::new();
    assert_eq!(
        encrypt_with_chunk_size(&mk, ID, &b"x"[..], &mut out, 0).unwrap_err(),
        CoreError::Encrypt
    );
}

#[test]
fn streams_through_small_reads() {
    // A reader that returns at most 7 bytes per call.
    struct Trickle<'a>(&'a [u8]);
    impl Read for Trickle<'_> {
        fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
            let n = buf.len().min(7).min(self.0.len());
            buf[..n].copy_from_slice(&self.0[..n]);
            self.0 = &self.0[n..];
            Ok(n)
        }
    }
    let mk = master_key();
    let data = pattern(200);
    let mut sealed = Vec::new();
    encrypt_with_chunk_size(&mk, ID, Trickle(&data), &mut sealed, 32).expect("encrypt");
    let mut plain = Vec::new();
    decrypt_file(&mk, ID, Trickle(&sealed), &mut plain).expect("decrypt");
    assert_eq!(plain, data);
}

#[test]
fn full_hierarchy_passphrase_and_recovery() {
    let v = VaultHeader::create(b"pass", KdfParams::TEST, None).expect("create");
    let data = pattern(70_000);
    let sealed = encrypt_bytes(&v.master_key, ID, &data).expect("encrypt");

    let stored = VaultHeader::from_bytes(&v.header.to_bytes()).expect("parse");
    let via_pass = stored
        .unlock_with_passphrase(b"pass", None)
        .expect("unlock");
    assert_eq!(
        &*decrypt_bytes(&via_pass, ID, &sealed).expect("decrypt"),
        &data
    );

    let via_recovery = stored
        .unlock_with_recovery_phrase(&v.recovery_phrase)
        .expect("recovery");
    assert_eq!(
        &*decrypt_bytes(&via_recovery, ID, &sealed).expect("decrypt"),
        &data
    );
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(64))]

    #[test]
    fn prop_round_trip(data in proptest::collection::vec(any::<u8>(), 0..2048), chunk in 1u32..300) {
        let mk = master_key();
        let sealed = seal(&mk, &data, chunk);
        let expected_chunks = if data.is_empty() { 1 } else { data.len().div_ceil(chunk as usize) };
        prop_assert_eq!(sealed.len(), FILE_HEADER_LEN + data.len() + expected_chunks * TAG_LEN);
        prop_assert_eq!(&*open(&mk, &sealed).expect("decrypt"), &data);
    }

    #[test]
    fn prop_any_bit_flip_fails(
        data in proptest::collection::vec(any::<u8>(), 0..512),
        chunk in 1u32..128,
        pos in any::<proptest::sample::Index>(),
        bit in 0u8..8,
    ) {
        let mk = master_key();
        let mut sealed = seal(&mk, &data, chunk);
        let i = pos.index(sealed.len());
        sealed[i] ^= 1 << bit;
        prop_assert!(open(&mk, &sealed).is_err());
    }

    #[test]
    fn prop_any_truncation_fails(
        data in proptest::collection::vec(any::<u8>(), 0..512),
        chunk in 1u32..128,
        cut in any::<proptest::sample::Index>(),
    ) {
        let mk = master_key();
        let sealed = seal(&mk, &data, chunk);
        let len = cut.index(sealed.len()); // strictly shorter than the file
        prop_assert!(open(&mk, &sealed[..len]).is_err());
    }

    #[test]
    fn prop_swapping_two_chunks_fails(
        data in proptest::collection::vec(any::<u8>(), 2..512),
        chunk in 1u32..64,
        a in any::<proptest::sample::Index>(),
        b in any::<proptest::sample::Index>(),
    ) {
        let mk = master_key();
        let sealed = seal(&mk, &data, chunk);
        let ranges = chunk_ranges(&sealed, chunk);
        // Only full-size chunks can be swapped without changing lengths.
        let full: Vec<_> = ranges.iter().filter(|r| r.len() == chunk as usize + TAG_LEN).cloned().collect();
        prop_assume!(full.len() >= 2);
        let (i, j) = (a.index(full.len()), b.index(full.len()));
        prop_assume!(i != j && sealed[full[i].clone()] != sealed[full[j].clone()]);

        let mut t = sealed.clone();
        let (ci, cj) = (sealed[full[i].clone()].to_vec(), sealed[full[j].clone()].to_vec());
        t[full[i].clone()].copy_from_slice(&cj);
        t[full[j].clone()].copy_from_slice(&ci);
        prop_assert_eq!(open(&mk, &t).unwrap_err(), CoreError::Decrypt);
    }

    #[test]
    fn prop_vault_unlock_round_trip(pass in proptest::collection::vec(any::<u8>(), 1..64)) {
        let v = VaultHeader::create(&pass, KdfParams::TEST, None).expect("create");
        let parsed = VaultHeader::from_bytes(&v.header.to_bytes()).expect("parse");
        let mk = parsed.unlock_with_passphrase(&pass, None).expect("unlock");
        prop_assert_eq!(mk.secret().as_bytes(), v.master_key.secret().as_bytes());

        let mut wrong = pass.clone();
        wrong[0] ^= 1;
        prop_assert_eq!(parsed.unlock_with_passphrase(&wrong, None).unwrap_err(), CoreError::Decrypt);
    }
}

// ---- random access (ChunkReader) ----

fn reader(mk: &MasterKey, sealed: &[u8]) -> Result<ChunkReader<std::io::Cursor<Vec<u8>>>> {
    ChunkReader::open(mk, ID, std::io::Cursor::new(sealed.to_vec()))
}

fn read_range(r: &mut ChunkReader<std::io::Cursor<Vec<u8>>>, at: u64, n: usize) -> Vec<u8> {
    let mut buf = vec![0u8; n];
    let got = r.read_at(at, &mut buf).expect("read_at");
    buf.truncate(got);
    buf
}

#[test]
fn random_access_matches_plaintext_at_every_boundary() {
    let mk = master_key();
    for len in [0usize, 1, 15, 16, 17, 32, 40] {
        let data = pattern(len);
        let mut r = reader(&mk, &seal(&mk, &data, 16)).expect("open");
        assert_eq!((r.len(), r.is_empty()), (len as u64, len == 0));
        for at in 0..len + 2 {
            for n in [0, 1, 16, 17, 100] {
                let end = (at + n).min(len);
                assert_eq!(
                    read_range(&mut r, at as u64, n),
                    data[at.min(len)..end.max(at.min(len))]
                );
            }
        }
        assert_eq!(read_range(&mut r, u64::MAX, 4), b"");
    }
}

#[test]
fn random_access_with_wrong_key_or_id_fails() {
    let mk = master_key();
    let sealed = seal(&mk, &pattern(40), 16);
    assert_eq!(
        reader(&MasterKey::generate(), &sealed).unwrap_err(),
        CoreError::Decrypt
    );
    assert_eq!(
        ChunkReader::open(&mk, b"another id", std::io::Cursor::new(sealed)).unwrap_err(),
        CoreError::Decrypt
    );
}

#[test]
fn random_access_rejects_every_truncation_and_appended_data() {
    let mk = master_key();
    let sealed = seal(&mk, &pattern(48), 16);
    for cut in 0..sealed.len() {
        assert!(reader(&mk, &sealed[..cut]).is_err(), "cut at {cut}");
    }
    let mut longer = sealed;
    longer.push(0);
    assert!(reader(&mk, &longer).is_err());
}

#[test]
fn random_access_never_returns_a_tampered_or_reordered_chunk() {
    let mk = master_key();
    let data = pattern(40);
    let sealed = seal(&mk, &data, 16);
    let chunks = chunk_ranges(&sealed, 16);

    let mut tampered = sealed.clone();
    tampered[chunks[1].start] ^= 1;
    let mut r = reader(&mk, &tampered).expect("last chunk is intact");
    let mut buf = [0u8; 16];
    assert_eq!(r.read_at(16, &mut buf).unwrap_err(), CoreError::Decrypt);
    assert_eq!(r.read_at(8, &mut buf).unwrap_err(), CoreError::Decrypt);
    // The others still read, and the failure left nothing in the cache.
    assert_eq!(read_range(&mut r, 0, 16), data[..16]);
    assert_eq!(read_range(&mut r, 32, 16), data[32..]);
    assert_eq!(r.read_at(16, &mut buf).unwrap_err(), CoreError::Decrypt);

    let mut swapped = sealed.clone();
    swapped[chunks[0].clone()].copy_from_slice(&sealed[chunks[1].clone()]);
    swapped[chunks[1].clone()].copy_from_slice(&sealed[chunks[0].clone()]);
    let mut r = reader(&mk, &swapped).expect("open");
    assert_eq!(r.read_at(0, &mut buf).unwrap_err(), CoreError::Decrypt);

    let mut bad_last = sealed;
    bad_last[chunks[2].start] ^= 1;
    assert_eq!(reader(&mk, &bad_last).unwrap_err(), CoreError::Decrypt);
}
