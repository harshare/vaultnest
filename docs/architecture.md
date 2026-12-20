# Architecture

Status: draft v0.1.

## Layout

```
/core        Rust crate `vault_core`: all crypto and encrypted storage. No UI, no platform code.
/app         Flutter app (Android first, iOS later)
  /rust      Rust crate `vault_bridge`: flutter_rust_bridge glue over vault_core. No crypto logic.
  /lib       Dart code (riverpod for state, go_router for navigation)
/docs        This file and threat-model.md
```

Data flow: Flutter UI -> generated Dart bindings (`app/lib/src/rust`) -> `vault_bridge` -> `vault_core` -> encrypted files on device.

Rules for the boundary:

- Dart never sees key material. It holds opaque handles.
- Plaintext crosses into Dart only for display, and only in memory.
- `vault_bridge` converts types; any logic that touches secrets belongs in `vault_core`.
- Platform key storage (Android Keystore, iOS Keychain/Secure Enclave) is called from the platform side and passes only wrapped keys or handles to Rust.

## flutter_rust_bridge setup

Config lives in `app/flutter_rust_bridge.yaml`. The Rust and Dart `flutter_rust_bridge` versions must match exactly (currently 2.13.0).

- `app/rust/src/api/` is the API that Dart sees. After changing it, run `flutter_rust_bridge_codegen generate` in `app/` and commit the regenerated `app/lib/src/rust/` and `app/rust/src/frb_generated.rs`. Never edit them by hand.
- `app/rust_builder/` is the cargokit FFI plugin (package `rust_lib_vault`), taken from `flutter_rust_bridge_codegen integrate` and trimmed to Android and iOS. It compiles `vault_bridge` during `flutter build`/`flutter run`, and its library name is `vault_bridge`.
- `vault_core` forbids `unsafe`. `vault_bridge` denies it, and only the generated `frb_generated` module is allowed to use it (FFI glue).
- `main()` calls `RustLib.init()` before `runApp`. `app/integration_test/vault_test.dart` runs the vault checks in `vault_checks.dart` against the real Rust vault on a device or emulator; `app/test/bridge_host_test.dart` runs the same checks on the host against `rust/target/release/libvault_bridge.*` (skipped if it isn't built; CI builds it).
- Android application id is the placeholder `com.example.vault`; change it before any release.

## Bridge API (`app/rust/src/api/vault.rs`)

**One store per process, held in Rust.** `app/rust/src/store.rs` keeps the single `VaultStore` in a `static Mutex`. Dart calls free functions and holds no handle at all; native code (for example a future JNI entry point that receives a platform key from the Android Keystore) can reach the same store through `store::with_store` without the key passing through Dart.

| Dart call | Runs on | Crosses into Dart |
|---|---|---|
| `openStore(rootDir)` | Rust worker | nothing |
| `vaultCount()` | Rust worker | the number of vaults (visible on disk anyway) |
| `createVault(passphrase)` | Rust worker | the 24 recovery words, once (see below) |
| `unlock(passphrase)` | Rust worker | nothing |
| `lock()`, `isUnlocked()` | calling thread (sync) | a bool |
| `importPhoto(name, createdAt, bytes)` | Rust worker | the new item's random id |
| `listPhotos()` | Rust worker | per photo: random id, created date, has-thumbnail flag. No names. |
| `readThumbnail(id)`, `readItem(id)` | Rust worker | decrypted JPEG thumbnail / content, for display |

- Every call except `lock` and `isUnlocked` runs on a Rust worker thread, so key derivation, import, thumbnails and decryption never block the UI isolate. `lock` is synchronous so it can run as the app goes to the background; it waits for any vault call in progress (for example an unlock) to finish, then locks. The Dart state notifier ignores an unlock that finishes after a lock.
- Errors cross as `VaultError`, a data-free enum, so no plaintext, key or name can end up in a Dart exception or log.
- Passphrases cross as UTF-8 bytes; Rust wraps them in `Zeroizing`, and the Dart repository zero-fills its byte copy after the call. Photo bytes are zeroized in Rust after import and zero-filled in Dart. The Dart `String` from the text field cannot be wiped; it is cleared from the field and dropped.
- `readItem` decrypts into a `Zeroizing` buffer and returns only after the whole file verifies, so a truncated or tampered file never reaches Dart partially.
- **Recovery phrase exception.** The phrase is key material, but it must be shown to the user once, and Flutter can only draw Dart strings. It is the one secret that crosses into Dart: it lives in memory (`pendingRecoveryPhraseProvider`) only until the user confirms they wrote it down, or the vault locks. There is no copy button.
- **Copies we cannot wipe:** the bridge's serialization buffers, Dart strings and `Uint8List`s handed to `Image.memory`, and Flutter's decoded-image cache. On lock the app clears Flutter's image cache and the router drops every vault screen, so the providers holding decrypted bytes are disposed; the memory is freed but not overwritten.

### Dart side (`app/lib/src/features/vault/`)

- `VaultRepository` (`vault_repository.dart`) is the only code that calls the bridge; `vaultRepositoryProvider` is overridden with a fake in widget tests.
- `vaultStateProvider` (`vault_state.dart`): loading while the store opens, then `noVault`, `locked`, `unlocking` or `unlocked`. Methods: `create`, `unlock`, `lock`, `refresh` (re-reads the lock state from Rust after a native unlock), and `runWithoutAutoLock` with `autoLockSuspended`, for flows such as the photo picker that leave the app briefly.
- The router sends every location to `/unlock` unless the state is `unlocked`, and to `/recovery` while a new vault's phrase is pending.
- Thumbnails and photos are read through `autoDispose` providers, so decrypted bytes are released as soon as no tile or viewer shows them.

### No plaintext on disk when importing or viewing

- **Import:** the Android photo picker is called from `MainActivity` over the `vaultnest/photo_picker` method channel. The photo is read from its content URI straight into memory (at most 64 MiB) and passed to Rust. No copy goes to a cache or temp file, which is why we don't use `image_picker` or `file_picker`: both copy the picked file into the app's cache directory. The Kotlin buffers are zero-filled after the hand-off. iOS has no picker yet.
- **Viewing:** photos are decoded from memory with `Image.memory`. No temp file exists, so there is nothing to clean up on lock, background or launch. Video playback (which may need a file path) is not built yet; it must stream from the core or follow the cleanup rule in the product plan.

## Key hierarchy (implemented in `vault_core`)

```
passphrase ──Argon2id(salt, params)──> KEK_p ─┐
recovery phrase (24 words = 256 bits) ────────┼─ each wraps a copy of ─> MasterKey (256-bit random, one per vault)
platform key (from Keystore/Secure Enclave) ──┘                              │
                                                                             └─ wraps ─> FileKey (256-bit random, one per file)
                                                                                           └─ encrypts ─> file chunks (STREAM)
```

- `VaultHeader::create(passphrase, KdfParams::MOBILE)` returns the `MasterKey`, the header to store, and the `RecoveryPhrase` to show once.
- Unlock with `unlock_with_passphrase`, `unlock_with_recovery_phrase` or `unlock_with_platform_key`. Each returns the same master key.
- The **platform key** is supplied by the app on each call (`PlatformKey::from_bytes`). The core never stores it; only the slot it wraps is stored. Remove the slot (`remove_platform_key`) when biometrics change.
- `change_passphrase` and `set_platform_key` first check the given master key against the header's key check, so a slot is never re-wrapped with the wrong key.
- Every key type (`MasterKey`, `FileKey`, `PlatformKey`, `RecoveryPhrase`, internal KEKs) zeroizes on drop and prints `[REDACTED]` in `Debug`.

### Argon2id parameters

`KdfParams::MOBILE` = **64 MiB memory, 3 passes, 1 lane**, 32-byte output, 16-byte random salt per vault.

- This is RFC 9106's second recommended option, with 1 lane because the implementation is single-threaded. It is well above OWASP's minimum (19 MiB, 2 passes).
- Expected cost is roughly 0.3–1 s on a mid-range phone. Measured on the dev Mac (Apple Silicon), it's about 0.08 s.
- Parameters are stored in the header, so they can be raised later via `change_passphrase`.
- Accepted range when reading:
  - memory 19 MiB–1 GiB
  - passes 2–32
  - lanes 1–8

  The minimums stop a weakened header and the maximums stop a header that forces huge memory use. Only the crate's own unit tests may use smaller values.
- `argon2` is built with `opt-level = 3` even in debug builds (in both `core/` and `app/rust/`), so unlocking in a debug app isn't 10× slower.

### Recovery phrase

- 256 random bits shown as 24 English BIP39 words with an 8-bit checksum.
- Typing is case- and whitespace-insensitive.
- A typo is caught by the checksum before any decryption is attempted (`InvalidRecoveryPhrase`).
- The entropy is uniform, so it is used directly as the recovery slot's KEK, with no stretching.

## Vault header format v1 (`vault_core::vault`)

All integers are big-endian. Wrapped slots use the sealed format below and are 73 bytes each (1 version + 24 nonce + 32 key + 16 tag).

| Offset | Len | Field |
|---|---|---|
| 0 | 4 | magic `VNVK` |
| 4 | 1 | version = 1 |
| 5 | 12 | Argon2id memory KiB, passes, lanes (u32 each) |
| 17 | 16 | salt (new on every passphrase change) |
| 33 | 41 | key check: `seal(MK, "", AAD="vaultnest/v1/key-check")` |
| 74 | 73 | passphrase slot: `seal(KEK_p, MK, AAD="vaultnest/v1/slot/passphrase" ‖ bytes 0..33)` |
| 147 | 73 | recovery slot: `seal(recovery entropy, MK, AAD="vaultnest/v1/slot/recovery")` |
| 220 | 1 | platform slot present: 0 or 1 |
| 221 | 73 | platform slot: `seal(platform key, MK, AAD="vaultnest/v1/slot/platform")`, only if present |

- Total size is 221 bytes, or 294 with a platform slot.
- Each slot has its own label, so slots can't be swapped.
- The passphrase slot also authenticates the magic, version, KDF parameters and salt.
- A wrong passphrase, phrase or platform key gives `CoreError::Decrypt`. An unknown version gives `UnsupportedVersion`.

## Encrypted file format v1 (`vault_core::file`)

Content uses the **STREAM** construction (Hoang, Reyhanitabar, Rogaway, Vizár 2015) over XChaCha20-Poly1305, via RustCrypto's `aead::stream::StreamBE32`:

- per-chunk nonce = 19-byte random prefix ‖ 32-bit big-endian chunk index ‖ last-chunk flag (1 byte)
- per-chunk AAD = full 101-byte file header ‖ caller's file id

| Offset | Len | Field |
|---|---|---|
| 0 | 4 | magic `VNFL` |
| 4 | 1 | version = 1 |
| 5 | 4 | chunk size (u32 BE, plaintext bytes per full chunk; 64 KiB for new files, at most 1 MiB accepted) |
| 9 | 19 | STREAM nonce prefix (random per file) |
| 28 | 73 | file key: `seal(MK, FileKey, AAD="vaultnest/v1/file-key" ‖ file id)` |
| 101 | … | chunks: `chunk size + 16` bytes each; the last is 16 to `chunk size + 16` bytes |

What each protection relies on:

- **Reordering or duplicating chunks** fails, because the chunk index is in the nonce.
- **Truncation** fails, because only the true last chunk was sealed with the last flag. Dropping trailing chunks or cutting mid-chunk is detected.
- **Swapping chunks or headers between files** fails, because the header (random prefix and wrapped key) and the file id are in every chunk's AAD.
- **An empty file** is one empty last chunk (117 bytes in total). A file whose size is an exact multiple of the chunk size ends in a full last chunk, with no empty trailer.
- **Streaming:** `decrypt_file` streams and verifies each chunk before writing it, but truncation is only known at the end. **On error, callers must discard everything already written.** `decrypt_bytes` returns plaintext only after the whole file verifies.
- **Counter limit:** the 32-bit counter allows 2³² chunks, which is 256 TiB at 64 KiB per chunk.

**Deviation from the original spec:** the brief asked for the chunk index and final flag in the AAD. STREAM puts them in the nonce instead. They're authenticated either way, and this is the analysed construction also used by `age` and Tink, so we don't invent our own.

## Vault storage (`vault_core::store`)

### Why an encrypted record store, not SQLCipher

**Decision:** metadata is stored as one sealed record per item or album, using the same AEAD as everything else, and indexed in memory while the vault is unlocked.

- **One crypto stack:** records use our own AEAD and key types. SQLCipher would add a second stack (AES-CBC, HMAC, PBKDF2, written in C) to review.
- **No C code:** SQLCipher would need C and OpenSSL cross-compiled for every Android ABI and iOS target. The record store keeps `/core` pure Rust with `unsafe` forbidden.
- **Fewer leaks to manage:** SQLCipher's temp files, journal and page cache need careful settings not to leak. The record store writes nothing besides the sealed records.
- **Cost:** no SQL, and unlock decrypts every record, which takes milliseconds for thousands of items. Past roughly 100k items we would revisit this.

### On-disk layout

```
<root>/vaults/<vault id>/header            VaultHeader v1 (key slots)
<root>/vaults/<vault id>/records/<id>      seal(MK, JSON record, AAD = "vaultnest/v1/record" ‖ vault id ‖ record id)
<root>/vaults/<vault id>/blobs/<blob id>   encrypted file format v1, file id = vault id ‖ blob id
```

- All ids are 128-bit random values, written as 32 hex characters.
- There are no names, extensions or dates on disk. Every file's modification time is set to 2000-01-01 (best effort).
- Each record is bound to its own file name and vault, so swapping records between items or vaults makes them fail to decrypt.
- Blobs are bound to their vault and blob id, so they can't be swapped either.
- A record is JSON `{"v":1,"record":{"kind":"item"|"album",…}}`. An item holds: id, type, original name, album, created date, size, content blob id, thumbnail blob id, document fields (type, expiry date, masked number) and OCR text.
- Writes are atomic (temp file, fsync, rename).
- **Crash cleanup at unlock:** leftover `.tmp` files are deleted. Blobs no record refers to are deleted too, but only if every record decrypted, so a corrupted record never causes data loss.
- **Records that fail to decrypt** are skipped and counted (`skipped_records()`), not deleted.

### Multiple vaults and the decoy

- Each vault is an independent directory with its own master key.
- `unlock(passphrase)` runs the KDF against **every** vault, with no early exit, and opens the one that matches. Real and decoy vaults share one unlock screen, and unlock time doesn't depend on which one opened.
- `create_vault` refuses a passphrase that already opens another vault.
- **Not hidden:** the number of vault directories and their sizes are visible on disk. A decoy resists casual coercion only, as the threat model says.

### Search

- At unlock, the decrypted records feed an in-memory inverted index of names, OCR text and document types.
- Tokens are runs of letters or digits, lower-cased. A query matches when every query word is a prefix of some token.
- No file content is decrypted to search, and the index is never written to disk.
- **No searchable encryption on disk:** we deliberately avoid on-disk schemes such as blind indexes, which leak query and access patterns.

### Thumbnails

- Made at import and stored as their own encrypted blob.
- `/core` decodes JPEG and PNG itself.
- HEIC, video and PDF previews come from the app. `/core` re-encodes every thumbnail, including the app's, to a JPEG of at most 256 px, which strips EXIF and GPS data.
- The decoder is limited to 16k × 16k pixels and 512 MiB, against decompression bombs.
- Pixel buffers are zeroized afterwards.

### Lock and memory

- `lock()` drops the session. That zeroizes the master key, every `ItemMeta` and `Album` (`ZeroizeOnDrop`), and the search index's tokens.
- There are no other caches.
- **Best effort only:** allocator copies left by `HashMap`/`BTreeMap` resizing, and serde's temporary buffers, can't be guaranteed wiped.

### Delete

- The record is deleted first, then the content and thumbnail blobs.
- Each file is overwritten with random bytes, fsynced, then removed.
- On flash storage with wear levelling, old blocks may survive. They are still ciphertext under keys that need the vault secret.

### Known leaks

- Blob sizes reveal approximate file sizes; no padding yet.
- The number of items is visible.
- Directory modification times change.

All of these are within what the threat model already concedes to forensic tools.

## Sealed format v1 (`vault_core::aead`)

```
version (1 byte, 0x01) || nonce (24 bytes, random) || ciphertext || Poly1305 tag (16 bytes)
```

- AAD passed to the cipher is `version || caller_aad`, so the version byte is authenticated.
- Used to wrap keys (vault slots, file keys) and for the key check. Callers pass a label and/or item id as `caller_aad`, so ciphertexts cannot be swapped.
- `open` returns `CoreError::Malformed` for short input or unknown version, and `CoreError::Decrypt` for any authentication failure, without saying why.
- Decrypted plaintext is returned as `Zeroizing<Vec<u8>>`; `SecretKey` zeroizes on drop and redacts its `Debug` output.

## Crypto change log

Every crypto change adds an entry here (and unit tests in `/core`).

| Date | Change | Tests |
|---|---|---|
| 2026-12-20 | Added `aead` module: XChaCha20-Poly1305 seal/open, sealed format v1, `SecretKey` with zeroize-on-drop | `core/src/aead.rs` tests: round trip, empty input, layout, nonce uniqueness, wrong key, wrong AAD, tampered ciphertext and nonce, unknown version, truncation, Debug redaction |
| 2026-12-20 | Key hierarchy: `MasterKey`, passphrase slot (Argon2id 64 MiB/3/1, per-vault salt), 24-word recovery slot, platform-key slot, key check, vault header v1; per-file keys and chunked STREAM file format v1 (64 KiB chunks); new error variants | `core/src/{keys,kdf,recovery,vault}.rs` and `core/src/file/tests.rs`: round trips (passphrase incl. real mobile params, recovery, platform), wrong passphrase/phrase/platform key/master key/file id, tampered header and chunks, truncation at every chunk boundary and mid-chunk, reordered and duplicated chunks, chunks moved between files, slot swapping, header parsing; proptest: round trip, any bit flip, any truncation, swapping any two chunks, vault unlock |
| 2026-12-20 | Vault storage: multiple vaults per install (decoy), unlock tries every vault with no early exit, sealed per-item/album records (AAD binds vault id and record id), blobs bound to vault id and blob id, in-memory search index, encrypted thumbnails, atomic writes, best-effort secure delete, orphan cleanup | `core/src/store/tests.rs` (plus `search`, `thumbnail`, `fsutil` unit tests): every API while locked and unlocked, lock/unlock cycles, search after re-unlock, no plaintext/names/dates on disk, swapped records skipped, blobs not movable between vaults, decoy isolation |
