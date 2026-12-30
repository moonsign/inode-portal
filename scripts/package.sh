#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

STAGE_DIR="$(mktemp -d /tmp/inode-portal-package.XXXXXX)"
trap 'rm -rf "$STAGE_DIR"' EXIT

INODE_STAGE_DIR="$STAGE_DIR" "$ROOT/scripts/build.sh"

VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$ROOT/Info.plist")"
SIGNED_APP="$STAGE_DIR/iNode Portal.app"
ZIP="$ROOT/dist/iNode-Portal-${VERSION}-arm64.zip"
rm -f "$ZIP"
ditto -c -k --norsrc --keepParent "$SIGNED_APP" "$ZIP"

BIN_DIR="$(TMPDIR="$ROOT/.build/tmp/" CLANG_MODULE_CACHE_PATH="$ROOT/.build/module-cache" SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.build/module-cache" swift build -c release --arch arm64 --show-bin-path --disable-sandbox --cache-path "$ROOT/.swiftpm-cache" -Xswiftc -file-prefix-map -Xswiftc "$ROOT/Sources=Sources")"
PROBE="$ROOT/dist/inode-portal-probe-arm64"
cp "$BIN_DIR/inode-portal-probe" "$PROBE"
strip -x "$PROBE"
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
PROBE_SIGN_ARGS=(--force --options runtime --sign "$CODESIGN_IDENTITY")
if [[ "$CODESIGN_IDENTITY" == *"Developer ID"* ]]; then
    PROBE_SIGN_ARGS+=(--timestamp)
fi
codesign "${PROBE_SIGN_ARGS[@]}" "$PROBE" >/dev/null

(
    cd "$ROOT/dist"
    shasum -a 256 "$(basename "$ZIP")" "$(basename "$PROBE")" | tee SHA256SUMS.txt
)
echo "Application zip : $ZIP"
echo "CLI probe       : $PROBE"
