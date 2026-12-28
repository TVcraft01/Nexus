#!/bin/bash
# Puts the newest phone APK and its manifest where the PC app serves updates
# from. Default folder: ~/.local/share/dev.nexus.nexus/updates
# Usage: tool/publish_update.sh [path/to/app-release.apk]
set -euo pipefail

cd "$(dirname "$0")/.."
APK="${1:-build/app/outputs/flutter-apk/app-release.apk}"
DEST="${NEXUS_UPDATE_DIR:-$HOME/.local/share/dev.nexus.nexus/updates}"

if [ ! -f "$APK" ]; then
  echo "APK not found: $APK" >&2
  exit 1
fi

VERSION_LINE=$(grep -m1 '^version:' pubspec.yaml)
VERSION_FULL="${VERSION_LINE#version: }"
VERSION_FULL="${VERSION_FULL%% *}"
VERSION_NAME="${VERSION_FULL%%+*}"
VERSION_CODE="${VERSION_FULL##*+}"
if ! [[ "$VERSION_CODE" =~ ^[0-9]+$ ]]; then
  echo "Bad version line in pubspec.yaml: $VERSION_LINE" >&2
  exit 1
fi

mkdir -p "$DEST"
TMP_APK="$DEST/nexus-update.apk.part"
TMP_MANIFEST="$DEST/manifest.json.tmp"
cp "$APK" "$TMP_APK"
chmod 600 "$TMP_APK"
mv -f "$TMP_APK" "$DEST/nexus-update.apk"

SIZE=$(stat -c%s "$DEST/nexus-update.apk")
SHA=$(sha256sum "$DEST/nexus-update.apk" | cut -d' ' -f1)
python3 - "$TMP_MANIFEST" "$VERSION_CODE" "$VERSION_NAME" "$SIZE" "$SHA" <<'PY'
import json, sys
path, code, name, size, sha = sys.argv[1:6]
with open(path, 'w') as f:
    json.dump({
        'versionCode': int(code),
        'versionName': name,
        'size': int(size),
        'sha256': sha,
    }, f, indent=2)
    f.write('\n')
PY
chmod 600 "$TMP_MANIFEST"
mv -f "$TMP_MANIFEST" "$DEST/manifest.json"
echo "Published $VERSION_NAME+$VERSION_CODE ($SIZE bytes, sha256 $SHA)"
echo "Folder: $DEST"
