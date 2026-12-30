# Threat model

Status: v0.8. Review whenever a change touches keys, storage, unlock, backup or sharing. The requirements at the end are binding on later work.

The app is a private photo/video vault and document hub (scan, OCR, expiry reminders, redacted sharing) for Android and iOS. No accounts, no ads, no tracking. Content is encrypted on the device before it is stored, backed up or shared.

## Assets

| Asset | Includes | Why it matters |
|---|---|---|
| Media | Photos, videos, thumbnails, previews | The core private content |
| Documents | Scans, PDFs, OCR text, and what is recognised in it: names, numbers, nationality, dates | IDs, medical, financial and legal data |
| Metadata | Names, albums, tags, dates, sizes, item count, reminders | Can reveal as much as the content |
| Keys | Vault secret, master key, item keys, backup key, share-link keys | Unlock everything above |

## Assumptions

- The OS, its sandbox and the hardware keystore (Android Keystore/StrongBox, iOS Secure Enclave) work as documented.
- The audited crypto libraries we use are correct.
- The user's vault secret is not the device PIN and has not been told to the adversary.
- The source is public. Every adversary knows exactly how the app works, including that decoy vaults exist.

## Adversaries

### 1. Someone who picks up an unlocked phone

- **Defend:** a locked vault. With the vault locked, they see the app and nothing inside it. With the calculator disguise on, they see a working calculator.
- **Don't defend:** a vault that is open on screen when the phone is taken. They see whatever is open until auto-lock fires.
  - A safe copy that was just shared. It stays in memory for the app that gets it, also after the lock. There is no way to open it from this app again.
  - What the user lets out: a reminder says that some document expires, the widget how many do, and their names if the user turns that on. Whoever holds the phone can read it, and Android keeps past notifications in its history for a day.
- **How:** separate vault secret. Lock immediately on backgrounding and after a short idle timeout. A system picker or question that the app opened delays that by at most 2 minutes, because the app can't tell whether the user is still on it. Keys are zeroized on lock. App-switcher snapshots are hidden (`FLAG_SECURE`, iOS snapshot blur). Notifications are generic ("A document expires in 30 days", on iOS not even the number of days), and never say which one or what kind. The widget shows nothing about the vault until the user chooses so inside it. Changing the PIN, pattern or passphrase, turning on biometric unlock and getting a new recovery phrase need the current one first, so someone holding an open vault can't replace it or add a way in for later.

### 2. A partner or family member who knows the device PIN

- **Defend:** vault contents, even with full device access, as long as they don't know the vault secret.
- **Don't defend:**
  - The fact that the app is installed, even with the calculator disguise (see 5), or deletion of the app and its data (availability).
  - Stalkerware they install, or an observed or guessed vault secret. An unlock pattern is the easiest to see over a shoulder or read from smudges on the screen.
  - Biometric unlock with their own enrolled fingerprint or face.
- **How:** the vault secret is never the device PIN and the app refuses to reuse it where it can tell. Biometric unlock is opt-in, needs the vault secret to turn on, warns about shared enrolments, and its key is invalidated when a new biometric is enrolled. Failed attempts are shown to the user on the next unlock, and after 5 in a row the app makes them wait, up to an hour. Someone who can change the phone's clock can skip the wait.
- **Limit:** biometric unlock opens whichever vault it was enabled from. Someone who can force your finger opens that vault, not a decoy. The enable screen says so. A vault that has a decoy can't have biometric unlock, but the decoy can.

### 3. A thief with a locked phone

- **Defend:** all content and metadata, beyond the OS file-based encryption.
- **Don't defend:** getting the device or its data back. That needs a backup.
- **How:** two layers: OS encryption plus our encryption. The vault key is derived with a memory-hard KDF and, where available, bound to a hardware-backed key, so guessing must happen on the device at the speed of its secure hardware.

### 4. Someone with forensic tools

Full filesystem extraction, possibly of a phone unlocked at OS level.

