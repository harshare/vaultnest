#!/usr/bin/env bash
# Checks everything that can be checked without a phone, then builds the
# bundle for Google Play. The rest is in docs/release/checklist.md.
#
#   tool/release.sh               the checks and the bundle
#   tool/release.sh --apk         no checks, an APK to try on a phone. Works
#                                 without the upload key.
set -euo pipefail
cd "$(dirname "$0")/.."

version=$(sed -n 's/^version: //p' pubspec.yaml)
out="build/release/$version"
kind=${1:-bundle}

if [[ $kind != --apk ]]; then
  if [[ -n $(git status --porcelain) ]]; then
    echo "There are changes that aren't committed." >&2
    exit 1
  fi
  if [[ ! -f android/key.properties ]]; then
    echo "android/key.properties is missing: see docs/release/checklist.md." >&2
    exit 1
  fi
  if [[ -e $out ]]; then
    echo "$out exists: raise the version in pubspec.yaml, or delete it." >&2
    exit 1
  fi
  # Test tracks can have the draft, so this doesn't stop the build.
  if grep -q "Not in force" assets/privacy-policy.md; then
    echo "WARNING: the privacy policy in the app is still the draft." >&2
  fi
  # The release rule of docs/threat-model.md (R7).
  (cd ../core && cargo test --release --test backup_restore)
  for crate in ../core ../scan rust; do
    (cd "$crate" && cargo test && cargo audit)
  done
  cargo build --release --manifest-path rust/Cargo.toml
  flutter pub get --enforce-lockfile
  flutter analyze --fatal-infos
  flutter test
fi

rm -rf "$out"
mkdir -p "$out"
options=(--release --obfuscate "--split-debug-info=$out/dart-symbols")
if [[ $kind == --apk ]]; then
  flutter build apk "${options[@]}" --target-platform android-arm64
  cp build/app/outputs/flutter-apk/app-release.apk "$out/"
else
  flutter build appbundle "${options[@]}"
  cp build/app/outputs/bundle/release/app-release.aab "$out/"
fi
cp build/app/outputs/mapping/release/mapping.txt "$out/"
git rev-parse HEAD > "$out/commit"

# A library can bring permissions along. A new one has to be explained in
# docs/release/data-safety.md and the privacy policy first.
manifest=build/app/intermediates/merged_manifests/release/processReleaseManifest/AndroidManifest.xml
if ! diff tool/permissions.txt <(
  grep -o '<uses-permission[^>]*android:name="[^"]*"' "$manifest" |
    sed 's/.*"\(.*\)"/\1/' | grep -v DYNAMIC_RECEIVER_NOT_EXPORTED | LC_ALL=C sort
); then
  echo "The app's permissions aren't those in tool/permissions.txt." >&2
  exit 1
fi

# The "Licences" page has to cover every library in the app.
dart run tool/licences.dart --check

echo "Done: app/$out"
echo "Keep that directory for as long as anyone uses this version. Without it,"
echo "crash reports can't be read. It holds no secrets."
