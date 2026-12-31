# Google Play: store listing (draft)

English (United Kingdom), the only country at first. Each text is within Google's limit. Every claim is one the app keeps today; the table at the end says where.

## App name (30 characters at most)

> Vaultberry: Photo & ID Vault

28 characters. Before publishing, check "Vaultberry" in the UK trade mark register, classes 9 and 42. The name can be changed later, but reviews and links build on it, and the application id, `uk.co.emergys.vaultberry`, can never change.

## Short description (80 at most)

> Private photo vault and secure document scanner with passport expiry reminders.

79 characters. Alternative, 70 characters, that leads with the photos:

> Hide photos, videos and documents in an encrypted vault. No ads, ever.

## Full description (4,000 at most)

> Vaultberry is a photo vault and a secure document scanner in one app. It keeps private photos, videos, passports and other papers encrypted on your phone. There is no account to create, there are no ads, and we can't see what you store.
>
> HIDE PHOTOS AND VIDEOS
> • Import from your gallery, then choose to delete the originals
> • Sort them into albums and watch videos inside the vault
> • Take photos and videos with a camera that never saves to your gallery (Pro)
> • Export your files again whenever you like. That is always free
>
> SCAN AND FIND DOCUMENTS
> • Scan passports, ID cards, driving licences, insurance papers and receipts
> • The page is found and straightened, and its text is read on your phone, not on a server
> • Names, numbers and dates are filled in for you to check
> • Search the text on every page (Pro)
>
> KNOW BEFORE THEY EXPIRE
> • Get a reminder before a passport, visa or insurance runs out (Pro)
> • Notifications never say which document it is
> • A home screen widget can show how many expire soon (Pro)
>
> SHARE A SAFER COPY
> • Black out what the other side doesn't need. It is removed from the picture, not just covered (Pro)
> • Print the purpose across the page, such as "For tenancy application" (Pro)
>
> PRIVACY FOR EVERYDAY LIFE
> • Unlock with a PIN, pattern, passphrase, fingerprint or face
> • The vault locks when you leave the app
> • Screenshots are blocked, and the preview in recent apps is hidden
> • Calculator disguise: if you turn it on, the app shows a calculator icon and opens as a working calculator (Pro)
> • Decoy vault: a second PIN opens a separate vault (Pro)
>
> BACKUP THAT ONLY YOU CAN OPEN
> • Optional backup to your own Google Drive, encrypted before it leaves your phone
> • 24 recovery words restore it on a new phone
> • Backup and restore are free
>
> WHAT YOU SHOULD KNOW
> • We can't reset your PIN. If you lose both your PIN and your 24 words, nobody can open your vault, including us.
> • A long passphrase protects better than a PIN or a pattern.
> • The decoy and the disguise help against a quick look. They don't fool an expert who examines your phone. The phone's app settings still show the app's real name.
> • No app can protect an open vault, or a phone that has been hacked.
> • Text recognition works for Latin letters, and can make mistakes. Check the dates.
>
> FREE AND PRO
> Free: 75 photos, videos and files, 2 documents, fingerprint unlock, and encrypted backup.
> Pro: no limits, and everything marked Pro above. You pay once, there is no subscription.
>
> The app's source code is public, so anyone can check how it works.

## Search terms

Google reads the name and the descriptions; there is no keyword field. Repeating words breaks its [metadata policy](https://support.google.com/googleplay/android-developer/answer/9898842?hl=en), so each target appears once or twice, in a sentence.

| Target | Where |
|---|---|
| photo vault | Short description, first sentence |
| hide photos | First heading |
| secure document scanner | Short description, first sentence |
| passport expiry reminder | Short description ("passport expiry reminders"), third section |

## What we don't say

- "Unhackable", "100% secure", "military-grade", "undetectable", "plausible deniability", "best", "#1".
- "Audited". The app hasn't been audited. Some of the encryption libraries have.
- "Nobody can tell there is a second vault". The threat model says who can.
- "Zero knowledge". It means something else in cryptography.
- That a deleted original is gone. It may survive in a cloud photo library or on the phone's storage.
- Prices or discounts in the name, the icon or the screenshots. Google forbids it there.

## Claims and where they hold

| Claim | Basis |
|---|---|
| Encrypted on the phone, before storage and backup | `docs/architecture.md`, "Encrypted file format", "What is stored" |
| We can't see it, no account | No server of ours exists. `app/test/no_network_test.dart` |
| Camera never saves to the gallery | `integration_test/camera_test.dart` |
| Text read on the phone | `scan/tests/no_network.rs` |
| Notifications never say which document | `Expiry.kt`. The widget shows names only if the user chooses that |
| Removed, not just covered | `scan/src/redact.rs`; tests read the pixels of the finished file |
| Locks when you leave the app | `VaultLifecycleGuard`. A photo or video being captured is saved first (3 seconds at most), and a system screen that the app opened gets up to 2 minutes |
| Free limits, what is Pro | `features/entitlements/` |
| Source code is public | The GitHub repository. **Remove the sentence if it is made private** |

**Not proven on a real phone yet:** backup and restore with real Google Drive, fingerprint unlock, the camera, and buying Pro. Don't publish before the checklist's phone tests pass.

## Graphics still needed

| What | Size | Note |
|---|---|---|
| App icon | 512 × 512 PNG | Done: [`play-icon.png`](play-icon.png). Google rounds the corners itself. The app has the same picture as an adaptive icon |
| Feature graphic | 1024 × 500 PNG, no transparency | Draft: [`feature-graphic.png`](feature-graphic.png), in the colours of the icon |
| Phone screenshots | At least 2, better 4 to 8 | The app blocks screenshots, so they need a build without `FLAG_SECURE`, made only for this. Use made-up documents and photos you may publish. Show at least one of the calculator setting, so that the disguise is documented |

## Developer and contact

| Field | Value |
|---|---|
| Developer name | Akshainie Limited |
| Website | https://www.emergys.co.uk/ (Emergys is the company's trading name) |
| Email | info@akshainielimited.co.uk. Shown to the public |
| Phone | [public phone number]. Shown to the public. Enter it in Play Console only, not here: this repository is public |

Category: Tools or Productivity.
