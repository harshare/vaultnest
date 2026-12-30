# Porting to iOS

What works on iOS today, what is missing, and what to build it with. The list follows the code as of version 0.9.0. Nothing here has been built or tried on an iPhone, and it can't be without a Mac with Xcode and an Apple Developer account.

## What carries over

| Part | State |
|---|---|
| `/core` (crypto, storage, backup logic) | Plain Rust, no platform code. CI should also build it for `aarch64-apple-ios` |
| `/scan` (finding pages, reading text, recognising documents, blacking out, PDF) | The same |
| `/app/lib` (screens and state) | Runs. Every platform feature says "not available" and its button is hidden, because the channel has no iOS side |
| `/app/rust` | Builds with cargokit. `android.rs` has the entry points for Kotlin; iOS needs its own (see below) |

## Before anything else: Swift to Rust

Kotlin calls Rust directly through JNI, so that keys and content never pass through Dart. iOS needs the same as C functions (`#[unsafe(no_mangle)] extern "C"`) in a new `app/rust/src/ios.rs`, with a header for Swift. Most of `platform.rs` can be reused.

- Reading from pointers needs `unsafe` blocks, which `CLAUDE.md` forbids outside of generated code. That rule has to be widened on purpose, for one small file with a review. Generating the glue, for example with `uniffi` or `swift-bridge`, would keep hand-written `unsafe` out.
- Swift has no byte buffer that is sure to be wiped. Use `UnsafeMutableRawBufferPointer` and `memset_s`, not `Data`, for keys.

## Feature by feature

