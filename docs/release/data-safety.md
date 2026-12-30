# Google Play: Data safety answers (draft)

For Play Console, "Policy and programs > App content". Written from the code as of version 0.9.0, against [Google's rules](https://support.google.com/googleplay/android-developer/answer/10787469?hl=en) as read on 2026-12-23. Akshainie Limited, as the owner of the Play account, is responsible for the answers, so read them before sending. Go through the last section again before every release.

## The form

| Question | Answer |
|---|---|
| Does your app collect or share any of the required user data types? | **No** |
| Is all of the user data collected by your app encrypted in transit? | Not asked after "No". (It would be yes: the only traffic is HTTPS) |
| Do you provide a way for users to request that their data is deleted? | Not asked after "No". Users can delete the backup in the app |
| Account creation | The app has no accounts |
| Independent security review | No. Only claim one after it was done |

The listing then says "No data collected" and "No data shared with third parties". A privacy policy is still required.

## Why "No" is right

Google's definition: "collect" means transmitting data from the app off the user's device. This is everything that leaves the phone:

| What leaves | When | Why it isn't collected or shared, in Google's terms |
|---|---|---|
| Backup to the user's own Google Drive | Only after the user turns it on | Encrypted end to end: only the user has the key. Google's rules exempt data that nobody but sender and recipient can read, "including the developer". Google Drive does see random file ids, sizes and times, and which account it is. None of that goes to us |
| Permission for Google Drive | When backup is turned on, or for a restore | Google Play services asks the user. The app gets a token that is only good for its own hidden folder, not a name or address |
| Buying Pro | When a vault is first opened after an install, so that an earlier purchase comes back, and when the user opens the paywall. Then at most about once a day while they have Pro | Google Play handles it. The app never sees payment details, and passes on nothing it learns |
| A copy of a document, or an export | When the user does it, after a warning | The user hands it to an app they chose. Google exempts transfers that a user starts and expects |
| Crash reports | When the user shares them | The same. They are off by default, hold nothing from the vault, and the app never sends them itself |

Everything else stays on the phone: photos, documents, text recognition, search, reminders and location. Location is only read if the user turns "keep location" on in the camera, and ends up inside the encrypted photo.

**Two points to think about before you confirm:**

1. **Purchase history.** Google tells developers to consider it. Our reading: the app asks Google Play what the user owns and keeps the answer on the phone, so nothing is transmitted by us. The cautious alternative is to declare "Purchase history: collected, for app functionality". It costs the "No data collected" badge.
2. **Crash reports by email.** Someone who mails you a report gives you their address and what is in the report. That is ordinary email, not collection by the app, but the privacy policy covers it.

Neither Google library has been inspected: `play-services-auth` and the billing library are closed source. [Google's list of libraries that collect nothing](https://developers.google.com/android/guides/play-data-disclosure) names the shared parts of Play services, but not `play-services-auth`. The billing library's usage reports are cut off (`docs/architecture.md`, "What the store learns").

## Other declarations

| Declaration | Answer |
|---|---|
| Privacy policy | The public address of the final `docs/privacy-policy.md`. Google also wants it **inside the app**: it is in the menu, under "Privacy policy" |
| Developer | Akshainie Limited, with an organization account |
| Ads | No ads |
| Sign-in details (app access) | "All or some functionality is restricted". See the note for reviewers below |
| Content rating | Utility. No violence, sexual content, gambling or user interaction. Users can't publish anything to others |
| Target audience | 18 and over. Including children brings in the Families policy |
| Advertising ID | Not used. The release build doesn't have the `AD_ID` permission; `tool/release.sh` checks it |
| Photos and videos permission | Not requested. The app uses Android's photo picker |
| Location | Only while the camera is open, only if the user turns it on. No background location |
| Government, financial, health features | None. The app stores documents that the user scans; it isn't connected to any authority |

### Note for Google's reviewers

> The app has no accounts. On first start, choose any PIN with 6 digits, for example 492716, then write down the 24 recovery words: the app asks for all of them, in order. Everything can be used after that.
>
> Calculator disguise (Pro, off by default): the user can choose to show the app with a calculator icon. It is described in the store listing and in the app, only the user can turn it on, and it can be turned off again under "Calculator disguise". To open the vault while it is on, type the PIN and press =, or hold =.

Google's [Deceptive Behavior policy](https://support.google.com/googleplay/android-developer/answer/9888077) forbids hidden or undocumented features, and changes to icons without consent. That is why the disguise is in the listing, and why the app must never be published *as* a calculator.

## Check again before each release

- [ ] `app/test/no_network_test.dart` and `scan/tests/no_network.rs` pass unchanged. If their lists were loosened, this page is out of date.
- [ ] `app/tool/permissions.txt` is unchanged. `tool/release.sh` stops if the app asks for anything else.
- [ ] No new library that sends anything. Read its own Data safety page.
- [ ] Share links, once built, send data to our server. The answers change then.
