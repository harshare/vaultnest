# Porting to iOS

What works on iOS, what is missing, and what to build it with. `.github/workflows/ios.yml` builds the app and checks it in an iPhone simulator. It has not been tried on a real iPhone.

Tried by hand in the simulator (iOS 27.3): creating a vault, importing photos, videos and files, playing a video, exporting (copies are identical to the originals), deleting originals, making documents from photos and PDFs, searching their text, sharing a safe copy, Face ID, and locking when the app is left. **Only a real iPhone can show** that the Keychain protects the platform key: the simulator has no passcode and refuses `evaluateAccessControl`, so a simulator build uses an unprotected stand-in.

## Written so far

- `app/rust/src/ios.rs` and `VaultNative.swift`: Swift reaches the vault without Dart.
- `MediaTransfer.swift`, `LibraryStream.swift`: import from the photo library and Files, delete originals, export.
- Documents from photos and PDFs (`MediaTransfer.swift`, `Previews.swift`). Finding pages, reading and recognising is `/scan`, as on Android.
- `VaultCamera.swift`, `VideoRecorder.swift`: the camera, and scanning with it. Photos, encoded video and pages go to Rust from memory. **The camera has not run yet**, because the simulator has none; the recorder was tested there with made-up pictures and sound.
- `Backup.swift`, `DriveRemote.swift`, `DriveAccess.swift`: encrypted backup and restore with Google Drive. **It has not talked to Google yet:** that needs the app's id there (below). Tested against a stand-in.
- `SafeCopy.swift`: shares a safe copy through the share sheet, from memory.
- `ProStore.swift`: buying Pro with StoreKit 2. `ProPurchasesTests.swift` runs it against Apple's test store, with the products in `RunnerTests/Products.storekit`.
- `VaultPlayer.swift`: video playback, decrypted range by range in memory.
- `BiometricVault.swift`: unlocking with Face ID or Touch ID. It asks when the app is opened, not after the vault was locked in front of the user: Face ID needs no touch, so it would open again at once.
- The vaults' directory is left out of iCloud and computer backups.
- `HardwareKey.swift`: a PIN needs keys from this phone's Secure Enclave.

**Before any release:** run the Swift tests on a Mac (`CLAUDE.md`), because the purchase tests don't work on GitHub's computers. On a real iPhone, try Face ID, the PIN's keys and the camera: both cameras, all ways of holding the phone, flash, sound, location on and off, a call during a recording, and a scan. Say in the privacy policy, which the app shows, what Apple does instead of Google, and that iOS keeps the days of reminders unencrypted.

## What carries over

| Part | State |
|---|---|
| `/core` (crypto, storage, backup logic) | Plain Rust, no platform code. CI should also build it for `aarch64-apple-ios` |
| `/scan` (finding pages, reading text, recognising documents, blacking out, PDF) | The same |
| `/app/lib` (screens and state) | Runs. What iOS can't do yet is hidden, also from the list of what Pro has: see `hasExpiryWidget` in `on_iphone.dart`, and remove it once the widget is written. The calculator disguise is hidden wherever the platform doesn't have it |
| `/app/rust` | Builds with cargokit. `android.rs` has the entry points for Kotlin; iOS needs its own (see below) |

## Swift to Rust

Kotlin calls Rust directly through JNI, so that keys and content never pass through Dart. `ios.rs` does the same for Swift with C functions, declared in `VaultNative.h`. Swift passes buffers of fixed sizes, so the parameters are plain references to arrays and Rust needs no `unsafe` blocks. What the compiler can't check is that Swift keeps to those sizes: only `VaultNative.swift` makes the pointers, and it, the header and `ios.rs` change together.

Swift's `Data` can't be wiped for sure. Use `UnsafeMutableRawBufferPointer` and `memset_s` for keys. The one exception is the platform key when it is read from the Keychain, which only returns `Data`.

## Feature by feature