| Android | iOS | What to watch |
|---|---|---|
| `BiometricVault.kt`: Keystore key, biometric prompt | **Keychain and Secure Enclave.** A random platform key as a Keychain item with `kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly` and `SecAccessControl` flag `.biometryCurrentSet`, read through `LAContext` | `.biometryCurrentSet` is what makes a new face or finger invalidate it (R4). Never `.userPresence`: it accepts the phone's passcode. Keychain items survive deleting the app, so clear old ones at first start. Needs `NSFaceIDUsageDescription` |
| PIN bound to the phone (`HardwareKey.kt`) | A **Secure Enclave** key. It holds P-256 keys only and has no HMAC | The core asks for "a value from this phone for this input". Elliptic-curve key agreement with a fixed public point could give that, but it is a **crypto change**: design, review and tests first. Vaults are never moved between phones except by backup, so both can differ |
| `DriveRemote.kt`, `BackupWorker.kt` | **CloudKit**, private database: `CKAsset` records behind the `Remote` trait in `core/src/backup/` | Needs an iCloud container. Large files: `CKModifyRecordsOperation` with a long-lived configuration. Background: `BGProcessingTask`, which iOS starts when it likes, so "last backup" matters more. Exclude the vault directory from iCloud and computer backups (`isExcludedFromBackup`). Backups don't move between Android and iOS until both can use the same storage: decide whether to offer Google Drive on iOS as well |
| `VaultCamera.kt`, `VaultMuxer.kt` | `AVCaptureSession`: photos from `AVCapturePhotoOutput` in memory; video through `AVCaptureVideoDataOutput` and `VTCompressionSession` into our own MP4 writer in `/core` | `AVCaptureMovieFileOutput` and `AVAssetWriter` with a URL write files, so they are out (R1) |
| Document scanner (camera and `/scan`) | **VisionKit**, `VNDocumentCameraViewController`, returns pages as pictures in memory. Or keep our own scanner | Apple's is better at finding pages and costs no app size. Check that it writes nothing to disk and that `FLAG_SECURE`'s replacement covers it. Its pages can go to `/scan` for everything after |
| Text recognition (`/scan`, 22 MB of models) | **Vision**, `VNRecognizeTextRequest`, on the phone. `RecognizeDocumentsRequest` also gives tables and needs iOS 26 | Recognising documents only takes `TextLine`s, so either works. Results differ, so run the test documents through both. Keeping our own gives the same results on both systems. Vision would save the 22 MB and read more scripts |
| `Previews.kt`, PDF import | `CGImageSource`, `AVAssetImageGenerator` with a resource loader, `PDFKit` | From memory, never a temp file |
| `MediaTransfer.kt` | `PHPickerViewController` to import, `PHAssetChangeRequest` to delete originals, `PHAssetCreationRequest` to export | The picker's `loadFileRepresentation` **copies the file unencrypted into a temp directory**. For photos use `loadDataRepresentation`. Long videos don't fit in memory: ask for access to the library and stream with `PHAssetResourceManager.requestData`, or accept and document a wiped temp file. That would be an exception to R1 |
| `VaultPdf.kt`, `PdfService.kt` | `CGPDFDocument` with a direct-access `CGDataProvider` over `VaultStore::read_at` | Apps can't have a process of their own for it, so a flaw in the renderer could reach the keys |
| `VaultPlayer.kt` | `AVPlayer` with an `AVAssetResourceLoaderDelegate` over `VaultStore::read_at` | |
| `Disguise.kt`: calculator icon and name | **Alternate app icons**, `setAlternateIconName` | Only the icon can change. **The name under it can't**, and iOS shows a message when it changes. A calculator icon over the name "Vaultberry" fools nobody. Apple also rejects apps with hidden features (App Review Guideline 2.3.1), so ask before building. Likely outcome: neutral icons, no calculator |
| `ProStore.kt` | **StoreKit 2** behind `ProStore` in Dart | Same products, new ids in App Store Connect. `Transaction.currentEntitlements` is signed and works offline. A purchase on one system doesn't count on the other, because there are no accounts: say so before someone buys. "Restore purchases" is required. Family sharing is a choice per product |
| `Expiry*.kt`: reminders | `UNUserNotificationCenter`, planned ahead | No daily worker to rely on. iOS keeps the planned dates itself, unencrypted for whoever can read the phone's files. That is weaker than on Android (R2): use days without context and generic text, and write it into the threat model. At most 64 can be waiting |
| `ExpiryWidgetProvider.kt` | **WidgetKit** extension in SwiftUI | A separate process: it needs an App Group and a shared Keychain item to read the encrypted plan. The timeline refreshes daily |
| `SafeCopy.kt` | `UIActivityViewController` with an item provider that hands over data from memory | Check what the system writes for apps that want a file |
| `FLAG_SECURE` | A cover on `sceneWillResignActive` hides the app switcher's preview | **iOS can't block screenshots.** The app only learns of one afterwards (`userDidTakeScreenshotNotification`), and `isCaptured` tells of a recording. Change the texts in the app and the store that say screenshots are blocked |
| `Crashes.kt` | A Swift counterpart for the switch, the list and sharing. `MXCrashDiagnostic` from MetricKit gives places in the code after a crash | Check that no exception text gets in. `silenceLogs` already works |
| Android's own backup off | Data protection class `completeFileProtection` for the vault's files | Uploads run while locked, so the ciphertext may need `completeUntilFirstUserAuthentication` |

## Project setup

- Bundle id: `com.example.vault` in `Runner.xcodeproj` is a placeholder. The display name there is "Vaultberry".
- Minimum iOS version is 15.0 today.
- `Info.plist`: texts for Face ID, camera, microphone, location, and adding to and reading the photo library.
- Capabilities: iCloud (CloudKit), Keychain sharing, App Groups, background processing, in-app purchase.
- A privacy manifest (`PrivacyInfo.xcprivacy`) for the app, with reasons for file timestamp and `UserDefaults` access, and those of the plugins.
- Encryption: `ITSAppUsesNonExemptEncryption` is yes, since the app brings its own. Apple asks for [a French declaration](https://developer.apple.com/help/app-store-connect/reference/app-information/export-compliance-documentation-for-encryption/) if it is sold in France.
- CI on macOS: build without signing, and the integration tests in a simulator.

## Order

1. Swift to Rust, Keychain biometrics, app switcher cover. Import, export and player. After this it is a usable vault.
2. CloudKit backup, with the backup and restore test on two real iPhones.
3. Camera, scanner, safe copies.
4. StoreKit, reminders, widget.
5. App Store privacy answers, texts and screenshots. TestFlight.

## Decide first

- Calculator disguise: leave it out on iOS, or offer neutral icons?
- Should someone be able to move from Android to iPhone? That needs a shared backup storage.
- Our own scanner and text recognition, or Apple's?
