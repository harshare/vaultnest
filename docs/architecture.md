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
- Platform key storage (Android Keystore, iOS Keychain/Secure Enclave) is called from the platform side. The unwrapped platform key goes from Kotlin straight to Rust over JNI (`app/rust/src/android.rs`), never through Dart. See "Biometric unlock" below.

## flutter_rust_bridge setup

Config lives in `app/flutter_rust_bridge.yaml`. The Rust and Dart `flutter_rust_bridge` versions must match exactly (currently 2.13.0).

- `app/rust/src/api/` is the API that Dart sees. After changing it, run `flutter_rust_bridge_codegen generate` in `app/` and commit the regenerated `app/lib/src/rust/` and `app/rust/src/frb_generated.rs`. Never edit them by hand.
- `app/rust_builder/` is the cargokit FFI plugin (package `rust_lib_vault`), taken from `flutter_rust_bridge_codegen integrate` and trimmed to Android and iOS. It compiles `vault_bridge` during `flutter build`/`flutter run`, and its library name is `vault_bridge`.
- `vault_core` forbids `unsafe`. `vault_bridge` denies it. Two places may opt in: the generated `frb_generated` module (FFI glue), and the two JNI exports in `android.rs`, which need `#[unsafe(no_mangle)]` and contain no `unsafe` blocks.
- `main()` calls `RustLib.init()` before `runApp`. `app/integration_test/vault_test.dart` checks the repository against the real Rust vault, and `app_flow_test.dart` drives the whole app with it, on a device or emulator. `app/test/bridge_host_test.dart` runs the app-flow checks on the host against `rust/target/release/libvault_bridge.*` (skipped if it isn't built; CI builds it).
- Android application id is the placeholder `com.example.vault`; change it before any release.

## Dart side (`app/lib/src/vault/`)

```
UI ──> riverpod providers ──> VaultRepository ──> generated bindings ──> vault_bridge (VaultApi) ──> vault_core::VaultStore
```

- **`VaultApi`** (`app/rust/src/api/vault.rs`) is an opaque handle around `RwLock<VaultStore>`. Reads take the read lock and can run in parallel. Import, delete, unlock and lock take the write lock, so a lock request waits for a running import.
- **Off the UI isolate:** every bridge function except `isUnlocked`, `coreVersion` and `maskNumber` is async. The bridge runs them on its Rust thread pool, so Argon2id, encryption, thumbnails and decryption never block the Dart UI isolate. Dart only awaits results.
- **`VaultRepository`** is an interface with two implementations:
  - `BridgeVaultRepository`, the real one.
  - A fake in `test/`, for unit and widget tests.

  It turns the bridge's error enum into `VaultException(code)`. Codes are deliberately coarse: `wrongSecretOrCorrupted` never says which secret was wrong.
- **State:** `vaultControllerProvider` holds a `VaultState`: `VaultLocked(error?)`, `VaultUnlocking` or `VaultUnlocked(vaultId)`.
  - The item, thumbnail and image-bytes providers watch that state, so locking drops decrypted data held in Dart.
  - The thumbnail and image-bytes providers are auto-dispose, so decrypted data is held only while something displays it.
- **Secrets passed to Rust:** passphrases and imported bytes go over as `Uint8List` and are zeroed in Rust and in Dart after the call.
  - **Not covered:** a passphrase typed into a `TextField` is a Dart `String`, which is immutable and can't be cleared. The bridge's internal serialization buffers aren't zeroed either.

### Reading content

- **`readStream`:** Rust decrypts one 64 KiB chunk at a time and pushes it through a `StreamSink<ReadChunk>`.
  - The stream always ends with exactly one event marked `end`, which carries the error if reading failed.
  - The Dart side throws if it sees an error or the stream stops without that event.
  - Errors are deliberately not returned as Rust `Err`: flutter_rust_bridge delivers a stream function's `Err` *outside* the stream, so a failed or truncated read would look like a complete, shorter file. The integration tests caught this.
- **`readBytes`** collects the stream in memory, for `Image.memory`. Images never touch disk.
- **Video, the one exception to R1:** Flutter's `video_player` (ExoPlayer, AVPlayer) only accepts a file path or URL. So `openForPlayback` decrypts the video to `<app cache>/playback/<random>.<ext>`:
  - Permissions are `0600`, and the cache directory is excluded from backups.
  - The extension is kept because AVPlayer needs it to detect the format.
  - The directory is wiped (overwrite, fsync, delete) on lock, whenever the app is hidden or paused (`VaultLifecycleGuard`), and at every launch in `main()`. The launch wipe covers a previous run that was killed before it could clean up.
  - **To remove the temp file:** a native data source (Android `DataSource`, iOS `AVAssetResourceLoaderDelegate`) or a token-protected loopback server that serves decrypted chunk ranges. The chunked file format already allows random access by chunk.

### Auto-lock and screen protection (R5)

- `VaultLifecycleGuard` locks the vault when the app is hidden or paused. `inactive` alone does not lock, because the notification shade and the biometric prompt cause it.
- It also locks after **60 s without touches or key presses** (`IdleLock`, `app/lib/src/features/security/idle_lock.dart`).
- `VaultController.whileAway(action)` suspends the background lock while the app deliberately leaves the foreground, such as for a system picker or the camera. The idle timer keeps counting, but if it fires while away it starts over instead of locking.
- Lock calls `VaultStore::lock`, which zeroizes keys and metadata.
- `MainActivity` sets `FLAG_SECURE` before the first frame: no screenshots, screen recording or app-switcher previews. On iOS, `IdleLock` paints an opaque cover whenever the app is not in the foreground.
- `SecretTextField` is used for every secret. It is obscured, has no suggestions, autocorrect, IME personalised learning or autofill, and allows no selection or context menu, so nothing reaches the clipboard.
- **Known gap:** a video playing with no touches locks after 60 s. The player should suspend the idle timer while playing.

### Biometric unlock (Android, R4)

```
BiometricPrompt (BIOMETRIC_STRONG) ─unlocks─> Keystore AES-256-GCM key "vaultnest.platform.v1"
                                                 │ (StrongBox if present, per-use auth, invalidated on new enrolment,
                                                 │  unlocked device required)
noBackupFilesDir/platform_key.v1 ──decrypt─────> platform key (32 random bytes) ──JNI──> vault_bridge ──> VaultStore
```

- **Opt-in, never the only factor:** enabling needs a vault already unlocked with its passphrase. The passphrase always works. Turning it on shows a warning about shared enrolments and decoys first.
- **How Rust finds the store:** `VaultApi::open` registers a weak reference to its store in `app/rust/src/platform.rs`. The JNI calls use it. Once Dart drops the handle, biometric unlock finds no store. `VaultApi` has no method that takes a platform key.
- **Enable:**
  1. Kotlin (`BiometricVault.kt`) creates the Keystore key and shows the prompt with a `CryptoObject`.
  2. It draws 32 bytes from `SecureRandom` and encrypts them.
  3. It passes the plaintext to Rust (`enrollPlatformKey`, which sets the open vault's platform slot).
  4. It stores `version ‖ iv length ‖ iv ‖ ciphertext+tag` atomically and zero-fills its copy.
- **Unlock:** Kotlin decrypts after the prompt, calls Rust over JNI and zero-fills its copy. Rust copies the key into a `Zeroizing` buffer and a `PlatformKey`. Dart then calls `refreshAfterBiometricUnlock()`, which reads `currentVaultId`.
- **New biometric enrolled:** the Keystore throws `KeyPermanentlyInvalidatedException`. The app deletes the key and the wrapped blob, turns biometrics off and asks for the passphrase.
- **Disable:** removes the open vault's platform slot (`removePlatformKey`) and deletes the Keystore key and blob.
- **Not backed up:** the wrapped key sits in `noBackupFilesDir`, since the Keystore key can't leave the device.
- **One per install:** enabling from another vault replaces the stored key. The first vault's slot stays in its header, but its key is gone, so the slot can't be used.
- **Android 11+ only:** per-use `AUTH_BIOMETRIC_STRONG` keys need API 30. Older devices use the passphrase.
- **Dart sees only status strings** over the `vaultnest/security` channel. `hasPlatformKey` reports only the open vault, so a decoy reveals nothing about another vault's settings.
- `androidx.biometric` is pinned to 1.1.0. 1.4.0 needs `compileSdk` 36.1, which the vendored cargokit Gradle plugin can't parse yet.

### Screens and photo import (`app/lib/src/features/`)

- **Routing:** the router sends every location to `/unlock` unless `vaultControllerProvider` is `VaultUnlocked`, so a lock (button, background or idle) drops every vault screen and the providers holding decrypted bytes. While `setupProvider` has a step left it sends `/setup`.
- **Create or unlock** (`unlock/`): `vaultExistsProvider` (from `VaultRepository.vaultCount`) picks onboarding or the unlock form.
- **Onboarding** (`onboarding/`): three welcome screens, a PIN (6+ digits), pattern (6+ dots) or passphrase (8+ characters) with a strength check, the 24 words, a check of 3 random words, the biometric offer, and the backup offer. `SetupController` holds the current step. Backup is a stub (`backup/backup_service.dart`): the screen says it isn't available yet.
- **Interrupted onboarding:** a vault remembers, in a sealed settings record, whether its phrase was confirmed. If it locks before that, the words are gone, so the next unlock replaces the phrase with a new one and shows that.
- **While the phrase is shown or checked** the screen is kept on and the idle lock waits 5 minutes instead of 60 seconds, because writing down 24 words takes longer than that. Going to the background still locks at once.
- **Forgot PIN** (`/unlock/recover`): the 24 words unlock the vault, then the user must choose a new PIN, pattern or passphrase. The phrase stays the same.
- **Changing it** (`/change-secret`, from the home screen): asks for the current PIN, pattern or passphrase, then for a new one of any kind. Rust refuses the change without the first step, so an unlocked phone is not enough. Biometrics don't count as that step. The recovery phrase and biometric unlock stay as they are. "Forgot it?" locks the vault and opens `/unlock/recover`.
- **The kind of secret is not recorded.** PIN, pattern and passphrase all go through the same Argon2id slot. The unlock screen has one field for a PIN or passphrase, with a number-pad toggle, and a button for the pattern grid. It remembers the choice only in memory, so after a restart someone with a pattern taps "Use pattern" once. Storing the kind would tell an attacker what to guess.
- **Pattern** (`security/pattern_pad.dart`): a 3x3 grid. As on Android's lock screen, a line over an unused dot includes it. It becomes the secret `pattern:` followed by the dots in order, numbered 0 to 8 from the top left (for example `pattern:1652840`), so it never equals a PIN with the same digits. **Changing this form would lock out vaults that use a pattern.** Fewer than 6 dots at unlock is not counted as a wrong attempt.
- **Lock during unlock:** if the app goes to the background while a key is being derived, the vault is locked again as soon as that finishes.
- **Recovery phrase exception.** The phrase is key material, but it must be shown once, and Flutter can only draw Dart strings, so it is the one secret that crosses into Dart. It is held in `setupProvider` only until the user has typed 3 of its words back, and is dropped on lock. There is no copy button.
- **Lock** also clears Flutter's decoded-image cache; the memory is freed, not overwritten.
- **Photo import** (`photos/`, `vault/photo_picker.dart`): the Android system photo picker is called from `MainActivity` over the `vaultnest/photo_picker` method channel inside `whileAway`. The photo is read from its content URI straight into memory (at most 64 MiB) and passed to `importBytes`. No copy goes to a cache or temp file, which is why we don't use `image_picker` or `file_picker`: both copy the picked file into the app's cache directory. The Kotlin buffers are zero-filled after the hand-off. The channel delivers the bytes to Dart as a read-only view, so the picker copies them into a writable buffer that `importBytes` zeroes; the read-only original can only be freed, not wiped. iOS has no picker yet.
- **Deleting photos** (`photos/delete_photos.dart`): from the viewer, or several at once by selecting them in the grid. Always confirmed first, because there is no trash or undo. It calls `VaultRepository.delete` for each photo (see [Delete](#delete)) and then clears Flutter's image cache, so decoded copies of deleted photos don't stay there until lock.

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
<root>/attempts                            wrong-attempt counter (not encrypted)
<root>/vaults/<vault id>/header            VaultHeader v1 (key slots)
<root>/vaults/<vault id>/records/<id>      seal(MK, JSON record, AAD = "vaultnest/v1/record" ‖ vault id ‖ record id)
<root>/vaults/<vault id>/blobs/<blob id>   encrypted file format v1, file id = vault id ‖ blob id
```

- All ids are 128-bit random values, written as 32 hex characters.
- There are no names, extensions or dates on disk. Every file's modification time is set to 2000-01-01 (best effort).
- Each record is bound to its own file name and vault, so swapping records between items or vaults makes them fail to decrypt.
- Blobs are bound to their vault and blob id, so they can't be swapped either.
- A record is JSON `{"v":1,"record":{"kind":"item"|"album"|"settings",…}}`. Settings hold only whether the recovery phrase was confirmed. An item holds: id, type, original name, album, created date, size, content blob id, thumbnail blob id, document fields (type, expiry date, masked number) and OCR text.
- Writes are atomic (temp file, fsync, rename).
- **Crash cleanup at unlock:** leftover `.tmp` files are deleted. Blobs no record refers to are deleted too, but only if every record decrypted, so a corrupted record never causes data loss.
- **Records that fail to decrypt** are skipped and counted (`skipped_records()`), not deleted.

### Multiple vaults and the decoy

- Each vault is an independent directory with its own master key.
- `unlock(passphrase)` runs the KDF against **every** vault, with no early exit, and opens the one that matches. Real and decoy vaults share one unlock screen, and unlock time doesn't depend on which one opened.
- `create_vault` refuses a passphrase that already opens another vault.
- **Not hidden:** the number of vault directories and their sizes are visible on disk. A decoy resists casual coercion only, as the threat model says.

### Wrong-attempt delays

`<root>/attempts` counts wrong passphrases since the last unlock and when the last one was (17 bytes: `VNAT`, version, u32 count, i64 Unix seconds; layout in `core/src/store/attempts.rs`).

| Wrong attempts in a row | Wait before the next |
|---|---|
| 1–4 | none |
| 5 | 30 s |
| 6 | 1 min |
| 7 | 5 min |
| 8 | 15 min |
| 9 or more | 1 h |

- `VaultStore::unlock` enforces it, not the UI. The attempt is counted before the key is derived, so killing the app doesn't give a free guess, and the count survives restarts.
- One counter covers all vaults, so it says nothing about which one someone tried to open.
- The recovery phrase and biometrics are never delayed. Any successful unlock resets the counter, and the app then shows how many wrong attempts there were (R12).
- **It is not encrypted**, because it must be readable while locked. It reveals the number of wrong attempts and the time of the last one.
- **Limits:** it only slows typing guesses into the app. Copying the files, deleting the counter or moving the phone's clock forward gets around it. If the clock is moved back, the wait starts again at its full length.
- **Changing the passphrase** needs `verify_passphrase` with the current one first, or an unlock with the recovery phrase, and each allows one change. Wrong ones count in the same counter and cause the same waits, but don't lock the vault. The next unlock reports them unless the right one was entered after them.
- `change_passphrase` refuses a passphrase that opens another vault, so someone inside a decoy can test guesses at the real one that way. Changes since unlock are therefore counted too (in memory) and cause the same waits. Unlocking again resets that count, just as it resets the wrong-attempt counter on the unlock screen.

### Strength check (`vault_core::strength`)

- **Passphrase:** `zxcvbn` must score it 3 or 4 of 4 (about 10⁸ guesses or more).
- **PIN:** at least 6 digits, and no runs, repeated blocks, fewer than 3 different digits, or well-known PINs. A PIN is never rated "Strong".
- **Pattern:** at least 6 dots, drawable, and not a common shape (Z, S, U, N, M, O, P, spiral, snake) in any rotation, mirror image or direction. Never rated above "Fair".
- **There are only 380,336 patterns of 6 or more dots**, fewer than 6-digit PINs, so the next point applies to them even more.
- **A 6-digit PIN has only a million values.** Argon2id makes each guess cost about 0.1–1 s and 64 MiB, so someone who has copied the files can try them all in days on one computer. Hardware binding (R3) would stop that; it is not built yet.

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
- The wrong-attempt counter is readable.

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
| 2026-12-21 | Platform key handling: an Android Keystore AES-256-GCM key (StrongBox when available, per-use strong biometric, invalidated on new enrolment) wraps a random 32-byte platform key. The key goes Kotlin → Rust over JNI, never through Dart; `VaultApi::unlock_with_platform_key`/`enroll_platform_key` removed. Added `VaultStore::has_platform_key` | `core/src/store/tests.rs`: has/enrol/remove platform key, locked errors. `app/rust/src/platform.rs`: enrol while locked fails, enrol, wrong platform key, unlock with platform key reaches Dart's store, remove, no store after the handle is dropped. Kotlin: needs an on-device check |
| 2026-12-20 | Bridge: `VaultApi` exposes `VaultStore` to Dart. `export_for_playback` writes **plaintext video** to an app-private cache dir (0600, random name), wiped by `wipe_dir` on lock, background and launch (documented R1 exception). `read_stream` reports failures in-stream with an explicit end event | `core/src/store/tests.rs`: export and wipe. `app/integration_test/vault_test.dart` on device: create, import, lock, unlock, read back; streaming; truncation fails instead of returning partial data; playback file wiped on lock; decoy isolation |
| 2026-12-21 | Key slots can be replaced on an open vault: `VaultStore::change_passphrase` (new salt) and `renew_recovery_phrase` (new 256-bit phrase; the old one stops working). No format change. New sealed `settings` record. Escalating delays after wrong passphrases (`attempts`, unencrypted). PIN and passphrase strength check (`zxcvbn`). `write_atomic` replaces a stale temp file instead of failing forever | `core/src/vault.rs`: renew keeps other slots, old phrase and wrong master key fail, tampered slot fails. `core/src/store/tests.rs`: change after recovery, passphrase in use, locked errors, unconfirmed phrase survives a restart, delays survive a restart and apply to the right passphrase too. `attempts.rs`, `strength.rs`, `fsutil.rs` unit tests |
| 2026-12-21 | Unlock pattern: passed to the existing passphrase slot as `pattern:<dots>`. No change to algorithms, parameters or file formats | `core/src/strength.rs`: length, drawable, common shapes in every direction, number of patterns. `core/src/store/tests.rs`: opens only with the same dots in the same order; the same digits as a PIN fail |
| 2026-12-21 | `VaultStore::change_passphrase` now needs `verify_passphrase` (current passphrase) or an unlock with the recovery phrase first, once per change. Wrong current passphrases use the wrong-attempt counter; repeated changes are delayed as well. No change to algorithms, parameters or file formats | `core/src/store/tests.rs`: refused when only unlocked (passphrase or platform key), after a wrong, empty or other vault's passphrase, after a re-lock and for a second change; other slots keep working; delays for wrong ones and for repeated changes; locked error |
