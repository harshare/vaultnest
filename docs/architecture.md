# Architecture

Status: draft v0.1.

## Layout

```
/core        Rust crate `vault_core`: all crypto and encrypted storage. No UI, no platform code.
/scan        Rust crate `vault_scan`: finds pages in photos, reads their text, recognises documents, blacks out parts of pages, writes PDFs, reads Office files. In memory only: no files, no network, no crypto.
/app         Flutter app (Android first, iOS later)
  /rust      Rust crate `vault_bridge`: flutter_rust_bridge glue over vault_core and vault_scan. No crypto logic.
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
- `vault_core` forbids `unsafe`. `vault_bridge` denies it. Two places may opt in: the generated `frb_generated` module (FFI glue), and the JNI exports in `android.rs`, which need `#[unsafe(no_mangle)]` and contain no `unsafe` blocks.
- **Nothing is logged.** `init_app` sets a silent panic hook instead of the bridge's defaults, which log everything. A panic reaches Dart as an exception with its text, and `VaultRepository` replaces it by `VaultError.internal`. The JNI exports throw a fixed text (`ThrowPlainly`). Release builds print no Flutter errors (`silence_logs.dart`). `app/test/no_leaks_test.dart` checks this.
- `main()` calls `RustLib.init()` before `runApp`. `app/integration_test/vault_test.dart` checks the repository against the real Rust vault, and `app_flow_test.dart` drives the whole app with it, on a device or emulator. `app/test/bridge_host_test.dart` runs the app-flow checks on the host against `rust/target/release/libvault_bridge.*` (skipped if it isn't built; CI builds it).
- The Android application id is `uk.co.emergys.vaultberry`. The code's package stays `com.example.vault`: Rust, the R8 rules and the manifest name it, and users never see it.

## Dart side (`app/lib/src/vault/`)

```
UI ──> riverpod providers ──> VaultRepository ──> generated bindings ──> vault_bridge (VaultApi) ──> vault_core::VaultStore
```

- **`VaultApi`** (`app/rust/src/api/vault.rs`) is an opaque handle around `RwLock<VaultStore>`. Reads take the read lock and can run in parallel. Imports encrypt under the read lock too, and take the write lock only to add the finished item. Delete, unlock and lock take the write lock. A lock request stops running transfers instead of waiting (see "Moving media in and out").
- **Off the UI isolate:** every bridge function that does real work is async. The bridge runs them on its Rust thread pool, so Argon2id, encryption, thumbnails and decryption never block the Dart UI isolate. Dart only awaits results.
- **`VaultRepository`** is an interface with two implementations:
  - `BridgeVaultRepository`, the real one.
  - A fake in `test/`, for unit and widget tests.

  It turns the bridge's error enum into `VaultException(code)`. Codes are deliberately coarse: `wrongSecretOrCorrupted` never says which secret was wrong.
- **State:** `vaultControllerProvider` holds a `VaultState`: `VaultLocked(error?)`, `VaultUnlocking` or `VaultUnlocked(vaultId)`.
  - The item and album providers watch that state, so locking drops the metadata held in Dart.
  - Photos and thumbnails are loaded by `VaultImage`, an `ImageProvider`. It zeroes the decrypted bytes once Flutter has them, and the decoded pixels stay only in Flutter's image cache, which is limited in size and emptied on lock and delete.
- **Secrets passed to Rust:** passphrases and imported bytes go over as `Uint8List` and are zeroed in Rust and in Dart after the call.
  - **Not covered:** a passphrase typed into a `TextField` is a Dart `String`, which is immutable and can't be cleared. The bridge's internal serialization buffers aren't zeroed either.

### Reading content

- **`readStream`:** Rust decrypts one 64 KiB chunk at a time and pushes it through a `StreamSink<ReadChunk>`.
  - The stream always ends with exactly one event marked `end`, which carries the error if reading failed.
  - The Dart side throws if it sees an error or the stream stops without that event.
  - Errors are deliberately not returned as Rust `Err`: flutter_rust_bridge delivers a stream function's `Err` *outside* the stream, so a failed or truncated read would look like a complete, shorter file. The integration tests caught this.
- **`readBytes`** collects the stream in memory, for `Image.memory`. Images never touch disk.
- **Video** is played by Android's own `MediaPlayer`, fed by a `MediaDataSource` (`VaultPlayer.kt`). The player asks for byte ranges, `VaultStore::read_at` decrypts just the 64 KiB chunks they touch, and the bytes go over JNI into the player. **No decrypted file is written.** The picture reaches Flutter as a texture.
  - Every chunk is authenticated before the player sees it. When the vault locks, the next range fails and playback stops.
  - The core keeps the open item's file key and one decrypted chunk in memory, zeroized on lock, on delete or when another item is opened. The player's own buffers live in Android's media process and are not ours to wipe.
  - On iOS, `VaultPlayer.swift` does the same with an `AVAssetResourceLoaderDelegate` on `read_at`.

### Opening files

`FileScreen` shows what was imported as a file. `file_type.dart` decides how, by the file's first 4 KiB where they are clear and by its name otherwise.

| Files | Shown by | Runs in |
|---|---|---|
| PDF | Android's `PdfRenderer`, page by page (`VaultPdf.kt`, `PdfService.kt`). Android 8 and newer | A process of its own |
| Pictures (JPEG, PNG, GIF, WebP, BMP, HEIC, AVIF where Android can) | `VaultImage`, like photos | The app |
| Video and sound | `VaultPlayer.kt` | Android's media process |
| Text, and anything unknown that has only text in it | Flutter, the first 2 MiB. UTF-8, UTF-16 or Windows-1252 | The app |
| Word, PowerPoint, Excel (`.docx`, `.pptx`, `.xlsx` and relatives) | `scan/src/office/`: text and tables, no layout and no pictures | The app, in Rust |
| Anything else, such as `.doc`, `.xls`, ZIP or files with a password | Not shown. The screen says why and offers to export | |

- **PDFs can come from anyone**, and what draws them is a large piece of C++. `PdfService` is an `isolatedProcess`: no permissions, no network, no access to the app's files or memory. It gets a file descriptor without a file behind it (`StorageManager.openProxyFileDescriptor`): each range it reads is decrypted by `VaultStore::read_at` in the app's process. It returns JPEGs through a pipe.
  - The process is ended when the PDF is closed or the vault locks. `PdfView` listens for the lock itself, because no frame is drawn in the background that would remove it. After a lock, reads fail as well.
  - A page that crashes the process shows "can't be shown". The app carries on.
  - Importing a PDF as a *document* still draws it in the app's process (`MediaTransfer.kt`).
- **Office files** are XML in a ZIP file. The reader is Rust without `unsafe`. It runs no macros, follows no links to other files, expands no entities of its own, and limits what a file unpacks to (64 MiB a part, 160 MiB in all) and how much is shown. Dates and numbers are written the way the cell's format asks for, as far as `number.rs` follows it; the month is always a word.
- Text can't be selected or copied: the clipboard would take it out of the vault.
- **On iOS** (`VaultPdf.swift`) PDFs are drawn by Apple's PDFKit in the app's own process, because apps can't start one of their own. A flaw in it could reach an open vault, which is weaker than on Android. The PDF is decrypted into memory that is wiped when it is closed; copies that PDFKit makes can't be. Over 128 MiB it stays encrypted and `CGPDFDocument` reads the ranges it needs. That leaves out what was filled in on a form.
  - `VaultPlayer.swift` plays MP3, AAC, WAV, AIFF, FLAC and AMR besides video. `integration_test/files_test.dart` checks PDFs and sound on iOS too.

### Moving media in and out (`MediaTransfer.kt`)

```
content URI ──InputStream──> JNI (android.rs) ──> VaultStore::prepare_import ──> encrypted blob     import
encrypted blob ──> VaultStore::read_stream ──> JNI ──OutputStream──> MediaStore                      export
```

- **Content never enters Dart**, and no copy goes to a cache or temp file. That is why we don't use `image_picker` or `file_picker`: both copy the picked file into the app's cache directory. Bytes move 64 KiB at a time, so a video of any length can be imported. The transfer buffers on both sides are zeroed afterwards. Dart knows picked items only by their position.
- **Previews:** Android's decoders make a 512 px preview from the content URI (photos including HEIC and WebP on Android 9+, and a video frame). The core re-encodes it to the thumbnail. If there is none, the core decodes JPEG and PNG itself, honouring EXIF rotation.
- **Location:** Android's photo picker removes GPS data from the photos it hands over. The vault's copy has no location, so deleting the original loses it.
- **Locking doesn't wait for a transfer** (R5). Imports, exports and reads hold the store's read lock and check a flag at every chunk (`app/rust/src/shared.rs`); a lock request sets it, so they fail and clean up first. `prepare_import` writes the blobs and `commit_import` adds the record. An item prepared before a lock can't be committed after it. Kotlin asks for the current `Session` when the user acts and passes it along, so an import whose preview is still being made at the lock fails too, and can't end in another vault opened next. Locking also works after a panic left the lock poisoned.
- **Deleting originals** always needs three yeses: the vault's copy must read back in full (`VaultStore::verify`), the user must agree in the app, and again on Android's own screen (`MediaStore.createDeleteRequest`, Android 11+). Offered only for items in the phone's own gallery.
  - The photo picker doesn't return gallery URIs. For its local provider, the last part of the picker URI is the gallery id. This isn't documented by Android, so it is used only for the exact URI shape we know, and Android shows the user the photos before deleting.
- **Export** writes to `Pictures/Vaultberry`, `Movies/Vaultberry` or `Download/Vaultberry` after a warning that copies aren't encrypted. The file is hidden from other apps (`IS_PENDING`) until complete, and deleted if anything fails. If Android fails while publishing it, the file is emptied first, because it may already have been renamed out of reach of the delete. Before Android 10 the user picks a folder instead.

### In-vault camera (`VaultCamera.kt`, Android)

```
photo:  CameraX ImageCapture ──JPEG in memory──> JNI ──> location removed ──> VaultStore::prepare_import ──> encrypted blob
video:  CameraX Recorder ──encoded frames──> VaultMuxer ──JNI──> MP4 writer ──queue──> the same import, while recording
```

- **Nothing is written unencrypted:** no MediaStore entry, no gallery file, no temp file. Dart gets only the new item's id. `app/integration_test/camera_test.dart` checks this on a device: after a photo and a video, Android lists no new media from the app, and no file in the app's directory starts like a JPEG or MP4.
- **Why CameraX over a channel, not the `camera` plugin:** the plugin saves every photo and video to the app's cache directory first.
- **Video needs a hook that isn't public API.** CameraX's recorder only writes to a file. `Recorder.Builder.setMuxerFactory`, meant for CameraX's own libraries, lets `VaultMuxer.kt` take the encoded frames instead. So the CameraX version is pinned with `strictly`; check `VaultMuxer.kt` when raising it.
  - The recorder still wants a path. It gets `files/unused`, which is never created and only tells it which disk to check for free space.
- **MP4 writer** (`core/src/media/mp4.rs`): blobs are encrypted front to back, but MP4 writers usually go back to fill in a size. This one writes many small `mdat` boxes with known sizes, then the index. Players can seek in the result. A fragmented MP4 would also avoid going back, but Android's `MediaPlayer` can't seek in one without an index at the front. H.264 and AAC only.
- **Recording** (`app/rust/src/recording.rs`): the import runs on its own thread and holds the store's read lock, like any import. A queue of 4 writes connects the two. A recording that is cut off without its end marker fails the import and leaves nothing.
- **Thumbnail:** for a video it is made after the import, from the encrypted item (`VaultStore::set_thumbnail`).
- **Location:** left out unless the user turns it on in the camera screen. The choice is in the vault's sealed settings record.
  - *Off:* the app doesn't ask Android for the location. `core/src/media/location.rs` also removes the Exif GPS block from the JPEG on its way in, and blanks XMP, IPTC and any Exif it can't parse.
  - *On:* the camera hardware writes the location into the JPEG (`JPEG_GPS_LOCATION`). A video gets the place where it started. Android's location is used only while the camera is open.
- **Going to the background** ends a recording and saves it before the vault locks, for at most 3 seconds (`VaultController.lockInBackground`). It exists nowhere else, so locking at once would lose it on every phone call. Same for a photo being saved.

**On iOS** (`VaultCamera.swift`, `VideoRecorder.swift`) the screens, the MP4 writer, the queue and the import are the same:

```
photo:  AVCapturePhotoOutput ──JPEG in memory──> Rust ──> location removed ──> the same import
video:  camera and microphone ──> VTCompressionSession and AVAudioConverter ──encoded frames──> Rust ──> MP4 writer ──queue──> the same import
```

- AVFoundation's recorders only write to a file, so the app uses the phone's encoders itself. 1080p H.264 at about 10 Mbit/s and AAC with one channel. The encoder may not reorder frames, because the MP4 writer needs them in the order they are shown.
- If encrypting can't keep up, the video skips pictures instead of filling the memory.
- The thumbnail of a video is its first picture, made before the import. Photos are JPEGs, not HEIC, as on Android.
- With the location on, `AVCapturePhoto` writes it into the JPEG. Only the latitude and longitude.
- The simulator has no camera. `app/integration_test/recorder_test.dart` gives the recorder made-up pictures and sound, through a function that only debug builds have. The camera itself can only be tried on a phone.

#### Where captured plaintext is in memory

| Where | What | How long |
|---|---|---|
| Android's camera service and the graphics driver | Live picture, raw frames | While the camera is open. Not ours to wipe |
| CameraX's image buffer | One JPEG | From capture until its import ends, typically under a second. Then returned to Android, not wiped |
| Preview for the thumbnail (Kotlin) | A photo or video frame, at most 512 px | Until the import or thumbnail is done. The JPEG is zeroed; the bitmap is freed, not wiped |
| Android's video and sound encoders | Raw frames, encoded frames | A few frames. Not ours to wipe |
| CameraX before the recording starts | Encoded sound and first video frames | Until both encoders run, well under a second |
| `VaultMuxer` frame buffer (Kotlin) | One encoded frame | Overwritten by the next; zeroed at the end |
| JNI transfer buffers | 64 KiB of a photo, or one frame | One call, then zeroed |
| MP4 writer (Rust) | Up to 256 KiB or one frame, plus the index (times and sizes only) | Until written on; zeroed |
| Queue to the import (Rust) | Up to 4 writes, about 1 MiB; 1 to 2 seconds of 1080p video | Until encrypted; zeroed |
| Encryption (Rust) | Two 64 KiB chunks | Until encrypted; zeroed |
| Location, if turned on (Kotlin) | The last position | While the camera is open. Freed, not wiped |

On iOS, the camera service, the encoders and the thumbnail are the same as in the table, and so is everything in Rust. `VideoRecorder`'s frame buffer is wiped at the end. What differs: the JPEG of a photo or page is a `Data` that iOS makes, which is freed after its import but can't be wiped for sure. Up to 20 pictures wait to be encoded and encrypted, and sound from before the first encoded picture waits for it.

### Documents (`/scan`, `documents.rs`, `features/documents/`)

```
camera, photo picker ──JPEG in memory──> JNI ──> page found ──> scan in Rust memory ──user checks it──> PDF + page pictures ──> encrypted blobs
PDF from the phone ──> PdfRenderer or PDFKit ──page pictures──> JNI ──────────────────────────────────> the PDF itself + page pictures ──> encrypted blobs
page picture ──decrypted──> text models in Rust ──> text and where it is ──> kind and fields, once every page is read ──> the item's sealed record
```

- **Our own scanner and text recognition, not ML Kit.** The plan named Google's ML Kit. Its [data disclosure](https://developers.google.com/ml-kit/android-data-disclosure) says that it collects usage and diagnostic data, and describes no way to turn that off. The document scanner also runs in Google Play services, which downloads it, and hands its results over as files. That breaks R1 and R10. Nothing here needs Google Play services.
- **Nothing in this flow uses the network.** Two tests fail if that changes: `scan/tests/no_network.rs` checks every crate that ends up in the app against a list of networking crates, and `app/test/no_network_test.dart` checks the Dart and Kotlin sources (only the backup files may connect) and the dependencies.
- **Finding the page** (`scan/src/detect.rs`): outlines in a small version of the photo are reduced to four sides, and the largest clean one wins. If none is good enough, the page is the whole photo. The user can drag the corners. `page.rs` straightens it, at most 3000 px long, about 250 dots per inch for A4.
- **Reading text** (`scan/src/text.rs`): two PaddleOCR models, about 22 MB, are compiled into the app and run on the CPU by `rten`, a runtime written in Rust. `scan/models/README.md` says where they come from and how to check them. Latin script only: the characters of other scripts were cut out of the second model.
- **A saved scan** is one item: its content is a PDF made of the page pictures, and each page picture is a blob of its own, so that a page can be shown and read without opening the PDF. An imported PDF is kept byte for byte, and its page pictures are drawn by Android's `PdfRenderer`, straight from the content URI. At most 30 pages for a scan and 100 for a PDF. A longer PDF, or one with a password, can still go into Files.
- **Text is read after saving**, one page at a time, while the vault is open (`DocumentTextReader`). A page that hasn't been read has no text in its record, so reading goes on where it stopped the next time the documents are opened. The page is decrypted first and the vault released, so **locking never waits for it**: the models stop at the next line, and the result is dropped.
- **Work can't cross a lock** (`app/rust/src/documents.rs`). Each piece of work belongs to a session that ends with the next lock. Otherwise a photo taken in one vault could be added to another one opened a moment later, such as the decoy.
- **The number** is in full only on the document's own screen and in its sealed record, which also has the pages' text. Lists and search only know its last 4 characters; see [Search](#search).
- **Limit:** the free version adds up to 2 documents to each vault (see [Pro](#pro-featuresentitlements-prostorekt)). It is checked before adding and before saving. Documents over the limit, for example after a restore, can still be opened, changed and exported.
- On iOS, photos are decoded with ImageIO and PDF pages drawn with `PDFKit`, both in memory. Pages from the camera go the same way as chosen photos.

#### Recognising documents (`scan/src/recognise/`)

Runs once, when the last page of a document has been read. It takes lines of text and where they are, so it doesn't depend on what read them.

- **What kind it is** (`kind.rs`): a machine-readable zone decides. Otherwise words that are typical for a kind are counted, double if they are printed large, and so are the numbered fields of European driving licences. If that isn't clear, it is "Other". This is behind the `Classifier` trait, so that a model on the phone can take its place.
- **Machine-readable zones** (`mrz.rs`, ICAO Doc 9303): passports (TD3) and ID cards (TD1), also older cards (TD2) and visas (MRV-A, MRV-B). A number or date only counts if its own check digit confirms it. Letters and digits that look alike are exchanged where the format says which it must be. In document numbers that isn't known, so little is exchanged there: one wrong number in ten has the right check digit by chance. If it stays unconfirmed, the number printed on the page is used.
- **Everything else** (`fields.rs`, `layout.rs`, `dates.rs`) is found by its label, in seven languages: after it, to the right of it, or below it. A name in a table can go on in the next line.
- **Dates such as 03/04/2032** are never guessed. Another date on the page, a printed "DD/MM/YYYY", the machine-readable zone or an order that would be impossible can settle it. Otherwise the app asks.
- **What the user entered or chose stays.** Only empty fields are filled in, also while the document is being edited. The app asks the user to check what was filled in, until they do (`unchecked`). If the expiry date has passed, it asks about that date, because a misread year would also mean no reminders. A year that was misread as another one in the future can't be noticed.
- Pages keep where each line is (`boxes`). Pages read before that was stored are read again.
- Tests use made-up documents and the specimens of ICAO Doc 9303 only. Never add a real one.

#### Where scanned plaintext is in memory

Besides what the camera table above lists:

| Where | What | How long |
|---|---|---|
| Decoded photo or PDF page (Kotlin, Swift) | One picture | Until Rust has it. The JPEG is zeroed on Android; the bitmap, and on iOS both, are freed, not wiped |
| Unsaved scan (Rust) | Up to 30 photos as JPEG | Until saved, discarded or locked; zeroed |
| Pictures of a PDF being imported (Rust) | Up to 100 pages as JPEG | Until imported, stopped or locked; zeroed |
| Pixels while finding, straightening or reading a page (Rust) | One page | A few seconds; zeroed |
| Inside the text models (Rust) | What they compute from a page, such as its letters | Until the page is done. Freed, not wiped: `rten` has no way to do that |
| Safe copy being made (Rust) | Its finished pages | Until the screen is left, or locked; zeroed |
| Shared safe copy (Rust) | One file, without what was blacked out | **Also while locked:** until 10 minutes after it was last read, or the next one; zeroed |
| Page pictures on screen (Dart) | Decoded pages | In Flutter's image cache; emptied on lock and when a scan is discarded or a document deleted |

### Safe copies (`features/safe_copy/`, `redact.rs`, `safe_copy.rs`, `SafeCopy.kt`)

```
page picture ──decrypted──> purpose printed ──> parts black ──> new JPEG in Rust memory ──user checks it──> PDF or JPEG in Rust memory
the app that the user chose ──content URI──> SafeCopyProvider ──JNI──> that memory
```

"Share a safe copy" on a document's screen. The document itself doesn't change.

- **Real redaction (R9).** A copy is made from the pictures of the pages, never from an imported PDF, so there is no text layer, form or attachment to forget. Black pixels replace the page's before it is encoded, so nothing of what was there is in the file. The new JPEG has no metadata, and the PDF around it only says where the picture goes.
- **Black means 0, 0, 0** in the finished file. A JPEG is made of blocks of up to 16 pixels, and one that is only partly black would get grey smudges. So a box grows to whole blocks. That also covers the smudges that an earlier compression left around letters. A box that isn't on the page is an error, not skipped.
- **Suggestions** (`recognise/sensitive.rs`): the document's number and date of birth wherever they are written, also inside the machine-readable zone, that zone as a whole, and the free space next to a label such as "Signature". They come from the stored text and its places, and the fields in the vault, so a number that the user corrected is found as well. The user is told that not everything is found.
- **The purpose** is printed in grey all over the page, such as "For tenancy application, 22 Dec 2026". Flutter draws that line of text, because the phone has fonts for every script, and Rust prints it. Black boxes go on top. It makes a copy less useful for something else; it can't stop someone who edits the picture.
- **The user checks the finished pages**, which are read back from Rust exactly as they will be shared, then gets a warning that the copy isn't encrypted.
- **A copy has an id.** A page that finishes after its copy was dropped is refused, so it can't end up in the next one. If a page fails, there is no copy.
- **No file, not even in the cache.** `FileProvider` and the sharing plugins need one. Instead `SafeCopyProvider` serves the copy from memory, through `StorageManager.openProxyFileDescriptor`, which other apps can use like a file (a pipe before Android 8). The provider isn't exported: only the app that the user chooses may read, and only this one address, which has a random number in it. The name is always "Document.pdf" or "Document.jpg".
- **The shared copy outlives the lock.** Choosing an app sends this one to the background, which locks the vault, and the other app reads only after that. So the finished file is kept outside of the vault's session until 10 minutes after it was last read, until another copy is shared, or until the system ends the app. An app that reads it later than that gets an error. On iOS (`SafeCopy.swift`) it is also wiped when the share sheet is closed without choosing an app, and it is handed over whole, as `Data`, which can't be wiped for sure.
- iOS has no sharing yet. It needs `UIActivityViewController` with an item provider.

### Reminders and the widget (`features/reminders/`, `Expiry*.kt`, Android)

```
open vault ──dates (names if chosen)──> Reminders.kt ──> ExpiryPlan, encrypted with a Keystore key ──> file
once a day: ExpiryWorker ──decrypts the plan──> notifications due today, widget, next run
```

- **Our own code, not the plugins.** The plan named `home_widget`; `flutter_local_notifications` is the usual choice for the rest. Both keep what they are given in plain text in the app's preferences: texts, dates and names. That breaks R1 and R2.
- **Settings** are in each vault's sealed settings record: whether to remind, how many days before (90, 30, 7 and 0 at first), and what the widget shows (nothing, the number, or names too). All off until the user turns them on. They come back with a restored backup.
- **What leaves the vault:** the days on which documents expire, and names only for a widget that shows names. Never the kind of document. `reminderSyncProvider` hands them over at every unlock and after every change of documents or settings, which covers a restore as well.
- **The file** (`ExpiryFile.kt`, `noBackupFilesDir/expiry.v1`): `version (1) ‖ iv length ‖ iv ‖ AES-256-GCM ciphertext and tag`, AAD `"vaultnest/v1/expiry"`. The key `vaultnest.expiry.v1` is made in the Android Keystore and can't leave it. It needs no user authentication, because it is used while nobody is there. The plaintext is JSON, padded with spaces to a multiple of 4 KiB. If the file or key is damaged, nothing is shown until the next unlock writes it again.
- **No alarm for each date.** Android lists alarms, and WorkManager keeps its times in a plain database. Both would say when something expires. So `ExpiryWorker` runs every day at about 9:00 and looks into the plan. WorkManager starts it again after a reboot. Android may delay it to save battery.
- **Missed days** (phone off, or delayed) are made up for with the number of days that are left. The plan remembers for each document the last day that was checked, so nothing is said twice. A document, date or reminder day that is new since that morning's check is looked at once more the same day, within about 15 minutes, because WorkManager leaves that long between two runs. Documents that expire on the same day share a notification.
- **`ExpiryPlan.kt` has all of the logic** and is always told the time. `ExpiryPlanTest` runs it on a made-up clock.
- **With a decoy:** there is one plan for the phone, and it belongs to the vault without a decoy of its own. See [The decoy](#the-decoy). A vault that has one never touches the plan, not even to clear it.
- **With the disguise:** no notifications, and the widget's receiver is disabled, which takes it off the home screen and the list of widgets. After turning the disguise off, the user has to add the widget again. Reminders that came up meanwhile are not made up for.
- **"Expiring soon"** at the top of the documents is there in every vault. It goes from 90 days ahead to 30 days after.
- **On iOS** (`Reminders.swift`) there are reminders, but no widget yet.
  - iOS can't be relied on to run the app every day, so all reminders are planned ahead, again at every unlock. It keeps them unencrypted in a file of its own (`PendingNotifications.plist`; we looked at it in the simulator). So it gets only the days to remind on, at 9:00 by the phone's clock, each once however many documents it is for. The text is always the same.
  - `ReminderPlan` has the logic, and `ReminderPlanTests` tests it. iOS keeps at most 64: the soonest are planned, the rest at a later unlock.
  - A reminder for today that is new after 9:00 isn't made up for. The user has just opened the vault, where "Expiring soon" shows the document.

### Pro (`features/entitlements/`, `ProStore.kt`)

```
paywall ──plan──> ProStore.kt ──product id──> Play Store app on the phone ──> Google
unlock, at most once a day while the user has Pro ──> "what does this user own?" ──> remembered on the phone
```

- **One product for now:** a one-time purchase, `pro_lifetime` in the Play Console. The price comes from Google Play in the user's currency; none is in the app.
- **Subscriptions come later.** The code for them is there and tested, but the paywall doesn't offer or mention them, and Google Play isn't asked for their prices. To sell them, add them to `proPlansProvider` (`pro_store.dart`) and set up a subscription `pro` in the Play Console with the base plans `monthly` and `yearly`, and a free trial as an offer on `yearly`. Check the rules on renewals and cancelling first, and the privacy policy and terms.
- **Needs Pro:** more than 75 photos, videos and files or 2 documents in a vault, the camera, making a decoy, turning the disguise on, searching the text in documents, turning reminders or the widget on, and safe copies.
- **What is used** of the two limits shows on the home screen, above the photo, album, file and document lists, in the menu and on the paywall, with a notice for the last 10 photos and once a limit is reached (`free_usage.dart`). Each of these opens the paywall. On the home screen it is last, and first once little is left. It counts the open vault only. With Pro there is nothing to see.
- **Never needs Pro:** unlocking, viewing, exporting, backup, restore, searching names, "Expiring soon", deleting a decoy, turning anything off.
- **`requirePro`** is called when something new is about to start. It opens the paywall and goes on if the user buys. The paywall never opens by itself. `ProBadge` marks what needs Pro.
- **When Pro ends,** what is there stays: every item, a decoy, the disguise, and reminders that are on, also for documents added later. A missed passport would be too high a price.
- **What is remembered** (preferences `pro`, not encrypted): nothing, subscription or lifetime, when Google Play last said so, and whether to ask again. It says nothing about a vault, and is the same for all of them, so a decoy shows the same.
- **Offline:** a one-time purchase goes on for good, a subscription for 30 days after the last answer. Google Play doesn't tell the app when a subscription ends.
- **Interrupted purchases:** before Google's screen opens, the app notes that it has to ask again. The next unlock finds the purchase and acknowledges it, or Google would refund it after 3 days. Payments that arrive later, such as cash, work the same way.
- **No server, so no proof.** The app believes the Play Store app on the phone. Someone who controls their phone can fake that and get Pro without paying. They get no access to anyone's vault.
- **To try the paywall** without products: `flutter run --dart-define=DEMO_STORE=true`, debug builds only (`demo_store.dart`, which the tests use too).
- **On iOS** (`ProStore.swift`) StoreKit 2 does the same, with the ids `uk.co.emergys.vaultberry.pro_lifetime`, `.pro_yearly` and `.pro_monthly`.
  - iOS keeps what was bought, signed by Apple, so asking works offline. "Restore purchases" also syncs with Apple, which may ask the user to sign in.
  - StoreKit can't be asked about a purchase that waits for a parent's approval, and doesn't tell of a refusal. So the app remembers when it was asked for, and stops waiting after a day.
  - StoreKit isn't used before Dart asks for something. An app that uses it at launch also never sees Apple's test store.

#### What the store learns

- **Not RevenueCat.** The plan named it. We read version 11.10.1 of its Android SDK (`HTTPClient.kt`, `Backend.kt`). It never sees vault content or file names. But it contacts its servers when the app starts, with a random id that stays the same, the phone's model and brand, Android and app version, languages and store country; a purchase adds the purchase token, product and price. RevenueCat keeps a purchase history for each id, and [says](https://www.revenuecat.com/docs/platform-resources/google-platform-resources/google-plays-data-safety) that it also uses it for analytics. Usage reports are off, but can be turned on from its servers. That breaks R10.
- **On iOS** Apple learns the same instead of Google. StoreKit is part of the system, and the app passes on no account id (`appAccountToken`).
- **The app opens no connection.** The billing library talks to the Play Store app on the phone, and that to Google. It isn't contacted before the user opens the paywall.
- **Google learns** which Google account bought which product of this app, and when the app asks about it: at most about once a day while the user has Pro. The app passes on the product id and nothing else, no account or vault id. The purchase shows in the user's Google Play order history, with the app's name also while the app is disguised. The paywall says so.
- **The library's own reports are cut off.** It sends Google how it is used, through a library called "datatransport". That one looks in the manifest for where to send things, and drops every report if it finds nothing. `AndroidManifest.xml` removes the entry, and `no_network_test.dart` checks that. We read this in the code of billing 9.2.1 and datatransport 3.1.8: check again when raising the version.

### Home screen and menu (`features/home/`)

The home screen has the vault's content: photos and videos, albums and files, the camera, and documents. Settings and everything else are in the menu (`/menu`), which has the same entries in every vault. The home screen also shows what can't wait until someone opens the menu: wrong unlock attempts, and a backup of the open vault that is stuck.

### Privacy policy and licences (`features/about/`)

Both are in the menu, the same in every vault, and need no network.

- **Privacy policy:** `app/assets/privacy-policy.md`, a copy of `docs/privacy-policy.md`. A test compares them. `LegalText` shows the little Markdown it uses. Links can't be tapped: the app opens nothing outside of itself.
- **Licences:** Flutter's `LicensePage`. Flutter collects those of the Dart packages. `tool/licences.dart` collects those of the Rust crates, the Android libraries (with what Google built into its closed ones) and the text models into `app/licences/libraries.txt`, which `pubspec.yaml` names. `tool/release.sh`, and so the CI, checks that the file is up to date.

### Crash reports (`features/crash_reports/`, `Crashes.kt`, `panics.rs`)

```
Dart error ──kind and places──┐
Kotlin exception ──type and places──┼──> noBackupFilesDir/crashes ──> shown in the app ──user shares it──> any app
Rust panic ──hash of the file, line──┤        (only if turned on)
Android: native crash, no response ──┘
```

- **Off until the user turns them on, and never sent by the app.** There is no library, server or connection. The user reads the full text and can share it through Android's share sheet, as text in the request, not as a file. Turning them off deletes them.
- **What a report has:** the day (not the time), version, Android's API level, the kind of error and places in the code. **Never what an error said**, because that can quote a file name or a document. No model, id or language either.
- **Everything is let through a filter, not taken out by one:**
  - *Dart:* `errorKind` picks from a fixed list, and `codePlaces` keeps only lines that look exactly like a stack frame. In an obfuscated build these are addresses.
  - *Kotlin:* class names and stack frames. The handler is there in every release build, on or off, and hands Android the exception **without its text**, because Android stores it and may send it to Google (Android vitals). **It can't keep the text out of the phone's own log:** Android writes that first, before any handler that an app can set. See finding 18 in `security-review.md`.
  - *Rust:* the silent panic hook keeps the last line and a hash of the source file. The hash is there because the report is shown on screen, and a file name such as `decoy.rs` would tell someone looking on what to look for. `tool/find_panic.dart` finds the file.
  - *Android's list of ended processes* (11 and later): only that there was a native crash, no response, or too little memory, never its trace.
- **Not encrypted:** crashes happen while the vault is locked, and there is nothing of it in them. At most 10 reports.
- **One setting for the phone,** the same in every vault. A report doesn't say which vault was open.
- `docs/release/checklist.md` says how to read them.
- iOS has none yet.

### Release build

- `app/tool/release.sh` makes it: all checks, then a bundle for Google Play with Dart obfuscated (`--obfuscate --split-debug-info`) and Kotlin shrunk and renamed by R8. The symbols and `mapping.txt` are kept beside it.
- **Obfuscation doesn't protect anything.** The source is public. It makes the app smaller, and keeps names of types out of stack traces.
- **R8 rules:** `proguard-rules.pro` keeps what Rust calls by name, `crash-reports.pro` the line numbers. R8 can't see calls from Rust, and a missing rule fails only in release builds, quietly.
- **Signing:** `app/android/key.properties`, which Git ignores, names the upload key. Google signs what users get (Play App Signing). Without the file, a release APK is signed with the debug key for trying it out, and Gradle refuses to make a bundle.
- **Version:** `<name>+<code>` in `pubspec.yaml`.

### Auto-lock and screen protection (R5)

- `VaultLifecycleGuard` locks the vault when the app is hidden or paused. The camera may first finish what it is saving, for at most 3 seconds. `inactive` alone does not lock, because the notification shade and the biometric prompt cause it.
- It also locks after **60 s without touches or key presses** (`IdleLock`, `app/lib/src/features/security/idle_lock.dart`).
- `VaultController.whileBusy(action)` and `holdIdleLock()` pause only the idle lock, during an import, export, recording or playing video. Going to the background still locks at once, which stops an import. The screen is kept on meanwhile.
- `VaultController.whileAway(action)` suspends the background lock while the app deliberately leaves the foreground, such as for a system picker or a permission question. The idle timer keeps counting, but if it fires while away it starts over instead of locking. When `whileAway` or `whileBusy` ends, the 60 seconds start again, or the vault could lock moments after a picker closed.
  - **For at most 2 minutes** (`kAwayLimit`), counted from when the system screen opens. Then the vault locks, even if that screen is still open. Without a limit, leaving the app from a picker or question would keep the vault open for as long as it stays unanswered, because Android doesn't tell the app that the user went elsewhere.
  - The time is also checked against the clock on return, because Android may have stopped the app's timers.
  - What was picked is then dropped, and the user has to choose again after unlocking.
- Lock calls `VaultStore::lock`, which zeroizes keys and metadata.
- `MainActivity` sets `FLAG_SECURE` before the first frame: no screenshots, screen recording or app-switcher previews. On iOS, `IdleLock` paints an opaque cover whenever the app is not in the foreground.
- `SecretTextField` is used for every secret. It is obscured, has no suggestions, autocorrect, IME personalised learning or autofill, and allows no selection or context menu, so nothing reaches the clipboard.

### Biometric unlock (Android, R4)

```
BiometricPrompt (BIOMETRIC_STRONG) ─unlocks─> Keystore AES-256-GCM key "vaultnest.platform.v1"
                                                 │ (StrongBox if present, per-use auth, invalidated on new enrolment,
                                                 │  unlocked device required)
noBackupFilesDir/platform_key.v1 ──decrypt─────> platform key (32 random bytes) ──JNI──> vault_bridge ──> VaultStore
```

- **Opt-in, never the only factor:** turning it on shows a warning about shared enrolments and decoys, and asks for the vault's current PIN, pattern or passphrase (`EnableBiometricsScreen`). Rust refuses without it, so that someone who picks up an open vault can't give themselves lasting access. Only the setup of a new vault skips it, because the user has just typed it. The passphrase always works.
- **How Rust finds the store:** `VaultApi::open` registers a weak reference to its store in `app/rust/src/platform.rs`. The JNI calls use it. Once Dart drops the handle, biometric unlock finds no store. `VaultApi` has no method that takes a platform key.
- **Enable:**
  1. Kotlin (`BiometricVault.kt`) creates the Keystore key and shows the prompt with a `CryptoObject`.
  2. It draws 32 bytes from `SecureRandom` and encrypts them.
  3. It passes the plaintext to Rust (`enrollPlatformKey`, which sets the open vault's platform slot).
  4. It stores `version ‖ iv length ‖ iv ‖ ciphertext+tag` atomically and zero-fills its copy.
- **Unlock:** Kotlin decrypts after the prompt, calls Rust over JNI and zero-fills its copy. Rust copies the key into a `Zeroizing` buffer and a `PlatformKey`. Dart then calls `refreshAfterBiometricUnlock()`, which reads `currentVaultId`.
- **New biometric enrolled:** the Keystore throws `KeyPermanentlyInvalidatedException`. The app deletes the key and the wrapped blob, turns biometrics off and asks for the passphrase.
- **Disable:** removes the open vault's platform slot (`removePlatformKey`) and deletes the Keystore key and blob.
- **Android's own backup is off,** and `data_extraction_rules.xml` also keeps the vault's files out of a direct transfer to a new phone, which `allowBackup="false"` doesn't on every phone.
- **Not backed up:** the wrapped key sits in `noBackupFilesDir`, since the Keystore key can't leave the device.
- **Not in a vault that has a decoy** (see [The decoy](#the-decoy)).
- **One per install:** enabling from another vault replaces the stored key. The first vault's slot stays in its header, but its key is gone, so the slot can't be used.
- **Android 11+ only:** per-use `AUTH_BIOMETRIC_STRONG` keys need API 30. Older devices use the passphrase.
- **Dart sees only status strings** over the `vaultberry/security` channel. `hasPlatformKey` reports only the open vault, so a decoy reveals nothing about another vault's settings.
- `androidx.biometric` is pinned to 1.1.0. 1.4.0 needs `compileSdk` 36.1, which the vendored cargokit Gradle plugin can't parse yet.

### Screens and photo import (`app/lib/src/features/`)

- **Routing:** the router sends every location to `/unlock` unless `vaultControllerProvider` is `VaultUnlocked`, so a lock (button, background or idle) drops every vault screen and the providers holding decrypted bytes. While `setupProvider` has a step left it sends `/setup`.
- **Create or unlock** (`unlock/`): `vaultExistsProvider` (from `VaultRepository.vaultCount`) picks onboarding or the unlock form.
- **Onboarding** (`onboarding/`): three welcome screens, a PIN (6+ digits), pattern (6+ dots) or passphrase (8+ characters) with a strength check, the 24 words, a check of all 24, the biometric offer, and the backup offer. `SetupController` holds the current step. The backup offer turns on [encrypted backup](#encrypted-backup-and-restore); without Google Play services it says so instead.
- **Interrupted onboarding:** a vault remembers, in a sealed settings record, whether its phrase was confirmed. If it locks before that, the words are gone, so the next unlock makes a new phrase and shows that. It replaces the old one when it is confirmed.
- **While the phrase is shown or checked** the screen is kept on and the idle lock waits 5 minutes instead of 60 seconds, because writing down 24 words takes longer than that. Going to the background still locks at once.
- **Forgot PIN** (`/unlock/recover`): the 24 words unlock the vault, then the user must choose a new PIN, pattern or passphrase. The phrase stays the same.
- **The words are in one column**, numbered. Side by side, some people would read down and some across. All 24 have to be typed back, because a copying mistake otherwise shows only when the words are needed. A wrong one is named by its position, and "Show the words again" keeps what was typed.
- **Typing the words** (`RecoveryPhraseForm`, used in setup, "Forgot PIN" and restore): everything that isn't a letter only separates words, so `1.apple,` is `apple`. Words that aren't on the public list are named with their position, by `unknown_recovery_words`, which returns only positions. If all are on the list but the checksum is wrong, the app says that one may be a different word or two may be swapped. A valid phrase that opens nothing gets the same vague message as before, which says nothing about other vaults.
- **New words** (`/new-recovery-words`, from the menu): asks for the current PIN, pattern or passphrase, shows 24 new words and has them typed back. Only then do they replace the old ones, so stopping, a lock or a crash leaves the old words working. It is there in every vault and works the same in a decoy.
- **Changing it** (`/change-secret`, from the menu): asks for the current PIN, pattern or passphrase, then for a new one of any kind. Rust refuses the change without the first step, so an unlocked phone is not enough. Biometrics don't count as that step. The recovery phrase and biometric unlock stay as they are. "Forgot it?" locks the vault and opens `/unlock/recover`.
- **The kind of secret is not recorded.** PIN, pattern and passphrase all go through the same Argon2id slot. The unlock screen has one field for a PIN or passphrase, with a number-pad toggle, and a button for the pattern grid. It remembers the choice only in memory, so after a restart someone with a pattern taps "Use pattern" once, and "Use an older 3 x 3 pattern" every time if they made it before the grid had 5x5 dots. That grid is not remembered even in memory, because a lock screen that changes between two grids would hint at a second vault. Storing the kind would tell an attacker what to guess.
- **Pattern** (`security/pattern_pad.dart`): a 5x5 grid. As on Android's lock screen, a line over unused dots includes them. Slanted lines also pass close to other dots; `pattern_trace.dart` leaves those out unless the finger bends towards them. Slanted lines longer than 1 by 2 steps are still hard to draw the same way every time, so a new pattern can't have one. This is checked in the app only, and a pattern that has one still opens its vault. **Changing which dots a stroke gives would make people draw their pattern in another way.** The pattern becomes the secret `pattern5:` followed by the dots in order, lettered `a` to `y` from the top left (for example `pattern5:bfgmlqr`), so it never equals a passphrase of the same letters. Patterns made before 2026-12-23 are from a 3x3 grid and have the form `pattern:1652840`, with dots 0 to 8. They still open their vault, wherever the current secret is asked for, but a new one can't be made. **Changing either form would lock out vaults that use a pattern.** Fewer than 6 dots at unlock is not counted as a wrong attempt.
- **Lock during unlock:** if the app goes to the background while a key is being derived, the vault is locked again as soon as that finishes.
- **Recovery phrase exception.** The phrase is key material, but it must be shown once, and Flutter can only draw Dart strings, so it is the one secret that crosses into Dart. It is held in `setupProvider` only until the user has typed its words back, and is dropped on lock. There is no copy button.
- **Lock** also clears Flutter's decoded-image cache; the memory is freed, not overwritten.
- **Media** (`media/`): `ItemsScreen` shows all photos and videos, one album, or the Files album. Files is not a stored album: it lists every item of type file, so it can't be renamed or deleted. An item is in at most one album.
- **Import** (`import_items.dart`): pick up to 100 items, a progress sheet that can be stopped, then the offer to delete the originals. One bad item doesn't stop the rest. On iOS, `MediaTransfer.swift` does this (`docs/ios-port.md`).
- **Camera** (`camera/`): opened from the home screen, Photos & videos or an album, which then gets what is captured. Photo or video, flash, front or back, and the location switch. Back ends a recording before it leaves.
- **Viewer** (`viewer_screen.dart`): swipe between items, pinch or double-tap to zoom, and videos play when tapped. Photos are decoded at up to 4096 px a side, so a very large one can't exhaust memory.
- **Files** (`files/`, `/files/<id>`): opens an imported file in the app, see [Opening files](#opening-files). Free, like all viewing.
- **Deleting items** (`delete_items.dart`): from the viewer, or several at once by selecting them. Always confirmed first, because there is no trash or undo. It calls `VaultRepository.delete` for each item (see [Delete](#delete)) and then clears Flutter's image cache, so decoded copies don't stay there until lock.

### Calculator disguise (`features/disguise/`, Android)

- **Icon and name:** `Disguise.kt` enables one of two launcher activities: `MainActivity` or `CalculatorActivity`, an empty subclass with a calculator icon and the name "Calculator". The plan asked for `activity-alias` entries. Those would work for users, but `flutter run` and the integration tests only find a launcher entry on a real `<activity>`.
- Android ends the activity whose entry is disabled. So the app locks the vault, switches and closes itself, which also takes the old card off the list of recent apps.
- **What still says "vault":** the name and icon of the app as a whole (`android:label` and `android:icon` on `<application>`), which can't change at runtime. Android uses them in its app settings, and the name in permission prompts. In recent apps, the card shows the calculator icon, but Android's own launcher titles the menu behind that icon with the app's name and has TalkBack read "Vaultberry Calculator" ([`TaskUtils.getTitle`](https://android.googlesource.com/platform/packages/apps/Launcher3/+/master/quickstep/src/com/android/quickstep/TaskUtils.java)). A neutral name would fix that, but the undisguised app would then ask for the camera under a name its user doesn't know.
- Android remembers the choice, even if the app's data is cleared. `main()` reads it before the first frame.
- **The calculator** (`calculator.dart`) works like any other: operator precedence, percent, decimals, sign, backspace. While the app is disguised, the router shows it wherever it would show `/unlock`.
- **Opening the vault:** at least 6 digits, nothing else, then `=`. The number is shown at once and the PIN is tried in the background. A wrong one is not reported, but counts for the [delays](#wrong-attempt-delays), so typing five long numbers and `=` in a row starts a wait.
- **Holding `=`** shows the real unlock screen, for patterns, passphrases, biometrics, the recovery phrase and the countdown. Leaving the app or opening a vault puts the calculator back. This is not a secret: it is in the public source.
- The disguise belongs to the phone, so every vault shows the same setting.
- The PIN is visible while it is typed, and is an ordinary Dart string, as in `SecretTextField`.
- With the disguise on, `flutter run` can't start the app. Turn it off first, or run `adb shell pm enable uk.co.emergys.vaultberry/com.example.vault.MainActivity`.

### Large vaults

- The grid builds only visible tiles, and `VaultImage` lets Flutter hold back decryption during a fast fling. `test/features/media/large_vault_test.dart` checks both with 5,000 photos.
- Measured with 5,000 photos on a 4-core x86 cloud machine, not a phone: unlock 0.2 s including key derivation, listing in Rust 2 ms, one thumbnail 0.1 ms. Passing the list to Dart takes about 15–45 ms on the UI isolate in debug mode, once after each change. If that shows as a hitch on phones, load the list in pages.

## Key hierarchy (implemented in `vault_core`)

```
passphrase ──Argon2id(salt, params)──> KEK_p ─┐   (plus KEK_d = HMAC(device key, KEK_p), see below)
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

### The device key (R3, `core/src/device_key.rs`, `HardwareKey.kt`, `HardwareKey.swift`)

A PIN has too few values to protect files that someone copied. So the passphrase slot also needs a key that can't be copied:

- **The key:** HMAC-SHA256, 256 bits, made in the Android Keystore as `vaultnest.pin.v1`, in StrongBox if there is one. It can't be read, only used. There is one per install, so it says nothing about how many vaults there are.
- **How it is used:** the slot is sealed twice, `seal(KEK_d, seal(KEK_p, MK))`, with `KEK_d = HMAC(device key, KEK_p)`. Every guess needs one answer from this phone. If the Keystore were worthless, Argon2id would protect the slot as before.
- **It needs no biometric and no screen lock.** Android deletes keys that do when the user removes the screen lock, and the PIN would go with them.
- **The path:** Rust calls Kotlin over JNI on the thread that unlocks (`JavaKey` in `android.rs`). Dart never sees it. `KEK_p` crosses in a byte array that is wiped on both sides. What Android's own Keystore client does with its copy is out of our hands.
- **Checked before use:** a slot is only bound to a key that gives the same answer twice and different answers to different questions.
- **Existing vaults** (header v1) are changed over the first time the PIN, pattern or passphrase is entered, at unlock or in a settings screen. The new slot is opened once as a test, then the header is replaced in one atomic write. If any of it fails, the vault stays as it was and the next time tries again. Unlocking with the words or a finger doesn't change it over, as the passphrase isn't known then.
- **If the key is lost** (`DeviceKeyError::Lost`), the app says so and asks for the 24 words, then for a new PIN, which gets a new key. The app never makes a new key just because the old one is missing at unlock. With two vaults, the first new PIN makes a new key, and the other vault then only says "wrong PIN" until its words are used.
- **If it doesn't answer** (`Unavailable`), the app says to try again. Such attempts still count for the delays, as another vault may have been tried.
- **On iOS** (`HardwareKey.swift`, `SwiftKey` in `ios.rs`) the Secure Enclave has no HMAC, only ECDH on P-256. So there are two keys, `vaultnest.pin.v1.a` and `.b`, both made in it, unreadable and not in any backup.
  - `KEK_d = X9.63-KDF-SHA256(ECDH(a, B), "vaultnest.pin.v1" || KEK_p)`, all by Apple's Security framework (`ecdhKeyExchangeStandardX963SHA256`). Everything else in this section is the same.
  - The shared secret needs one of the two private keys. With one key and a point made from the PIN's key instead, anyone who has the public key could compute the answer without the phone.
  - **Weaker than on Android:** the shared secret is always the same, and the derivation runs outside the Secure Enclave. Someone who runs code as this app could take it along and then guess elsewhere. Copied files alone are as useless as on Android. A secret-free answer for every guess would need hashing to the curve, for which there is no audited library (`p256` 0.14 says its arithmetic has never been independently audited).
  - What crosses comes back as `Data`, which can't be wiped for sure.
  - The keys can be used only while the phone is unlocked. They are not deleted when the app is installed again: unlike the biometric key, they open nothing.
- **Without such a key** (tests on the host) vaults keep header v1.
- **What it doesn't stop:** someone who can run code as this app on the phone can ask the key as often as it answers. The PIN then lasts as long as a million answers take, which hasn't been measured. Old copies of a v1 header, also in worn flash blocks, stay open to guessing.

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
- A typo is caught by the checksum before any decryption is attempted (`InvalidRecoveryPhrase`). `RecoveryPhrase::unknown_words` gives the positions of words that aren't on the list, never the words.
- **Replacing it:** `renew_recovery_phrase` makes a new phrase and keeps it only in the open session. `confirm_recovery_phrase` wraps the master key with it and replaces the header in one atomic write, so at every moment exactly one of the two phrases opens the vault. A lock or `cancel_recovery_phrase` drops the new one.
- **Backups** hold a copy of the header. The stored backup opens with the old words until the next run replaces it, and an older copy of a backup always will. The app tells users who have backup on to keep the old words until then.
- The entropy is uniform, so it is used directly as the recovery slot's KEK, with no stretching.

## Vault header formats v1 and v2 (`vault_core::vault`)

**v2** is for vaults whose passphrase needs the device key. **v1** is for backups, which must open on another phone, for devices without such a key, and for vaults not opened with their passphrase since v2 came.

Format v1:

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

Format v2 differs in this:

| Offset | Len | Field |
|---|---|---|
| 4 | 1 | version = 2 |
| 74 | 114 | passphrase slot: `seal(KEK_d, seal(KEK_p, MK, AAD), AAD)`, with the same AAD as in v1 (bytes 0..33 include the version) |
| 188 | … | the rest as in v1, 41 bytes later |

- Total size is 221 bytes (v2: 262), or 294 (v2: 335) with a platform slot.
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
<root>/vaults/<vault id>/backup/           only while backup is on: the sealed head, and unencrypted state (see "Encrypted backup and restore")
<root>/restoring/                          only during a restore: downloaded ciphertext
```

- All ids are 128-bit random values, written as 32 hex characters.
- There are no names, extensions or dates on disk. Every file's modification time is set to 2000-01-01 (best effort).
- Each record is bound to its own file name and vault, so swapping records between items or vaults makes them fail to decrypt.
- Blobs are bound to their vault and blob id, so they can't be swapped either.
- **Sizes are padded** before encryption (`core/src/store/padding.rs`), so that a file's size doesn't show which original it is, or which vault it belongs to.
  - Blobs: zeros up to the next of 8 steps between powers of two, and at least 16 KiB. That costs at most 1/8 for files over 16 KiB, about 6% on average. Most thumbnails end up the same size.
  - Records: trailing spaces, which JSON allows, with the same steps and at least 1 KiB. Settings records all have the same size, with or without a decoy.
  - The backup manifest is padded like a blob.
  - No format changed: the padding is part of the plaintext, and the real size is in the item's sealed record. Items imported before padding stay as they are and can still be read.
- A record is JSON `{"v":1,"record":{"kind":"item"|"album"|"settings",…}}`. Settings hold whether the recovery phrase was confirmed, whether the camera keeps the location, whether the passphrase opens the backup, the id of the vault's decoy, and the settings for reminders and the widget (all but the first missing in older records, which means no). An item holds: id, type, original name, album, created date, size, content blob id, thumbnail blob id and size, document fields (type, holder, number, masked number, nationality, birth, issue and expiry date, dates that the user has to decide on, and whether what was recognised is still unchecked) and, for each page of a document, a blob id, size, text and where each line of it is.
- Writes are atomic (temp file, fsync, rename).
- **Crash cleanup at unlock:** leftover `.tmp` files are deleted. Blobs no record refers to are deleted too, but only if every record decrypted, so a corrupted record never causes data loss.
- **Records that fail to decrypt** are skipped and counted (`skipped_records()`), not deleted.

### Multiple vaults and the decoy

- Each vault is an independent directory with its own master key.
- `unlock(passphrase)` runs the KDF against **every** vault, with no early exit, and opens the one that matches. Real and decoy vaults share one unlock screen.
- **Unlock time:** loading a vault takes longer the more it holds. With more than one vault, loading is stretched to at least 0.5 s, so a nearly empty decoy doesn't open faster. A vault that needs longer than that to load is still slower. On a 4-core server, 10,000 items with 300 words of OCR text each load in under 0.2 s; phones are slower, and that hasn't been measured. Each extra vault adds one key derivation to every unlock, right or wrong, so someone who times it can tell how many there are.
- `create_vault` refuses a passphrase that already opens another vault.
- **Not hidden:** the number of vault directories and their sizes are visible on disk. A decoy resists casual coercion only, as the threat model says.

### The decoy

`core/src/store/decoy.rs`, `app/lib/src/features/decoy/`. A decoy is an ordinary vault. The only link to it is its id in the sealed settings of the vault it was made from.

**Inside the decoy, everything looks as in a vault without one:**

| What | How |
|---|---|
| "Decoy vault" in the menu | There in every vault. In the decoy it says "Off", and making another decoy from there works |
| Setup | The decoy's recovery phrase is shown once when it is made, and counts as confirmed. Otherwise the decoy would ask about it when first opened |
| Choosing a PIN that opens another vault | "Choose a different PIN, pattern or passphrase", the same as for the vault's own PIN. Someone who suspects why has a guess confirmed, but could have tried it on the unlock screen. Each decoy made or PIN changed counts for the same delays |
| Biometric unlock | The unlock screen offers it for the whole install. If it opened the real vault, the switch inside the decoy would say "Off" and contradict that. So making a decoy turns it off for the real vault, and Rust refuses to turn it on again. It can be turned on in the decoy |
| Reminders and the widget | They would be about documents that the decoy doesn't have. So making a decoy turns them off for the real vault, takes back what is planned or showing, and Rust refuses to turn them on again. They can be turned on in the decoy. Inside the real vault, the settings say why they are off |
| Backup | Settings and status are per vault. The upload bar only shows while the open vault itself has something to upload |
| Calculator disguise | One setting for the phone, the same in every vault |
| Crash reports | The same. A report has the day but no time, and hashes instead of names of Rust files |

**Making one** needs the current PIN, pattern or passphrase first. **Deleting it** from the real vault overwrites its key slots, which makes the rest unreadable, and then deletes the files. If it was backed up, only its backup state stays until the next run has deleted the backup.

**With backup and restore:**

- Each vault has its own backup, off by default. The storage shows how many vaults are backed up, so the app advises against turning it on in a decoy.
- A restore opens only the backup whose words were typed and never mentions others. The app offers a restore only when it has no vault yet, so on a new phone the decoy has to be made again. The link in the restored vault then points to nothing, which counts as no decoy.
- **Known gap:** if the user gave Google permission for one vault's backup, turning on backup in the other doesn't ask again. Asking anyway would let the account change for both.

If a decoy that has its own decoy is deleted, that third vault stays and can only be opened with its own PIN.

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
- **Pattern:** at least 6 dots of the 5x5 grid, drawable, and with at least 4 strokes, so not a V, Z, N or U. Common shapes with more strokes (square, S, M, P, R, diamond, spiral, snake) are refused at any size, in any rotation, mirror image or direction. Never rated above "Fair".
- **There are about 2 million accepted patterns of 6 dots**, and more of the longer ones, without the long slanted lines that the app refuses because they are hard to draw. That is more than 6-digit PINs, but people draw only a small part of them, so the next point applies to patterns as well. The old 3x3 grid had only 380,336 patterns of 6 or more dots.
- **A 6-digit PIN has only a million values.** Argon2id makes each guess cost about 0.1–1 s and 64 MiB, so someone who has copied the files can try them all in days on one computer. [The device key](#the-device-key-r3-coresrcdevice_keyrs-hardwarekeykt) stops that for vaults with header v2, but not for a backup that the PIN opens.

### Search

- The first search after an unlock builds an in-memory inverted index of names, text on pages, and document types, holders, nationalities and the last 4 characters of numbers from the decrypted records. Not the unlock itself: with a lot of OCR text the index takes far longer than loading, which would tell a full vault from a nearly empty decoy.
- Tokens are runs of letters or digits, lower-cased and without accents, so "muller" finds "Müller". Letters such as ł, ø, đ and ß count as l, o, d and ss. A query matches when every query word is a prefix of some token.
- **Document numbers:** a document's number is taken out of the text of its pages before that is indexed, however it is spaced and even if some letters and digits that look alike were mixed up. Machine-readable lines are left out completely. This can only hide a number that is in the document's "Number" field. Other numbers on a page, and a number in the document's name, can be found.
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

- The record is deleted first, then the content, thumbnail and page blobs.
- Each file is renamed to `.tmp`, overwritten with random bytes, fsynced, then removed. The rename comes first so that a running backup never takes a half-overwritten blob for a good one.
- On flash storage with wear levelling, old blocks may survive. They are still ciphertext under keys that need the vault secret.

### Known leaks

- Padded blob sizes still reveal roughly how large files are, to within 1/8. Blobs from before padding show it exactly.
- The number of vaults, and how much each holds.
- The number of items is visible.
- Directory modification times change.
- The wrong-attempt counter is readable.
- The header's version shows whether a vault was opened with its passphrase since the device key came. If one of two vaults has v1, it hasn't been used since.
- With reminders or the widget on, there is a file that says so. Its content is encrypted, but not with the vault's key (see [Reminders and the widget](#reminders-and-the-widget-featuresreminders-expirykt-android)).
- With backup on, its state is readable: whether it is on, the Wi-Fi choice, when the last one was made and last checked, its size, the last problem and the list of blob ids and sizes.

All of these are within what the threat model already concedes to forensic tools.

## Encrypted backup and restore

```
VaultStore ──lock / "Back up now"──> sealed head + plan (on disk)
BackupWorker (WorkManager) ──> DriveRemote ──JNI──> vault_core::backup::run ──ciphertext──> Google Drive appDataFolder
new phone: fetch_heads ──> open_backup(24 words, or PIN if allowed) ──> download + verify every blob ──> finish_restore
```

All decisions are in `core/src/backup/`, which has no network code. It drives a `Remote` trait: Google Drive on both systems, a fake in the tests. So a backup made on an Android phone can be restored on an iPhone, and the other way round.

**`core/tests/backup_restore.rs` must pass before every release.** It backs up to a fake storage, wipes the phone, restores, and compares every file byte for byte. CI runs it with the other core tests.

### What is stored

| Remote name | Content |
|---|---|
| `<vault id>-b-<blob id>` | A content, thumbnail or page blob, byte for byte as on disk |
| `<vault id>-h-<generation>-<tag>` | The head: key slots and the sealed manifest |

- **The provider sees** random ids, sizes, the number of blobs, and when they were uploaded. It can also tell how many vaults are backed up in one account, a decoy included.
- **Incremental:** blobs never change once written, so only those missing remotely (by name and size) are uploaded.
- **The head goes last** and lists every blob it needs. Then older heads and blobs that are no longer needed are deleted. An interrupted backup leaves the previous one intact.

### Backup head format v1 (`core/src/backup/head.rs`)

Integers are big-endian.

| Offset | Len | Field |
|---|---|---|
| 0 | 4 | magic `VNBK` |
| 4 | 1 | version = 1 |
| 5 | 16 | vault id |
| 21 | 8 | generation, counts up |
| 29 | 8 | random tag; tells apart two phones that reach the same generation |
| 37 | 221 | vault header v1, without the platform slot |
| 258 | … | manifest: encrypted file format v1 under MK, file id = `"vaultnest/v1/backup"` ‖ bytes 0..258 |

- The manifest is JSON: `{"v":1,"created_at":…,"blobs":[{"id","size"}],"records":[…]}`. The records are the vault's items, albums and settings.
- Everything before the manifest is in its associated data. A head can't pass for another vault's or another generation's, and its key slots can't be exchanged.
- **The PIN, pattern or passphrase does not open a backup unless the user allows it.** By default the salt and passphrase slot are replaced with random bytes of the same length (`VaultHeader::for_backup`), so only the 24 words work. A PIN can be guessed in days, and a backup can be copied by anyone who gets into the account. The choice is in the sealed settings record. From outside, a random slot can't be told from a real one.
- **The slot in the backup is another one than the vault's,** because the vault's needs this phone. It is made when the user allows it, which is why the app asks for the PIN then, and again when the PIN changes. It is kept in the sealed settings record. Vaults that allowed it before the device key have their old slot copied there when they are changed over. After a restore with the PIN, the next unlock ties the vault to the new phone.
- **Changing the PIN or the words** reaches the backup with the next head. Google may keep deleted files or older versions for a while, so an old head may still open with the old secret.

### Uploading while the vault is locked

- A head can only be sealed while the vault is open, but uploads take longer than that. So `lock()` seals a new head if anything changed, and writes a plan: the blobs it needs. `run` needs no key.
- `<vault>/backup/` holds `state`, `plan`, the sealed head and a `changed` marker. The marker is written before a change and removed with the next head, so a crash can't hide a change. State and plan are not encrypted, because they are needed while locked. They hold random ids, sizes, the settings and times.
- If an item is deleted while its backup runs, the run stops as stale and the next head puts it right.

### When something is off

| Found | What happens |
|---|---|
| A newer head, or an unknown one | Another phone has taken over. Nothing is uploaded until the user chooses "Use this phone" |
| Only a head older than the last one made here | It is replaced, and the user is warned that someone may have rolled the backup back |
| No head | Everything missing is uploaded again |
| Records or blobs that can't be read here | No new head is written, so the last good backup is never replaced by a damaged one |

On a new phone there is nothing to compare with, so a rollback shows only in the backup's date, which the app displays before restoring.

"Last backup" on the backup screen is that same date, sealed in the head. A run that finds nothing new doesn't change it, and is shown separately as "Checked", so a user who compares the two dates isn't alarmed for nothing.

### Restore

1. Download the newest head of every vault in the account. No secret is needed.
2. Try the user's secret on all of them, with no early exit. Rust now holds the master key; Dart gets only the date, number of items and size.
3. Download each blob to `<root>/restoring` and decrypt it completely to check it, throwing the plaintext away. An interrupted restore continues with what is there, after checking it again.
4. If items are damaged or missing, say how many. The user can restore the rest.
5. Write the records, rename the directory into place and open the vault. Backup stays on for it, on Wi-Fi only.

After a restore with the words, the user must choose a new PIN. Going to the background stops a restore and drops the key, as it locks an open vault. Nothing downloaded is trusted until it decrypts under the vault's key.

### Google Drive (`DriveRemote.kt`, `DriveAccess.kt`)

- **Scope `drive.appdata` only:** a hidden folder for this app. The app can't see other files and doesn't learn the user's name or address.
- **Google's `AuthorizationClient`**, since the old Google Sign-In is deprecated. It comes with `play-services-auth`, which talks to the Play services app on the phone. That app belongs to Google and may send its own usage data. It runs only for backup: the client is not used until the user turns backup on or restores. Access tokens last an hour and stay in memory; Google Play services keeps the grant.
- **Drive's REST API over plain HTTPS**, without Google's Drive library. The User-Agent is `vault`, since Android's default names the phone's model.
- **Resumable uploads** for files over 4 MiB, in 8 MiB pieces. The upload's address is kept in `noBackupFilesDir/backup_upload`, so it continues after a restart. Google forgets it after a week. The address is only used if it points to Google.
- **Setup, once per signing key:** a Google Cloud project with the Drive API on and an Android OAuth client for the application id and the key's SHA-1. There is no secret to put in the app. Without it, sign-in fails and backup stays off.
- `DriveRemoteTest` runs it on the JVM against a fake Drive: pieces, resuming, expired tokens and uploads, quotas, cut-off downloads and stopping.

### Scheduling (`BackupWorker.kt`)

- WorkManager runs a backup once a day while backup is on, and one as soon as possible after the vault locks with changes, or on "Back up now". The network must be unmetered if "Only on Wi-Fi" is on.
- Android stops a worker after 10 minutes, so ours stops after 9 and schedules the rest. There is no notification.
- Offline and temporary failures are retried with growing delays. What only the user can solve is shown on the home and backup screens.
- **Android's own backup is off** (`allowBackup="false"`), so there is no second copy that the user doesn't know about.

### On iOS (`Backup.swift`, `DriveRemote.swift`, `DriveAccess.swift`)

The same folder in Google Drive, the same files and the same steps as on Android. `ios.rs` hands Rust a `Remote` whose functions are Swift's.

- **Google Drive, not iCloud:** backups can move between Android and iPhone, and CloudKit would need a second implementation of everything.
- **Signing in without Google's library:** Google's page opens in `ASWebAuthenticationSession`, with PKCE and a random `state`. The window is private, so no Google sign-in stays in Safari, and none from there is used. The scope is `drive.appdata` here too.
- **The permission is a token in the Keychain,** since there is no Google Play services to keep it. `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`: uploads run while the phone is locked, and it is in no backup of the phone. It opens only the encrypted files and says nothing about vaults, but someone who can read this app's Keychain can delete the backup. It is dropped when no vault has backup on, at the latest the next time after the app was started again, and after the app was deleted.
- **When it uploads:** as soon as the vault locks with changes, or on "Back up now", while the app is open and for about half a minute after the user left it. What is left waits until the app is open again, or for a background task (`BGProcessingTask`), which iOS starts when it likes, mostly while the phone charges. iOS starts none if the user closed the app in the app switcher. So "Last backup" matters more here than on Android, and the app asks the user to keep it open while it uploads.
- **Setup, once:** an iOS OAuth client for the bundle id in the same Google Cloud project as Android's. The hidden folder belongs to the project, so with another project neither phone would find the other's backup. Its id goes in the build setting `GOOGLE_CLIENT_ID` and isn't a secret. Without it, backup reports itself as unavailable.
- **Tests:** `DriveRemoteTests.swift` does what `DriveRemoteTest` does on Android, and also covers the permission. `integration_test/backup_test.dart` backs up with the real code, wipes, restores and compares every byte. Both use `FakeDrive.swift`, which is only in debug builds. Google itself, its sign-in page and the background task have not been tried yet.

### Dart side (`features/backup/`)

- `BackupService` is the platform channel `vaultberry/backup`: signing in, scheduling, progress and downloads. No secret goes through it. Settings, status and the restore's secret go through `VaultRepository`.
- `BackupScreen` is at `/backup`, `RestoreScreen` at `/unlock/restore` from the welcome screens. Both suspend the background lock only while Google's own screen is open.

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
| 2026-12-21 | `ChunkReader`: random access to file format v1 for video, using the same STREAM construction, keys, nonces and AAD through RustCrypto's `StreamPrimitive` (no format change). The last chunk is authenticated on open, so the length is known to be genuine. `VaultStore::read_at`, `verify`, and import split into `prepare_import` and `commit_import`. **Removed** `export_for_playback`, `wipe_dir` and `wipe_file`: no plaintext video file any more | `core/src/file/tests.rs`: matches plaintext at every boundary, wrong key and file id, truncation at every length, appended data, tampered and reordered chunks. `core/src/store/tests.rs`: seeking, lock, delete, damaged copy fails `verify`, failed import leaves no files, commit after a lock is refused. `app/rust/src/shared.rs`: a lock stops a running import |
| 2026-12-21 | Unlock pattern: passed to the existing passphrase slot as `pattern:<dots>`. No change to algorithms, parameters or file formats | `core/src/strength.rs`: length, drawable, common shapes in every direction, number of patterns. `core/src/store/tests.rs`: opens only with the same dots in the same order; the same digits as a PIN fail |
| 2026-12-21 | `VaultStore::change_passphrase` now needs `verify_passphrase` (current passphrase) or an unlock with the recovery phrase first, once per change. Wrong current passphrases use the wrong-attempt counter; repeated changes are delayed as well. No change to algorithms, parameters or file formats | `core/src/store/tests.rs`: refused when only unlocked (passphrase or platform key), after a wrong, empty or other vault's passphrase, after a re-lock and for a second change; other slots keep working; delays for wrong ones and for repeated changes; locked error |
| 2026-12-21 | In-vault camera. No change to algorithms, keys or file formats: photos and videos go through the existing import. The sealed `settings` record gains `camera_keeps_location` (defaults to no). `VaultStore::set_thumbnail` replaces a thumbnail blob. A recording is imported while it is made, and must end with an explicit marker, so a cut-off one is never stored as complete | `core/src/store/tests.rs`: setting is sealed, survives a restart, locked errors, old records still load; thumbnail replaced without leftovers, bad image, locked. `core/src/media/`: location removed in both byte orders, unparseable Exif and XMP blanked; every MP4 sample found through the index. `app/rust/src/recording.rs`: read back in full, dropped, empty and locked recordings leave nothing |
| 2026-12-22 | Encrypted backup and restore. New backup head format v1: a copy of the vault header and a manifest in encrypted file format v1 under MK, bound to vault id, generation and key slots. `VaultHeader::for_backup` leaves out the platform slot and, unless the user allows it, replaces the salt and passphrase slot with random bytes. The sealed `settings` record gains `backup_passphrase` (defaults to no). `secure_delete` renames before overwriting. No change to algorithms, keys, KDF parameters or existing formats | `core/tests/backup_restore.rs`: back up, wipe, restore, every file byte for byte. `core/src/backup/tests.rs`: head round trip, wrong key, tampering, truncation, head under another name, exchanged key slots; PIN refused by default; incremental, interrupted and stale runs; other phone, rollback, damaged vault; damaged, missing and swapped blobs on restore; no plaintext or names in the storage |
| 2026-12-22 | Decoy vault and size padding. No change to algorithms, keys, KDF parameters or formats. Content, thumbnails and the backup manifest are padded with zeros or spaces before encryption, records with spaces. The sealed item record gains `thumbnail_size` and the sealed `settings` record gains `decoy`. `create_decoy` needs `verify_passphrase`, counts for the change delays and removes the platform slot; `enroll_platform_key` is refused in a vault that has a decoy. `remove_decoy` overwrites the key slots first. With several vaults, loading after unlock takes at least 0.5 s | `core/src/store/decoy_tests.rs`: neither vault sees the other's items, albums or search results, even by id; nothing in the decoy differs from a vault without one; delays; biometrics; removal with and without a backup; load time; same file sizes in both vaults; content of every size around the steps reads back exactly; unpadded items still read, too short ones fail. `core/src/store/padding.rs` unit tests. Existing tampering, truncation and wrong-key tests cover padded files |
| 2026-12-22 | Documents. No change to algorithms, keys, KDF parameters or formats. Each page of a document is another encrypted blob, padded and bound to its vault and blob id like the others. The sealed item record gains `pages` (blob, size, text) and the document fields `holder`, `number` and `issue_date`. Backup, restore, delete and the clean-up at unlock cover page blobs | `core/src/store/document_tests.rs`: pages, text and fields read back after a restart, nothing of them on disk in plaintext; tampered, truncated and swapped page blobs fail, as does another vault; older records still load; delete and failed imports leave no page behind; locked errors. `core/src/store/decoy_tests.rs`: documents stay in their vault. `core/src/backup/tests.rs`, `core/tests/backup_restore.rs`: documents back up and restore byte for byte, a damaged page counts. `app/rust/src/documents.rs`: locking wipes an unsaved scan and stops reading |
| 2026-12-22 | Recognised documents. No change to algorithms, keys, KDF parameters or formats. The document fields in the sealed item record gain `nationality`, `birth_date`, `date_questions` and `unchecked`, and each page gains `boxes`. All are missing in older records, which means empty; pages without `boxes` are read again. The search index no longer has a document's full number or machine-readable lines | `core/src/store/document_tests.rs`: the new fields and boxes read back after a restart, older records still load, what the user entered stays, a printed number is only found by its last 4 characters. `core/src/store/search.rs`: numbers with other spacing, misread or short. `core/tests/backup_restore.rs`: backed up and restored with the rest. Existing tampering, truncation and wrong-key tests cover the record, whose encryption is the same |
| 2026-12-22 | Reminders and the widget. New file outside the vault, `expiry.v1`, only while the user has one of them on: expiry days, and names if chosen, under an AES-256-GCM key made in the Android Keystore (random 12-byte nonce from the Keystore, fixed AAD, padded). It can't use the vault's keys, because it is needed while locked. The sealed `settings` record gains `expiry`, which `create_decoy` turns off and `set_expiry_settings` refuses to turn on in a vault that has a decoy. No change to the vault's algorithms, keys or formats | `ExpiryFileTest` (JVM, not `/core`, since the key is Android's): round trip, wrong key, a changed byte, truncation, no plaintext, new nonce for each write, same size for a few documents, delete drops the key. The Keystore itself needs an on-device check. `core/src/store/decoy_tests.rs`, `document_tests.rs`: off in a vault with a decoy, limits, survives a lock, older records load |
| 2026-12-23 | Security review (`docs/security-review.md`). `enroll_platform_key` and `renew_recovery_phrase` now need `verify_passphrase` first, once per change, except while a new vault is being set up (opened with its passphrase, phrase not confirmed before that). Argon2's working memory is supplied by us and wiped. Typed recovery words are normalised in one wiped buffer. No change to algorithms, keys, KDF parameters or formats | `core/src/store/tests.rs`: allowed once in setup, refused when only unlocked (passphrase or platform key), after a wrong passphrase, for a second change and after a re-lock; the slots stay as they were. `core/src/kdf.rs`: same keys as with the library's own memory. The existing slot tests cover wrong key, tampering, truncation and associated data, which are the same |
| 2026-12-23 | Unlock patterns are drawn on a 5x5 grid and passed to the existing passphrase slot as `pattern5:<dots>`. The old `pattern:<dots>` form of the 3x3 grid still opens vaults that have it. No change to algorithms, parameters or file formats | `core/src/strength.rs`: length, drawable (checked against an independent count), common shapes at any size and in every direction, old form refused for new patterns. `core/src/store/tests.rs`: both forms open only with the same dots in the same order, and not as each other. `app/test/features/unlock/unlock_flow_test.dart`, `change_secret_test.dart`: an old pattern unlocks and can be changed |
| 2026-12-23 | A new recovery phrase replaces the old one only in `confirm_recovery_phrase`, no longer in `renew_recovery_phrase`; until then it is only in memory, zeroized on lock, on `cancel_recovery_phrase` and when replaced. `VaultHeader::set_recovery_phrase` takes the phrase instead of making it. Added `RecoveryPhrase::unknown_words` (positions only). `verify_passphrase` is needed as before. No change to algorithms, keys, KDF parameters or formats | `core/src/store/tests.rs`: the old phrase works until the new one is confirmed, also after a lock or cancel; only the last one shown counts; a failed header write keeps the old one and can be retried; a passphrase change in between; locked errors. `core/src/store/device_tests.rs`: new words open a vault without the phone's hardware key, and the PIN keeps needing it. `core/src/store/decoy_tests.rs`: each vault's phrase stays its own, and a decoy asks nothing after stopping halfway. `core/src/backup/tests.rs`: old words open the stored backup until the next run, then only the new ones. `core/src/vault.rs`: wrong master key, tampered slot, other slots stay. `core/src/recovery.rs`: every unknown position |
| 2026-12-23 | **Vault header v2: the passphrase slot also needs a key in the phone's secure hardware** (R3). The slot is sealed twice with the existing sealed format: under the Argon2id key, then under HMAC-SHA256 of that key by a non-exportable Android Keystore key. v1 stays readable, is used in backups and where there is no such key, and is replaced at the next correct passphrase. The sealed `settings` record gains `backup_slot`. `set_backup_passphrase` became `allow_backup_passphrase`, which needs the current passphrase, and `forbid_backup_passphrase`. No change to Argon2id's parameters, to the other slots or to the backup format | `core/src/vault.rs`: round trip, wrong passphrase, wrong, missing and broken device key, every byte tampered, every truncation, v2 passed off as v1, wrong associated data, neither key enough alone, backups never need the device. `core/src/device_key.rs`: unreliable keys refused. `core/src/store/device_tests.rs`: vaults from before (one made by that version) change over once, stay usable if that fails or stops, lost key and recovery, delays, two vaults. `core/src/backup/tests.rs`: PIN-opened backups on another phone, after a PIN change, and from before. `app/integration_test/security_test.dart`: a new and an old vault with the real Keystore |
| 2026-12-29 | Platform key on iOS (`BiometricVault.swift`): the random 32-byte key is a Keychain item (`WhenPasscodeSetThisDeviceOnly`, `.biometryCurrentSet`, never synchronised), so iOS only releases it after Face ID or Touch ID, and not once faces or fingers change. It goes Swift → Rust through `ios.rs`, never through Dart. The Keychain hands it over as `Data`, which can't be wiped for sure. A key left by an earlier installation is deleted at first start. No change to the platform slot, algorithms or file formats | The slot: existing tests in `core/src/store/tests.rs` and `app/rust/src/platform.rs`. `app/rust/src/ios.rs`: the entry points. The Keychain part needs a check by hand |
| 2026-12-29 | **The passphrase slot is bound to the phone on iOS too** (R3, `HardwareKey.swift`): instead of an HMAC, X9.63 key derivation with SHA-256 from an ECDH secret of two P-256 keys in the Secure Enclave, with the Argon2id key as shared info, all by Apple's Security framework. Vaults made on iOS before (header v1) change over at the next correct passphrase. No change to Argon2id's parameters, the slots, the header format or Android | The slot, wrong, missing and broken keys, tampering and changing over: existing tests in `core/src/vault.rs`, `core/src/device_key.rs` and `core/src/store/device_tests.rs`. `app/rust/src/ios.rs`: a lost key, a failing one, and an answer that must not be used. `app/integration_test/security_test.dart` in the simulator: a new and an old vault. By hand in the simulator: after a restart, a wrong PIN, and the keys deleted. Not yet on an iPhone |
