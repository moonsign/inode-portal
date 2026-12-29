import SwiftUI
import AppKit
import Network
import SystemConfiguration
import Security
import InodePortalCore

struct RouteTableFailure: LocalizedError {
    let message: LocalizedMessage
    var errorDescription: String? { message.english }
}

enum RouteTableService {
    private static let netstatPath = "/usr/sbin/netstat"
    private static let routePath = "/sbin/route"

    static func readSnapshot() -> Result<RouteTableSnapshot, RouteTableFailure> {
        let table = runReadOnly(executable: netstatPath, arguments: ["-rn", "-f", "inet"])
        guard table.status == 0 else {
            let detail = table.error.isEmpty ? "netstat exited \(table.status)." : table.error
            return .failure(RouteTableFailure(message: LocalizedMessage(
                "Could not read the IPv4 route table: \(detail)",
                "无法读取 IPv4 路由表：\(detail)"
            )))
        }
        let effective = runReadOnly(executable: routePath, arguments: ["-n", "get", "default"])
        return .success(RouteTableParser.parse(
            netstatOutput: table.output,
            effectiveDefaultOutput: effective.status == 0 ? effective.output : "",
            readAt: Date()
        ))
    }

    private struct ProcessOutput {
        let status: Int32
        let output: String
        let error: String
    }

    private static func runReadOnly(executable: String, arguments: [String]) -> ProcessOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        environment["LANG"] = "C"
        process.environment = environment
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
            let error = String(data: errorData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return ProcessOutput(status: process.terminationStatus, output: output, error: error)
        } catch {
            return ProcessOutput(status: -1, output: "", error: error.localizedDescription)
        }
    }

}

private typealias RouteAuthorizationExecuteFunction = @convention(c) (
    AuthorizationRef,
    UnsafePointer<CChar>,
    AuthorizationFlags,
    UnsafePointer<UnsafeMutablePointer<CChar>?>,
    UnsafeMutablePointer<UnsafeMutablePointer<FILE>?>?
) -> OSStatus

/// `AuthorizationExecuteWithPrivileges` is still exported by Security.framework
/// but unavailable to Swift at compile time. Resolve it dynamically so one
/// AuthorizationRef can be reused for the whole app process.
private let routeAuthorizationExecute: RouteAuthorizationExecuteFunction? = {
    guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
          let symbol = dlsym(handle, "AuthorizationExecuteWithPrivileges") else {
        return nil
    }
    return unsafeBitCast(symbol, to: RouteAuthorizationExecuteFunction.self)
}()

/// Holds one Authorization Services reference so the administrator password is
/// requested once per app process, not once per route add/delete.
struct RouteAdministratorCommand {
    let arguments: [String]
    let ignoreFailure: Bool
}

final class RouteAdministrator {
    static let shared = RouteAdministrator()

    private let lock = NSLock()
    private var authorization: AuthorizationRef?
    private let queue = DispatchQueue(label: "dev.inodeportal.app.route-admin", qos: .userInitiated)

    private init() {}

    deinit {
        if let authorization {
            AuthorizationFree(authorization, [.destroyRights])
        }
    }

