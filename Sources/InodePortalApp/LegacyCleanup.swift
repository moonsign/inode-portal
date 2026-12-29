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
        var parts: [String] = []
        if language == .english {
            if appPresent { parts.append("stock app") }
            if uninstallerPresent { parts.append("uninstaller") }
            if launchDaemonPresent { parts.append("LaunchDaemon file") }
            if startupItemPresent { parts.append("StartupItem") }
            if !loadedDaemonLabels.isEmpty {
                parts.append("loaded services (\(loadedDaemonLabels.joined(separator: ", ")))")
            }
            if !runningProcesses.isEmpty {
                parts.append("running processes (\(runningProcesses.joined(separator: ", ")))")
            }
            if !libraryPaths.isEmpty {
                parts.append("\(libraryPaths.count) \(libraryPaths.count == 1 ? "stock library" : "stock libraries")")
            }
            if !receiptPaths.isEmpty {
                parts.append("\(receiptPaths.count) \(receiptPaths.count == 1 ? "vendor receipt" : "vendor receipts")")
            }
            if configPresent { parts.append("/etc/iNode config") }
        } else {
            if appPresent { parts.append("原版应用") }
            if uninstallerPresent { parts.append("卸载脚本") }
            if launchDaemonPresent { parts.append("LaunchDaemon 文件") }
            if startupItemPresent { parts.append("StartupItem") }
            if !loadedDaemonLabels.isEmpty {
                parts.append("已加载的服务（\(loadedDaemonLabels.joined(separator: "、"))）")
            }
            if !runningProcesses.isEmpty {
                parts.append("运行中的进程（\(runningProcesses.joined(separator: "、"))）")
            }
            if !libraryPaths.isEmpty { parts.append("\(libraryPaths.count) 个原版库") }
            if !receiptPaths.isEmpty { parts.append("\(receiptPaths.count) 个厂商收据") }
            if configPresent { parts.append("/etc/iNode 配置") }
        }
        return parts.joined(separator: language == .english ? ", " : "、")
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
            let message = LocalizedMessage(
                "No stock iNodeClient components were detected.",
                "未检测到原版 iNodeClient 组件。"
            )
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
                            completion(.success(LocalizedMessage(
                                "Final scan is clean: no stock app, services, libraries, receipts, or config remain.",
                                "最终扫描通过：没有原版应用、服务、库、安装收据或配置残留。"
                            )))
                        } else {
                            let message = LocalizedMessage(
                                "Cleanup finished, but stock components remain: \(after.remainingSummary(.english)).",
                                "清理已完成，但仍检测到原版组件：\(after.remainingSummary(.chinese))。"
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
                        ? LocalizedMessage("Done.", "完成。")
                        : LocalizedMessage(output, output)
                    DispatchQueue.main.async { completion(.success(message)) }
                } else {
                    let status = process.terminationStatus
                    let message: LocalizedMessage
                    if errorText.isEmpty {
                        message = LocalizedMessage(
                            "Administrator action failed (exit \(status)).",
                            "管理员操作失败（退出码 \(status)）。"
                        )
                    } else {
                        message = LocalizedMessage(errorText, errorText)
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
