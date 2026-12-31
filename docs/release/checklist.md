# Release checklist (Android)

Nothing goes to production while a box in "Before the first release" or "Every release" is open. Tests that need a phone can't be replaced by the emulator, which has no real camera, fingerprint sensor or security chip.

## Before the first release

### Decisions and accounts (the owner's)

- [x] **Application id:** `uk.co.emergys.vaultberry`, in `app/android/app/build.gradle.kts`. It can never change after the first upload.
- [x] **Name**, "Vaultberry", searched in the UK trade mark register on 30 December 2026. The closest mark is VAULT BOY, UK00918168692, in classes 9 and 41.
- [ ] A solicitor asked whether VAULT BOY is a reason not to launch under that name. Do this before the production release.
- [x] Play Console account for **Akshainie Limited**, of the type **Organization**, verified by Google. The company's name and address there have to stay the same as in the Dun & Bradstreet record, at [Companies House](https://find-and-update.company-information.service.gov.uk/company/11327657), and in the privacy policy and the terms.
- [ ] Play Console doesn't ask for a closed test before production. Google states its rule about [at least 12 testers for 14 days](https://support.google.com/googleplay/android-developer/answer/14151465?hl=en) only for new personal accounts.
- [x] Payments profile for the company, linked in Play Console. Selling Pro needs it.
- [x] Price for Pro: **£34.99**, paid once. The first release sells **only the one-time purchase**. Subscriptions come later, if at all: contracts made from 1 January 2027 fall under the [UK's subscription rules](https://assets.publishing.service.gov.uk/media/6acf97da2de3184ccf8b814e/subscription-contracts-rules-guidance.pdf), so the terms, the privacy policy and the reminders need work first.
- [ ] `docs/privacy-policy.md` and `docs/terms.md` are final, with nothing left in [square brackets], and have public pages on www.emergys.co.uk, not PDFs. No lawyer has reviewed them. A short paid review is recommended before the first sale, mainly of "Our responsibility" and refunds in the terms.
- [x] www.emergys.co.uk shows the company's name, that it is registered in England and Wales, its number and its registered office. [The law asks for that](https://www.legislation.gov.uk/uksi/2015/17) on every company website.
- [ ] **ICO data protection fee paid**, £52, before the production release. [The ICO's self-assessment](https://ico.org.uk/for-organisations/data-protection-fee/) says that the company must pay it.
- [x] [Trader status](https://support.google.com/googleplay/android-developer/answer/17594752) declared in Play Console.
- [ ] The link to the terms added for the app in Play Console, which Google asks of traders.
- [ ] Before 1 March 2027, when Google plans to make Google Play a marketplace in the UK: check in Google's new terms who the seller is, who handles refunds, and **who asks buyers to agree that they lose the 14-day right to cancel** and confirms it to them. If Google doesn't, [the law](https://www.legislation.gov.uk/uksi/2013/3134/regulation/37) lets them cancel, and the app has to ask. Then update "Who sells it" in the terms.
- [x] The public support email address, info@akshainielimited.co.uk, receives mail. It is in the Play listing, the privacy policy and the terms.
- [ ] The public phone number, entered directly in Play Console. Don't write it in this repository.
- [ ] Export rules for encryption: write down why the app meets the UK's [Cryptography Note](https://www.gov.uk/government/publications/notice-to-exporters-201807-guidance-on-the-cryptography-note/notice-to-exporters-201807-guidance-on-the-cryptography-note) for products sold to everyone, and answer Play Console's questions about it.

### Still to build

- [ ] **The final privacy policy in the app.** The page is there, but shows the draft. Put the final text in `docs/privacy-policy.md`, then run `cp ../docs/privacy-policy.md assets/privacy-policy.md` in `app/`. A test fails if the two differ, and `tool/release.sh` warns while it is the draft.
- [x] **The PIN change** (PIN needs a key from the phone's security chip) was tested on a real phone without StrongBox. See finding 1 in `docs/security-review.md`.
- [ ] **The same on a phone with StrongBox**, such as a Pixel: make a vault, restart the phone, and unlock. Note whether unlocking is slow.
- [ ] **A backup that the PIN opens:** turn it on, back up with a release build, restore on another phone or after a reinstall with the PIN, then unlock twice.

### Upload key, once

Google makes and keeps the key that signs what users install ([Play App Signing](https://support.google.com/googleplay/android-developer/answer/9842756)). You keep an *upload key*, which proves that a bundle comes from you. If it is lost, Google can replace it.

1. Run `cd app && tool/make_upload_key.sh`. It makes the key, `~/vaultberry-upload.jks`, with a random password that it writes to `app/android/key.properties`. Git ignores both. It prints the key's SHA-1 for Google Cloud, and never the password.
2. Keep a copy of both files in a password manager. **Never commit them**, and don't paste them into a chat.

### Google Cloud, for backup

Backup only works if the project knows the application id *and* the certificate that signed the app. There are three certificates, each with its own Android OAuth client:

- [ ] the debug key, for development
- [ ] the upload key, for builds installed directly
- [x] **Google's app signing key**, for everyone who installs from Google Play. Its SHA-1 is in Play Console on the Play app signing page. On a current app that page can list more than one certificate: add every classical one, the previous key too. **Forgetting this breaks backup for all users, and only for them.**
- [ ] Consent screen set to "In production". While it says "Testing", only listed test users can turn backup on, and their permission runs out: add each tester under "Audience > Test users". "Publish app" stays greyed out until the "Branding" page is complete. The only scope is `drive.appdata`, which Google counts as [non-sensitive](https://developers.google.com/workspace/drive/api/guides/api-specific-auth). Showing a name or logo there needs [brand verification](https://developers.google.com/identity/protocols/oauth2/production-readiness/brand-verification), with a home page and privacy policy on a domain of yours.

### First upload, to the internal test

[An internal test](https://support.google.com/googleplay/android-developer/answer/9845334?hl=en) works before the listing, the declarations and the public policy are done. Purchases and backup can only be tested this way.

1. Make the upload key (above) and the bundle: `cd app && tool/release.sh`.
2. In Play Console, create the app with the package name `uk.co.emergys.vaultberry`, as a free app. The package name can never change.
3. "Test and release > Testing > Internal testing": add the testers, upload `app-release.aab` and roll it out.
4. Add Google's signing certificates to Google Cloud (above). They exist only after the first upload.
5. Create and activate the product, and add the licence testers (below).
6. Install the app from the test's link, and go through "On a real phone" below.

Done on 30 December 2026 with 0.9.0+3: installing, a backup to Google Drive, buying Pro, and restoring every file after a reinstall all worked. The Pro badge next to Camera stayed after the reinstall, although the Pro page showed the purchase.

Done on 31 December 2026 with a later build, asked for as 0.9.0+5 (the tester didn't note the version): a new backup, and a restore after a reinstall, worked. The Pro badge no longer showed afterwards. Opening pictures, videos and sound inside the vault is still to be tested on a phone.

### Play Console

- [ ] Store listing and graphics: `store-listing.md`
- [ ] Data safety and the other declarations: `data-safety.md`
- [x] The one-time product `pro_lifetime`, with the purchase option `lifetime` (Buy), at £34.99 as the price that buyers in the UK see. No subscription in the first release
- [ ] Licence testers, to buy without paying: "Play apps settings > Monetization settings > License testing"
- [ ] Countries: **United Kingdom only** at first. Other countries need changes to the terms and the privacy policy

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
- [ ] As a licence tester: buy the one-time purchase. Pro turns on, and no subscription is offered.
- [ ] Refund it in Play Console: everything can still be opened and exported, and new Pro actions ask again.
- [ ] Play Console shows no more about an order than the privacy policy says under "Buying Pro".
- [ ] Delete and install the app, and restore the backup: Pro is on soon after the vault opens, without opening the Pro page. "Restore purchases" works too.

**Camera, unlocking, screen**
- [ ] Photo and video with the in-vault camera, front and back. Nothing appears in the gallery.
- [ ] Scan a document. Text and dates are filled in.
- [ ] Turn on fingerprint unlock, lock, unlock. Add a new fingerprint in Android's settings: it no longer opens the vault, the PIN does.
- [ ] The vault locks when the app goes to the background. Recent apps shows no content. A screenshot is refused.
- [ ] Calculator disguise on, open with PIN and `=`, off again. The icon and name change each time. With themed icons on too (Android 13 or later).
- [ ] Real vault with 1,000 items and an empty decoy: both open in about the same time.
- [ ] A reminder for a document that expires today arrives.

**Files**
- [ ] Import a PDF of several pages, a Word and an Excel file, a sound and a ZIP file into Files. Each opens, or says why it can't. Leave the app with the PDF open: it is locked on return.

**Crash reports**
- [ ] Turn them on. With the phone on a computer, run `adb shell am crash uk.co.emergys.vaultberry`, then open the app. The report is there, with nothing in it but the date, versions and places in the code.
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
