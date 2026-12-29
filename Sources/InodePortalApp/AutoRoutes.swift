import SwiftUI
import AppKit
import Combine
import LocalAuthentication
import Network
import UniformTypeIdentifiers
import InodePortalCore

private enum RouteConfigImportError: Error, CustomStringConvertible {
    case fileTooLarge

    var description: String {
        "The route configuration file is too large (maximum 2 MB)."
    }
}

enum AutoRouteAuthorizationStage {
    case biometric
    case administrator
}

struct AutoRouteAppliedRoute: Codable, Equatable {
    let destination: String
    let gateway: String
}

struct AutoRouteAppliedRecord: Codable, Equatable {
    let profileIDs: [String]
    let timestamp: Date
    let routes: [AutoRouteAppliedRoute]
}

private enum RouteBiometricGate {
    static func authorize(reason: String,
                          completion: @escaping (Bool, LocalizedMessage?) -> Void) {
        let context = LAContext()
        var authError: NSError?
        let policy: LAPolicy
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &authError) {
            policy = .deviceOwnerAuthenticationWithBiometrics
        } else if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError) {
            policy = .deviceOwnerAuthentication
        } else {
            let detail = authError?.localizedDescription ?? "not available"
            DispatchQueue.main.async {
                completion(false, LocalizedMessage(
                    "Touch ID or device authentication is unavailable: \(detail)",
                    "触控 ID 或设备认证不可用：\(detail)"
                ))
            }
            return
        }
        context.evaluatePolicy(policy, localizedReason: reason) { success, error in
            DispatchQueue.main.async {
                if success {
                    completion(true, nil)
                    return
                }
                if let laError = error as? LAError {
                    switch laError.code {
                    case .userCancel, .systemCancel, .appCancel:
                        completion(false, LocalizedMessage(
                            "Touch ID was cancelled; routes were not applied.",
                            "触控 ID 已取消；未应用路由。"
                        ))
                    case .authenticationFailed:
                        completion(false, LocalizedMessage(
                            "Touch ID authentication failed; routes were not applied.",
                            "触控 ID 认证失败；未应用路由。"
                        ))
                    case .biometryNotAvailable, .biometryNotEnrolled, .biometryLockout, .passcodeNotSet:
                        completion(false, LocalizedMessage(
                            "Touch ID is unavailable or locked; routes were not applied.",
                            "触控 ID 不可用或已锁定；未应用路由。"
                        ))
                    default:
                        completion(false, LocalizedMessage(
                            "Authentication failed: \(laError.localizedDescription)",
                            "认证失败：\(laError.localizedDescription)"
                        ))
                    }
                } else {
                    let detail = error?.localizedDescription ?? "unknown error"
                    completion(false, LocalizedMessage(
                        "Authentication failed: \(detail)",
                        "认证失败：\(detail)"
                    ))
                }
            }
        }
    }
}

final class LocationRouteStore: ObservableObject {
    private enum Keys {
        static let config = "autoRouteConfigV1"
        static let autoApply = "autoRouteAutoApplyEnabled"
        static let lastApplied = "autoRouteLastAppliedV1"
    }

    @Published private(set) var config: LocationRouteConfig
    @Published var autoApplyEnabled: Bool {
        didSet {
            defaults.set(autoApplyEnabled, forKey: Keys.autoApply)
            if autoApplyEnabled, started, !fixtureEnabled, !isApplying {
                lastAutoAttemptSignature = nil
                refresh(triggerAutoApply: true)
            }
        }
    }
    @Published private(set) var localAddresses: [LocalIPv4Address] = []
    @Published private(set) var plan: LocationRoutePlan = .empty
    @Published private(set) var snapshot: RouteTableSnapshot?
    @Published private(set) var readFailure: LocalizedMessage?
    @Published private(set) var isRefreshing = false
    @Published private(set) var isApplying = false
    @Published private(set) var authorizationStage: AutoRouteAuthorizationStage?
    @Published private(set) var statusMessage: LocalizedMessage?
    @Published private(set) var statusIsError = false
    @Published private(set) var lastApplied: AutoRouteAppliedRecord?

    var onLog: ((LocalizedMessage) -> Void)?
    var language: AppLanguage = .english

    private let defaults: UserDefaults
    private let operationQueue = DispatchQueue(label: "dev.inodeportal.app.auto-routes", qos: .userInitiated)
    private let pathMonitorQueue = DispatchQueue(label: "dev.inodeportal.app.auto-routes-path-monitor", qos: .utility)
    private var pathMonitor: NWPathMonitor?
    private var configurationMonitor: NetworkConfigurationMonitor?
    private var pendingNetworkRefresh: DispatchWorkItem?
    private var refreshInFlight = false
    private var refreshAgain = false
    private var pendingAutoCheck = false
    private var started = false
    private var lastAutoAttemptSignature: String?