    /// Run several `/sbin/route` invocations under one cached authorization in
    /// a single privileged shell invocation. Delete failures can be ignored so
    /// the delete/add sequence succeeds even when a destination was not present
    /// yet.
    func executeBatch(commands: [RouteAdministratorCommand],
                      completion: @escaping (Result<LocalizedMessage, RouteTableFailure>) -> Void) {
        queue.async { [self] in
            lock.lock()
            defer { lock.unlock() }
            let result = runBatchLocked(commands: commands)
            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    private func invalidateAuthorizationLocked() {
        if let authorization {
            AuthorizationFree(authorization, [.destroyRights])
            self.authorization = nil
        }
    }

    private func runBatchLocked(commands: [RouteAdministratorCommand]) -> Result<LocalizedMessage, RouteTableFailure> {
        guard !commands.isEmpty else {
            return .success(LocalizedMessage("Done.", "完成。"))
        }
        // Encode each command as [mode ("ignore"|"strict"), argc, arg1, ..., argN]
        // passed purely through positional parameters ("$@"), never interpolated.
        var batchArguments: [String] = []
        for command in commands {
            batchArguments.append(command.ignoreFailure ? "ignore" : "strict")
            batchArguments.append(String(command.arguments.count))
            batchArguments.append(contentsOf: command.arguments)
        }
        let script = """
        rc=0
        while [ "$#" -gt 0 ]; do
          mode="$1"; shift
          count="$1"; shift
          cmd_out=""
          # Copy count positional arguments into an array-free POSIX invocation.
          case "$count" in
            1) cmd_out="$(/sbin/route "$1" 2>&1)"; cmd_rc=$?; shift 1 ;;
            2) cmd_out="$(/sbin/route "$1" "$2" 2>&1)"; cmd_rc=$?; shift 2 ;;
            3) cmd_out="$(/sbin/route "$1" "$2" "$3" 2>&1)"; cmd_rc=$?; shift 3 ;;
            4) cmd_out="$(/sbin/route "$1" "$2" "$3" "$4" 2>&1)"; cmd_rc=$?; shift 4 ;;
            5) cmd_out="$(/sbin/route "$1" "$2" "$3" "$4" "$5" 2>&1)"; cmd_rc=$?; shift 5 ;;
            6) cmd_out="$(/sbin/route "$1" "$2" "$3" "$4" "$5" "$6" 2>&1)"; cmd_rc=$?; shift 6 ;;
            7) cmd_out="$(/sbin/route "$1" "$2" "$3" "$4" "$5" "$6" "$7" 2>&1)"; cmd_rc=$?; shift 7 ;;
            *) cmd_out="Unsupported route argument count: $count"; cmd_rc=1; break ;;
          esac
          if [ "$cmd_rc" -ne 0 ] && [ "$mode" = "strict" ]; then
            printf '%s\\n' "$cmd_out"
            rc="$cmd_rc"
            break
          fi
        done
        printf '\\n__INODE_ROUTE_EXIT__=%s\\n' "$rc"
        exit "$rc"
        """
        return executeScriptLocked(script: script, arguments: batchArguments, allowRetryOnAuthReset: true)
    }

    private func executeScriptLocked(script: String,
                                     arguments: [String],
                                     allowRetryOnAuthReset: Bool) -> Result<LocalizedMessage, RouteTableFailure> {
        let hadCachedAuthorization = authorization != nil
        let reference: AuthorizationRef
        do {
            reference = try authorizedReferenceLocked()
        } catch let failure as RouteTableFailure {
            return .failure(failure)
        } catch {
            return .failure(RouteTableFailure(message: LocalizedMessage(
                "Administrator authorization failed: \(error.localizedDescription)",
                "管理员授权失败：\(error.localizedDescription)"
            )))
        }

        let toolArguments = ["-c", script, "inode-route-helper"] + arguments
        let allocated = toolArguments.map { strdup($0) }
        guard !allocated.contains(where: { $0 == nil }) else {
            for pointer in allocated { free(pointer) }
            return .failure(RouteTableFailure(message: LocalizedMessage(
                "Could not allocate memory for the administrator route command.",
                "无法为管理员路由命令分配内存。"
            )))
        }
        let argv = allocated + [nil]
        var pipe: UnsafeMutablePointer<FILE>?
        guard let execute = routeAuthorizationExecute else {
            for pointer in allocated { free(pointer) }
            return .failure(RouteTableFailure(message: LocalizedMessage(
                "The system administrator execution API is unavailable.",
                "系统管理员执行 API 不可用。"
            )))
        }
        let status = argv.withUnsafeBufferPointer { buffer in
            "/bin/sh".withCString { path in
                execute(reference, path, AuthorizationFlags(), buffer.baseAddress!, &pipe)
            }
        }
        for pointer in allocated {
            free(pointer)
        }
        guard status == errAuthorizationSuccess else {
            if status != errAuthorizationCanceled {
                invalidateAuthorizationLocked()
                // If a previously cached authorization expired or became invalid,
                // retry once so the user gets a fresh prompt instead of a wedged ref.
                if hadCachedAuthorization && allowRetryOnAuthReset {
                    return executeScriptLocked(script: script, arguments: arguments, allowRetryOnAuthReset: false)
                }
            }
            return .failure(RouteTableFailure(message: authorizationFailure(status)))
        }
        guard let pipe else {
            return .failure(RouteTableFailure(message: LocalizedMessage(
                "Administrator action did not return a result pipe.",
                "管理员操作未返回结果管道。"
            )))
        }
        let output = drain(pipe)
        let marker = "__INODE_ROUTE_EXIT__="
        guard let range = output.range(of: marker, options: .backwards) else {
            let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(RouteTableFailure(message: LocalizedMessage(
                detail.isEmpty ? "Administrator route command returned no status." : detail,
                detail.isEmpty ? "管理员路由命令未返回状态。" : detail
            )))
        }
        let codeText = output[range.upperBound...]
            .prefix(while: { $0 != "\n" && $0 != "\r" && $0 != " " })
        let code = Int(codeText) ?? -1
        let detail = output[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        if code == 0 {
            return .success(LocalizedMessage("Done.", "完成。"))
        }
        let text = detail.isEmpty ? "route exited \(code)." : detail
        return .failure(RouteTableFailure(message: LocalizedMessage(text, text)))
    }

    private func authorizedReferenceLocked() throws -> AuthorizationRef {
        if let authorization { return authorization }
        var reference: AuthorizationRef?
        let createStatus = AuthorizationCreate(nil, nil, [], &reference)
        guard createStatus == errAuthorizationSuccess, let reference else {
            throw RouteTableFailure(message: authorizationFailure(createStatus))
        }
        let copyStatus: OSStatus = kAuthorizationRightExecute.withCString { rightName in
            var item = AuthorizationItem(
                name: rightName,
                valueLength: 0,
                value: nil,
                flags: 0
            )
            return withUnsafeMutablePointer(to: &item) { itemPointer in
                var rights = AuthorizationRights(count: 1, items: itemPointer)
                let flags: AuthorizationFlags = [.interactionAllowed, .extendRights, .preAuthorize]
                return AuthorizationCopyRights(reference, &rights, nil, flags, nil)
            }
        }
        guard copyStatus == errAuthorizationSuccess else {
            AuthorizationFree(reference, [])
            throw RouteTableFailure(message: authorizationFailure(copyStatus))
        }
        authorization = reference
        return reference
    }

    private func authorizationFailure(_ status: OSStatus) -> LocalizedMessage {
        if status == errAuthorizationCanceled {
            return LocalizedMessage(
                "Administrator authorization was cancelled.",
                "管理员授权已取消。"
            )
        }
        if status == errAuthorizationDenied {
            return LocalizedMessage(
                "Administrator authorization was denied.",
                "管理员授权被拒绝。"
            )
        }
        return LocalizedMessage(
            "Administrator authorization failed (code \(status)).",
            "管理员授权失败（代码 \(status)）。"
        )
    }

    private func drain(_ pipe: UnsafeMutablePointer<FILE>) -> String {
        let fd = fileno(pipe)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress, raw.count)
            }
            if count > 0 {
                data.append(contentsOf: buffer[0..<count])
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
        fclose(pipe)
        return String(decoding: data, as: UTF8.self)
    }
}

final class NetworkConfigurationMonitor {
    fileprivate let handler: () -> Void
    private var store: SCDynamicStore?
    private var source: CFRunLoopSource?

    init(handler: @escaping () -> Void) {
        self.handler = handler
    }

    func start() {
        guard source == nil else { return }
        var context = SCDynamicStoreContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        guard let store = SCDynamicStoreCreate(
            kCFAllocatorDefault,
            "dev.inodeportal.app.route-monitor" as CFString,
            routeNetworkChangedCallback,
            &context
        ) else { return }
        let patterns = [
            "State:/Network/Global/IPv4",
            "State:/Network/Service/.*/IPv4",
            "State:/Network/Interface/.*/IPv4",
        ] as CFArray
        guard SCDynamicStoreSetNotificationKeys(store, nil, patterns),
              let source = SCDynamicStoreCreateRunLoopSource(kCFAllocatorDefault, store, 0) else {
            return
        }
        self.store = store
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    func stop() {
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        source = nil
        store = nil
    }

    deinit {
        stop()
    }
}

private func routeNetworkChangedCallback(_ center: SCDynamicStore?,
                                         _ changedKeys: CFArray?,
                                         _ info: UnsafeMutableRawPointer?) {
    guard let info else { return }
    let monitor = Unmanaged<NetworkConfigurationMonitor>.fromOpaque(info).takeUnretainedValue()
    DispatchQueue.main.async {
        monitor.handler()
    }
}

final class RouteTableStore: ObservableObject {
    @Published private(set) var snapshot: RouteTableSnapshot?
    @Published var selectedRouteID: String?
    @Published private(set) var isRefreshing = false
    @Published private(set) var readFailure: LocalizedMessage?

    private let fixtureEnabled: Bool = {
        #if DEBUG
        return ProcessInfo.processInfo.environment["INODE_SNAPSHOT_ROUTE_FIXTURE"] == "1"
        #else
        return false
        #endif
    }()
    private let operationQueue = DispatchQueue(label: "dev.inodeportal.app.routes", qos: .userInitiated)
    private let pathMonitorQueue = DispatchQueue(label: "dev.inodeportal.app.route-path-monitor", qos: .utility)
    private var pathMonitor: NWPathMonitor?
    private var configurationMonitor: NetworkConfigurationMonitor?
    private var pollTimer: Timer?
    private var pendingNetworkRefresh: DispatchWorkItem?
    private var started = false
    private var refreshInFlight = false
    private var refreshAgain = false

    func start() {
        guard !started else { return }
        started = true
        if fixtureEnabled {
            snapshot = Self.fixtureSnapshot()
            return
        }
        let pathMonitor = NWPathMonitor()
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            DispatchQueue.main.async {
                self?.scheduleNetworkRefresh()
            }
        }
        self.pathMonitor = pathMonitor
        pathMonitor.start(queue: pathMonitorQueue)

        let configurationMonitor = NetworkConfigurationMonitor { [weak self] in
            self?.scheduleNetworkRefresh()
        }
        self.configurationMonitor = configurationMonitor
        configurationMonitor.start()

        let timer = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.pollTick()
        }
        pollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        refresh(showProgress: false)
    }

    func stop() {
        guard started else { return }
        started = false
        pendingNetworkRefresh?.cancel()
        pendingNetworkRefresh = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        configurationMonitor?.stop()
        configurationMonitor = nil
        pollTimer?.invalidate()
        pollTimer = nil
    }

    deinit {
        stop()
    }

    private func pollTick() {
        guard started, !fixtureEnabled, !NSApp.isHidden else { return }
        let windowVisible = NSApp.windows.contains(where: {
            $0.isVisible && !$0.isMiniaturized && $0.contentView != nil
        })
        guard windowVisible else { return }
        refresh(showProgress: false)
    }

    private func scheduleNetworkRefresh() {
        guard started else { return }
        pendingNetworkRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pendingNetworkRefresh = nil
            self?.refresh(showProgress: false)
        }
        pendingNetworkRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    func refresh(showProgress: Bool = false) {
        guard !fixtureEnabled else { return }
        guard !refreshInFlight else {
            refreshAgain = true
            return
        }
        refreshInFlight = true
        if showProgress { isRefreshing = true }
        operationQueue.async { [weak self] in
            let result = RouteTableService.readSnapshot()
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshInFlight = false
                self.isRefreshing = false
                switch result {
                case .success(let snapshot):
                    self.snapshot = snapshot
                    self.readFailure = nil
                    if let selected = self.selectedRouteID,
                       !snapshot.routes.contains(where: { $0.id == selected }) {
                        self.selectedRouteID = nil
                    }
                case .failure(let failure):
                    self.readFailure = failure.message
                }
                if self.refreshAgain {
                    self.refreshAgain = false
                    if self.started { self.refresh(showProgress: false) }
                }
            }
        }
    }

