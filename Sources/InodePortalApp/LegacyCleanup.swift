import Foundation

struct StockInstallationStatus: Equatable {
    let appPresent: Bool
    let uninstallerPresent: Bool
    let launchDaemonPresent: Bool
    let startupItemPresent: Bool
    let loadedDaemonLabels: [String]
    let runningProcesses: [String]
    let libraryPaths: [String]
    let receiptPaths: [String]
    let configPresent: Bool

    var isClean: Bool {
        !appPresent
            && !uninstallerPresent
            && !launchDaemonPresent
            && !startupItemPresent
            && loadedDaemonLabels.isEmpty
            && runningProcesses.isEmpty
            && libraryPaths.isEmpty
            && receiptPaths.isEmpty
            && !configPresent
    }

    func remainingSummary(_ language: AppLanguage) -> String {
        remainingSummaryMessage.text(language)
    }

    var remainingSummaryMessage: LocalizedMessage {
        var parts: [LocalizedMessage] = []
        if appPresent { parts.append(LocalizedMessage(key: "cleanup.item.stock_app")) }
        if uninstallerPresent { parts.append(LocalizedMessage(key: "cleanup.item.uninstaller")) }
        if launchDaemonPresent { parts.append(LocalizedMessage(key: "cleanup.item.launch_daemon")) }
        if startupItemPresent { parts.append(LocalizedMessage(key: "cleanup.item.startup_item")) }
        if !loadedDaemonLabels.isEmpty {
            let joined = loadedDaemonLabels.dropFirst().reduce(LocalizedMessage.verbatim(loadedDaemonLabels[0])) { acc, item in
                LocalizedMessage(key: "common.list_join", .message(acc), .string(item))
            }
            parts.append(LocalizedMessage(key: "cleanup.item.loaded_services", .message(joined)))
        }
        if !runningProcesses.isEmpty {
            let joined = runningProcesses.dropFirst().reduce(LocalizedMessage.verbatim(runningProcesses[0])) { acc, item in
                LocalizedMessage(key: "common.list_join", .message(acc), .string(item))
            }
            parts.append(LocalizedMessage(key: "cleanup.item.running_processes", .message(joined)))
        }
        if !libraryPaths.isEmpty {
            let key = libraryPaths.count == 1 ? "cleanup.item.library_one" : "cleanup.item.library_other"
            parts.append(LocalizedMessage(key: key, .int(libraryPaths.count)))
        }
        if !receiptPaths.isEmpty {
            let key = receiptPaths.count == 1 ? "cleanup.item.receipt_one" : "cleanup.item.receipt_other"
            parts.append(LocalizedMessage(key: key, .int(receiptPaths.count)))
        }
        if configPresent { parts.append(LocalizedMessage(key: "cleanup.item.etc_config")) }
        return parts.dropFirst().reduce(parts.first ?? .verbatim("")) { acc, item in
            LocalizedMessage(key: "common.list_join", .message(acc), .message(item))
        }
    }
}

/// Read-only detection and explicitly confirmed cleanup of the stock
/// iNodeClient installation and services.
enum LegacyCleanup {
    static let launchDaemonPath = "/Library/LaunchDaemons/com.apple.iNodeClient.plist"
    static let startupItemPath = "/Library/StartupItems/iNodeAuthService"
    static let stockUninstallerPath = "/Applications/iNodeClient/uninstall.sh"
    static let daemonLabels = ["com.h3c.inodeclient.backend", "com.apple.iNodeClient", "com.apple.iNodeClient.AuthMon"]
    static let stockProcessNames = ["AuthenMngService", "iNodeMon", "iNodeTray", "iNodeClient"]
    static let appBundlePath = "/Applications/iNodeClient"

    static func pathExists(_ path: String) -> Bool {
        if FileManager.default.fileExists(atPath: path) { return true }
        // Also detect a dangling symlink, which fileExists(atPath:) ignores.
        if let attributes = try? FileManager.default.attributesOfItem(atPath: path), !attributes.isEmpty { return true }
        return false
    }

    private static func runningProcesses(named names: [String]) -> [String] {
        names.filter { commandSucceeds("/usr/bin/pgrep", arguments: ["-x", $0]) }
    }

