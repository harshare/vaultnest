# app

Flutter client. See the root `CLAUDE.md` for commands and
`docs/architecture.md` for how it talks to `/core`.

- `lib/`: Dart code; `lib/src/rust/` is generated bindings
- `rust/`: `vault_bridge` crate (Dart-facing API over `vault_core`)
- `rust_builder/`: cargokit plugin that compiles `rust/` during Flutter builds
- `integration_test/`: on-device tests, including the Dart -> Rust bridge check