    /// Returns a validation error without starting an operation, or nil when
    /// the administrator request was started.
    static func fixtureSnapshot() -> RouteTableSnapshot {
        let table = """
        Routing tables

        Internet:
        Destination        Gateway            Flags               Netif Expire
        default            link#24            UCSg                utun4
        default            192.0.2.254        UGScIg              en0
        198.51.100/24      192.0.2.254        UGSc                en0
        203.0.113/24       203.0.113.254      UGSc                en0
        
        192.0.2.0/24       link#14            UCS                 en0      !
        192.0.2.42         link#14            UHLWI               en0
        """
        let effective = """
           route to: default
        destination: default
           mask: default
        interface: utun4
           flags: <UP,DONE,CLONING,STATIC,GLOBAL>
        """
        return RouteTableParser.parse(
            netstatOutput: table,
            effectiveDefaultOutput: effective,
            readAt: Date()
        )
    }
}

struct RouteTableView: View {
    @EnvironmentObject private var languageStore: LanguageStore
    @StateObject private var store = RouteTableStore()

    private var language: AppLanguage { languageStore.language }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let snapshot = store.snapshot {
                routeTable(snapshot)
                tableFooter(snapshot)
            } else if let readFailure = store.readFailure {
                readFailureView(readFailure)
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(language.text("Reading the IPv4 route table…", "正在读取 IPv4 路由表…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 150)
            }

            actionRow
            operationMessage
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            store.start()
        }
        .onDisappear {
            store.stop()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in
            store.stop()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didUnhideNotification)) { _ in
            store.start()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { _ in
            store.stop()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didDeminiaturizeNotification)) { _ in
            store.start()
        }
    }

    private func routeTable(_ snapshot: RouteTableSnapshot) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: 0) {
                tableHeader
                Divider()
                ForEach(snapshot.routes) { route in
                    routeRow(route, snapshot: snapshot)
                }
                if snapshot.routes.isEmpty {
                    Text(language.text("No IPv4 routes were returned.", "未返回 IPv4 路由。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 120)
                }
            }
        }
        .frame(minHeight: 110, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: appInnerPillRadius(glassOuter: 24, padding: 14, legacyRadius: 8), style: .continuous)
                .fill(Color.primary.opacity(0.025))
        )
        .overlay(
            RoundedRectangle(cornerRadius: appInnerPillRadius(glassOuter: 24, padding: 14, legacyRadius: 8), style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var tableHeader: some View {
        HStack(spacing: 8) {
            Color.clear.frame(width: 18, height: 1)
            tableCell(language.text("Destination", "目标"), width: 150, alignment: .leading)
            tableCell(language.text("Gateway", "网关"), width: 160, alignment: .leading)
            tableCell(language.text("Interface", "接口"), width: 70, alignment: .leading)
            tableCell(language.text("Flags", "标志"), width: 78, alignment: .leading)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 7)
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(.secondary)
    }

    private func routeRow(_ route: RouteEntry, snapshot: RouteTableSnapshot) -> some View {
        let selected = store.selectedRouteID == route.id
        let effective = snapshot.isEffectiveDefault(route)
        return Button {
            store.selectedRouteID = route.id
        } label: {
            HStack(spacing: 8) {
                ZStack {
                    if effective {
                        Image(systemName: "arrow.right.circle.fill")
                            .foregroundStyle(onlineGreen)
                            .help(language.text("Effective default route", "当前生效的默认路由"))
                    } else if route.isDefault {
                        Image(systemName: "arrow.right.circle")
                            .foregroundStyle(.orange)
                            .help(language.text("Additional default route", "其他默认路由"))
                    } else if !RouteCommandBuilder.canDelete(route) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(.secondary)
                            .help(language.text("Interface/link route", "接口/链路路由"))
                    }
                }
                .frame(width: 18, height: 16)
                Text(route.destination)
                    .frame(width: 150, alignment: .leading)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(route.gateway)
                    .frame(width: 160, alignment: .leading)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(route.interface)
                    .frame(width: 70, alignment: .leading)
                    .lineLimit(1)
                Text(route.flags)
                    .frame(width: 78, alignment: .leading)
                    .lineLimit(1)
            }
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(route.isDefault ? Color.primary : Color.primary.opacity(0.88))
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(selected ? appAccent.opacity(0.14) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(routeHelp(route, effective: effective))
    }

    private func tableCell(_ text: String, width: CGFloat, alignment: Alignment) -> some View {
        Text(text)
            .frame(width: width, alignment: alignment)
            .lineLimit(1)
    }

    private func routeHelp(_ route: RouteEntry, effective: Bool) -> String {
        var parts: [String] = []
        if effective { parts.append(language.text("Effective default route", "当前生效的默认路由")) }
        else if route.isDefault { parts.append(language.text("Additional default route", "其他默认路由")) }
        if let expire = route.expire, !expire.isEmpty {
            parts.append(language.text("Expire: \(expire)", "过期：\(expire)"))
        }
        if !RouteCommandBuilder.canDelete(route) {
            parts.append(language.text("Interface/link route", "接口/链路路由"))
        }
        return parts.joined(separator: " · ")
    }

    private func tableFooter(_ snapshot: RouteTableSnapshot) -> some View {
        HStack(spacing: 8) {
            Text(language.text(
                "\(snapshot.routes.count) routes",
                "\(snapshot.routes.count) 条路由"
            ))
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer()
            Text(language.text(
                "Updated \(timeString(snapshot.readAt))",
                "更新于 \(timeString(snapshot.readAt))"
            ))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var actionRow: some View {
        HStack(spacing: 10) {
            Button {
                store.refresh(showProgress: true)
            } label: {
                Label(language.text("Refresh", "刷新"), systemImage: "arrow.clockwise")
            }
            .appSecondaryButton()
            .controlSize(.small)
            if store.isRefreshing {
                ProgressView().controlSize(.small)
            }
            Spacer()
            Label(language.text("Review only", "仅供查看"), systemImage: "eye")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var operationMessage: some View {
        if let readFailure = store.readFailure, store.snapshot != nil {
            messageBanner(readFailure, isError: true)
        }
    }

    private func readFailureView(_ failure: LocalizedMessage) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(failure.text(language))
                .font(.caption)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, minHeight: 150)
        .padding(.horizontal, 20)
    }

    private func messageBanner(_ message: LocalizedMessage, isError: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(isError ? Color.red : onlineGreen)
                .font(.caption)
            Text(message.text(language))
                .font(.caption)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill((isError ? Color.red : onlineGreen).opacity(0.10))
        )
    }

    private func timeString(_ date: Date) -> String {
        AppTimeFormat.mediumTime(date)
    }
}
