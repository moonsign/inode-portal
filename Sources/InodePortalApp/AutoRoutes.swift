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
                completion(false, LocalizedMessage(key: "routes.touch_id_or_device_authentication", .string(String(describing: detail))))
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
                        completion(false, LocalizedMessage(key: "routes.touch_id_was_cancelled_routes"))
                    case .authenticationFailed:
                        completion(false, LocalizedMessage(key: "routes.touch_id_authentication_failed_routes"))
                    case .biometryNotAvailable, .biometryNotEnrolled, .biometryLockout, .passcodeNotSet:
                        completion(false, LocalizedMessage(key: "routes.touch_id_is_unavailable_or"))
                    default:
                        completion(false, LocalizedMessage(key: "routes.authentication_failed", .string(String(describing: laError.localizedDescription))))
                    }
                } else {
                    let detail = error?.localizedDescription ?? "unknown error"
                    completion(false, LocalizedMessage(key: "routes.authentication_failed", .string(String(describing: detail))))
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
        statusMessage = LocalizedMessage(key: "routes.waiting_for_touch_id")
        let names = plan.matchedProfileIDs.joined(separator: " + ")
        let reason = language.localized("routes.apply_network_routes_for", String(describing: names))
        RouteBiometricGate.authorize(reason: reason) { [weak self] authorized, failure in
            guard let self else { return }
            guard authorized else {
                self.finishApplyFailure(failure ?? LocalizedMessage(key: "routes.authentication_failed_routes_were_not"), automatic: automatic)
                return
            }
            if automatic && !self.autoApplyEnabled {
                self.finishApplyFailure(LocalizedMessage(key: "routes.auto_apply_was_turned_off"), automatic: automatic)
                return
            }
            if self.config.locations.isEmpty || self.plan != plan {
                self.finishApplyFailure(LocalizedMessage(key: "routes.network_or_route_rules_changed"), automatic: automatic)
                return
            }
            self.authorizationStage = .administrator
            self.statusMessage = LocalizedMessage(key: "routes.applying_routes_with_administrator_privileges")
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
            finishApplyFailure(LocalizedMessage(key: "routes.the_generated_route_plan_was", .string(String(describing: error.localizedDescription))), automatic: automatic)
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
                self.statusMessage = LocalizedMessage(key: "routes.applied_route_s_for", .string(String(describing: plan.routes.count)), .string(String(describing: names)))
                self.log(LocalizedMessage(key: "routes.auto_routes_applied_route_s", .string(String(describing: plan.routes.count)), .string(String(describing: names))))
                self.refresh(triggerAutoApply: false)
            case .failure(let failure):
                self.finishApplyFailure(
                    LocalizedMessage(key: "routes.apply.failed", .message(failure.message)),
                    automatic: automatic
                )
            }
        }
    }

    private func finishApplyFailure(_ message: LocalizedMessage, automatic: Bool) {
        isApplying = false
        authorizationStage = nil
        statusIsError = true
        statusMessage = message
        let key = automatic ? "routes.log.auto_prefix" : "routes.log.manual_prefix"
        log(LocalizedMessage(key: key, .message(message)))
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
            statusMessage = LocalizedMessage(key: "routes.saved_route_locations", .string(String(describing: validated.locations.count)))
            log(LocalizedMessage(key: "routes.auto_routes_saved_locations_from", .string(String(describing: validated.locations.count))))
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
            statusMessage = LocalizedMessage(key: "routes.exported_locations_to", .string(String(describing: config.locations.count)), .string(String(describing: url.lastPathComponent)))
            log(LocalizedMessage(key: "routes.auto_routes_exported_config_to", .string(String(describing: url.lastPathComponent))))
        } catch {
            let message = configError(error)
            statusIsError = true
            statusMessage = LocalizedMessage(key: "routes.export.failed", .message(message))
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
            statusMessage = LocalizedMessage(key: "routes.imported_locations_from", .string(String(describing: loaded.locations.count)), .string(String(describing: url.lastPathComponent)))
            log(LocalizedMessage(key: "routes.auto_routes_imported_config_from", .string(String(describing: url.lastPathComponent))))
            refresh(triggerAutoApply: true)
        } catch {
            let message = configError(error)
            statusIsError = true
            statusMessage = LocalizedMessage(key: "routes.import.failed", .message(message))
            log(LocalizedMessage(key: "routes.log.import_failed", .message(message)))
        }
    }

    private func configError(_ error: Error) -> LocalizedMessage {
        if let configError = error as? LocationRouteConfigError {
            return localizedConfigError(configError)
        }
        if let importError = error as? RouteConfigImportError {
            switch importError {
            case .fileTooLarge:
                return LocalizedMessage(key: "routes.error.file_too_large")
            }
        }
        if error is DecodingError {
            return LocalizedMessage(key: "routes.error.invalid_json")
        }
        return .verbatim(error.localizedDescription)
    }

    private func localizedConfigError(_ error: LocationRouteConfigError) -> LocalizedMessage {
        switch error {
        case .unsupportedVersion(let version):
            return LocalizedMessage(key: "routes.error.unsupported_version", .int(version), .int(LocationRouteConfig.currentVersion))
        case .emptyLocations:
            return LocalizedMessage(key: "routes.error.empty_locations")
        case .emptyLocationID:
            return LocalizedMessage(key: "routes.error.empty_location_id")
        case .duplicateLocationID(let id):
            return LocalizedMessage(key: "routes.error.duplicate_location_id", .string(id))
        case .emptyMatch(let id):
            return LocalizedMessage(key: "routes.error.empty_match", .string(id))
        case .invalidMatchPattern(let location, let pattern):
            return LocalizedMessage(key: "routes.error.invalid_match_pattern", .string(location), .string(pattern))
        case .emptyRoutes(let id):
            return LocalizedMessage(key: "routes.error.empty_routes", .string(id))
        case .invalidRoute(let location, let route):
            return LocalizedMessage(key: "routes.error.invalid_route", .string(location), .string(route))
        case .invalidGateway(let location, let gateway):
            return LocalizedMessage(key: "routes.error.invalid_gateway", .string(location), .string(gateway))
        }
    }
}