    private static func commandSucceeds(_ executable: String, arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    private static func loadedStockDaemonLabels() -> [String] {
        daemonLabels.filter { label in
            commandSucceeds("/bin/launchctl", arguments: ["print", "system/\(label)"])
        }
    }

    static func scanStockInstallation() -> StockInstallationStatus {
        let appPresent = pathExists(appBundlePath)
        let uninstallerPresent = FileManager.default.isReadableFile(atPath: stockUninstallerPath)
        let daemonPresent = pathExists(launchDaemonPath)
        let startupPresent = pathExists(startupItemPath)
        let loaded = loadedStockDaemonLabels()
        let running = runningProcesses(named: stockProcessNames)
        let libraries = stockLibraryPaths()
        let receipts = stockReceiptPaths()
        let configPresent = pathExists("/etc/iNode")
        return StockInstallationStatus(
            appPresent: appPresent,
            uninstallerPresent: uninstallerPresent,
            launchDaemonPresent: daemonPresent,
            startupItemPresent: startupPresent,
            loadedDaemonLabels: loaded,
            runningProcesses: running,
            libraryPaths: libraries,
            receiptPaths: receipts,
            configPresent: configPresent
        )
    }

    private static func stockLibraryPaths() -> [String] {
        let directory = "/usr/local/lib"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        let exact: Set<String> = [
            "libCoreUtils.dylib", "libOesisCore.dylib", "tables.dat",
            "libInodeUtility.dylib", "libInodePortalPt.dylib",
            "libInodeX1Pt.dylib", "libInodeSecurityAuth.dylib",
        ]
        return names.filter { name in
            name.hasPrefix("libiNode") || name.hasPrefix("libImpl") || exact.contains(name)
        }
        .map { "\(directory)/\($0)" }
        .filter(pathExists)
        .sorted()
    }

    private static func stockReceiptPaths() -> [String] {
        var paths: [String] = []
        let receiptDirectory = "/private/var/db/receipts"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: receiptDirectory)) ?? []
        paths.append(contentsOf: names.filter { $0.hasPrefix("com.h3c.inode") }.map { "\(receiptDirectory)/\($0)" })
        if pathExists("/Library/Receipts/iNodeClient.pkg") {
            paths.append("/Library/Receipts/iNodeClient.pkg")
        }
        return paths.filter(pathExists).sorted()
    }

    /// Removes every detected stock component using native administrator
    /// cleanup only. The vendor `uninstall.sh` is intentionally NOT executed as
    /// root because stock `postinstall` leaves `/Applications/iNodeClient`
    /// group-writable (`0775 root:admin`), `uninstall.sh` runs unverified helper
    /// scripts (`StopService.sh`), and it sweeps unrelated `/usr/local/lib/libACE*`,
    /// `libdnet*`, and `libwx*` libraries. The action is considered successful
    /// only if a fresh scan finds nothing.
    static func runStockUninstall(status: StockInstallationStatus,
                                  completion: @escaping (Result<LocalizedMessage, Error>) -> Void) {
        guard !status.isClean else {
            let message = LocalizedMessage(key: "cleanup.error.none_detected")
            completion(.failure(LegacyCleanupError(message: message)))
            return
        }

        runAdmin(nativeCleanupCommand(for: status)) { result in
            switch result {
            case .success:
                DispatchQueue.global(qos: .userInitiated).async {
                    let after = scanStockInstallation()
                    DispatchQueue.main.async {
                        if after.isClean {
                            completion(.success(LocalizedMessage(key: "cleanup.success.clean")))
                        } else {
                            let message = LocalizedMessage(
                                key: "cleanup.error.remaining",
                                .message(after.remainingSummaryMessage)
                            )
                            completion(.failure(LegacyCleanupError(message: message)))
                        }
                    }
                }
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    private static func nativeCleanupCommand(for status: StockInstallationStatus) -> String {
        var commands: [String] = []
        for label in daemonLabels {
            commands.append("/bin/launchctl bootout system/\(shellQuote(label)) >/dev/null 2>&1 || true")
        }
        for name in stockProcessNames {
            commands.append("/usr/bin/pkill -x \(shellQuote(name)) >/dev/null 2>&1 || true")
        }
        commands.append("/bin/sleep 1")
        for name in stockProcessNames {
            commands.append("/usr/bin/pkill -9 -x \(shellQuote(name)) >/dev/null 2>&1 || true")
        }

        // Use only fixed vendor paths and paths produced by the scan. Do not
        // sweep generic library names (such as libwx or libACE) that could
        // belong to unrelated software.
        var paths = [
            appBundlePath,
            launchDaemonPath,
            startupItemPath,
            "/Library/Receipts/iNodeClient.pkg",
            "/etc/iNode",
            "/var/log/inodeinstall.log",
        ]
        paths.append(contentsOf: status.libraryPaths)
        paths.append(contentsOf: status.receiptPaths)
        let uniquePaths = Array(Set(paths)).sorted()
        commands.append("/bin/rm -rf -- \(uniquePaths.map(shellQuote).joined(separator: " ")) || true")
        return commands.joined(separator: "; ")
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func runAdmin(_ shellCommand: String, completion: @escaping (Result<LocalizedMessage, Error>) -> Void) {
        let escaped = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script]
            let outputPipe = Pipe()
            let errorPipe = Pipe()
            process.standardOutput = outputPipe
            process.standardError = errorPipe
            do {
                try process.run()
                var outputData = Data()
                var errorData = Data()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                group.wait()
                process.waitUntilExit()
                let output = String(data: outputData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let errorText = String(data: errorData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if process.terminationStatus == 0 {
                    let message = output.isEmpty
                        ? LocalizedMessage(key: "common.done")
                        : LocalizedMessage.verbatim(output)
                    DispatchQueue.main.async { completion(.success(message)) }
                } else {
                    let status = process.terminationStatus
                    let message: LocalizedMessage
                    if errorText.isEmpty {
                        message = LocalizedMessage(key: "cleanup.error.admin_exit", .int(Int(status)))
                    } else {
                        message = LocalizedMessage.verbatim(errorText)
                    }
                    let error = LegacyCleanupError(message: message)
                    DispatchQueue.main.async { completion(.failure(error)) }
                }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }
}
