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

## Key hierarchy (planned)

```
passphrase --Argon2id--> KEK  (optionally combined with a hardware-backed device key)
KEK  --wraps--> master key  (random, 256-bit)
master key --wraps--> per-item key  (random, 256-bit, one per photo/video/document)
per-item key --encrypts--> item content, thumbnail, and metadata record
```

Only the wrapped master key and wrapped item keys are stored. Rotating the passphrase re-wraps the master key only.

## Encrypted storage (planned)

- Each item is stored under a random id; no plaintext names, extensions or dates on disk.
- Metadata (name, album, tags, dates, OCR text, expiry date) is a separate sealed record per item, with an encrypted index for search and reminders.
- Large media is sealed in fixed-size chunks so video can stream without decrypting the whole file. Chunk index is bound in the associated data.

## Crypto primitives

| Purpose | Choice | Library | Status |
|---|---|---|---|
| AEAD | XChaCha20-Poly1305 | RustCrypto `chacha20poly1305` 0.10 (NCC Group audit, 2020) | Implemented |
| Randomness | OS CSPRNG | `rand_core::OsRng` (getrandom) | Implemented |
| Zeroization | — | `zeroize` | Implemented |
| Passphrase KDF | Argon2id | to be chosen (audit status must be checked) | Planned |

## Sealed format v1 (`vault_core::aead`)

```
version (1 byte, 0x01) || nonce (24 bytes, random) || ciphertext || Poly1305 tag (16 bytes)
```

- AAD passed to the cipher is `version || caller_aad`, so the version byte is authenticated.
- Callers pass the item id (and later the chunk index) as `caller_aad`, so ciphertexts cannot be swapped between items.
- `open` returns `CoreError::Malformed` for short input or unknown version, and `CoreError::Decrypt` for any authentication failure, without saying why.
- Decrypted plaintext is returned as `Zeroizing<Vec<u8>>`; `SecretKey` zeroizes on drop and redacts its `Debug` output.

## Crypto change log

Every crypto change adds an entry here (and unit tests in `/core`).

| Date | Change | Tests |
|---|---|---|
| 2026-12-20 | Added `aead` module: XChaCha20-Poly1305 seal/open, sealed format v1, `SecretKey` with zeroize-on-drop | `core/src/aead.rs` tests: round trip, empty input, layout, nonce uniqueness, wrong key, wrong AAD, tampered ciphertext and nonce, unknown version, truncation, Debug redaction |