- **Defend:** content and metadata of a locked vault. No plaintext, names or thumbnails on disk.
- **Don't defend:**
  - That the app is installed, how large the store is, how many vaults it holds, roughly how large each file is (to within 1/8), and when it was modified.
  - Keys in RAM if the vault was open when the phone was seized.
  - A weak vault secret: guessing needs a key in the phone's secure hardware, so a copy of the files alone is not enough. Offline guessing still works, in days for a 6-digit PIN or an unlock pattern, on vaults not opened with their PIN or pattern since that was added, and on a copy made before. There are more patterns than 6-digit PINs, but people draw only a small part of them, and those made on the old 3x3 grid are fewer. Someone who can run code as this app on the phone, for example after rooting it, can guess there without the app's delays. On iOS they could even take what they need along and guess elsewhere (`architecture.md`, "The device key"). How long a PIN lasts then depends on the phone. The app says a passphrase protects far better.
  - The number of recent wrong unlock attempts and the time of the last one.
  - Whether backup is on, and when the last one was.
  - With crash reports on, the days on which the app crashed and where in its code. Nothing about the content.
  - **When documents expire, if reminders or the widget are on**, and their names if the widget shows names. Both work while the vault is locked, so the vault's key can't protect them. They are encrypted with a key in the Android Keystore that never leaves the phone: a copy of the files is of no use, but someone who can run code as this app on the phone can read them. Turning both off deletes the data and the key.
  - **On an iPhone, the days on which to remind, not encrypted.** iOS doesn't run an app every day, so it gets the reminders in advance and keeps them in a file of its own. Someone who can read the phone's system files sees the days and the app's name. They can work out when something expires, because reminders come a fixed number of days before. iOS isn't told which document, what kind, how many or how many days are left, and all reminders have the same text. This is weaker than on Android. It is off until the user turns it on, the app says so there, and turning it off deletes them. iOS still keeps when the last one came.
  - The existence of a decoy or hidden vault (see 5).
- **How:** encrypt before write; random ids on disk; no plaintext temp files or caches; zeroize keys; Argon2id with documented parameters.
- **Originals:** importing copies. Until the user deletes the original from the gallery, it is still there unencrypted. After deleting, flash storage, a cloud photo library or a backup may still have it. The app offers the deletion but can't guarantee it.
- **In-vault camera:** what it captures never reaches the gallery, so there is no original to delete. Where a photo was taken is left out unless the user turns that on; then it is inside the encrypted photo, and in any copy they export.
- **Scanner:** photos of a document stay in memory until it is saved, and reach neither the gallery nor a file. Text is read on the phone and only stored encrypted. A PDF or photo that was imported still has its original on the phone.
- **Safe copies:** made and shared from memory, never written to a file by this app. The app that gets one can store it anywhere. A shared copy stays in memory until 10 minutes after it was last read, even though the vault is locked. It holds only what the user chose to hand out.
- **Memory while unlocked:** decrypted thumbnails and photos on screen, and a new recovery phrase until the user has typed its words back, are held in Dart memory, which cannot be zeroized. The camera's live picture and the last moments of a recording are also in the camera and encoder memory of Android or iOS. They are released on lock but may linger in freed memory. This is within "keys in RAM if the vault was open" above.

### 5. A coercer forcing an unlock

- **Defend:** casual coercion only, such as an abusive partner or a quick check at a border.
  - A decoy vault opens with a second secret and shows content the user chose. Neither vault can read, list or search the other.
  - Both open from the same screen, in the same way and in about the same time. Nothing shown inside the decoy says that there is another vault, or that it is a decoy.
  - The calculator disguise hides the app from someone who glances at the home screen, the recent apps or the opened app. In recent apps, only until they tap the card's icon (see below).
- **Don't defend:**
  - Anyone who knows the feature exists, which anyone can learn from the public source.
  - Forensic analysis. The number of vaults, their size, write patterns and app state show that more data exists than the decoy explains. Padding only keeps single files from being matched.
  - Someone who suspects a decoy and looks for signs: an empty or implausible one, few recent items, or an unlock that takes one key derivation longer than on a phone with a single vault.
  - Someone inside the decoy who guesses the real PIN. Choosing it as a new PIN is refused, which confirms the guess. The delays are those of the unlock screen.
  - Anyone who can see the backup account, if both vaults are backed up (see 6).
  - Reminders in the decoy, if notifications were allowed from the real vault before: Android doesn't ask again.
  - A reminder of the real vault from before the decoy was made. It is taken back, but Android's notification history has it for a day.
  - Turning on backup in the decoy, if the real vault is backed up already: Google doesn't ask for permission again, which someone may notice.
  - **The disguise, on a closer look.** Android's app settings, the app store and its install history show the real name and icon. The menu that opens when someone taps the calculator's icon in recent apps shows the real name, and TalkBack reads the real name out there. So do permissions a calculator doesn't need, and its screenshots are black. The app's list of notification settings names "Reminders" once one was shown. Holding `=` shows the unlock screen. The PIN is readable on the calculator's display while it is typed.
  - Repeated or physical coercion. We do not claim deniability.
