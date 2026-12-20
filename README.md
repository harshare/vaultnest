# Vault

Privacy-first encrypted photo/video vault and document hub for Android and iOS.
No accounts, no ads, no tracking. Everything is encrypted on device.

- `core/`: Rust crypto and encrypted storage
- `app/`: Flutter app (bridged to `core/` with flutter_rust_bridge)
- `docs/`: [threat model](docs/threat-model.md), [architecture](docs/architecture.md)

See [CLAUDE.md](CLAUDE.md) for build, test and lint commands and the security rules.
