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
- `main()` calls `RustLib.init()` before `runApp`. `app/integration_test/bridge_test.dart` checks that the Dart → Rust call works on a device or emulator.
- Android application id is the placeholder `com.example.vault`; change it before any release.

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

## Encrypted storage (planned)

- Each item is stored under a random id, which is passed as the file id above. There are no plaintext names, extensions or dates on disk.
- Metadata (name, album, tags, dates, OCR text, expiry date) is a separate sealed record per item, with an encrypted index for search and reminders.
- Large media uses the chunked file format, so video can stream without decrypting the whole file.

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
