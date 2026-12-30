#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

export TMPDIR="$ROOT/.build/tmp/"
export CLANG_MODULE_CACHE_PATH="$ROOT/.build/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$ROOT/.build/module-cache"
mkdir -p "$TMPDIR" "$CLANG_MODULE_CACHE_PATH" "$ROOT/.swiftpm-cache" "$ROOT/dist"

SWIFT_FLAGS=(
    --arch arm64
    --disable-sandbox
    --cache-path "$ROOT/.swiftpm-cache"
    -Xswiftc -file-prefix-map -Xswiftc "$ROOT/Sources=Sources"
)
swift build -c release "${SWIFT_FLAGS[@]}"
BIN_DIR="$(swift build -c release --show-bin-path "${SWIFT_FLAGS[@]}")"

APP="$ROOT/dist/iNode Portal.app"
OWNED_STAGE_DIR=""
if [ -n "${INODE_STAGE_DIR:-}" ]; then
    STAGE_DIR="$INODE_STAGE_DIR"
else
    OWNED_STAGE_DIR="$(mktemp -d /tmp/inode-portal-build.XXXXXX)"
    STAGE_DIR="$OWNED_STAGE_DIR"
    trap 'rm -rf "$OWNED_STAGE_DIR"' EXIT
fi
STAGING="$STAGE_DIR/iNode Portal.app"
rm -rf "$STAGING"
mkdir -p "$STAGING/Contents/MacOS" "$STAGING/Contents/Resources"
cp "$BIN_DIR/InodePortalApp" "$STAGING/Contents/MacOS/InodePortalApp"
strip -x "$STAGING/Contents/MacOS/InodePortalApp"
# SwiftPM stamps LC_BUILD_VERSION with sdk=13.0 (matching the deployment
# target), which forces macOS 26+ AppKit into legacy pre-26 control styling
# (old round switches/pickers). Stamp the actual installed SDK version while
# keeping minos=13.0 so macOS 26+ renders native Liquid Glass controls and
# macOS 13-15 remain supported.
SDK_VERSION="$(xcrun --show-sdk-version 2>/dev/null || true)"
if [ -n "$SDK_VERSION" ] && command -v vtool >/dev/null 2>&1; then
    vtool -set-build-version macos 13.0 "$SDK_VERSION" -replace \
        -output "$STAGING/Contents/MacOS/InodePortalApp" \
        "$STAGING/Contents/MacOS/InodePortalApp"
fi
cp "$ROOT/Info.plist" "$STAGING/Contents/Info.plist"

ICONSET="$ROOT/.build/AppIcon.iconset"
swift "$ROOT/scripts/make_icon.swift" "$ICONSET" >/dev/null
iconutil -c icns "$ICONSET" -o "$STAGING/Contents/Resources/AppIcon.icns"

# Copy native macOS .lproj localization bundles into Contents/Resources so
# Bundle.main resolves Localizable.strings natively (and macOS localizes the
# system menu bar and Settings -> Language & Region per-app language).
for lproj in "$ROOT/Sources/InodePortalApp/Resources/"*.lproj; do
    [ -d "$lproj" ] && cp -R "$lproj" "$STAGING/Contents/Resources/"
done

xattr -cr "$STAGING" 2>/dev/null || true
xattr -d com.apple.FinderInfo "$STAGING" 2>/dev/null || true

CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
SIGN_ARGS=(--force --options runtime --sign "$CODESIGN_IDENTITY" --identifier dev.inodeportal.app)
if [ "$CODESIGN_IDENTITY" = "-" ]; then
    # Attach a stable designated identifier requirement to ad-hoc builds so
    # updater signature verification matches across releases. Note that macOS
    # Keychain still pins ad-hoc ACLs to the binary CDHash; set
    # CODESIGN_IDENTITY to a local or Developer ID Code Signing certificate to
    # preserve Keychain "Always Allow" across rebuilds.
    SIGN_ARGS+=(--requirements '=designated => identifier "dev.inodeportal.app"')
elif [[ "$CODESIGN_IDENTITY" == *"Developer ID"* ]]; then
    SIGN_ARGS+=(--timestamp)
fi
codesign "${SIGN_ARGS[@]}" "$STAGING/Contents/MacOS/InodePortalApp" >/dev/null
codesign "${SIGN_ARGS[@]}" "$STAGING" >/dev/null
codesign --verify --deep --strict --verbose=2 "$STAGING" 2>&1 | tail -2

# Publish the already-signed bundle. Signing in a temporary directory avoids
# macOS attaching FinderInfo/file-provider metadata while the app is running
# from dist/.
rm -rf "$APP"
ditto "$STAGING" "$APP"
# The workspace may be synced by macOS file providers, which can re-attach
# FinderInfo/file-provider xattrs to the published bundle after the signed
# staging copy is moved. Those xattrs make codesign reject the bundle; strip
# them from the published copy as well (the signature itself stays intact).
xattr -cr "$APP" 2>/dev/null || true
xattr -d com.apple.FinderInfo "$APP" 2>/dev/null || true
codesign --verify --deep --strict --verbose=2 "$APP" 2>&1 | tail -2

echo "Built: $APP"
file "$APP/Contents/MacOS/InodePortalApp"
