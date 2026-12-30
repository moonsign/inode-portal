#!/bin/bash
set -euo pipefail

# Verified installer for iNode Portal (Apple Silicon macOS).
# Downloads from GitHub Releases over HTTPS, verifies SHA-256 and code
# signature, and installs into /Applications without browser quarantine flags.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/moonsign/inode-portal/main/scripts/install.sh | bash
#   ./scripts/install.sh              # latest stable release
#   ./scripts/install.sh v0.2.3       # specific release tag

REPO="moonsign/inode-portal"
BUNDLE_ID="dev.inodeportal.app"
APP_NAME="iNode Portal.app"
EXECUTABLE_NAME="InodePortalApp"
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
REQUESTED_TAG="${1:-}"

fail() {
    echo "Error: $*" >&2
    exit 1
}

[ "$(uname -s)" = "Darwin" ] || fail "iNode Portal runs on macOS only."
[ "$(uname -m)" = "arm64" ] || fail "iNode Portal requires Apple Silicon (arm64)."

if pgrep -x "$EXECUTABLE_NAME" >/dev/null 2>&1; then
    fail "iNode Portal is currently running. Please quit it first, then re-run this installer."
fi

if [ -n "$REQUESTED_TAG" ]; then
    case "$REQUESTED_TAG" in
        v[0-9]*) ;;
        [0-9]*) REQUESTED_TAG="v${REQUESTED_TAG}" ;;
        *) fail "Invalid release tag: $REQUESTED_TAG" ;;
    esac
    API_URL="https://api.github.com/repos/${REPO}/releases/tags/${REQUESTED_TAG}"
else
    API_URL="https://api.github.com/repos/${REPO}/releases/latest"
fi

TMP_DIR="$(mktemp -d /tmp/inode-portal-install.XXXXXX)"
chmod 700 "$TMP_DIR"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "Fetching release metadata from ${API_URL}..."
RELEASE_JSON="$TMP_DIR/release.json"
curl --proto '=https' --tlsv1.2 -fsSL \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    -H "User-Agent: iNode-Portal-Installer" \
    "$API_URL" -o "$RELEASE_JSON"

TAG="$(grep -o '"tag_name"[[:space:]]*:[[:space:]]*"[^"]*"' "$RELEASE_JSON" | head -n 1 | sed -E 's/.*"([^"]+)"$/\1/')"
[ -n "$TAG" ] || fail "Could not determine release tag from GitHub API response."
VERSION="${TAG#v}"
ZIP_NAME="iNode-Portal-${VERSION}-arm64.zip"

ZIP_URL="$(grep -o '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]*"' "$RELEASE_JSON" | sed -E 's/.*"([^"]+)"$/\1/' | grep "/${ZIP_NAME}$" | head -n 1 || true)"
SUMS_URL="$(grep -o '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]*"' "$RELEASE_JSON" | sed -E 's/.*"([^"]+)"$/\1/' | grep '/SHA256SUMS\.txt$' | head -n 1 || true)"

EXPECTED_PREFIX="https://github.com/${REPO}/releases/download/"
case "$ZIP_URL" in
    "${EXPECTED_PREFIX}"*) ;;
    *) fail "Missing or untrusted archive URL for ${ZIP_NAME}." ;;
esac
case "$SUMS_URL" in
    "${EXPECTED_PREFIX}"*) ;;
    *) fail "Missing or untrusted SHA256SUMS.txt URL." ;;
esac

echo "Downloading ${ZIP_NAME} (${TAG})..."
curl --proto '=https' --tlsv1.2 -fsSL "$SUMS_URL" -o "$TMP_DIR/SHA256SUMS.txt"
curl --proto '=https' --tlsv1.2 -fL --progress-bar "$ZIP_URL" -o "$TMP_DIR/$ZIP_NAME"

echo "Verifying SHA-256 checksum..."
EXPECTED_LINE="$(grep -E "^[0-9a-fA-F]{64}[[:space:]]+\*?${ZIP_NAME}$" "$TMP_DIR/SHA256SUMS.txt" | head -n 1 || true)"
[ -n "$EXPECTED_LINE" ] || fail "SHA256SUMS.txt does not contain an entry for ${ZIP_NAME}."
(
    cd "$TMP_DIR"
    printf '%s\n' "$EXPECTED_LINE" | shasum -a 256 -c -
)

EXTRACT_DIR="$TMP_DIR/extracted"
mkdir -p "$EXTRACT_DIR"
ditto -x -k "$TMP_DIR/$ZIP_NAME" "$EXTRACT_DIR"

STAGED_APP="$EXTRACT_DIR/$APP_NAME"
[ -d "$STAGED_APP" ] && [ ! -L "$STAGED_APP" ] || fail "Extracted archive does not contain a valid ${APP_NAME} bundle."

PLIST="$STAGED_APP/Contents/Info.plist"
ACTUAL_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$PLIST" 2>/dev/null || true)"
ACTUAL_EXEC="$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$PLIST" 2>/dev/null || true)"
[ "$ACTUAL_BUNDLE_ID" = "$BUNDLE_ID" ] || fail "Unexpected bundle identifier: ${ACTUAL_BUNDLE_ID}"
[ "$ACTUAL_EXEC" = "$EXECUTABLE_NAME" ] || fail "Unexpected executable name: ${ACTUAL_EXEC}"

xattr -dr com.apple.quarantine "$STAGED_APP" 2>/dev/null || true
codesign --verify --deep --strict "-R=identifier \"${BUNDLE_ID}\"" "$STAGED_APP" \
    || fail "Code signature verification failed."

ARCH_INFO="$(file -b "$STAGED_APP/Contents/MacOS/$EXECUTABLE_NAME")"
case "$ARCH_INFO" in
    *"Mach-O"*"arm64"*) ;;
    *) fail "Unexpected binary architecture: ${ARCH_INFO}" ;;
esac

mkdir -p "$INSTALL_DIR"
TARGET_APP="${INSTALL_DIR}/${APP_NAME}"
BACKUP_APP="${TARGET_APP}.backup-$$"

USE_SUDO=0
run_install_cmd() {
    if [ "$USE_SUDO" = "1" ]; then
        sudo "$@"
    else
        "$@"
    fi
}

install_bundle() {
    if [ -e "$TARGET_APP" ]; then
        run_install_cmd mv "$TARGET_APP" "$BACKUP_APP"
    fi
    if ! run_install_cmd ditto "$STAGED_APP" "$TARGET_APP"; then
        if [ -e "$BACKUP_APP" ]; then
            run_install_cmd mv "$BACKUP_APP" "$TARGET_APP" || true
        fi
        fail "Could not copy ${APP_NAME} into ${INSTALL_DIR}."
    fi
    if [ -e "$BACKUP_APP" ]; then
        run_install_cmd rm -rf "$BACKUP_APP" 2>/dev/null || true
    fi
    run_install_cmd xattr -dr com.apple.quarantine "$TARGET_APP" 2>/dev/null || true
}

echo "Installing to ${TARGET_APP}..."
if [ -w "$INSTALL_DIR" ] && { [ ! -e "$TARGET_APP" ] || [ -w "$TARGET_APP" ]; }; then
    USE_SUDO=0
else
    echo "Administrator permission is required to write to ${INSTALL_DIR}."
    USE_SUDO=1
fi
install_bundle

echo "Installed iNode Portal ${TAG} to ${TARGET_APP}."
echo "Launch it with: open \"${TARGET_APP}\""
