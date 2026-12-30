# CLAUDE.md

## Product

A privacy-first encrypted vault for Android and iOS: a private photo/video vault plus a document hub (scan, OCR, expiry reminders, redacted sharing).
No accounts, no ads, no third-party tracking SDKs. All content is encrypted on device before it is stored or backed up.

## Repo layout

- `/core`: Rust crate `vault_core`. All crypto and encrypted storage. No UI, no platform code.
- `/scan`: Rust crate `vault_scan`. Finds pages in photos, reads their text, recognises documents by it, blacks out parts of pages, writes PDFs and reads Office files. In memory only: no files, no network, no crypto.
- `/app`: Flutter app (Android first, iOS later). `/app/rust` is the `vault_bridge` crate that exposes `/core` and `/scan` to Dart through flutter_rust_bridge.
- `/docs`: `threat-model.md`, `architecture.md`, `security-review.md` (findings, and what is still open), `privacy-policy.md` and `terms.md` (drafts), `ios-port.md`, and `release/` (checklist, Play listing, Data safety answers).

## Security rules (non-negotiable)

- Never log plaintext, keys or file names. Not in `print`/`debugPrint`/`log`, not in `println!`/`dbg!`/tracing, not in error messages, not in tests' failure output.
- No analytics, crash-reporting, ad or tracking SDKs. Do not add any dependency that phones home.
- Only audited crypto libraries. Never write our own crypto primitives; compose audited ones in `/core` only.
- All metadata is encrypted: file names, albums, tags, dates, OCR text, expiry dates, thumbnails. On-disk names are random ids.
- Zeroize secrets after use (`zeroize`, `Zeroizing<_>`, `ZeroizeOnDrop`). Secret types must redact `Debug`.
- Key material never crosses into Dart; Dart holds opaque handles only.
- No plaintext temp files or caches.

## Commands

### /core (Rust)

```bash
cd core
cargo build
cargo test
cargo clippy --all-targets -- -D warnings
cargo fmt --check
```

### /scan (Rust)

Same commands as `/core`, in `scan`. The text models are in `scan/models/`; its README says how they were made.

### /app/rust (bridge crate)

```bash
cd app/rust
cargo clippy --all-targets -- -D warnings
cargo test
cargo fmt --check
# The JNI module only builds for Android (dart-sys needs the NDK's clang):
CC_aarch64_linux_android=$NDK/toolchains/llvm/prebuilt/<host>/bin/aarch64-linux-android24-clang \
AR_aarch64_linux_android=$NDK/toolchains/llvm/prebuilt/<host>/bin/llvm-ar \
  cargo clippy --target aarch64-linux-android -- -D warnings
```

### /app (Flutter)

```bash
cd app
flutter pub get
flutter analyze --fatal-infos
flutter test                           # vault checks against real Rust need: cargo build --release --manifest-path rust/Cargo.toml
dart format --set-exit-if-changed lib/main.dart lib/src/app.dart lib/src/router.dart lib/src/features lib/src/vault test integration_test tool
flutter_rust_bridge_codegen generate   # after changing app/rust/src/api; commit the output
dart run tool/licences.dart            # after changing a Rust or Android dependency; commit the output
(cd android && ./gradlew :app:testDebugUnitTest)  # Kotlin tests; needs one `flutter build apk --config-only` first
flutter test integration_test          # on a device/emulator: checks Dart -> Rust
(cd ios && xcodebuild test -workspace Runner.xcworkspace -scheme Runner -destination 'name=iPhone 17' -parallel-testing-enabled NO)  # Swift tests; needs one simulator build first
flutter run                            # Android device or emulator
tool/release.sh --apk                  # obfuscated release APK for a phone; without --apk, the bundle for Google Play (docs/release/checklist.md)
```

One-time tool install: Rust via rustup (with clippy, rustfmt), Flutter stable, and `cargo install flutter_rust_bridge_codegen --version 2.13.0 --locked`.

## Conventions