- **Reminders and the widget** would give away the vault they are about, if the vault that someone is shown doesn't have those documents. So a vault that has a decoy can't have them, and making a decoy turns them off. The decoy can have its own. While the app is disguised there are neither, because Android puts the app's real name on both.
- **How:** the decoy has its own keys and looks the same in the UI. A quick lock gesture closes the vault. The app and its docs never call decoys undetectable, and the screens that set up a decoy and the disguise state these limits.

### 6. A compromised backup account (Google)

- **Defend:** content and metadata in backups. The attacker gets ciphertext only.
- **Don't defend:**
  - Deleting backups.
  - Backup size and timing.
  - The number of items, roughly, and how many vaults are backed up in the account. With backup on for both a real and a decoy vault, that shows there are two.
  - Restoring an older backup to roll back the vault. The phone that made the backup notices and says so. **A new phone can't:** it only shows the backup's date before restoring.
  - A PIN or pattern, if the user lets it open the backup. Whoever copies the backup can guess it in days, with no waiting time. This is off by default and the app warns first.
  - Copies made earlier. After turning backup off, changing a secret or getting new recovery words, the provider or an attacker may still hold an old backup that opens with the old secret.
- **How:** backups contain only the encrypted store. By default only the 24 recovery words (256 random bits) open them, and the words are never in the backup. An authenticated manifest, bound to a generation number, detects swapped, damaged and missing files. Every file is decrypted once to check it before a restore is accepted.
- **Google Play services** hands out the permission for Google Drive. It is Google's own app, and learns that this app uses Drive. The app itself doesn't learn who the user is. On an iPhone the user signs in on Google's own page, and the app keeps the permission in the Keychain. It is only good for the app's hidden folder, whose files are encrypted.

### 7. A malicious server for share links

The share service is the only server we run, and it has no accounts.

- **Defend:** the contents of shared items. The server stores ciphertext only.
- **Don't defend:**
  - IP addresses, sizes and timing of uploads and downloads.
  - Ignoring expiry or deletion.
  - Anyone who gets the full link.
  - **A web viewer served by that same server:** it could be changed to steal the key from the link.
- **How:**
  - Encryption happens on the device, with a fresh key per share. The key sits in the URL fragment (`#…`), which browsers do not send to the server.
  - Expiry is also enforced in the encrypted payload, so honest clients refuse expired shares.
  - An optional passphrase on the link.
  - Opening shares in the app is preferred. Any web viewer is static, versioned, hosted separately from the upload API and pinned with Subresource Integrity, and the doc states its residual risk.
  - Redaction re-renders the page so hidden text, layers, EXIF and the OCR layer are removed, not just covered. This is built: see "Safe copies" in `architecture.md`.

## Out of scope

- Rooted or jailbroken devices.
- Malware with OS privileges or accessibility-service abuse.
- Attacks on the secure element hardware.
- A compromised OS or update channel.
- Side channels such as power or EM.
- A user who willingly hands over the vault secret.
- Legal compulsion beyond what a decoy offers.

For these we make a best effort only: short key lifetime and zeroization.

Also in scope, though not listed above:
- **Other apps on the device:** nothing goes in shared storage unless the user exports it, and secrets never go on the clipboard. Other apps can start this one, but not on a screen of their choice. An app that gets a safe copy can read that copy and nothing else, but learns which app it came from, also while that is disguised as a calculator.
- **Network observers:** the only traffic is share-link ciphertext and, if the user turns it on, backup to Google Drive, both over HTTPS. Observers can see when and how much is backed up.
- **Supply chain:** pinned lockfiles, minimal dependencies and audited crypto.

