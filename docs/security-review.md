# Security review

Review of `/core`, `/scan`, `/app/rust` and `/app` on 2026-12-23, at commit dcb5cc7, by Claude (Prompt 16 of the plan). `threat-model.md` was the checklist, read as a hostile reviewer would. It is a review by an AI model of code that was also written with AI, so it doesn't replace an external audit. What such an audit should look at first is [at the end](#for-an-external-auditor).

**Result:** the one high finding is fixed and was tested on a phone. All six medium findings are fixed, with tests. No critical ones were found: nothing that lets someone without the vault's secret read a well-protected vault, and no misuse of the ciphers.

What was not done: no attack on a running app, no measurements on a phone, and no review of iOS, which isn't built yet.

## Findings

| # | Severity | Finding | Status |
|---|---|---|---|
| 1 | High | A PIN or pattern can be guessed from a copy of the files | Fixed |
| 2 | Medium | Android could copy the vault's files to a new phone | Fixed |
| 3 | Medium | Error and panic texts could reach the system log | Fixed |
| 4 | Medium | Someone holding an open vault could add their own way in | Fixed |
| 5 | Medium | An import could end in a vault opened later | Fixed |
| 6 | Medium | After an internal error, locking left the keys in memory | Fixed |
| 7 | Medium | Debug output of bridge types held names and recovery words | Fixed |
| 8 | Low | Argon2's working memory wasn't wiped | Fixed |
| 9 | Low | Typed recovery words left copies in memory | Fixed |
| 10 | Low | Other apps could ask for a screen of this one | Fixed |
| 11 | Low | The album name field offered autofill | Fixed |
| 12–18 | Low | See [Open, low](#open-low) | Open |
| 19 | Low | Release builds could break what Rust calls in Kotlin | Fixed |

### High

**1. A PIN or pattern can be guessed from a copy of the files (R3).** The key for the passphrase slot comes from the secret and a salt in the header, and nothing else. Someone who gets the app's files (forensic extraction, a rooted phone) can try every 6-digit PIN on their own computers. At 0.1 to 1 s a guess that takes from about a day to twelve days on one computer, and less on more. There were fewer patterns than that when this was found, on a grid of 3x3 dots; the 5x5 grid has more, but people draw only a small part of them. The delays in the app don't help, and a good passphrase does.

- The threat model already said so. It is still the weakest point of the design, because most people will choose a PIN.
- **Plan at the time:** mix a key into the derivation that only exists in the phone's Keystore, so that guessing needs the phone. This changes the header format, existing vaults have to be upgraded, and a mistake or a Keystore that loses its key would lock people out of their PIN (the recovery words would still work). So it gets its own change, and must not be merged before the upgrade was tested, also on a real phone.
- **Fix:** the passphrase slot also needs an HMAC key in the Android Keystore ("The device key" in `architecture.md`). Existing vaults are changed over at the next correct PIN. *Tests:* `core/src/store/device_tests.rs`, `core/src/vault.rs`, and with the real Keystore `app/integration_test/security_test.dart`.
- **Tested on a phone** (moto g73 5G, Android 14, hardware-backed keys but no StrongBox, 2026-12-23): a vault with a PIN from before opened twice after the update, with its photo and video. A new vault opened with its 24 words, and with its pattern after a restart. On an Android 16 emulator, vaults with a PIN and with patterns of both grids were changed over and also opened with their 24 words. **Not tested:** a phone with StrongBox, a restart after a vault was changed over, and a backup that the PIN opens.
- **What is left:** a backup that the user lets the PIN open, copies made before the change, and someone who can run code as the app on the phone itself. How fast a phone's Keystore answers, and so how long a PIN lasts against that, has to be measured.

### Medium

**2. Android could copy the vault's files to a new phone.** `allowBackup="false"` stops cloud backups. But [Android's documentation](https://developer.android.com/identity/data/autobackup) says that on some manufacturers' phones with Android 12 or later it doesn't stop a direct transfer to a new phone. That would have made a copy of the encrypted files, which finding 1 makes worth having.
*Fix:* `data_extraction_rules.xml` and `backup_rules.xml` exclude every kind of storage. *Test:* `app/test/no_leaks_test.dart`.

**3. Error and panic texts could reach the system log (R10).** The bridge's default setup switched on logging at the most detailed level, in release builds too. A panic in Rust crossed to Dart with its text, and Flutter prints exceptions that nobody catches. In the JNI functions, the text went into a Java exception. Panic texts can quote the string that was being worked on, such as a file name or a line of a document. No case was found where this happened.
*Fix:* Rust logs nothing and its panics are silent. `VaultRepository` replaces a panic by a plain "internal" error. JNI errors carry a fixed text. Release builds print no Flutter errors (`silence_logs.dart`). *Tests:* `no_leaks_test.dart` covers each of these except the JNI errors, for which it only checks that `jni`'s own policies aren't used, and it fails if code starts to log.

**4. Someone holding an open vault could add their own way in (R4).** Turning on biometric unlock only showed a warning. A partner whose finger is enrolled on the phone could pick it up while the vault was open, turn it on and come back whenever they liked. The core would also hand out a new recovery phrase to whoever had the vault open, although no screen offered that.
*Fix:* both now need the current PIN, pattern or passphrase first, once per change, like changing the PIN. The core enforces it. The only exception is the setup of a new vault, whose owner has just typed it. *Tests:* `core/src/store/tests.rs` (`a_new_way_in_needs_the_passphrase_again`), `app/test/biometric_flow_test.dart`.

**5. An import could end in a vault opened later (R6).** An import starts with slow work outside the vault, such as making a preview. If the vault locked meanwhile and another one was opened, the photo landed in that one: a private photo in the decoy, for example. Documents were already protected.
*Fix:* photos, videos and recordings carry the same session number as documents, taken when the user acts. It ends with the lock. *Test:* `app/rust/src/shared.rs` (`an_import_never_ends_in_a_vault_opened_later`).

**6. After an internal error, locking left the keys in memory (R5).** If any function panicked while it held the store, every later call failed, including the lock. The app showed the lock screen while the keys stayed in memory.
*Fix:* locking always drops the keys, and the store can be used again afterwards. *Test:* `shared.rs` (`locking_works_after_a_panic`).

**7. Debug output of bridge types held names and recovery words.** `CreatedVault`, `VaultItem` and others would print everything if anything ever formatted them, for example a failing test. Nothing did.
*Fix:* they print only their type, as in the core. *Test:* `api/vault.rs` (`debug_output_says_nothing`).

### Low, fixed

- **8. Argon2's 64 MiB of working memory** went back to the system unwiped, and the key follows from it. It is wiped now. The derived keys are the same (`kdf.rs`, `matches_the_library_with_its_own_memory`).
- **9. Typed recovery words** were split into separate strings that weren't wiped. They go into one wiped buffer now.
- **10. Flutter's deep links were on** by default, so another app could start this one on a screen of its choice. The lock screen still came first. They are off now.
- **11. The album name field** didn't refuse Android's autofill, which can send what it sees to the autofill service.

- **19. In release builds, Android's code shrinker could rename or drop what Rust calls by name.** Backup would have failed there, and the phone's key (finding 1) would silently not have been used. Found while fixing finding 1, by reading the build scripts. A release build with the fix used the phone's key on an emulator; a backup from one hasn't been tried. `app/android/app/proguard-rules.pro` keeps them, which `app/test/release_build_test.dart` checks.

### Open, low

- **12. A checked PIN counts until it is used or the vault locks.** Someone who confirms their PIN, changes their mind and hands over the open vault leaves one change allowed. The app doesn't show it: every screen asks again.
- **13. A biometric prompt that succeeds just after the app went to the background** could open the vault there. Android normally closes the prompt first. The change in PR 22 touches the same code, so this is better done after it.
- **14. Overlays.** Another app with permission to draw over others could cover the PIN screen. Android 12 and later block touches through such windows; older versions don't.
- **15. `VaultApi::import_file`** takes any path and nothing uses it. It can go when the bridge is next changed.
- **16. The timing floor for decoys** (0.5 s) may be too short for a very large vault on a slow phone. See below.
- **17. Release builds are signed with the debug key** and the application id is a placeholder. *Since fixed* in the release preparation: Gradle refuses to make a bundle for Google Play without the upload key.
- **18. If the app crashes in Kotlin or Java, Android writes the exception's text to the phone's log.** Found on the emulator after this review. Android does it before any handler that an app can set, so `Crashes.kt` only keeps the text out of our reports and Android's stored ones. Other apps can't read the log; someone with debugging on and a computer, or whoever gets a bug report, can. Our own code puts no names or content in exceptions, but one from Android could quote the address of a picked file. Catching everything on the main thread's loop and in every background thread could avoid it, but libraries have their own threads and it would be fragile, so we don't.

## What was checked

| Area | Result |
|---|---|
| Plaintext in logs | Finding 3. No logging calls in our Dart, Kotlin or Rust code |
| Temp files and caches | None hold plaintext. Media goes from stream to ciphertext. The path that CameraX is given is never created |
| Clipboard | Never used by the app. Secret fields allow no selection |
| Notifications and widget | Generic text. Expiry dates are encrypted with a Keystore key, as the threat model says |
| Thumbnails | Encrypted. None in Android's media store or caches. `FLAG_SECURE` is set before the first frame |
| Android backup | Finding 2 |
| Keys in Dart | None. The 24 words and typed secrets do pass through Dart, whose strings can't be wiped. The threat model says so |
| Keys crossing the bridge | The biometric key, from Kotlin to Rust, and since finding 1 was fixed the passphrase's key to the Keystore and its answer back. Wiped on both sides |
| Nonces | Random 24 bytes for XChaCha20-Poly1305, a fresh key per file for the streams. No reuse found |
| Associated data | Every ciphertext is bound to its vault, its id and its format version |
| Unauthenticated data | The header's KDF parameters are checked against limits before use. The wrong-attempt counter and the backup's state file aren't authenticated and protect nothing against someone who can write files |
| KDF | Argon2id with 64 MiB and 3 passes, above OWASP's minimum. Weaker headers are refused |

### Timing of real and decoy unlock

Every vault is tried on every unlock, in the same order, with no early exit. Then loading is stretched to 0.5 s. Measured with a release build on a 4-core server, two vaults, 7 runs each:

| Vault | Median | Range |
|---|---|---|
| Real, 10,000 items with 300 words each | 745 ms | 727–789 ms |
| Decoy, empty | 724 ms | 719–775 ms |

The 21 ms between the medians is within the spread of the runs, though 7 runs are too few to rule out a small difference. Loading itself took 131 ms for the large vault. A phone that is four times slower would pass the 0.5 s, and the large vault would then open visibly later. **This has to be measured on a phone.** Someone with a stopwatch can tell that there is more than one vault, because each adds one key derivation. The threat model says so.

### Dependencies

- **Rust:** `cargo audit` found no known vulnerabilities in `core`, `scan` or `app/rust` (advisory database of 2026-12-22). CI doesn't run it; `app/tool/release.sh` does.
- **Flutter:** 63 packages from pub.dev, most of them only for development. Their Dart and Android sources were searched for network and tracking code. Matches were in Flutter itself (`Image.network`, which the app doesn't use and a test forbids), in development tools and in comments. No tracking code.
- **Android:** two Google libraries can cause traffic, and neither opens a connection for us. Play services hands out the permission for Google Drive, and only for backup. The billing library talks to the Play Store app. Its usage reports are cut off in the manifest, which a test checks. These two are closed source and were not inspected.

## For an external auditor

In this order:

1. **Key hierarchy and header** (`core/src/vault.rs`, `keys.rs`, `kdf.rs`): slots, the key check, and the device key (`device_key.rs`, `HardwareKey.kt`), including the upgrade of old vaults and what happens when the Keystore loses its key.
2. **File format** (`core/src/file.rs`): the use of STREAM, random access for video (`ChunkReader`), truncation and the padding.
3. **Master key lifetime.** It never changes. An old copy of the header still opens with the old PIN, and the key from it opens everything added since. Is that acceptable, or does changing the PIN after a suspected leak need a new master key?
4. **Rollback and deletion.** Someone who can write to the app's files can remove records or put old ones back, and the vault doesn't notice. Only the backup detects this, and only on the phone that made it.
5. **Backup and restore** (`core/src/backup/`): the manifest, generations, what a malicious storage provider can do, and what a restore accepts.
6. **The decoy** (`core/src/store/decoy.rs`, "The decoy" in `architecture.md`): anything that differs between a decoy and an ordinary vault, on screen, in time or in the files.
7. **The JNI boundary** (`app/rust/src/android.rs`, `platform.rs`) and `BiometricVault.kt`: the biometric key's path, Keystore flags and invalidation.
8. **Decoders for untrusted input:** `image` and the page finder and text models (`scan`) run in the app's process, with the open vault. So do the reader of Office files (`scan/src/office/`, in safe Rust), Android's image decoder, and Android's PDF renderer when a PDF is imported as a document. A flaw in one could reach the keys. PDFs that are opened from Files are drawn in an isolated process (`PdfService.kt`): check that it can reach nothing else. Would the same be worth it for the others?
9. **Memory:** what is left after a lock. Dart strings, Flutter's image cache, the bridge's buffers and Android's camera buffers can't be wiped by us.
10. **CameraX's internal hook** (`VaultMuxer.kt`): that no version in use writes a file.
11. **Redaction** (`scan/src/redact.rs`): that nothing under the black areas survives in the finished file.
