# iNode Portal for Apple Silicon

An independent, native **arm64** macOS client for the H3C iNode **Portal v2** protocol (compatible with iNode `7.30-E0660`), built in Swift using Apple system frameworks only.

> Not affiliated with or endorsed by H3C, HPE, or Unis. iNode is a trademark of its respective owner.

## Features

- **Native Apple Silicon (`arm64`)** — no Rosetta and no third-party runtime dependencies.
- **Portal v2 authentication & keepalive** — UDP/50200 domain discovery, login, heartbeat monitoring, sleep/wake recovery, and optional automatic reconnect.
- **macOS Keychain vault** — stores remembered credentials in a single encrypted Keychain item, with optional one-time read-only import from an existing stock iNodeClient installation.
- **Auto Routes & Route Table** — location-based static IPv4 route rules gated by Touch ID / device authentication (with JSON import/export) plus a read-only kernel route viewer.
- **Stock client cleanup** — optional tool to remove legacy `/Applications/iNodeClient` components without running vendor uninstall scripts.
- **Native Settings (`⌘,`) & updates** — dedicated macOS Settings window for language (`Follow System`, `English`, `简体中文` via native `.lproj` bundles), Launch at Login (`SMAppService`), and SHA-256 + code-signature verified updates from GitHub Releases.

## Requirements

- **Running:** Apple Silicon Mac running macOS 13 or later.
- **Building from source:** Xcode Command Line Tools (`swift` 5.9+ and `iconutil`; Xcode 26 / Swift 6.2+ enables macOS 26 Liquid Glass styling, while older toolchains automatically build the standard macOS UI).

## Install

### Option 1 — Verified one-command install (recommended, no Gatekeeper popup)

Downloads the latest arm64 release from GitHub Releases over HTTPS, verifies `SHA256SUMS.txt` and code signature, and installs into `/Applications`:

```sh
curl -fsSL https://raw.githubusercontent.com/moonsign/inode-portal/main/scripts/install.sh | bash
```

### Option 2 — Manual download or build from source

Download the latest `iNode-Portal-*-arm64.zip` from [GitHub Releases](https://github.com/moonsign/inode-portal/releases), or build from source:

```sh
git clone https://github.com/moonsign/inode-portal.git
cd inode-portal

# Build and package dist/iNode Portal.app, a transferable .zip, and the CLI probe
./scripts/package.sh
```

To install manually:

1. Copy `dist/iNode Portal.app` (or unzip `dist/iNode-Portal-*-arm64.zip`) into `/Applications`.
2. Because releases are ad-hoc signed and not notarized, clear the browser quarantine attribute if downloaded in a browser:
   ```sh
   xattr -dr com.apple.quarantine "/Applications/iNode Portal.app"
   ```
   Or via the macOS 15+ (Sequoia and later) UI: double-click the app once, click **Done**, then open **System Settings → Privacy & Security** and click **Open Anyway**.

### Other commands

```sh
./scripts/build.sh                                          # Build dist/iNode Portal.app only
CODESIGN_IDENTITY="My Signing Cert" ./scripts/build.sh      # Sign with a local or Developer ID certificate
swift test                                                  # Run unit tests
./dist/inode-portal-probe-arm64 domains <portal-server>     # Read-only CLI domain query
```

## Notes & Limitations

- **Scope:** Implements H3C Portal v2 authentication only. SSL VPN, 802.1X, EAD/posture checks, and SMS/captcha challenges are not supported.
- **Protocol security:** H3C Portal v2 uses unkeyed MD5 packet digests and fixed-key TEA password obfuscation rather than modern transport encryption. Use it only on your organization's access network.
- **Keychain across updates/rebuilds:** Ad-hoc signed builds have no certificate identity, so macOS Keychain pins **Always Allow** to each build's binary hash and prompts once after each update. Signing local builds with a persistent Code Signing certificate via `CODESIGN_IDENTITY` preserves Keychain access across rebuilds.

## License

MIT — see [LICENSE](LICENSE).