- Rust: `cargo clippy -D warnings` must pass; errors use `thiserror` enums (see `core/src/error.rs`); public items documented; no `unwrap`/`expect` outside tests. `unsafe` is forbidden in `vault_core`; in `vault_bridge` it is denied everywhere except the generated `frb_generated` module and the `#[unsafe(no_mangle)]` exports for Kotlin in `app/rust/src/android.rs` and for Swift in `ios.rs` (no `unsafe` blocks in either).
- Flutter: state with `riverpod`, navigation with `go_router`, lints from `very_good_analysis`. Import widgets from `package:material_ui/material_ui.dart` (`package:flutter/material.dart` is deprecated). Package imports only (`package:vault/...`). Features live under `lib/src/features/<name>/`.
- Generated code (`app/lib/src/rust/`, `app/rust/src/frb_generated.rs`) and the vendored `app/rust_builder/` are not edited by hand.
- Load the Rust library with `loadRust()` (`app/lib/src/vault/load_rust.dart`), not `RustLib.init`: on iOS the bridge doesn't find it by itself.
- All vault access from Dart goes through `VaultRepository` (`app/lib/src/vault/`); widgets never call the generated bindings directly. Lock state comes from `vaultControllerProvider`.
- Steps the user must finish before reaching an open vault (recovery phrase, new PIN after recovery) are `SetupStep`s in `lib/src/features/onboarding/setup.dart`; the router keeps them on `/setup`.
- Screens shown while locked (`/unlock`, `/calculator`) use `NoTransitionPage`: a transition would still show the vault screen when the app is opened again. Keep page snapshots off in `app.dart`.
- Errors and panics must not reach the system log: keep the silent panic hook in `init_app`, `guardBridgeCall`, `ThrowPlainly` in `android.rs` and `silenceLogs`. `app/test/no_leaks_test.dart` checks it. An uncaught Kotlin exception is the exception: Android logs its text before we can act, so never put a name, path or content in one. Bridge types that hold names, text or secrets go in `redacted_debug!`, not `derive(Debug)`.
- Whatever adds something to the vault takes a `Session` (`VaultNative.session()` in Kotlin) when the user acts, before slow work, so it can't end in a vault opened later.
- The passphrase slot needs the phone's own Keystore key (`HardwareKey.kt`, on iOS the Secure Enclave keys in `HardwareKey.swift`; `core/src/device_key.rs`). Never delete or replace that key, never give it a biometric or screen lock requirement, and never create it while unlocking a vault that needs it: a lost key means only the 24 words work. Vaults of every older header version must keep opening (`core/src/store/testdata`).
- A new way into an open vault (secret, platform key, recovery phrase) needs `verify_passphrase` first, enforced in `/core`.
- **Crash reports** (`Crashes.kt`, `features/crash_reports/`) hold places in the code, never what an error said, and the app never sends them. Add new kinds of errors to `errorKind`; don't widen what `codePlaces` lets through.
- Kotlin that Rust calls by name needs a rule in `app/android/app/proguard-rules.pro`: R8 can't see the call, and only release builds fail.
- The app shows a copy of `docs/privacy-policy.md`: after changing it, run `cp ../docs/privacy-policy.md assets/privacy-policy.md` in `app/`.
- What leaves the phone, permissions or what is free: update `docs/release/data-safety.md`, `docs/release/store-listing.md` and `docs/privacy-policy.md` with the change.
- Bridge streams report failure in-stream (final event with `end`/`error`), never by returning `Err` from a stream function.
- Never write plaintext to disk. The only exception is an export the user confirmed. Media goes between Android and Rust through `MediaTransfer.kt`, `VaultPlayer.kt` and `VaultCamera.kt` (the Swift files of the same names on iOS), never through Dart or a temp file.
- CameraX is pinned: `VaultMuxer.kt` uses a hook that isn't public API. Check it when raising the version, and run `integration_test/camera_test.dart` on a device. On iOS, `VideoRecorder.swift` drives the encoders itself: never use `AVAssetWriter` or `AVCaptureMovieFileOutput`, which write files. Run `integration_test/recorder_test.dart` after changing it.
- **Documents:** no network anywhere in scanning, importing, reading or searching. `scan/tests/no_network.rs` and `app/test/no_network_test.dart` enforce it; don't loosen their lists. No ML Kit: it sends usage data to Google.
- Unsaved scans live in `app/rust/src/documents.rs` and are wiped on lock. Anything slow there must take a `Session` first and check it before it stores a result, and must not hold the store's lock while it computes.
- **Recognising documents** (`scan/src/recognise/`) works on `TextLine`s only, never on what read them. Document kinds are in `kind.rs` and `document_type.dart`; a test keeps them the same. Test with made-up documents, never real ones. A date that could be read in two ways is a question for the user, not a guess.
- **Opening files** (`features/files/`): from memory only, and always free. PDFs are drawn in `PdfService.kt`, an isolated process: it must never load `vault_bridge` or get anything but the one PDF. iOS has no such process: `VaultPdf.swift` draws them in the app. `docs/architecture.md`, "Opening files", lists the types.
- **Safe copies** (`features/safe_copy/`, `scan/src/redact.rs`): black out pixels before encoding, never draw over a finished file or PDF. Share only through `SafeCopyProvider` (`SafeCopy.swift` on iOS), from memory: `FileProvider` and sharing plugins need a plaintext file. Show the user the finished pages before they are shared.
- **Pro** (`features/entitlements/`): call `requirePro` when something new that needs Pro is about to start. Never gate unlocking, viewing, exporting, backup, restore or turning something off. Limits come from `entitlementsProvider` and `roomFor`. It must look the same in every vault.
- Payments go through Google Play's billing library (`ProStore.kt`) and StoreKit 2 on iOS (`ProStore.swift`) only. No RevenueCat: it sends a lasting id and device details to its servers. The billing library's own usage reports are cut off in `AndroidManifest.xml`; check that they still are when raising its version. `--dart-define=DEMO_STORE=true` gives a debug build a store that takes no money. Only the one-time purchase is for sale for now (`proPlansProvider`); keep the subscription code working.
- Backup logic lives in `core/src/backup/` behind the `Remote` trait; `DriveRemote.kt` and `DriveRemote.swift` only move ciphertext, and must store it the same way, so that backups move between the systems. `integration_test/backup_test.dart` checks iOS, in a simulator without a vault. Uploads run while the vault is locked, so they must never need a key. `core/tests/backup_restore.rs` must pass before every release.
- **Recovery words** are typed in `RecoveryPhraseForm` everywhere. Errors about them may cross the bridge as positions only, never as words. A new phrase replaces the old one only in `confirm_recovery_phrase`, after the user typed it back, so there is always one that works.
- Whatever shows outside the app while it is locked (notifications, widget) goes through `Expiry.kt` (`Reminders.swift` on iOS, which keeps the planned days unencrypted, so give it nothing but days): generic text, nothing in plain preferences, nothing for a vault that has a decoy, nothing while disguised. Don't use notification or widget plugins; they store what they show unencrypted.
- Show photos and thumbnails with `VaultImage`, not `Image.memory`. Wrap long work in `VaultController.whileBusy`, and system screens in `whileAway`.
- **Decoy:** nothing in the UI may show that another vault exists, or that this one is a decoy. Settings and status come from the open vault only; anything that belongs to the whole phone (a stored key, a running upload) must not contradict them. `docs/architecture.md`, "The decoy", lists how each feature does this.
- The app shows its name in Android's recent apps and has two launcher activities (`Disguise.kt`). The `<application>` label can't be disguised (`docs/architecture.md`, "Calculator disguise"). Don't add text that names the vault where the locked, disguised app can show it, such as notifications.
- `flutter_rust_bridge` versions in `app/pubspec.yaml` and `app/rust/Cargo.toml` must match exactly.
- Secret input (passphrase, PIN, recovery words) always uses `SecretTextField`, and an unlock pattern `PatternPad`. The one exception is the PIN typed into the calculator (`features/disguise/`). Biometric unlock goes through `BiometricUnlock` and `BiometricUnlockButton`; the platform key never enters Dart, so never add a bridge function that takes it.

## Rule for crypto changes

Every change that touches crypto (algorithms, formats, key handling, KDF parameters, storage encryption) must:

1. Include unit tests in `/core` (round trip plus failure cases: wrong key, tampering, truncation, wrong associated data).
2. Add an entry to the crypto change log in `docs/architecture.md`, and update the format/primitive sections if they changed.
3. Revisit `docs/threat-model.md` if it changes what is protected or from whom.
