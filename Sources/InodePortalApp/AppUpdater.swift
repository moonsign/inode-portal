import AppKit
import Combine
import Foundation
import InodePortalCore

enum AppUpdateState: Equatable {
    case idle
    case checking
    case upToDate(checkedAt: Date)
    case available(GitHubReleaseInfo)
    case downloading(GitHubReleaseInfo, progress: Double)
    case verifying(GitHubReleaseInfo)
    case installing(GitHubReleaseInfo)
    case manualInstallReady(GitHubReleaseInfo, zipURL: URL)
    case failed(LocalizedMessage)
}

/// Native GitHub Releases updater using `URLSession` + `CryptoKit` SHA-256 +
/// `codesign` verification (zero third-party dependencies).
final class AppUpdateStore: NSObject, ObservableObject {
    private enum PreferenceKey {
        static let autoCheck = "updateAutoCheckEnabled"
        static let autoInstallWhenIdle = "updateAutoInstallWhenIdle"
        static let lastCheckTimestamp = "updateLastCheckTimestamp"
        static let lastETag = "updateLastReleaseETag"
        static let cachedReleaseJSON = "updateCachedReleaseJSON"
    }

    static let latestReleaseEndpoint = URL(string: "https://api.github.com/repos/moonsign/inode-portal/releases/latest")!
    static let releasesPageURL = URL(string: "https://github.com/moonsign/inode-portal/releases")!
    private static let expectedBundleID = "dev.inodeportal.app"
    private static let autoCheckInterval: TimeInterval = 24 * 60 * 60
    private static let minimumLaunchRecheckInterval: TimeInterval = 60 * 60

    @Published private(set) var state: AppUpdateState = .idle
    @Published private(set) var lastCheckedAt: Date?
    @Published var autoCheckEnabled: Bool {
        didSet {
            defaults.set(autoCheckEnabled, forKey: PreferenceKey.autoCheck)
            scheduleBackgroundChecks()
        }
    }
    @Published var autoInstallWhenIdle: Bool {
        didSet {
            defaults.set(autoInstallWhenIdle, forKey: PreferenceKey.autoInstallWhenIdle)
            if autoInstallWhenIdle {
                installAvailableUpdateIfIdle()
            }
        }
    }

    /// Returns true when no Portal session is active or connecting so a
    /// background auto-install will never interrupt an active session.
    var isIdleForAutoInstall: (() -> Bool)?

    /// Called right before terminating to swap bundles. Must invoke its
    /// completion on the main queue once active Portal sessions are logged out
    /// (or after a short bounded timeout).
    var prepareForRelaunch: ((@escaping () -> Void) -> Void)?

    /// Called exclusively right after the update helper launches and right
    /// before `NSApp.terminate(nil)` so quit confirmation is only bypassed for
    /// an active update relaunch.
    var onWillTerminateForUpdate: (() -> Void)?

    /// Optional Activity log hook.
    var onLog: ((LocalizedMessage) -> Void)?

    private let defaults = UserDefaults.standard
    private let workQueue = DispatchQueue(label: "dev.inodeportal.app.updater", qos: .utility)
    private let redirectValidator = UpdateRedirectValidator()
    private let urlSession: URLSession
    private var backgroundTimer: Timer?
    private var launchWorkItem: DispatchWorkItem?
    private var started = false
    private var downloadObservation: NSKeyValueObservation?
    private var activeTask: URLSessionTask?

    let currentVersionString: String
    let currentBuildString: String
    let currentVersion: SemanticVersion