    private var fixtureEnabled: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["INODE_SNAPSHOT_ROUTE_FIXTURE"] == "1"
        #else
        return false
        #endif
    }

    private var autoApplySuppressed: Bool {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        return fixtureEnabled
            || environment["INODE_SNAPSHOT_PATH"] != nil
            || environment["INODE_SNAPSHOT_OFFLINE"] == "1"
            || environment["INODE_SNAPSHOT_ONLINE"] == "1"
        #else
        return false
        #endif
    }

    var isPlanSatisfied: Bool {
        guard let snapshot else { return false }
        return plan.isSatisfied(by: snapshot)
    }

    var canApply: Bool {
        !plan.isEmpty && !isApplying && !fixtureEnabled
    }

    /// Auto apply stays off by default and can only be switched on once a
    /// configured location actually matches a local IPv4 address and produces
    /// at least one route. When it is already on, always allow turning it off.
    var canToggleAutoApply: Bool {
        if isApplying { return false }
        if autoApplyEnabled { return true }
        return !plan.isEmpty && !plan.routes.isEmpty
    }

    private static let snapshotFixtureConfig = LocationRouteConfig(
        version: 1,
        locations: [
            LocationRouteProfile(
                id: "lab-a",
                match: ["192.0.2.*"],
                gateway: "192.0.2.254",
                routes: ["198.51.100.0/24"]
            ),
            LocationRouteProfile(
                id: "lab-vpn",
                match: ["203.0.113.*"],
                gateway: "203.0.113.254",
                routes: ["203.0.113.0/24"]
            ),
        ]
    )

    init() {
        let defaults = UserDefaults.standard
        self.defaults = defaults
        #if DEBUG
        if ProcessInfo.processInfo.environment["INODE_SNAPSHOT_ROUTE_FIXTURE"] == "1" {
            self.config = Self.snapshotFixtureConfig
            self.autoApplyEnabled = false
            self.lastApplied = nil
            return
        }
        #endif
        let loadedConfig: LocationRouteConfig
        if let data = defaults.data(forKey: Keys.config),
           let saved = try? LocationRouteConfig.decode(from: data) {
            loadedConfig = saved
        } else {
            loadedConfig = .empty
        }
        self.config = loadedConfig
        if loadedConfig.locations.isEmpty {
            // No rules means Auto apply cannot run; clear any stale saved
            // on-state or applied record from an older config.
            self.autoApplyEnabled = false
            self.lastApplied = nil
            defaults.removeObject(forKey: Keys.autoApply)
            defaults.removeObject(forKey: Keys.lastApplied)
        } else {
            self.autoApplyEnabled = defaults.bool(forKey: Keys.autoApply)
            if let data = defaults.data(forKey: Keys.lastApplied),
               let saved = try? JSONDecoder().decode(AutoRouteAppliedRecord.self, from: data) {
                self.lastApplied = saved
            } else {
                self.lastApplied = nil
            }
        }
    }

    func start() {
        guard !started else { return }
        started = true
        if fixtureEnabled {
            loadFixture()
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

        refresh(triggerAutoApply: true)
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
    }

    deinit {
        stop()
    }

    private func loadFixture() {
        let environment = ProcessInfo.processInfo.environment
        var addresses: [LocalIPv4Address] = []
        if let raw = environment["INODE_SNAPSHOT_ROUTE_FIXTURE_ADDRESSES"] {
            for part in raw.split(separator: ",") {
                let fields = part.split(separator: "=", maxSplits: 1).map(String.init)
                if fields.count == 2 {
                    addresses.append(LocalIPv4Address(interfaceName: fields[0], address: fields[1]))
                }
            }
        }
        if addresses.isEmpty {
            addresses = [
                LocalIPv4Address(interfaceName: "en0", address: "192.0.2.42"),
                LocalIPv4Address(interfaceName: "utun4", address: "203.0.113.42"),
            ]
        }
        localAddresses = addresses
        plan = LocationRoutePlanner.plan(config: config, localAddresses: addresses)
        snapshot = RouteTableStore.fixtureSnapshot()
        if let snapshot, plan.isSatisfied(by: snapshot) {
            lastApplied = AutoRouteAppliedRecord(
                profileIDs: plan.matchedProfileIDs,
                timestamp: Date(),
                routes: plan.routes.map {
                    AutoRouteAppliedRoute(destination: $0.destination, gateway: $0.gateway)
                }
            )
        }
    }

    private func scheduleNetworkRefresh() {
        guard started, !fixtureEnabled else { return }
        pendingNetworkRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pendingNetworkRefresh = nil
            self?.refresh(triggerAutoApply: true)
        }
        pendingNetworkRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    func refresh(showProgress: Bool = false, triggerAutoApply: Bool = false) {
        guard !fixtureEnabled else { return }
        if triggerAutoApply { pendingAutoCheck = true }
        if refreshInFlight {
            refreshAgain = true
            return
        }
        refreshInFlight = true
        if showProgress { isRefreshing = true }
        let configSnapshot = config
        operationQueue.async { [weak self] in
            let addresses = LocalIPv4Addresses.current()
            let result = RouteTableService.readSnapshot()
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshInFlight = false
                self.isRefreshing = false
                if self.config != configSnapshot {
                    let shouldAuto = self.pendingAutoCheck
                    self.pendingAutoCheck = false
                    self.refreshAgain = false
                    self.refresh(showProgress: showProgress, triggerAutoApply: shouldAuto)
                    return
                }
                self.localAddresses = addresses
                let newPlan = LocationRoutePlanner.plan(config: configSnapshot, localAddresses: addresses)
                self.plan = newPlan
                switch result {
                case .success(let snapshot):
                    self.snapshot = snapshot
                    self.readFailure = nil
                case .failure(let failure):
                    self.readFailure = failure.message
                }
                let shouldAuto = self.pendingAutoCheck
                self.pendingAutoCheck = false
                if self.refreshAgain {
                    self.refreshAgain = false
                    self.refresh(showProgress: false, triggerAutoApply: shouldAuto)
                    return
                }
                if shouldAuto {
                    self.considerAutoApply(for: newPlan, snapshot: self.snapshot)
                }
            }
        }
    }

    private func considerAutoApply(for plan: LocationRoutePlan, snapshot: RouteTableSnapshot?) {
        guard !plan.isEmpty,
              autoApplyEnabled,
              !autoApplySuppressed,
              !isApplying,
              let snapshot,
              !plan.isSatisfied(by: snapshot) else { return }
        let signature = planSignature(plan)
        guard lastAutoAttemptSignature != signature else { return }
        lastAutoAttemptSignature = signature
        apply(plan: plan, automatic: true)
    }

    private func planSignature(_ plan: LocationRoutePlan) -> String {
        let matches = plan.matches.map(\.profileID).joined(separator: ",")
        let routes = plan.routes.map { "\($0.destination)>\($0.gateway)>\($0.winningProfileID)" }
            .joined(separator: ";")
        return "\(matches)#\(routes)"
    }

    func applyNow() {
        guard !plan.isEmpty, !isApplying, !fixtureEnabled else { return }
        lastAutoAttemptSignature = nil
        apply(plan: plan, automatic: false)
    }

    private func apply(plan: LocationRoutePlan, automatic: Bool) {
        guard !plan.isEmpty else { return }
        isApplying = true
        statusIsError = false
        authorizationStage = .biometric
        statusMessage = LocalizedMessage("Waiting for Touch ID…", "正在等待触控 ID…")
        let names = plan.matchedProfileIDs.joined(separator: " + ")
        let reason = language.text("Apply network routes for \(names)", "为 \(names) 应用网络路由")
        RouteBiometricGate.authorize(reason: reason) { [weak self] authorized, failure in
            guard let self else { return }
            guard authorized else {
                self.finishApplyFailure(failure ?? LocalizedMessage(
                    "Authentication failed; routes were not applied.",
                    "认证失败；未应用路由。"
                ), automatic: automatic)
                return
            }
            if automatic && !self.autoApplyEnabled {
                self.finishApplyFailure(LocalizedMessage(
                    "Auto apply was turned off; routes were not applied.",
                    "自动应用已关闭；未应用路由。"
                ), automatic: automatic)
                return
            }
            if self.config.locations.isEmpty || self.plan != plan {
                self.finishApplyFailure(LocalizedMessage(
                    "Network or route rules changed during authentication; routes were not applied.",
                    "认证期间网络或路由规则已变化；未应用路由。"
                ), automatic: automatic)
                return
            }
            self.authorizationStage = .administrator
            self.statusMessage = LocalizedMessage(
                "Applying routes with administrator privileges…",
                "正在以管理员权限应用路由…"
            )
            self.executePrivileged(plan: plan, automatic: automatic)
        }
    }

    private func executePrivileged(plan: LocationRoutePlan, automatic: Bool) {
        var commands: [RouteAdministratorCommand] = []
        do {
            for route in plan.routes {
                let destination = try RouteCommandBuilder.normalizedDestination(route.destination)
                guard !LocationIPv4Network.isDefaultOrSplitDefault(destination) else {
                    throw LocationRouteConfigError.invalidRoute(
                        location: route.winningProfileID,
                        route: route.destination
                    )
                }
                let gateway = try RouteCommandBuilder.validatedGateway(route.gateway)
                if destination.hasSuffix("/32") {
                    let hostIP = String(destination.dropLast(3))
                    commands.append(RouteAdministratorCommand(
                        arguments: ["-n", "delete", "-host", hostIP],
                        ignoreFailure: true
                    ))
                }
                commands.append(RouteAdministratorCommand(
                    arguments: ["-n", "delete", "-net", destination],
                    ignoreFailure: true
                ))
                let add = try RouteCommandBuilder.addArguments(
                    destination: destination,
                    gateway: gateway
                )
                commands.append(RouteAdministratorCommand(arguments: add, ignoreFailure: false))
            }
        } catch {
            finishApplyFailure(LocalizedMessage(
                "The generated route plan was invalid: \(error.localizedDescription)",
                "生成的路由计划无效：\(error.localizedDescription)"
            ), automatic: automatic)
            return
        }
        RouteAdministrator.shared.executeBatch(commands: commands) { [weak self] result in
            guard let self else { return }
            self.isApplying = false
            self.authorizationStage = nil
            let names = plan.matchedProfileIDs.joined(separator: " + ")
            switch result {
            case .success:
                self.statusIsError = false
                self.lastApplied = AutoRouteAppliedRecord(
                    profileIDs: plan.matchedProfileIDs,
                    timestamp: Date(),
                    routes: plan.routes.map {
                        AutoRouteAppliedRoute(destination: $0.destination, gateway: $0.gateway)
                    }
                )
                self.saveLastApplied()
                self.lastAutoAttemptSignature = nil
                self.statusMessage = LocalizedMessage(
                    "Applied \(plan.routes.count) route(s) for \(names).",
                    "已为 \(names) 应用 \(plan.routes.count) 条路由。"
                )
                self.log(LocalizedMessage(
                    "Auto routes: applied \(plan.routes.count) route(s) for \(names).",
                    "自动路由：已为 \(names) 应用 \(plan.routes.count) 条路由。"
                ))
                self.refresh(triggerAutoApply: false)
            case .failure(let failure):
                self.finishApplyFailure(LocalizedMessage(
                    "Applying routes failed: \(failure.message.english)",
                    "应用路由失败：\(failure.message.chinese)"
                ), automatic: automatic)
            }
        }
    }

    private func finishApplyFailure(_ message: LocalizedMessage, automatic: Bool) {
        isApplying = false
        authorizationStage = nil
        statusIsError = true
        statusMessage = message
        log(LocalizedMessage(
            automatic ? "Auto routes: \(message.english)" : "Routes (manual apply): \(message.english)",
            automatic ? "自动路由：\(message.chinese)" : "路由（手动应用）：\(message.chinese)"
        ))
    }

    private func saveLastApplied() {
        if let lastApplied, let data = try? JSONEncoder().encode(lastApplied) {
            defaults.set(data, forKey: Keys.lastApplied)
        } else {
            defaults.removeObject(forKey: Keys.lastApplied)
        }
    }

    private func log(_ message: LocalizedMessage) {
        onLog?(message)
    }

    /// Validate, persist and activate an edited configuration. Returns a
    /// localized validation error without changing the current config when the
    /// draft is invalid.
    func updateConfig(_ candidate: LocationRouteConfig) -> LocalizedMessage? {
        do {
            let validated = try candidate.validated()
            config = validated
            if let encoded = try? validated.encodedJSON() {
                defaults.set(encoded, forKey: Keys.config)
            }
            if validated.locations.isEmpty {
                autoApplyEnabled = false
            }
            lastApplied = nil
            saveLastApplied()
            lastAutoAttemptSignature = nil
            statusIsError = false
            statusMessage = LocalizedMessage(
                "Saved \(validated.locations.count) route locations.",
                "已保存 \(validated.locations.count) 个路由位置。"
            )
            log(LocalizedMessage(
                "Auto routes: saved \(validated.locations.count) locations from the editor.",
                "自动路由：已通过编辑器保存 \(validated.locations.count) 个位置。"
            ))
            refresh(triggerAutoApply: false)
            return nil
        } catch {
            return configError(error)
        }
    }

    func exportConfig(to url: URL) {
        do {
            let data = try config.encodedJSON()
            try data.write(to: url, options: .atomic)
            statusIsError = false
            statusMessage = LocalizedMessage(
                "Exported \(config.locations.count) locations to \(url.lastPathComponent).",
                "已导出 \(config.locations.count) 个位置到 \(url.lastPathComponent)。"
            )
            log(LocalizedMessage(
                "Auto routes: exported config to \(url.lastPathComponent).",
                "自动路由：已导出配置到 \(url.lastPathComponent)。"
            ))
        } catch {
            let message = configError(error)
            statusIsError = true
            statusMessage = LocalizedMessage(
                "Export failed: \(message.english)",
                "导出失败：\(message.chinese)"
            )
        }
    }

    func importConfig(from url: URL) {
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey])
            if let size = values.fileSize, size > 2_000_000 {
                throw RouteConfigImportError.fileTooLarge
            }
            let data = try Data(contentsOf: url)
            let loaded = try LocationRouteConfig.decode(from: data)
            config = loaded
            if let encoded = try? loaded.encodedJSON() {
                defaults.set(encoded, forKey: Keys.config)
            }
            if loaded.locations.isEmpty {
                autoApplyEnabled = false
            }
            lastApplied = nil
            saveLastApplied()
            lastAutoAttemptSignature = nil
            statusIsError = false
            statusMessage = LocalizedMessage(
                "Imported \(loaded.locations.count) locations from \(url.lastPathComponent).",
                "已从 \(url.lastPathComponent) 导入 \(loaded.locations.count) 个位置。"
            )
            log(LocalizedMessage(
                "Auto routes: imported config from \(url.lastPathComponent).",
                "自动路由：已从 \(url.lastPathComponent) 导入配置。"
            ))
            refresh(triggerAutoApply: true)
        } catch {
            let message = configError(error)
            statusIsError = true
            statusMessage = LocalizedMessage(
                "Import failed: \(message.english)",
                "导入失败：\(message.chinese)"
            )
            log(LocalizedMessage(
                "Auto routes: import failed: \(message.english)",
                "自动路由：导入失败：\(message.chinese)"
            ))
        }
    }

    private func configError(_ error: Error) -> LocalizedMessage {
        if let configError = error as? LocationRouteConfigError {
            return localizedConfigError(configError)
        }
        if let importError = error as? RouteConfigImportError {
            switch importError {
            case .fileTooLarge:
                return LocalizedMessage(
                    importError.description,
                    "路由配置文件过大（最大 2 MB）。"
                )
            }
        }
        if error is DecodingError {
            return LocalizedMessage(
                "The file is not a valid route configuration JSON.",
                "该文件不是有效的路由配置 JSON。"
            )
        }
        return LocalizedMessage(error.localizedDescription, error.localizedDescription)
    }

    private func localizedConfigError(_ error: LocationRouteConfigError) -> LocalizedMessage {
        let chinese: String
        switch error {
        case .unsupportedVersion(let version):
            chinese = "不支持的路由配置版本 \(version)；仅支持版本 \(LocationRouteConfig.currentVersion)。"
        case .emptyLocations:
            chinese = "路由配置中不包含任何位置。"
        case .emptyLocationID:
            chinese = "存在名称/ID 为空的位置条目。"
        case .duplicateLocationID(let id):
            chinese = "位置 ID “\(id)” 重复出现。"
        case .emptyMatch(let id):
            chinese = "位置 “\(id)” 未配置匹配前缀。"
        case .invalidMatchPattern(let location, let pattern):
            chinese = "位置 “\(location)” 包含无效的 IPv4 匹配前缀 “\(pattern)”。"
        case .emptyRoutes(let id):
            chinese = "位置 “\(id)” 未配置目标网段。"
        case .invalidRoute(let location, let route):
            chinese = "位置 “\(location)” 包含无效的 IPv4 目标网段 “\(route)”。"
        case .invalidGateway(let location, let gateway):
            chinese = "位置 “\(location)” 包含无效的网关 “\(gateway)”。"
        }
        return LocalizedMessage(error.description, chinese)
    }
}

