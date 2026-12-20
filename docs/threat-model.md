# Threat model

Status: draft v0.1. Review whenever a feature touches keys, storage, backup or sharing.

## What we protect

| Asset | Why it matters |
|---|---|
| Photos and videos in the vault | The core private content |
| Documents, scans and OCR text | Often contain IDs, addresses, medical or financial data |
| Metadata: file names, dates, sizes, albums, tags, expiry dates, thumbnails | Can reveal as much as the content |
| Key material: master key, item keys, passphrase | Unlocks everything above |
| That a given item exists at all | Counting or sizing items can leak information |

## Who we defend against

| Adversary | Capability | In scope? |
|---|---|---|
| Thief or finder of a **locked** device | Physical access, can image storage | Yes: all content and metadata unreadable without the vault secret |
| Cloud backup provider (Google, Apple, other) | Reads every backed-up byte | Yes: backups hold ciphertext only |
| Other apps on the device | Shared storage, media scanner, clipboard, screenshots | Yes: nothing in shared storage, no clipboard of secrets, `FLAG_SECURE` / iOS snapshot blur |
| Network observer | Sees all traffic | Yes: the app makes no network calls with user data; no analytics or ad SDKs |
| Recipient of a shared (redacted) document | Gets the exported file | Yes: redaction must remove the underlying data, not just draw over it; export strips EXIF and metadata |
| Supply chain (malicious dependency) | Code runs in our process | Partly: minimal dependencies, pinned lockfiles, audited crypto only, dependency review in CI |
| Someone holding an **unlocked** device with the vault open | Full UI access | Limited: auto-lock on background and timeout |
| Rooted or jailbroken device, malware with OS privileges | Reads process memory | Out of scope (best effort: zeroize secrets, short key lifetime) |
| Coercion to unlock | Forces the user | Out of scope for v1 (decoy vault is a possible later feature) |

## Main risks and mitigations

1. **Plaintext leaking to disk.** Decrypt only into memory. No plaintext temp files, thumbnails or caches; any cache is encrypted. Camera capture and scanning write straight into the encrypted store.
2. **Leaks through logs and crash reports.** Never log plaintext, keys or file names. No third-party crash reporter. Errors carry no user data.
3. **Metadata leaks.** File names, albums, tags, dates and expiry reminders are encrypted. On-disk names are random ids. Notification text for expiry reminders stays generic (for example "A document needs attention").
4. **Weak passphrase.** Passphrase goes through a memory-hard KDF (planned: Argon2id). Optionally bound to a hardware-backed key (Android Keystore / StrongBox, iOS Secure Enclave), so offline guessing needs the device.
5. **Implementation bugs in crypto.** Only audited libraries, no home-made primitives, every crypto change has unit tests and an entry in `architecture.md`.
6. **Tampering and swapping ciphertexts.** AEAD with associated data that binds each blob to its item id and format version.
7. **Redaction that does not redact.** Redacted exports are re-rendered (rasterised) so hidden text and layers are gone; OCR text layer is not exported for redacted regions.
8. **Data left after delete.** Delete removes ciphertext and its wrapped key; deleting the item key makes any remaining copies (backups, flash wear levelling) unreadable.

## Open questions

- Argon2id parameters per device class, and whether the RustCrypto `argon2` crate meets the "audited only" rule or we need another implementation.
- Backup design: OS backup of the encrypted store vs. user-exported encrypted archive. How key recovery works without accounts.
- Whether OCR runs fully on-device on both platforms (it must; no cloud OCR).
- Biometric unlock: which keys it may release, and fallback rules.
