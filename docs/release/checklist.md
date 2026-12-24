# Release checklist (Android)

Nothing goes to production while a box in "Before the first release" or "Every release" is open. Tests that need a phone can't be replaced by the emulator, which has no real camera, fingerprint sensor or security chip.

## Before the first release

### Decisions and accounts (the owner's)

- [x] **Application id:** `uk.co.emergys.vaultnest`, in `app/android/app/build.gradle.kts`. It can never change after the first upload.
- [ ] **Name** checked for trade marks.
- [ ] Play Console account for **Akshainie Limited**, of the type **Organization**. [Google asks for](https://support.google.com/googleplay/android-developer/answer/13628312?hl=en):
  - a **D-U-N-S number**. It is free from Dun & Bradstreet and can take up to 30 days. An existing company may already have one.
  - the legal name and address exactly as in the Dun & Bradstreet record. Check that they also match [Companies House](https://find-and-update.company-information.service.gov.uk/company/11327657), the privacy policy and the terms.
  - the company's website (https://www.emergys.co.uk/) and phone number, and a contact email address that is neither generic nor personal.
  - Google Play shows everyone the legal name, address, D-U-N-S number, and the developer email address and phone number.
  - Google states its rule about [a closed test](https://support.google.com/googleplay/android-developer/answer/14151465?hl=en) with at least 12 testers for 14 days in a row for personal accounts made after 13 November 2023. The page doesn't mention organization accounts, so check in Play Console that it asks for none.
- [ ] Prices for Pro.
- [ ] A lawyer has reviewed `docs/privacy-policy.md` and `docs/terms.md`, and the final texts have a public address.
- [x] The public support email address, info@akshainielimited.co.uk, receives mail. It is in the Play listing, the privacy policy and the terms.
- [ ] The public phone number, entered directly in Play Console. Don't write it in this repository.
- [ ] Export rules for apps with encryption, for the countries where it is offered.

### Still to build

- [ ] **The reviewed privacy policy in the app.** The page is there, but shows the draft. Put the final text in `docs/privacy-policy.md`, then run `cp ../docs/privacy-policy.md assets/privacy-policy.md` in `app/`. A test fails if the two differ, and `tool/release.sh` warns while it is the draft.
- [x] **The PIN change** (PIN needs a key from the phone's security chip) was tested on a real phone without StrongBox. See finding 1 in `docs/security-review.md`.
- [ ] **The same on a phone with StrongBox**, such as a Pixel: make a vault, restart the phone, and unlock. Note whether unlocking is slow.
- [ ] **A backup that the PIN opens:** turn it on, back up with a release build, restore on another phone or after a reinstall with the PIN, then unlock twice.

### Upload key, once

Google makes and keeps the key that signs what users install ([Play App Signing](https://support.google.com/googleplay/android-developer/answer/9842756)). You keep an *upload key*, which proves that a bundle comes from you. If it is lost, Google can replace it.

1. Make it, outside of the repository:

   ```bash
   keytool -genkeypair -v -keystore ~/vaultnest-upload.jks -alias upload \
     -keyalg RSA -keysize 4096 -validity 10000
   ```

2. Create `app/android/key.properties`. Git ignores it. **Never commit it or the key**, and don't paste them into a chat.

   ```properties
   storeFile=/home/you/vaultnest-upload.jks
   storePassword=…
   keyAlias=upload
   keyPassword=…
   ```

3. Keep a copy of the key and its password in a password manager.

### Google Cloud, for backup

Backup only works if the project knows the application id *and* the certificate that signed the app. There are three certificates, each with its own Android OAuth client:

- [ ] the debug key, for development
- [ ] the upload key, for builds installed directly
- [ ] **Google's app signing key**, for everyone who installs from Google Play. Its SHA-1 is in Play Console on the Play app signing page. On a current app that page can list more than one certificate: add every classical one. **Forgetting this breaks backup for all users, and only for them.**
- [ ] Consent screen set to "In production". While it says "Testing", only listed test users can turn backup on, and their permission runs out. The only scope is `drive.appdata`, which Google counts as [non-sensitive](https://developers.google.com/workspace/drive/api/guides/api-specific-auth). Showing a name or logo there needs [brand verification](https://developers.google.com/identity/protocols/oauth2/production-readiness/brand-verification), with a home page and privacy policy on a domain of yours.

### Play Console

- [ ] Store listing and graphics: `store-listing.md`
- [ ] Data safety and the other declarations: `data-safety.md`
- [ ] Subscription `pro` with the base plans `monthly` and `yearly`, the 7-day trial as an offer on `yearly`, and the one-time product `pro_lifetime`
- [ ] Licence testers, to buy without paying
- [ ] Countries

## Every release

### 1. Version

- [ ] Raise `version` in `app/pubspec.yaml`: `<name>+<code>`. The name is for people (`1.2.0`: fixes raise the last number, features the middle one). **The code goes up by at least 1 every time**, also for a test track.
- [ ] Every change since the last release that touches crypto has its entry in the crypto change log.
- [ ] `docs/security-review.md` has no open high or medium finding.
- [ ] Google's [required target API level](https://developer.android.com/google/play/requirements/target-sdk) is met. It is 36 since 31 August 2026, and Flutter 3.50 sets 36.

### 2. Build

- [ ] GitHub's checks pass on the commit.
- [ ] `cd app && tool/release.sh`. It needs `cargo install cargo-audit`, the upload key and no uncommitted changes. It runs:
  - **the backup and restore test** (`core/tests/backup_restore.rs`): back up, wipe, restore, compare every file byte for byte. **It must pass before every release.**
  - all Rust and Flutter tests, `cargo audit`, and the analyzer
  - the obfuscated, shrunk bundle
- [ ] Keep `app/build/release/<version>/` somewhere safe. Crash reports of that version can't be read without it.
- [ ] The script stops if `app/licences/libraries.txt`, which the "Licences" page shows, is out of date. Run `dart run tool/licences.dart` in `app/` and commit the file. A library from a new maker has to be added to that script first, with its licence.
- [ ] The script stops if the app has a permission that isn't in `app/tool/permissions.txt`. Explain a new one in `data-safety.md` and the privacy policy before you add it there.

### 3. On a real phone, with the build from Google Play's internal test track

Not a build from your computer: Google signs it again, and backup and purchases depend on that. Tick each with the phone and Android version.

**Update**
- [ ] Install the previous version, make a vault with photos and documents, update. It opens with its PIN, with the 24 words and with a fingerprint, and everything is there.

**Backup, with real Google Drive**
- [ ] Turn on backup, add photos, a video over 100 MB and documents, lock, wait until the app says it is done.
- [ ] On a second phone, or after deleting the app: restore with the 24 words. Open several photos, the video and a document.
- [ ] The same with "PIN can open the backup" on, restoring with the PIN.
- [ ] Interrupt a backup and a restore by turning Wi-Fi off. Both carry on.
- [ ] "Turn off and delete backup", then a restore finds nothing.

**Purchases**
- [ ] As a licence tester: monthly, yearly with the trial, and lifetime. Pro turns on each time.
- [ ] Cancel, let it run out: everything can still be opened and exported, and new Pro actions ask again.
- [ ] Delete and install the app: "Restore purchases" works.

**Camera, unlocking, screen**
- [ ] Photo and video with the in-vault camera, front and back. Nothing appears in the gallery.
- [ ] Scan a document. Text and dates are filled in.
- [ ] Turn on fingerprint unlock, lock, unlock. Add a new fingerprint in Android's settings: it no longer opens the vault, the PIN does.
- [ ] The vault locks when the app goes to the background. Recent apps shows no content. A screenshot is refused.
- [ ] Calculator disguise on, open with PIN and `=`, off again. The icon and name change each time. With themed icons on too (Android 13 or later).
- [ ] Real vault with 1,000 items and an empty decoy: both open in about the same time.
- [ ] A reminder for a document that expires today arrives.

**Crash reports**
- [ ] Turn them on. With the phone on a computer, run `adb shell am crash uk.co.emergys.vaultnest`, then open the app. The report is there, with nothing in it but the date, versions and places in the code.
- [ ] `adb logcat` shows nothing of ours while using the app. For that crash it shows "shell-induced crash", which is Android's doing (`docs/security-review.md`, 18).

### 4. Publish

- [ ] `data-safety.md` is still true: its last section.
- [ ] Release notes, in words that users understand.
- [ ] Closed test first, then production to 10%, then 50%, then everyone, with at least two days between and a look at Android vitals each time. A rollout can be stopped, but an installed update can't be taken back.
- [ ] Tag the commit: `git tag v<name>`.

## Reading a crash report

With the files kept for that version (`release/<version>/`), at its commit:

| Report says | How to read it |
|---|---|
| `Dart` | Save its lines to a file. `dart pub global activate native_stack_traces 0.7.3`, then `dart pub global run native_stack_traces:decode translate -d dart-symbols/app.android-arm64.symbols -i report.txt`. `flutter symbolize` in Flutter 3.50.4 can't read its own traces |
| `Kotlin` | `$ANDROID_HOME/cmdline-tools/latest/bin/retrace mapping.txt report.txt` |
| `Rust` | `cd app && dart run tool/find_panic.dart e40c292c:218` |
| `Native code, signal …` | Only that it happened. Play Console, "Android vitals", may have more |
