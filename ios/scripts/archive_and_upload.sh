#!/usr/bin/env bash
set -euo pipefail

# Local macOS archive, export, and App Store Connect upload script for HKEXBuybackApp.
# Required environment variables:
#   APPLE_TEAM_ID      - Apple Developer 10-character Team ID
#   ASC_KEY_ID         - App Store Connect API Key ID
#   ASC_ISSUER_ID      - App Store Connect API Issuer ID
#   ASC_KEY_P8_PATH    - Path to AuthKey_<KEY_ID>.p8 (OR pass ASC_KEY_P8_BASE64)
# Optional:
#   SKIP_UPLOAD=1      - Build archive & export IPA only, do not upload to App Store Connect

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PROJECT_PATH="$IOS_DIR/HKEXBuybackApp.xcodeproj"
EXPORT_OPTIONS="$IOS_DIR/ExportOptions.plist"
BUILD_ROOT="${BUILD_ROOT:-$IOS_DIR/build}"
ARCHIVE_PATH="$BUILD_ROOT/HKEXBuybackApp.xcarchive"
EXPORT_PATH="$BUILD_ROOT/export"

if [ "$(uname -s)" != "Darwin" ]; then
  echo "Error: archive_and_upload.sh must run on macOS with Xcode 16+." >&2
  exit 1
fi

: "${APPLE_TEAM_ID:?Set APPLE_TEAM_ID to your Apple Developer Team ID}"
: "${ASC_KEY_ID:?Set ASC_KEY_ID to your App Store Connect API Key ID}"
: "${ASC_ISSUER_ID:?Set ASC_ISSUER_ID to your App Store Connect API Issuer ID}"

TEMP_KEY_FILES=()
TEMP_KEY_DIRS=()
cleanup() {
  if [ "${#TEMP_KEY_FILES[@]}" -gt 0 ]; then
    for f in "${TEMP_KEY_FILES[@]}"; do
      if [ -n "$f" ] && [ -f "$f" ]; then
        rm -f "$f"
      fi
    done
  fi
  if [ "${#TEMP_KEY_DIRS[@]}" -gt 0 ]; then
    for d in "${TEMP_KEY_DIRS[@]}"; do
      if [ -n "$d" ] && [ -d "$d" ]; then
        rm -rf "$d"
      fi
    done
  fi
}
trap cleanup EXIT

if [ -n "${ASC_KEY_P8_PATH:-}" ]; then
  KEY_PATH="$ASC_KEY_P8_PATH"
  if [ ! -f "$KEY_PATH" ]; then
    echo "Error: ASC_KEY_P8_PATH does not exist: $KEY_PATH" >&2
    exit 1
  fi
elif [ -n "${ASC_KEY_P8_BASE64:-}" ]; then
  KEY_DIR="$HOME/.appstoreconnect/private_keys"
  mkdir -p "$KEY_DIR"
  KEY_PATH="$KEY_DIR/AuthKey_${ASC_KEY_ID}.p8"
  if [ -f "$KEY_PATH" ]; then
    TMP_KEY_DIR="$(mktemp -d)"
    TEMP_KEY_DIRS+=("$TMP_KEY_DIR")
    KEY_PATH="$TMP_KEY_DIR/AuthKey_${ASC_KEY_ID}.p8"
  else
    TEMP_KEY_FILES+=("$KEY_PATH")
  fi
  KEY_PATH="$KEY_PATH" python3 - <<'PY'
import base64
import os
import pathlib

raw_b64 = "".join(os.environ["ASC_KEY_P8_BASE64"].split())
if not raw_b64:
    raise SystemExit("Error: ASC_KEY_P8_BASE64 is empty after stripping whitespace.")
p = pathlib.Path(os.environ["KEY_PATH"])
p.write_bytes(base64.b64decode(raw_b64, validate=True))
p.chmod(0o600)
PY
else
  echo "Error: set either ASC_KEY_P8_PATH or ASC_KEY_P8_BASE64." >&2
  exit 1
fi

mkdir -p "$BUILD_ROOT"
rm -rf "$ARCHIVE_PATH" "$EXPORT_PATH"

echo "==> Xcode version:"
xcodebuild -version

echo "==> Archiving HKEXBuybackApp (Release)..."
xcodebuild -project "$PROJECT_PATH" \
  -scheme HKEXBuybackApp \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$ARCHIVE_PATH" \
  DEVELOPMENT_TEAM="$APPLE_TEAM_ID" \
  -allowProvisioningUpdates \
  -authenticationKeyPath "$KEY_PATH" \
  -authenticationKeyID "$ASC_KEY_ID" \
  -authenticationKeyIssuerID "$ASC_ISSUER_ID" \
  archive

echo "==> Exporting App Store Connect IPA..."
xcodebuild -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportOptionsPlist "$EXPORT_OPTIONS" \
  -exportPath "$EXPORT_PATH" \
  -allowProvisioningUpdates \
  -authenticationKeyPath "$KEY_PATH" \
  -authenticationKeyID "$ASC_KEY_ID" \
  -authenticationKeyIssuerID "$ASC_ISSUER_ID"

IPA_PATH="$(find "$EXPORT_PATH" -maxdepth 1 -name '*.ipa' | head -n1)"
if [ -z "$IPA_PATH" ]; then
  echo "Error: no .ipa produced under $EXPORT_PATH" >&2
  exit 1
fi
echo "==> Exported IPA: $IPA_PATH"

if [ "${SKIP_UPLOAD:-0}" = "1" ]; then
  echo "==> SKIP_UPLOAD=1 set; skipping App Store Connect upload."
  exit 0
fi

# xcrun altool searches ~/.appstoreconnect/private_keys/AuthKey_<KEY_ID>.p8
ALTOOL_KEY_DIR="$HOME/.appstoreconnect/private_keys"
ALTOOL_KEY_FILE="$ALTOOL_KEY_DIR/AuthKey_${ASC_KEY_ID}.p8"
if [ ! -f "$ALTOOL_KEY_FILE" ]; then
  mkdir -p "$ALTOOL_KEY_DIR"
  TEMP_KEY_FILES+=("$ALTOOL_KEY_FILE")
  cp "$KEY_PATH" "$ALTOOL_KEY_FILE"
  chmod 600 "$ALTOOL_KEY_FILE"
fi

echo "==> Uploading IPA to App Store Connect via xcrun altool..."
xcrun altool --upload-app \
  --type ios \
  -f "$IPA_PATH" \
  --apiKey "$ASC_KEY_ID" \
  --apiIssuer "$ASC_ISSUER_ID"

echo "==> Upload complete."
