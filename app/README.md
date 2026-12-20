# app

Flutter client. See the root `CLAUDE.md` for commands and
`docs/architecture.md` for how it talks to `/core`.

Platform folders (`android/`, `ios/`) are not committed yet. Generate them once
with a Flutter SDK installed:

    flutter create --org <your.reverse.domain> --project-name vault --platforms=android,ios .
