#!/usr/bin/env bash
# update_appcast.sh - Sign zip and update appcast.xml
# Usage: update_appcast.sh <zip_path> <release/notes/TAG.md> [--tag TAG]
# Uses macOS Keychain (https://sparkle-project.org, account ed25519) by default via Sparkle sign_update;
# honors SPARKLE_KEY_FILE (or legacy ~/.config/mos/sparkle_private_key) if explicitly present.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
RELEASE_DIR="$ROOT_DIR/release"

die() { echo "Error: $*" >&2; exit 1; }
info() { echo "[appcast] $*"; }

ZIP_PATH="${1:-}"
NOTES_FILE="${2:-}"
TAG_OVERRIDE=""

shift 2 2>/dev/null || true
while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag) TAG_OVERRIDE="$2"; shift 2 ;;
    *) die "Unknown arg: $1" ;;
  esac
done

[[ -n "$ZIP_PATH" && -f "$ZIP_PATH" ]] || die "Usage: update_appcast.sh <zip_path> <release/notes/TAG.md> [--tag TAG]"
[[ -n "$NOTES_FILE" && -f "$NOTES_FILE" ]] || die "Approved bilingual Markdown file required"

VERSION_JSON=$(python3 "$SCRIPT_DIR/archive-version.py" "$ZIP_PATH")
ENTRY_TOOL="$ROOT_DIR/website/scripts/release-entry.mjs"
ENTRY_ARGS=("$TAG_OVERRIDE" "$ZIP_PATH" "$NOTES_FILE" "$VERSION_JSON")
node "$ENTRY_TOOL" check "${ENTRY_ARGS[@]}"

# Find Sparkle sign_update tool (scoped to Mos project DerivedData)
DERIVED_DATA_DIR="$HOME/Library/Developer/Xcode/DerivedData"
SIGN_UPDATE=$(find "$DERIVED_DATA_DIR"/Mos-* -path "*/artifacts/sparkle/Sparkle/bin/sign_update" -print -quit 2>/dev/null || true)
if [[ -z "$SIGN_UPDATE" ]]; then
  SIGN_UPDATE=$(find "$DERIVED_DATA_DIR" -name sign_update -not -path "*/old_dsa_scripts/*" -not -path "*/checkouts/*" -print -quit 2>/dev/null || true)
fi
[[ -n "$SIGN_UPDATE" ]] || die "Sparkle sign_update not found. Build the project in Xcode first."

# Sign the zip (Keychain default; optional SPARKLE_KEY_FILE or legacy file override)
if [[ -n "${SPARKLE_KEY_FILE:-}" ]]; then
  [[ -f "$SPARKLE_KEY_FILE" ]] || die "SPARKLE_KEY_FILE not found: $SPARKLE_KEY_FILE"
  SIGN_OUTPUT=$("$SIGN_UPDATE" --ed-key-file "$SPARKLE_KEY_FILE" "$ZIP_PATH" 2>&1) || die "Signing failed with key file: $SPARKLE_KEY_FILE"
elif [[ -f "$HOME/.config/mos/sparkle_private_key" ]]; then
  SIGN_OUTPUT=$("$SIGN_UPDATE" --ed-key-file "$HOME/.config/mos/sparkle_private_key" "$ZIP_PATH" 2>&1) || die "Signing failed with key file: $HOME/.config/mos/sparkle_private_key"
else
  SIGN_OUTPUT=$("$SIGN_UPDATE" "$ZIP_PATH" 2>&1) || die "Signing failed. Import Mos Sparkle EdDSA key into login Keychain with: generate_keys -f <key_file> (or set SPARKLE_KEY_FILE)"
fi

ED_SIGNATURE=$(echo "$SIGN_OUTPUT" | grep -o 'sparkle:edSignature="[^"]*"' | sed 's/sparkle:edSignature="//;s/"//')
[[ -n "$ED_SIGNATURE" ]] || die "Failed to parse edSignature from sign_update output"

# Serialize the read/modify/write across concurrent local release preparations.
python3 - "$RELEASE_DIR" node "$ENTRY_TOOL" record "${ENTRY_ARGS[@]}" "$ED_SIGNATURE" <<'PYTHON'
import fcntl, os, subprocess, sys
directory = os.open(sys.argv[1], os.O_RDONLY)
try:
    fcntl.flock(directory, fcntl.LOCK_EX)
    subprocess.run(sys.argv[2:], check=True)
finally:
    os.close(directory)
PYTHON

info "Recorded the signed archive and approved notes in release/appcast.xml and build/appcast.xml"