enum RouteToolsTab: String, CaseIterable, Identifiable {
    case autoRoutes
    case routeTable

    var id: String { rawValue }

    func title(_ language: AppLanguage) -> String {
        switch self {
        case .autoRoutes: return language.localized("routes.auto_routes")
        case .routeTable: return language.localized("routes.route_table")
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
                    sectionTitle(language.localized("routes.routes"), systemImage: "arrow.triangle.branch")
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
    @EnvironmentObject private var commandBus: AppCommandBus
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
            commandBus.isModalSheetPresented = showEditor
        }
        .onChange(of: showEditor) { isPresented in
            commandBus.isModalSheetPresented = isPresented
        }
        .onDisappear {
            commandBus.isModalSheetPresented = false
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
                            Text(language.localized("routes.no_route_locations_configured"))
                                .font(.system(size: 12, weight: .semibold))
                            Text(language.localized("routes.use_edit_or_import_to"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            Text(language.localized("routes.no_matching_location"))
                                .font(.system(size: 12, weight: .semibold))
                            Text(language.localized(
                                "routes.waiting_for_one_of",
                                store.config.locations.map(\.id).joined(separator: language.localized("common.list_separator"))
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
                    Text(language.localized("routes.auto_apply"))
                        .font(.system(size: 11, weight: .semibold))
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(!store.canToggleAutoApply)
                .help(store.canToggleAutoApply
                      ? language.localized("routes.apply_matching_route_rules_automatically")
                      : language.localized("routes.add_or_import_a_route"))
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
            case .biometric: return language.localized("routes.waiting_for_touch_id_2")
            case .administrator: return language.localized("routes.waiting_for_administrator")
            case .none: return language.localized("routes.applying")
            }
        }
        if store.plan.isEmpty {
            if let last = store.lastApplied {
                return language.localized("routes.last_auto_applied", String(describing: last.profileIDs.joined(separator: " + ")), String(describing: timeString(last.timestamp)))
            }
            if store.config.locations.isEmpty {
                return language.localized("routes.no_rules_configured")
            }
            return language.localized("routes.detected_automatically_from_ipv4")
        }
        if store.isPlanSatisfied {
            if let last = store.lastApplied,
               last.profileIDs == store.plan.matchedProfileIDs {
                return language.localized("routes.applied", String(describing: last.profileIDs.joined(separator: " + ")), String(describing: timeString(last.timestamp)))
            }
            return language.localized("routes.applied_2", String(describing: store.plan.matchedProfileIDs.joined(separator: " + ")))
        }
        if store.lastApplied != nil {
            return language.localized("routes.network_changed_re_apply_needed")
        }
        if store.autoApplyEnabled {
            return language.localized("routes.not_applied_touch_id_required")
        }
        return language.localized("routes.not_applied_use_apply_now")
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
                            Text(language.localized("routes.no_auto_route_locations_yet"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Text(language.localized("routes.use_edit_to_add_a"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        } else {
                            Text(language.localized("routes.no_local_ipv4_address_matches"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Text(language.localized("routes.import_a_route_config_or"))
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
            planCell(language.localized("routes.destination"), width: 145, alignment: .leading)
            planCell(language.localized("routes.gateway"), width: 145, alignment: .leading)
            planCell(language.localized("routes.applied_by"), width: 95, alignment: .leading)
            planCell(language.localized("routes.status"), width: 56, alignment: .leading)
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
            Text(present ? language.localized("routes.active") : (pending ? "…" : language.localized("routes.pending")))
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
            return language.localized("routes.matched_by_later_location_wins", String(describing: route.appliedByProfileIDs.joined(separator: " → ")))
        }
        return language.localized("routes.matched_by", String(describing: route.appliedByProfileIDs.joined(separator: " → ")))
    }

    @ViewBuilder
    private var appliedStatusRow: some View {
        if !store.plan.isEmpty {
            HStack(spacing: 6) {
                Text(language.localized("routes.routes_config_v_locations", String(describing: store.plan.routes.count), String(describing: store.config.version), String(describing: store.config.locations.count)))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                if !store.localAddresses.isEmpty {
                    Text(language.localized("routes.local_ipv4", String(describing: store.localAddresses.count)))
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
                Label(language.localized("routes.refresh"), systemImage: "arrow.clockwise")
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
                Label(language.localized("routes.import"), systemImage: "square.and.arrow.down")
            }
            .appSecondaryButton()
            .controlSize(.small)
            .disabled(store.isApplying)
            .help(language.localized("routes.import_route_config_json"))
            Button {
                exportConfig()
            } label: {
                Label(language.localized("routes.export"), systemImage: "square.and.arrow.up")
            }
            .appSecondaryButton()
            .controlSize(.small)
            .disabled(store.isApplying)
            .help(language.localized("routes.export_route_config_json"))
            Button {
                showEditor = true
            } label: {
                Label(language.localized("routes.edit"), systemImage: "slider.horizontal.3")
            }
            .appSecondaryButton()
            .controlSize(.small)
            .disabled(store.isApplying)
            .help(language.localized("routes.edit_location_entries"))
            Spacer()
            Button {
                store.applyNow()
            } label: {
                Label(language.localized("routes.apply_now"), systemImage: "touchid")
                    .foregroundStyle(appProminentLabelColor())
            }
            .appProminentButton(tint: appAccent)
            .controlSize(.small)
            .disabled(!store.canApply)
            .help(language.localized("routes.authenticate_with_touch_id_and"))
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
            return language.localized("routes.waiting_for_touch_id_to")
        case .administrator:
            return language.localized("routes.waiting_for_administrator_authorization")
        case .none:
            return language.localized("routes.applying_routes")
        }
    }

    private func importConfig() {
        let panel = NSOpenPanel()
        panel.title = language.localized("routes.import_route_configuration")
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        store.importConfig(from: url)
    }

    private func exportConfig() {
        let panel = NSSavePanel()
        panel.title = language.localized("routes.export_route_configuration")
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
    @Environment(\.colorScheme) private var colorScheme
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
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(LinearGradient(colors: [appAccent, appAccentDeep], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 28, height: 28)
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    Text(language.localized("routes.edit_auto_routes"))
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                    Spacer()
                    Text(language.localized("routes.entries", String(describing: locations.count)))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                        .monospacedDigit()
                }
                Text(language.localized("routes.entries_lower_in_the_list"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(alignment: .top, spacing: 14) {
                sidebar
                detailPane
            }
            .frame(height: 398)

            if let validationMessage {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                        .padding(.top, 1)
                    Text(validationMessage.text(language))
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.orange.opacity(0.12))
                )
            }

            Divider()

            HStack(spacing: 10) {
                Button(language.localized("routes.clear_all")) {
                    showClearConfirm = true
                }
                .appSecondaryButton()
                .controlSize(.regular)
                .disabled(locations.isEmpty)
                Spacer()
                Button(language.localized("common.cancel")) {
                    dismiss()
                }
                .appSecondaryButton()
                .controlSize(.regular)
                .keyboardShortcut(.cancelAction)
                Button {
                    save()
                } label: {
                    Text(language.localized("routes.save_changes"))
                        .foregroundStyle(appProminentLabelColor())
                }
                .appProminentButton(tint: appAccent)
                .controlSize(.regular)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 636)
        .background {
            if #available(macOS 26.0, *) {
                LiquidGlassBackdrop()
            } else {
                Color(nsColor: .windowBackgroundColor)
            }
        }
        .alert(language.localized("routes.clear_all_route_locations"), isPresented: $showClearConfirm) {
            Button(language.localized("routes.clear_all_2"), role: .destructive) {
                clearDraft()
            }
            Button(language.localized("common.cancel"), role: .cancel) { }
        } message: {
            Text(language.localized("routes.this_removes_every_entry_from"))
        }
    }

    private var selectedIndex: Int? {
        guard let selectedID else { return nil }
        return locations.firstIndex(where: { $0.id == selectedID })
    }

    private var sidebar: some View {
        Card(fillHeight: true) {
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle(language.localized("routes.locations").uppercased(), systemImage: "mappin.and.ellipse")

                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 3) {
                        ForEach(locations) { location in
                            sidebarRow(location)
                        }
                    }
                    .padding(4)
                }
                .frame(maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: appInnerPillRadius(glassOuter: 24, padding: 14, legacyRadius: 8), style: .continuous)
                        .fill(Color.primary.opacity(0.025))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: appInnerPillRadius(glassOuter: 24, padding: 14, legacyRadius: 8), style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )

                HStack(spacing: 5) {
                    Button {
                        addLocation()
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 14, height: 14)
                    }
                    .appSecondaryButton()
                    .controlSize(.small)
                    .help(language.localized("routes.add_location"))

                    Button {
                        deleteSelected()
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11, weight: .medium))
                            .frame(width: 14, height: 14)
                    }
                    .appSecondaryButton()
                    .controlSize(.small)
                    .disabled(selectedID == nil)
                    .help(language.localized("routes.remove_selected_location"))

                    Spacer(minLength: 4)

                    Button {
                        moveSelected(-1)
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 14, height: 14)
                    }
                    .appSecondaryButton()
                    .controlSize(.small)
                    .disabled(selectedIndex == nil || selectedIndex == 0)
                    .help(language.localized("routes.move_earlier"))

                    Button {
                        moveSelected(1)
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 14, height: 14)
                    }
                    .appSecondaryButton()
                    .controlSize(.small)
                    .disabled(selectedIndex == nil || selectedIndex == locations.count - 1)
                    .help(language.localized("routes.move_later"))
                }
            }
        }
        .frame(width: 204)
    }

    private func sidebarRow(_ location: EditableRouteLocation) -> some View {
        let selected = location.id == selectedID
        let rowFill: Color = {
            guard selected else { return .clear }
            return appAccent.opacity(colorScheme == .dark ? 0.28 : 0.16)
        }()
        return Button {
            selectedID = location.id
        } label: {
            HStack(spacing: 7) {
                Capsule()
                    .fill(selected ? appAccent : Color.clear)
                    .frame(width: 3, height: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(location.name.isEmpty ? language.localized("routes.unnamed") : location.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                    Text(location.gateway.isEmpty ? language.localized("routes.no_gateway") : location.gateway)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(rowFill)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    @ViewBuilder
    private var detailPane: some View {
        Card(fillHeight: true) {
            if let index = selectedIndex {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            sectionTitle(language.localized("routes.location_entry").uppercased(), systemImage: "pencil.line")
                            Spacer()
                            Text(language.localized("routes.position_of", String(describing: index + 1), String(describing: locations.count)))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        labeledField(language.localized("routes.name_id")) {
                            TextField("location1", text: textBinding(\.name))
                                .textFieldStyle(.roundedBorder)
                        }
                        labeledField(language.localized("routes.match_ipv4_prefixes"),
                                     hint: language.localized("routes.comma_separated_include_a_trailing")) {
                            TextField("192.0.2.*, 198.51.100.*", text: textBinding(\.matchText))
                                .textFieldStyle(.roundedBorder)
                        }
                        labeledField(language.localized("routes.gateway"),
                                     hint: language.localized("routes.ipv4_gateway_or_use_third")) {
                            TextField(language.localized("routes.gateway_address_or_third_template"), text: textBinding(\.gateway))
                                .textFieldStyle(.roundedBorder)
                        }
                        labeledField(language.localized("routes.destinations"),
                                     hint: language.localized("routes.one_ipv4_cidr_per_line")) {
                            routesEditor
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .padding(.horizontal, -4)
                .padding(.vertical, -4)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                VStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(Color.primary.opacity(0.05))
                            .frame(width: 42, height: 42)
                        Image(systemName: "mappin.and.ellipse")
                            .font(.system(size: 18))
                            .foregroundStyle(.secondary)
                    }
                    Text(language.localized("routes.no_location_selected"))
                        .font(.system(size: 12.5, weight: .semibold))
                    Text(language.localized("routes.add_a_location_to_define"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button(language.localized("routes.add_location_2")) {
                        addLocation()
                    }
                    .appSecondaryButton()
                    .controlSize(.regular)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var routesEditor: some View {
        let binding = textBinding(\.routesText)
        let innerRadius = appInnerPillRadius(glassOuter: 24, padding: 14, legacyRadius: 8)
        return ZStack(alignment: .topLeading) {
            if binding.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(language.localized("routes.one_ipv4_cidr_per_line_2"))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 7)
                    .padding(.leading, 9)
                    .allowsHitTesting(false)
            }
            TextEditor(text: binding)
                .font(.system(size: 11.5, design: .monospaced))
                .scrollContentBackground(.hidden)
                .scrollIndicators(.never)
                .padding(.horizontal, 4)
                .padding(.vertical, 4)
        }
        .frame(height: 100)
        .background(
            RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.025))
        )
        .overlay(
            RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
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