    override init() {
        let info = Bundle.main.infoDictionary
        let shortVersion = (info?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let buildNumber = (info?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.currentVersionString = (shortVersion?.isEmpty == false) ? shortVersion! : "0.1.1"
        self.currentBuildString = (buildNumber?.isEmpty == false) ? buildNumber! : "1"
        self.currentVersion = SemanticVersion(parsing: self.currentVersionString) ?? SemanticVersion(major: 0, minor: 0, patch: 0)

        if defaults.object(forKey: PreferenceKey.autoCheck) == nil {
            self.autoCheckEnabled = true
        } else {
            self.autoCheckEnabled = defaults.bool(forKey: PreferenceKey.autoCheck)
        }
        self.autoInstallWhenIdle = defaults.bool(forKey: PreferenceKey.autoInstallWhenIdle)
        let ts = defaults.double(forKey: PreferenceKey.lastCheckTimestamp)
        self.lastCheckedAt = ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        self.urlSession = URLSession(configuration: .ephemeral, delegate: redirectValidator, delegateQueue: nil)
        super.init()
    }

    deinit {
        launchWorkItem?.cancel()
        backgroundTimer?.invalidate()
        downloadObservation?.invalidate()
        activeTask?.cancel()
        urlSession.invalidateAndCancel()
    }

    var availableRelease: GitHubReleaseInfo? {
        switch state {
        case .available(let release),
             .downloading(let release, _),
             .verifying(let release),
             .installing(let release),
             .manualInstallReady(let release, _):
            return release
        default:
            return nil
        }
    }

    var hasAvailableUpdate: Bool {
        availableRelease != nil
    }

    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .verifying, .installing:
            return true
        default:
            return false
        }
    }