| Android | iOS | What to watch |
|---|---|---|
| `BiometricVault.kt` (written): Keystore key, biometric prompt | **Keychain and Secure Enclave.** A random platform key as a Keychain item with `kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly` and `SecAccessControl` flag `.biometryCurrentSet`, read through `LAContext` | `.biometryCurrentSet` is what makes a new face or finger invalidate it (R4). Never `.userPresence`: it accepts the phone's passcode. Keychain items survive deleting the app, so clear old ones at first start. Needs `NSFaceIDUsageDescription` |
| PIN bound to the phone (`HardwareKey.kt`, written) | Two **Secure Enclave** keys and ECDH, since it holds P-256 keys only and has no HMAC | See `architecture.md`, "The device key". Vaults are never moved between phones except by backup, so both systems can differ |
| `DriveRemote.kt`, `BackupWorker.kt` (written) | Google Drive as well, over HTTPS | See `architecture.md`, "On iOS". iOS decides when a background task runs, so most uploads happen while the app is open |
| `VaultCamera.kt`, `VaultMuxer.kt` (written) | `AVCaptureSession`: photos from `AVCapturePhotoOutput` in memory; video through `AVCaptureVideoDataOutput` and `VTCompressionSession` into our own MP4 writer in `/core` | `AVCaptureMovieFileOutput` and `AVAssetWriter` with a URL write files, so they are out (R1) |
| Document scanner (camera and `/scan`, written) | Our own, as on Android, so that both give the same results | VisionKit's `VNDocumentCameraViewController` may be better at finding pages. Before using it, check that it writes nothing to disk and is covered in the app switcher |
| Text recognition (`/scan`, 22 MB of models) | **Vision**, `VNRecognizeTextRequest`, on the phone. `RecognizeDocumentsRequest` also gives tables and needs iOS 26 | Recognising documents only takes `TextLine`s, so either works. Results differ, so run the test documents through both. Keeping our own gives the same results on both systems. Vision would save the 22 MB and read more scripts |
| `Previews.kt`, PDF import (written) | `CGImageSource`, and `PDFKit` to draw pages with what was filled in on them | From memory, never a temp file. A PDF with a password is refused, as on Android |
| `MediaTransfer.kt` (written) | `PHPickerViewController` to import, `PHAssetChangeRequest` to delete originals, `PHAssetCreationRequest` to export | The picker's `loadFileRepresentation` **copies the file unencrypted into a temp directory**, so it isn't used. With access to the library, everything is streamed with `PHAssetResourceManager`. Without it, photos are loaded into memory and videos can't be imported. Only the still of a Live Photo is imported, so its original isn't offered for deletion. Photos takes a video only as a file: an exported one is unencrypted in the app's temp directory until it is moved into the library |
| `VaultPlayer.kt` (written) | `AVPlayer` with an `AVAssetResourceLoaderDelegate` over `VaultStore::read_at` | iOS plays fewer types than Android: no MKV, WebM, Ogg or MIDI. The app says that such a file can't be played |
| `VaultPdf.kt`, `PdfService.kt` (written) | PDFKit, from memory. Over 128 MiB `CGPDFDocument`, which reads ranges through `VaultStore::read_at` | Apps can't have a process of their own for it, so a flaw in the renderer could reach the keys. `CGPDFDocument` doesn't draw what was filled in on a form or written on a page |
| `Disguise.kt`: calculator icon and name | **Not on iOS** | The icon can change, but not the name under it. Apple's review guidelines want an app's name and alternate icons to be similar (2.3.8) and forbid hidden features (2.5.19). The decoy is a feature that users may keep to themselves, so describe it openly in the App Store text and in the notes for App Review |
| `ProStore.kt` (written) | **StoreKit 2** behind `ProStore` in Dart | The products have to be set up in App Store Connect with the ids in `ProStore.swift`. `Transaction.currentEntitlements` is signed and works offline. A purchase on one system doesn't count on the other, because there are no accounts: say so before someone buys. "Restore purchases" is required. Family sharing is a choice per product |
| `Expiry*.kt`: reminders (written) | `UNUserNotificationCenter`, planned ahead | No daily worker to rely on. iOS keeps the planned dates itself, unencrypted for whoever can read the phone's files. That is weaker than on Android (R2), so it gets only the days and one text for all of them. At most 64 can be waiting. Check on a real iPhone what happens to a reminder while the phone is off |
| `ExpiryWidgetProvider.kt` | **WidgetKit** extension in SwiftUI | A separate process: it needs an App Group and a shared Keychain item to read the encrypted plan. The timeline refreshes daily |
| `SafeCopy.kt` (written) | `UIActivityViewController` with an item provider that hands over data from memory | iOS wrote nothing in the app's own folder. An app that wants a file, such as Files, gets one in its own |
| `FLAG_SECURE` | A cover on `sceneWillResignActive` hides the app switcher's preview | **iOS can't block screenshots.** The app only learns of one afterwards (`userDidTakeScreenshotNotification`), and `isCaptured` tells of a recording. Change the texts in the app and the store that say screenshots are blocked |
| `Crashes.kt` | A Swift counterpart for the switch, the list and sharing. `MXCrashDiagnostic` from MetricKit gives places in the code after a crash | Check that no exception text gets in. `silenceLogs` already works |
| Android's own backup off | Data protection class `completeFileProtection` for the vault's files | Uploads run while locked, so the ciphertext may need `completeUntilFirstUserAuthentication` |

## Project setup

- Bundle id: `uk.co.emergys.vaultberry`, the same as on Android. It can't be changed once the app is in the App Store.
- Minimum iOS version is 15.0 today.
- `Info.plist`: texts for Face ID, camera, microphone, location, and adding to and reading the photo library.
- Capabilities: App Groups and Keychain sharing for the widget, background processing, in-app purchase.
- **Google Cloud, for backup,** once the bundle id is final:
  1. Open the project that Android's backup uses, not a new one: the backups are only visible within one project.
  2. Under Clients, create one of type iOS with the app's bundle id. The App Store and team ids can follow later.
  3. Put its client id, `….apps.googleusercontent.com`, in `ios/Flutter/GoogleClient.xcconfig` as `GOOGLE_CLIENT_ID = …`.
  4. Try it on a phone: turn backup on, leave the app, lock the phone, restore on another phone. Do it once from Android to iPhone and once the other way.
- The privacy manifest (`PrivacyInfo.xcprivacy`, written) says that nothing is collected or tracked, and why the app reads file times and `UserDefaults`. Flutter brings its own. Our Rust framework has none of its own: App Store Connect's answer to the first upload tells whether it needs one.
- Encryption: `ITSAppUsesNonExemptEncryption` is yes, since the app brings its own. Apple asks for [a French declaration](https://developer.apple.com/help/app-store-connect/reference/app-information/export-compliance-documentation-for-encryption/) if it is sold in France.
- CI on macOS: build without signing, and the integration tests in a simulator.

## Order

1. Swift to Rust, Keychain biometrics, app switcher cover. Import, export and player. After this it is a usable vault.
2. Backup to Google Drive. Written; to be tried with a real account, and between an Android phone and an iPhone.
3. Camera and scanner. Written; to be tried on a phone.
4. Widget.
5. App Store privacy answers, texts and screenshots. TestFlight.

## Decide first

- Our own scanner and text recognition, or Apple's?