## Security requirements

Every later change must meet these. A change that cannot meet one must say so and update this document first.

1. **R1 Encrypt before write.** No plaintext on disk, including temp files, thumbnails, caches, camera or scan output and OCR text.
   - Video plays from memory, a chunk at a time; no decrypted file is written.
   - The in-vault camera encrypts photos and videos as they are captured. `architecture.md` lists where they are in memory, and for how long.
   - Scans stay in memory until they are encrypted. PDFs are drawn in memory.
   - Files are opened in the app, from memory. On Android, PDFs are drawn in a process that can't reach the vault. iOS doesn't allow that, so there they are drawn in the app.
   - **Export is the user's choice to leave the vault:** it writes an unencrypted copy to the gallery or Downloads, after a warning that says so.
   - **Sharing a safe copy is too:** it hands an unencrypted copy to the app the user chooses, after the same kind of warning, from memory and without a file.
2. **R2 Metadata encrypted.** Names, albums, tags, dates, sizes where possible, and reminders. Use random ids on disk and generic notification text.
   - **Exception, off by default:** expiry dates for reminders and the widget, and names if the widget shows them, are encrypted with a Keystore key instead of the vault's (see 4). On iOS, the days to remind on are kept by the system, unencrypted. Nothing else may use this.
3. **R3 Separate vault secret.** Use a memory-hard KDF (Argon2id) plus a hardware-backed key where available, with parameters in `architecture.md`.
4. **R4 Biometrics opt-in.** Release keys only through the keystore with user authentication. Invalidate on new enrolment. Never make biometrics the only factor. Turning them on needs the vault secret.
5. **R5 Lock on background and idle.** (Idle is 60 seconds, or 5 minutes while the recovery phrase is being written down. It waits during imports, exports, recording and playback. Going to the background locks at once, except that a photo or video being captured is saved first, for at most 3 seconds.) Zeroize keys on lock. Use `FLAG_SECURE` or snapshot blur, no secrets on the clipboard, and no keyboard learning on secret fields.
6. **R6 Decoy vaults.** Use separate keys and the same UI. Whatever a vault shows must be the same in a decoy as in a vault that has none, including new settings that belong to the whole phone. What shows outside the app, such as reminders, must not be about a vault that has a decoy, nor show the app's name while it is disguised. Make no claims of undetectability in the app, store listing or docs.
7. **R7 Backups are ciphertext only.** The backup key is never in the backup. An authenticated, versioned manifest detects rollback on the phone that made the backup. A PIN, pattern or passphrase opens a backup only if the user allows it after a warning. The end-to-end restore test must pass before every release.
8. **R8 Share links.** Encrypt on the client with a per-share key in the URL fragment. The server holds ciphertext only and keeps no user accounts and minimal logs with short retention. Expiry goes inside the payload. Offer an optional link passphrase. Any web viewer is static and pinned with SRI.
9. **R9 Real redaction.** Redacted exports are re-rendered and stripped of EXIF, hidden layers and OCR text. What is blacked out is overwritten before the copy is encoded, and tests check the pixels of the finished file. The app must not claim to find everything that should be hidden: the user checks the finished copy.
10. **R10 No leaks.** Never log plaintext, keys or file names. Release builds print nothing, not even errors. The one exception is Android itself: if Kotlin or Java code crashes the app, Android writes the exception with its text to the phone's log, which only someone with a computer connected and debugging on, or a bug report, can read. So our Kotlin code puts nothing private in an exception. Crash reports are off by default, stay on the phone until the user shares them, and hold places in the code but never what an error said. No analytics, crash-reporting or ad SDKs, nor libraries that send usage data, such as ML Kit or RevenueCat. Buying Pro goes through the Play Store app and tells Google only that: no vault data or ids, and nothing before the user opens the paywall. No network access except the share service and, once the user turns it on or restores, their own backup storage (Google Drive).
11. **R11 Audited crypto only.** Never write our own primitives. Every crypto change needs unit tests and a change-log entry in `architecture.md`.
12. **R12 Honest UI.** Lock state is always visible. Show failed unlock attempts. Never imply protections from this out-of-scope list.