enum RouteToolsTab: String, CaseIterable, Identifiable {
    case autoRoutes
    case routeTable

    var id: String { rawValue }

    func title(_ language: AppLanguage) -> String {
        switch self {
        case .autoRoutes: return language.text("Auto Routes", "自动路由")
        case .routeTable: return language.text("Route Table", "路由表")
        }
    }

    var systemImage: String {
        switch self {
        case .autoRoutes: return "location.circle"
        case .routeTable: return "arrow.triangle.branch"
        }
    }

    static var initial: RouteToolsTab {
        #if DEBUG
        if ProcessInfo.processInfo.environment["INODE_SNAPSHOT_ROUTE_SUBTAB"]?.lowercased() == "table" {
            return .routeTable
        }
        #endif
        return .autoRoutes
    }
}

struct RouteToolsView: View {
    @EnvironmentObject private var languageStore: LanguageStore
    @Namespace private var routeTabNamespace
    @State private var selectedTab: RouteToolsTab = RouteToolsTab.initial

    private var language: AppLanguage { languageStore.language }

    var body: some View {
        Card(fillHeight: true) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    sectionTitle(language.text("ROUTES", "路由"), systemImage: "arrow.triangle.branch")
                    Spacer()
                    HStack(spacing: 2) {
                        ForEach(RouteToolsTab.allCases) { tab in
                            Button {
                                selectedTab = tab
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: tab.systemImage)
                                    Text(tab.title(language))
                                }
                                .font(.system(size: 11, weight: .semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                            .foregroundStyle(appGlassTabForeground(
                                selected: selectedTab == tab,
                                unselected: Color.secondary,
                                legacySelected: Color.primary
                            ))
                            .background {
                                GlassTabSelectionBackground(
                                    selected: selectedTab == tab,
                                    namespace: routeTabNamespace,
                                    id: "route-tab",
                                    cornerRadius: appInnerPillRadius(glassOuter: 16, padding: 3, legacyRadius: 6),
                                    legacyFill: appAccent.opacity(0.12),
                                    legacyRadius: 6
                                )
                            }
                        }
                    }
                    .padding(3)
                    .appGlassGroup(cornerRadius: 16, fallbackCornerRadius: 8, fallbackOpacity: 0.055)
                    .animation(.spring(response: 0.32, dampingFraction: 0.82), value: selectedTab)
                }
                switch selectedTab {
                case .autoRoutes:
                    AutoRoutesView()
                case .routeTable:
                    RouteTableView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

struct AutoRoutesView: View {
    @EnvironmentObject private var languageStore: LanguageStore
    @EnvironmentObject private var store: LocationRouteStore
    @State private var showEditor = false

    private var language: AppLanguage { languageStore.language }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            summaryRow
            routePlanTable
            appliedStatusRow
            actionRow
            operationBanner
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            #if DEBUG
            if ProcessInfo.processInfo.environment["INODE_SNAPSHOT_OPEN_ROUTES_EDITOR"] == "1" {
                showEditor = true
            }
            #endif
        }
        .sheet(isPresented: $showEditor) {
            AutoRoutesEditorSheet(config: store.config)
                .environmentObject(languageStore)
                .environmentObject(store)
        }
    }

    private var summaryRow: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                if store.plan.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "location.slash")
                            .foregroundStyle(.secondary)
                        if store.config.locations.isEmpty {
                            Text(language.text("No route locations configured", "未配置路由位置"))
                                .font(.system(size: 12, weight: .semibold))
                            Text(language.text(
                                "Use Edit… or Import… to add route rules.",
                                "使用“编辑…”或“导入…”添加路由规则。"
                            ))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            Text(language.text("No matching location", "未匹配到位置"))
                                .font(.system(size: 12, weight: .semibold))
                            Text(language.text(
                                "Waiting for one of: \(store.config.locations.map(\.id).joined(separator: ", "))",
                                "等待以下网段之一：\(store.config.locations.map(\.id).joined(separator: ", "))"
                            ))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        ForEach(store.plan.matches, id: \.profileID) { match in
                            HStack(spacing: 4) {
                                Image(systemName: "location.fill")
                                    .font(.system(size: 8))
                                Text(match.profileID)
                                    .font(.system(size: 10.5, weight: .semibold))
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .foregroundStyle(appAccent)
                            .background(Capsule().fill(appAccent.opacity(0.12)))
                        }
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(store.plan.matches, id: \.profileID) { match in
                            Text("\(match.interfaceName) \(match.address) → \(match.gateway)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 5) {
                Toggle(isOn: $store.autoApplyEnabled) {
                    Text(language.text("Auto apply", "自动应用"))
                        .font(.system(size: 11, weight: .semibold))
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(!store.canToggleAutoApply)
                .help(store.canToggleAutoApply
                      ? language.text(
                            "Apply matching route rules automatically after Touch ID",
                            "通过触控 ID 后自动应用匹配的路由规则"
                        )
                      : language.text(
                            "Add or import a route rule that matches this network first",
                            "请先添加或导入一条匹配当前网络的路由规则"
                        ))
                Text(statusBadgeText)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(statusBadgeColor)
                    .lineLimit(1)
            }
        }
    }

    private var statusBadgeText: String {
        if store.isApplying {
            switch store.authorizationStage {
            case .biometric: return language.text("Waiting for Touch ID…", "等待触控 ID…")
            case .administrator: return language.text("Waiting for administrator…", "等待管理员授权…")
            case .none: return language.text("Applying…", "应用中…")
            }
        }
        if store.plan.isEmpty {
            if let last = store.lastApplied {
                return language.text(
                    "Last auto-applied: \(last.profileIDs.joined(separator: " + ")) · \(timeString(last.timestamp))",
                    "上次自动应用：\(last.profileIDs.joined(separator: " + ")) · \(timeString(last.timestamp))"
                )
            }
            if store.config.locations.isEmpty {
                return language.text("No rules configured", "未配置规则")
            }
            return language.text("Detected automatically from IPv4", "根据 IPv4 自动检测")
        }
        if store.isPlanSatisfied {
            if let last = store.lastApplied,
               last.profileIDs == store.plan.matchedProfileIDs {
                return language.text(
                    "Applied: \(last.profileIDs.joined(separator: " + ")) · \(timeString(last.timestamp))",
                    "已应用：\(last.profileIDs.joined(separator: " + ")) · \(timeString(last.timestamp))"
                )
            }
            return language.text(
                "Applied: \(store.plan.matchedProfileIDs.joined(separator: " + "))",
                "已应用：\(store.plan.matchedProfileIDs.joined(separator: " + "))"
            )
        }
        if store.lastApplied != nil {
            return language.text("Network changed — re-apply needed", "网络已变化 — 需要重新应用")
        }
        if store.autoApplyEnabled {
            return language.text("Not applied · Touch ID required", "未应用 · 需要触控 ID")
        }
        return language.text("Not applied · Use Apply Now", "未应用 · 点击立即应用")
    }

    private var statusBadgeColor: Color {
        if store.isApplying { return .orange }
        if store.plan.isEmpty { return .secondary }
        if store.isPlanSatisfied { return onlineGreen }
        return .orange
    }

    private var routePlanTable: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: 0) {
                planHeader
                Divider()
                if store.plan.routes.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "location.slash")
                            .font(.system(size: 20))
                            .foregroundStyle(.secondary)
                        if store.config.locations.isEmpty {
                            Text(language.text(
                                "No auto route locations yet.",
                                "还没有自动路由位置。"
                            ))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Text(language.text(
                                "Use Edit… to add a location or Import… a JSON config. Nothing is applied without rules.",
                                "使用“编辑…”添加位置，或“导入…”JSON 配置；没有规则时不会应用任何路由。"
                            ))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        } else {
                            Text(language.text(
                                "No local IPv4 address matches the configured locations.",
                                "没有本地 IPv4 地址匹配已配置的位置。"
                            ))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Text(language.text(
                                "Import a route config or connect to a listed network. Matching runs automatically on network changes.",
                                "导入路由配置或连接到列表中的网络；网络变化时会自动重新匹配。"
                            ))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 120)
                    .padding(.horizontal, 24)
                } else {
                    ForEach(store.plan.routes, id: \.destination) { route in
                        planRow(route)
                    }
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

    private var planHeader: some View {
        HStack(spacing: 8) {
            Color.clear.frame(width: 18, height: 1)
            planCell(language.text("Destination", "目标"), width: 145, alignment: .leading)
            planCell(language.text("Gateway", "网关"), width: 145, alignment: .leading)
            planCell(language.text("Applied by", "应用位置"), width: 95, alignment: .leading)
            planCell(language.text("Status", "状态"), width: 56, alignment: .leading)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 7)
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(.secondary)
    }

    private func planRow(_ route: PlannedLocationRoute) -> some View {
        let present: Bool = {
            guard let snapshot = store.snapshot else { return false }
            return store.plan.isRoutePresent(route, in: snapshot)
        }()
        let pending = store.isApplying || store.snapshot == nil
        return HStack(spacing: 8) {
            Image(systemName: present ? "checkmark.circle.fill" : (pending ? "circle.dashed" : "circle"))
                .font(.system(size: 11))
                .foregroundStyle(present ? onlineGreen : (pending ? Color.secondary : Color.orange))
                .frame(width: 18, height: 16)
            Text(route.destination)
                .frame(width: 145, alignment: .leading)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(route.gateway)
                .frame(width: 145, alignment: .leading)
                .lineLimit(1)
                .truncationMode(.middle)
            HStack(spacing: 3) {
                Text(route.winningProfileID)
                    .lineLimit(1)
                if route.isOverridden {
                    Image(systemName: "arrow.triangle.merge")
                        .font(.system(size: 9))
                        .foregroundStyle(.orange)
                }
            }
            .frame(width: 95, alignment: .leading)
            .foregroundStyle(route.isOverridden ? Color.orange : Color.primary.opacity(0.88))
            Text(present ? language.text("Active", "生效") : (pending ? "…" : language.text("Pending", "待应用")))
                .frame(width: 56, alignment: .leading)
                .foregroundStyle(present ? onlineGreen : (pending ? Color.secondary : Color.orange))
        }
        .font(.system(size: 11, design: .monospaced))
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(routeHelp(route))
    }

    private func planCell(_ text: String, width: CGFloat, alignment: Alignment) -> some View {
        Text(text)
            .frame(width: width, alignment: alignment)
            .lineLimit(1)
    }

    private func routeHelp(_ route: PlannedLocationRoute) -> String {
        if route.isOverridden {
            return language.text(
                "Matched by \(route.appliedByProfileIDs.joined(separator: " → ")); later location wins.",
                "匹配位置：\(route.appliedByProfileIDs.joined(separator: " → "))；靠后的位置优先生效。"
            )
        }
        return language.text(
            "Matched by \(route.appliedByProfileIDs.joined(separator: " → ")).",
            "由 \(route.appliedByProfileIDs.joined(separator: " → ")) 匹配。"
        )
    }

    @ViewBuilder
    private var appliedStatusRow: some View {
        if !store.plan.isEmpty {
            HStack(spacing: 6) {
                Text(language.text(
                    "\(store.plan.routes.count) routes · config v\(store.config.version) · \(store.config.locations.count) locations",
                    "\(store.plan.routes.count) 条路由 · 配置 v\(store.config.version) · \(store.config.locations.count) 个位置"
                ))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                if !store.localAddresses.isEmpty {
                    Text(language.text(
                        "\(store.localAddresses.count) local IPv4",
                        "\(store.localAddresses.count) 个本地 IPv4"
                    ))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var actionRow: some View {
        HStack(spacing: 8) {
            Button {
                store.refresh(showProgress: true, triggerAutoApply: false)
            } label: {
                Label(language.text("Refresh", "刷新"), systemImage: "arrow.clockwise")
            }
            .appSecondaryButton()
            .controlSize(.small)
            .disabled(store.isApplying)
            if store.isRefreshing {
                ProgressView().controlSize(.small)
            }
            Button {
                importConfig()
            } label: {
                Label(language.text("Import…", "导入…"), systemImage: "square.and.arrow.down")
            }
            .appSecondaryButton()
            .controlSize(.small)
            .disabled(store.isApplying)
            .help(language.text("Import route config JSON", "导入 JSON 路由配置"))
            Button {
                exportConfig()
            } label: {
                Label(language.text("Export…", "导出…"), systemImage: "square.and.arrow.up")
            }
            .appSecondaryButton()
            .controlSize(.small)
            .disabled(store.isApplying)
            .help(language.text("Export route config JSON", "导出 JSON 路由配置"))
            Button {
                showEditor = true
            } label: {
                Label(language.text("Edit…", "编辑…"), systemImage: "slider.horizontal.3")
            }
            .appSecondaryButton()
            .controlSize(.small)
            .disabled(store.isApplying)
            .help(language.text("Edit location entries", "编辑位置条目"))
            Spacer()
            Button {
                store.applyNow()
            } label: {
                Label(language.text("Apply Now", "立即应用"), systemImage: "touchid")
                    .foregroundStyle(appProminentLabelColor())
            }
            .appProminentButton(tint: appAccent)
            .controlSize(.small)
            .disabled(!store.canApply)
            .help(language.text(
                "Authenticate with Touch ID and apply the computed routes",
                "使用触控 ID 认证并应用计算出的路由"
            ))
        }
    }

    @ViewBuilder
    private var operationBanner: some View {
        if store.isApplying {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(activeStageText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        } else if let message = store.statusMessage {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: store.statusIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(store.statusIsError ? Color.red : onlineGreen)
                    .font(.caption)
                Text(message.text(language))
                    .font(.caption)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill((store.statusIsError ? Color.red : onlineGreen).opacity(0.10))
            )
        } else if let failure = store.readFailure {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.caption)
                Text(failure.text(language))
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.orange.opacity(0.10))
            )
        }
    }

    private var activeStageText: String {
        switch store.authorizationStage {
        case .biometric:
            return language.text(
                "Waiting for Touch ID to authorize the route plan…",
                "正在等待触控 ID 授权应用路由计划…"
            )
        case .administrator:
            return language.text(
                "Waiting for administrator authorization…",
                "正在等待管理员授权…"
            )
        case .none:
            return language.text("Applying routes…", "正在应用路由…")
        }
    }

    private func importConfig() {
        let panel = NSOpenPanel()
        panel.title = language.text("Import route configuration", "导入路由配置")
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        store.importConfig(from: url)
    }

    private func exportConfig() {
        let panel = NSSavePanel()
        panel.title = language.text("Export route configuration", "导出路由配置")
        panel.nameFieldStringValue = "inode-routes.json"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        store.exportConfig(to: url)
    }

    private func timeString(_ date: Date) -> String {
        AppTimeFormat.mediumTime(date)
    }
}

private struct EditableRouteLocation: Identifiable, Equatable {
    let id: UUID
    var name: String
    var matchText: String
    var gateway: String
    var routesText: String

    init(id: UUID = UUID(),
         name: String = "",
         matchText: String = "",
         gateway: String = "",
         routesText: String = "") {
        self.id = id
        self.name = name
        self.matchText = matchText
        self.gateway = gateway
        self.routesText = routesText
    }
}

struct AutoRoutesEditorSheet: View {
    @EnvironmentObject private var languageStore: LanguageStore
    @EnvironmentObject private var store: LocationRouteStore
    @Environment(\.dismiss) private var dismiss
    @State private var locations: [EditableRouteLocation]
    @State private var selectedID: UUID?
    @State private var validationMessage: LocalizedMessage?
    @State private var showClearConfirm = false

    private var language: AppLanguage { languageStore.language }

    init(config: LocationRouteConfig) {
        let editable = Self.editableLocations(from: config)
        _locations = State(initialValue: editable)
        _selectedID = State(initialValue: editable.first?.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "slider.horizontal.3")
                    .foregroundStyle(appAccent)
                Text(language.text("Edit Auto Routes", "编辑自动路由"))
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                Text(language.text("\(locations.count) entries", "\(locations.count) 个条目"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text(language.text(
                "Entries lower in the list override earlier entries for the same destination. Edits stay in this draft until you save.",
                "列表靠后的条目会覆盖之前条目的相同目标。保存前修改只保留在草稿中。"
            ))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(alignment: .top, spacing: 12) {
                sidebar
                Divider()
                detailPane
            }
            .frame(height: 330)

            if let validationMessage {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                    Text(validationMessage.text(language))
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    Spacer(minLength: 0)
                }
                .padding(9)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.orange.opacity(0.10))
                )
            }

            HStack(spacing: 10) {
                Button(language.text("Clear All…", "全部清除…")) {
                    showClearConfirm = true
                }
                .appSecondaryButton()
                .controlSize(.small)
                .disabled(locations.isEmpty)
                Spacer()
                Button(language.text("Cancel", "取消")) {
                    dismiss()
                }
                .appSecondaryButton()
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
                Button {
                    save()
                } label: {
                    Text(language.text("Save Changes", "保存更改"))
                        .foregroundStyle(appProminentLabelColor())
                }
                .appProminentButton(tint: appAccent)
                .controlSize(.small)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 660)
        .alert(language.text("Clear all route locations?", "清除所有路由位置？"), isPresented: $showClearConfirm) {
            Button(language.text("Clear All", "全部清除"), role: .destructive) {
                clearDraft()
            }
            Button(language.text("Cancel", "取消"), role: .cancel) { }
        } message: {
            Text(language.text(
                "This removes every entry from the draft. Nothing is saved until you click Save Changes.",
                "这会从草稿中移除所有条目。点击“保存更改”前不会保存。"
            ))
        }
    }

    private var selectedIndex: Int? {
        guard let selectedID else { return nil }
        return locations.firstIndex(where: { $0.id == selectedID })
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(language.text("Locations", "位置"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    addLocation()
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help(language.text("Add location", "添加位置"))
                Button {
                    deleteSelected()
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .disabled(selectedID == nil)
                .help(language.text("Remove selected location", "移除所选位置"))
            }
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 2) {
                    ForEach(locations) { location in
                        sidebarRow(location)
                    }
                }
                .padding(3)
            }
            .frame(maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.025))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
            HStack(spacing: 4) {
                Button {
                    moveSelected(-1)
                } label: {
                    Image(systemName: "arrow.up")
                }
                .appSecondaryButton()
                .controlSize(.mini)
                .disabled(selectedIndex == nil || selectedIndex == 0)
                .help(language.text("Move earlier", "上移"))
                Button {
                    moveSelected(1)
                } label: {
                    Image(systemName: "arrow.down")
                }
                .appSecondaryButton()
                .controlSize(.mini)
                .disabled(selectedIndex == nil || selectedIndex == locations.count - 1)
                .help(language.text("Move later", "下移"))
                Spacer()
            }
        }
        .frame(width: 190)
    }

    private func sidebarRow(_ location: EditableRouteLocation) -> some View {
        let selected = location.id == selectedID
        return Button {
            selectedID = location.id
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(location.name.isEmpty ? language.text("Unnamed", "未命名") : location.name)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(selected ? appAccent : Color.primary)
                    .lineLimit(1)
                Text(location.gateway.isEmpty ? language.text("No gateway", "未设置网关") : location.gateway)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(selected ? appAccent.opacity(0.12) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    @ViewBuilder
    private var detailPane: some View {
        if let index = selectedIndex {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(language.text("Location entry", "位置条目"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(language.text("Position \(index + 1) of \(locations.count)", "第 \(index + 1) 项，共 \(locations.count) 项"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    labeledField(language.text("Name / ID", "名称 / ID")) {
                        TextField("location1", text: textBinding(\.name))
                            .textFieldStyle(.roundedBorder)
                    }
                    labeledField(language.text("Match IPv4 prefixes", "匹配 IPv4 前缀"),
                                 hint: language.text(
                                    "Comma-separated; include a trailing dot before * (192.0.2.*) to match whole octets—without a dot (192.0.2*) it also matches partial octets like 192.0.20.x.",
                                    "用逗号分隔；在 * 前加上点号（192.0.2.*）以按整段匹配；不加点号（192.0.2*）会按前缀匹配（如 192.0.20.x）。"
                                 )) {
                        TextField("192.0.2.*, 198.51.100.*", text: textBinding(\.matchText))
                            .textFieldStyle(.roundedBorder)
                    }
                    labeledField(language.text("Gateway", "网关"),
                                 hint: language.text(
                                    "IPv4 gateway, or use {third} for the third octet of the matched local IP.",
                                    "IPv4 网关，或使用 {third} 代入匹配本地 IP 的第三段。"
                                 )) {
                        TextField(language.text("Gateway address or {third} template", "网关地址或 {third} 模板"), text: textBinding(\.gateway))
                            .textFieldStyle(.roundedBorder)
                    }
                    labeledField(language.text("Destinations", "目标网段"),
                                 hint: language.text(
                                    "One IPv4 CIDR per line; shorthand like 198.51.100/24 is accepted.",
                                    "每行一个 IPv4 CIDR；支持 198.51.100/24 这类简写。"
                                 )) {
                        routesEditor
                    }
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "mappin.and.ellipse")
                    .font(.system(size: 22))
                    .foregroundStyle(.secondary)
                Text(language.text("No location selected", "未选择位置"))
                    .font(.system(size: 12, weight: .semibold))
                Text(language.text(
                    "Add a location to define where routes should apply.",
                    "添加一个位置来定义路由的应用范围。"
                ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button(language.text("Add Location", "添加位置")) {
                    addLocation()
                }
                .appSecondaryButton()
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var routesEditor: some View {
        let binding = textBinding(\.routesText)
        return ZStack(alignment: .topLeading) {
            if binding.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(language.text("One IPv4 CIDR per line", "每行一个 IPv4 网段"))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 5)
                    .padding(.leading, 6)
                    .allowsHitTesting(false)
            }
            TextEditor(text: binding)
                .font(.system(size: 11, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(2)
        }
        .frame(height: 104)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(0.025))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        )
    }

    private func labeledField<Content: View>(_ title: String,
                                             hint: String? = nil,
                                             @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
            content()
            if let hint {
                Text(hint)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func textBinding(_ keyPath: WritableKeyPath<EditableRouteLocation, String>) -> Binding<String> {
        Binding(
            get: {
                guard let index = selectedIndex else { return "" }
                return locations[index][keyPath: keyPath]
            },
            set: { newValue in
                guard let index = selectedIndex else { return }
                locations[index][keyPath: keyPath] = newValue
            }
        )
    }

    private func addLocation() {
        var suffix = 1
        var name = "location\(suffix)"
        while locations.contains(where: { $0.name == name }) {
            suffix += 1
            name = "location\(suffix)"
        }
        let newLocation = EditableRouteLocation(name: name)
        locations.append(newLocation)
        selectedID = newLocation.id
        validationMessage = nil
    }

    private func deleteSelected() {
        guard let index = selectedIndex else { return }
        locations.remove(at: index)
        selectedID = locations.isEmpty ? nil : locations[min(index, locations.count - 1)].id
        validationMessage = nil
    }

    private func moveSelected(_ delta: Int) {
        guard let index = selectedIndex else { return }
        let target = index + delta
        guard locations.indices.contains(target) else { return }
        locations.swapAt(index, target)
        validationMessage = nil
    }

    private func clearDraft() {
        locations = []
        selectedID = nil
        validationMessage = nil
    }

    private func save() {
        validationMessage = nil
        let candidate = LocationRouteConfig(
            version: LocationRouteConfig.currentVersion,
            locations: locations.map { location in
                LocationRouteProfile(
                    id: location.name.trimmingCharacters(in: .whitespacesAndNewlines),
                    match: splitValues(location.matchText),
                    gateway: location.gateway.trimmingCharacters(in: .whitespacesAndNewlines),
                    routes: splitValues(location.routesText)
                )
            }
        )
        if let error = store.updateConfig(candidate) {
            validationMessage = error
        } else {
            dismiss()
        }
    }

    private func splitValues(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: ", \n\r\t"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func editableLocations(from config: LocationRouteConfig) -> [EditableRouteLocation] {
        config.locations.map { location in
            EditableRouteLocation(
                name: location.id,
                matchText: location.match.joined(separator: ", "),
                gateway: location.gateway,
                routesText: location.routes.joined(separator: "\n")
            )
        }
    }
}