    func start() {
        guard !started else { return }
        started = true
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if env["INODE_SNAPSHOT_OFFLINE"] == "1" || env["INODE_DISABLE_AUTOUPDATE_CHECK"] == "1" {
            return
        }
        #endif
        scheduleBackgroundChecks()
        guard autoCheckEnabled else { return }
        let shouldCheckOnLaunch: Bool
        if let lastCheckedAt {
            shouldCheckOnLaunch = Date().timeIntervalSince(lastCheckedAt) >= Self.minimumLaunchRecheckInterval
        } else {
            shouldCheckOnLaunch = true
        }
        guard shouldCheckOnLaunch else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.checkForUpdates(userInitiated: false)
        }
        launchWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: item)
    }

    private func scheduleBackgroundChecks() {
        backgroundTimer?.invalidate()
        backgroundTimer = nil
        guard autoCheckEnabled else { return }
        backgroundTimer = Timer.scheduledTimer(withTimeInterval: 6 * 60 * 60, repeats: true) { [weak self] _ in
            guard let self, self.autoCheckEnabled else { return }
            if let lastCheckedAt = self.lastCheckedAt,
               Date().timeIntervalSince(lastCheckedAt) < Self.autoCheckInterval {
                return
            }
            self.checkForUpdates(userInitiated: false)
        }
    }

    func checkForUpdates(userInitiated: Bool) {
        guard !isBusy else { return }
        state = .checking
        var request = URLRequest(url: Self.latestReleaseEndpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("iNode-Portal/\(currentVersionString)", forHTTPHeaderField: "User-Agent")
        if !userInitiated, let etag = defaults.string(forKey: PreferenceKey.lastETag), !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let task = urlSession.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            let now = Date()
            if let error {
                DispatchQueue.main.async {
                    self.activeTask = nil
                    if userInitiated {
                        self.state = .failed(LocalizedMessage(key: "update.error.check_failed", .string(error.localizedDescription)))
                    } else {
                        self.state = .idle
                    }
                }
                return
            }
            guard let http = response as? HTTPURLResponse else {
                DispatchQueue.main.async {
                    self.activeTask = nil
                    self.state = userInitiated ? .failed(LocalizedMessage(key: "update.error.invalid_response")) : .idle
                }
                return
            }
            guard let finalURL = http.url, ReleaseMetadataParser.isAllowedAPIURL(finalURL) else {
                let raw = http.url?.absoluteString ?? Self.latestReleaseEndpoint.absoluteString
                DispatchQueue.main.async {
                    self.activeTask = nil
                    self.state = userInitiated ? .failed(LocalizedMessage(key: "error.update.untrusted_url", .string(raw))) : .idle
                }
                return
            }

            let payloadData: Data
            let freshResponseETag: String?
            let isFreshResponse: Bool
            if http.statusCode == 304,
               let cached = self.defaults.data(forKey: PreferenceKey.cachedReleaseJSON) {
                payloadData = cached
                freshResponseETag = nil
                isFreshResponse = false
            } else if http.statusCode == 200, let data {
                payloadData = data
                freshResponseETag = http.value(forHTTPHeaderField: "ETag")
                isFreshResponse = true
            } else {
                DispatchQueue.main.async {
                    self.activeTask = nil
                    if userInitiated {
                        self.state = .failed(LocalizedMessage(key: "update.error.http_status", .int(http.statusCode)))
                    } else {
                        self.state = .idle
                    }
                }
                return
            }

            do {
                let release = try ReleaseMetadataParser.parseGitHubRelease(from: payloadData)
                if isFreshResponse {
                    self.defaults.set(payloadData, forKey: PreferenceKey.cachedReleaseJSON)
                    if let etag = freshResponseETag {
                        self.defaults.set(etag, forKey: PreferenceKey.lastETag)
                    }
                }
                DispatchQueue.main.async {
                    self.activeTask = nil
                    self.lastCheckedAt = now
                    self.defaults.set(now.timeIntervalSince1970, forKey: PreferenceKey.lastCheckTimestamp)
                    if release.version > self.currentVersion {
                        self.state = .available(release)
                        self.onLog?(LocalizedMessage(key: "update.log.available", .string(release.tagName)))
                        if !userInitiated && self.autoInstallWhenIdle && (self.isIdleForAutoInstall?() ?? false) {
                            self.installUpdate(release, userInitiated: false)
                        }
                    } else {
                        self.state = .upToDate(checkedAt: now)
                    }
                }
            } catch {
                let localized = LocalizedMessage.forError(error)
                DispatchQueue.main.async {
                    self.activeTask = nil
                    if userInitiated {
                        self.state = .failed(localized)
                    } else {
                        self.state = .idle
                    }
                }
            }
        }
        activeTask = task
        task.resume()
    }

    func installAvailableUpdate() {
        guard let release = availableRelease else { return }
        installUpdate(release, userInitiated: true)
    }

    /// Triggers background installation of an already-discovered update once
    /// no Portal session is active or connecting.
    func installAvailableUpdateIfIdle() {
        guard autoInstallWhenIdle,
              !isBusy,
              case .available(let release) = state,
              isIdleForAutoInstall?() ?? false else { return }
        installUpdate(release, userInitiated: false)
    }

    func openReleasePage() {
        let url = availableRelease?.releaseURL ?? Self.releasesPageURL
        NSWorkspace.shared.open(url)
    }

    private func installUpdate(_ release: GitHubReleaseInfo, userInitiated: Bool) {
        guard !isBusy else { return }
        guard ReleaseMetadataParser.isAllowedDownloadURL(release.zipDownloadURL),
              ReleaseMetadataParser.isAllowedDownloadURL(release.checksumsDownloadURL) else {
            state = .failed(LocalizedMessage(key: "error.update.untrusted_url", .string(release.zipDownloadURL.absoluteString)))
            return
        }

        state = .downloading(release, progress: 0)
        onLog?(LocalizedMessage(key: "update.log.downloading", .string(release.tagName)))

        let sumsRequest = URLRequest(url: release.checksumsDownloadURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        let sumsTask = urlSession.dataTask(with: sumsRequest) { [weak self] sumsData, sumsResponse, sumsError in
            guard let self else { return }
            if let sumsError {
                self.failUpdate(LocalizedMessage(key: "update.error.download_failed", .string(sumsError.localizedDescription)), userInitiated: userInitiated)
                return
            }
            guard let http = sumsResponse as? HTTPURLResponse else {
                self.failUpdate(LocalizedMessage(key: "update.error.checksums_download_failed"), userInitiated: userInitiated)
                return
            }
            guard let finalURL = http.url, ReleaseMetadataParser.isAllowedDownloadURL(finalURL) else {
                let raw = http.url?.absoluteString ?? release.checksumsDownloadURL.absoluteString
                self.failUpdate(LocalizedMessage(key: "error.update.untrusted_url", .string(raw)), userInitiated: userInitiated)
                return
            }
            guard http.statusCode == 200,
                  let sumsData,
                  let sumsText = String(data: sumsData, encoding: .utf8) else {
                self.failUpdate(LocalizedMessage(key: "update.error.checksums_download_failed"), userInitiated: userInitiated)
                return
            }

            self.downloadZip(for: release, checksumsText: sumsText, userInitiated: userInitiated)
        }
        activeTask = sumsTask
        sumsTask.resume()
    }

    private func downloadZip(for release: GitHubReleaseInfo, checksumsText: String, userInitiated: Bool) {
        let zipRequest = URLRequest(url: release.zipDownloadURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 180)
        let downloadTask = urlSession.downloadTask(with: zipRequest) { [weak self] tempURL, response, error in
            guard let self else { return }
            DispatchQueue.main.async {
                self.downloadObservation?.invalidate()
                self.downloadObservation = nil
                self.activeTask = nil
            }
            if let error {
                self.failUpdate(LocalizedMessage(key: "update.error.download_failed", .string(error.localizedDescription)), userInitiated: userInitiated)
                return
            }
            guard let http = response as? HTTPURLResponse else {
                self.failUpdate(LocalizedMessage(key: "update.error.zip_download_failed"), userInitiated: userInitiated)
                return
            }
            guard let finalURL = http.url, ReleaseMetadataParser.isAllowedDownloadURL(finalURL) else {
                let raw = http.url?.absoluteString ?? release.zipDownloadURL.absoluteString
                self.failUpdate(LocalizedMessage(key: "error.update.untrusted_url", .string(raw)), userInitiated: userInitiated)
                return
            }
            guard http.statusCode == 200,
                  let tempURL else {
                self.failUpdate(LocalizedMessage(key: "update.error.zip_download_failed"), userInitiated: userInitiated)
                return
            }

            let stageDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("inode-portal-update-\(UUID().uuidString)", isDirectory: true)
            let stagedZip = stageDir.appendingPathComponent(release.zipAssetName)
            do {
                try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try FileManager.default.moveItem(at: tempURL, to: stagedZip)
            } catch {
                try? FileManager.default.removeItem(at: stageDir)
                self.failUpdate(LocalizedMessage(key: "update.error.staging_failed", .string(error.localizedDescription)), userInitiated: userInitiated)
                return
            }

            DispatchQueue.main.async {
                self.state = .verifying(release)
            }
            self.workQueue.async {
                self.verifyAndApply(release: release,
                                    stageDir: stageDir,
                                    stagedZip: stagedZip,
                                    checksumsText: checksumsText,
                                    userInitiated: userInitiated)
            }
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.activeTask = downloadTask
            self.downloadObservation = downloadTask.progress.observe(\.fractionCompleted, options: [.new]) { [weak self] progress, _ in
                let fraction = max(0, min(1, progress.fractionCompleted))
                DispatchQueue.main.async {
                    guard let self else { return }
                    if case .downloading(let current, _) = self.state, current == release {
                        self.state = .downloading(release, progress: fraction)
                    }
                }
            }
        }
        downloadTask.resume()
    }

    private func verifyAndApply(release: GitHubReleaseInfo,
                                stageDir: URL,
                                stagedZip: URL,
                                checksumsText: String,
                                userInitiated: Bool) {
        let cleanupOnFailure = {
            try? FileManager.default.removeItem(at: stageDir)
        }
        do {
            let zipData = try Data(contentsOf: stagedZip)
            try ReleaseMetadataParser.verifyDownloadedZip(
                zipData,
                filename: release.zipAssetName,
                checksumsText: checksumsText,
                apiDigest: release.zipExpectedSHA256
            )

            let extractDir = stageDir.appendingPathComponent("extracted", isDirectory: true)
            try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
            guard Self.runTool("/usr/bin/ditto", arguments: ["-x", "-k", stagedZip.path, extractDir.path]).status == 0 else {
                cleanupOnFailure()
                failUpdate(LocalizedMessage(key: "update.error.extract_failed"), userInitiated: userInitiated)
                return
            }

            let extractedApp = extractDir.appendingPathComponent("iNode Portal.app", isDirectory: true)
            let appValues = try? extractedApp.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard appValues?.isSymbolicLink == false,
                  appValues?.isDirectory == true,
                  Self.hasNoEscapingSymlinks(under: extractDir, allowedRoot: extractedApp) else {
                cleanupOnFailure()
                failUpdate(LocalizedMessage(key: "update.error.app_missing"), userInitiated: userInitiated)
                return
            }

            let plistURL = extractedApp.appendingPathComponent("Contents/Info.plist")
            guard let plistData = try? Data(contentsOf: plistURL),
                  let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
                  let bundleID = plist["CFBundleIdentifier"] as? String,
                  bundleID == Self.expectedBundleID,
                  let executableName = plist["CFBundleExecutable"] as? String,
                  executableName == "InodePortalApp",
                  let extractedVersionRaw = plist["CFBundleShortVersionString"] as? String,
                  let extractedVersion = SemanticVersion(parsing: extractedVersionRaw),
                  extractedVersion == release.version else {
                cleanupOnFailure()
                failUpdate(LocalizedMessage(key: "update.error.bundle_mismatch"), userInitiated: userInitiated)
                return
            }

            // Remove any quarantine attribute inherited from temporary staging
            // before checking the signature.
            _ = Self.runTool("/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", extractedApp.path])

            let codesign = Self.runTool(
                "/usr/bin/codesign",
                arguments: ["--verify", "--deep", "--strict", "-R=identifier \"\(Self.expectedBundleID)\"", extractedApp.path]
            )
            guard codesign.status == 0 else {
                cleanupOnFailure()
                failUpdate(LocalizedMessage(key: "update.error.signature_invalid"), userInitiated: userInitiated)
                return
            }

            let executablePath = extractedApp.appendingPathComponent("Contents/MacOS/InodePortalApp").path
            let archCheck = Self.runTool("/usr/bin/file", arguments: ["-b", executablePath])
            guard archCheck.status == 0 && archCheck.output.contains("Mach-O") && archCheck.output.contains("arm64") else {
                cleanupOnFailure()
                failUpdate(LocalizedMessage(key: "update.error.arch_invalid"), userInitiated: userInitiated)
                return
            }

            let currentBundleURL = Bundle.main.bundleURL.standardizedFileURL
            let canReplaceInPlace = currentBundleURL.pathExtension == "app"
                && !currentBundleURL.path.contains("/.build/")
                && FileManager.default.isWritableFile(atPath: currentBundleURL.path)
                && FileManager.default.isWritableFile(atPath: currentBundleURL.deletingLastPathComponent().path)

            if !canReplaceInPlace {
                // Keep the verified zip in Downloads (or stageDir) and let the
                // user install manually if running from a dev build or a
                // root-owned hardened /Applications bundle.
                let downloadsURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                let finalZip: URL
                if let downloadsURL {
                    let target = downloadsURL.appendingPathComponent(release.zipAssetName)
                    try? FileManager.default.removeItem(at: target)
                    if (try? FileManager.default.copyItem(at: stagedZip, to: target)) != nil {
                        try? FileManager.default.removeItem(at: stageDir)
                        finalZip = target
                    } else {
                        finalZip = stagedZip
                    }
                } else {
                    finalZip = stagedZip
                }
                DispatchQueue.main.async {
                    self.state = .manualInstallReady(release, zipURL: finalZip)
                    self.onLog?(LocalizedMessage(key: "update.log.manual_ready", .string(release.tagName)))
                    if userInitiated {
                        NSWorkspace.shared.activateFileViewerSelecting([finalZip])
                    }
                }
                return
            }

            // Re-check idle guard for background auto-install right before
            // interrupting the running app.
            if !userInitiated {
                var stillIdle = false
                DispatchQueue.main.sync {
                    stillIdle = self.autoInstallWhenIdle && (self.isIdleForAutoInstall?() ?? false)
                }
                if !stillIdle {
                    cleanupOnFailure()
                    DispatchQueue.main.async {
                        self.state = .available(release)
                    }
                    return
                }
            }

            let helperScript = stageDir.appendingPathComponent("apply-update.sh")
            let scriptBody = """
            #!/bin/sh
            set -eu
            PID="$1"
            STAGED_APP="$2"
            TARGET_APP="$3"
            STAGE_DIR="$4"
            BACKUP_APP="${TARGET_APP}.backup-$$"

            i=0
            while kill -0 "$PID" 2>/dev/null; do
                i=$((i + 1))
                if [ "$i" -ge 150 ]; then
                    break
                fi
                sleep 0.1
            done

            if kill -0 "$PID" 2>/dev/null; then
                rm -rf "$STAGE_DIR" 2>/dev/null || true
                exit 1
            fi

            relaunch_target() {
                if [ -d "$TARGET_APP" ]; then
                    if /bin/ps -eo command= | /usr/bin/grep -Fqx "$TARGET_APP/Contents/MacOS/InodePortalApp"; then
                        /usr/bin/open "$TARGET_APP" 2>/dev/null || true
                    else
                        /usr/bin/open -n "$TARGET_APP" 2>/dev/null || true
                    fi
                fi
            }

            rm -rf "$BACKUP_APP" 2>/dev/null || true
            if ! mv "$TARGET_APP" "$BACKUP_APP"; then
                rm -rf "$STAGE_DIR" 2>/dev/null || true
                relaunch_target
                exit 1
            fi

            if ! mv "$STAGED_APP" "$TARGET_APP"; then
                rm -rf "$TARGET_APP" 2>/dev/null || true
                mv "$BACKUP_APP" "$TARGET_APP" 2>/dev/null || true
                rm -rf "$STAGE_DIR" 2>/dev/null || true
                relaunch_target
                exit 1
            fi

            rm -rf "$BACKUP_APP" 2>/dev/null || true
            /usr/bin/xattr -dr com.apple.quarantine "$TARGET_APP" 2>/dev/null || true
            rm -rf "$STAGE_DIR" 2>/dev/null || true
            relaunch_target
            """
            try scriptBody.write(to: helperScript, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helperScript.path)

            DispatchQueue.main.async {
                self.state = .installing(release)
                self.onLog?(LocalizedMessage(key: "update.log.installing", .string(release.tagName)))
                let launchAndQuit = {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/bin/sh")
                    process.arguments = [
                        helperScript.path,
                        String(ProcessInfo.processInfo.processIdentifier),
                        extractedApp.path,
                        currentBundleURL.path,
                        stageDir.path,
                    ]
                    process.standardInput = FileHandle.nullDevice
                    process.standardOutput = FileHandle.nullDevice
                    process.standardError = FileHandle.nullDevice
                    do {
                        try process.run()
                        self.onWillTerminateForUpdate?()
                        // Schedule terminate on the main RunLoop in `.common`
                        // modes (outside DispatchQueue.main) so active menus or
                        // modal loops cannot starve termination and AppKit's
                        // termination loop cannot deadlock DispatchQueue.main.
                        NSApp.perform(
                            #selector(NSApplication.terminate(_:)),
                            with: nil,
                            afterDelay: 0,
                            inModes: [.common]
                        )
                    } catch {
                        cleanupOnFailure()
                        self.state = .failed(LocalizedMessage(key: "update.error.launch_helper_failed", .string(error.localizedDescription)))
                    }
                }
                if let prepare = self.prepareForRelaunch {
                    prepare(launchAndQuit)
                } else {
                    launchAndQuit()
                }
            }
        } catch {
            cleanupOnFailure()
            failUpdate(LocalizedMessage.forError(error), userInitiated: userInitiated)
        }
    }

    private func failUpdate(_ message: LocalizedMessage, userInitiated: Bool) {
        DispatchQueue.main.async {
            if userInitiated {
                self.state = .failed(message)
            } else if let release = self.availableRelease {
                self.state = .available(release)
            } else {
                self.state = .idle
            }
            self.onLog?(LocalizedMessage(key: "update.log.failed", .message(message)))
        }
    }

    private static func hasNoEscapingSymlinks(under directory: URL, allowedRoot: URL) -> Bool {
        let rootPath = allowedRoot.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []
        ) else {
            return false
        }
        for case let itemURL as URL in enumerator {
            guard let values = try? itemURL.resourceValues(forKeys: [.isSymbolicLinkKey]) else {
                return false
            }
            if values.isSymbolicLink == true {
                let resolved = itemURL.resolvingSymlinksInPath().standardizedFileURL.path
                if resolved != rootPath && !resolved.hasPrefix(rootPrefix) {
                    return false
                }
            }
        }
        return true
    }

    private static func runTool(_ path: String, arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        do {
            try process.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        var outData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            _ = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.wait()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: outData, as: UTF8.self))
    }
}

/// Validates every HTTP redirect issued during update checks and asset
/// downloads so `URLSession` can never follow redirects to untrusted hosts or
/// non-HTTPS origins.
private final class UpdateRedirectValidator: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let originalURL = task.originalRequest?.url,
              let targetURL = request.url,
              ReleaseMetadataParser.isAllowedRedirect(from: originalURL, to: targetURL) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}
