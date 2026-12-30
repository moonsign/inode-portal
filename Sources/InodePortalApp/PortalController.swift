import Foundation
import Combine
import AppKit
import InodePortalCore

final class PortalSessionHandle {
    let client: PortalClient
    private let lock = NSLock()
    private let stopSemaphore = DispatchSemaphore(value: 0)
    private var stopSignaled = false
    private var stopRequested = false
    private var logoutRequested = false

    init(client: PortalClient) {
        self.client = client
    }

    func requestLogout() {
        lock.lock()
        stopRequested = true
        logoutRequested = true
        let shouldSignal = !stopSignaled
        stopSignaled = true
        lock.unlock()
        if shouldSignal { stopSemaphore.signal() }
        client.wake()
    }

    func requestStop() {
        lock.lock()
        stopRequested = true
        let shouldSignal = !stopSignaled
        stopSignaled = true
        lock.unlock()
        if shouldSignal { stopSemaphore.signal() }
        client.cancel()
    }

    /// Block the worker thread without busy-polling until stop or logout is
    /// requested (used while holding an error-2 `alreadyOnline` session).
    func waitForStop() {
        lock.lock()
        let alreadyStopped = stopRequested
        lock.unlock()
        if alreadyStopped { return }
        stopSemaphore.wait()
    }

    var shouldStop: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopRequested
    }

    var wantsLogout: Bool {
        lock.lock()
        defer { lock.unlock() }
        return logoutRequested
    }
}

struct GatewaySummary: Equatable {
    var address: String
    var authType: UInt8
    var passwordEncoding: UInt8
    var heartbeatIntervalMilliseconds: UInt64?
    var heartbeatTimeoutMilliseconds: UInt64?
    var localIP: String
    var localInterface: String?
    var localMAC: String?
    var domains: [DomainOption]

    func heartbeatDescription(_ language: AppLanguage) -> String {
        guard let interval = heartbeatIntervalMilliseconds, interval > 0 else {
            return language.text("server-driven (none advertised)", "由服务器决定（未通告）")
        }
        let seconds = Int(interval / 1000)
        return language.text("\(seconds) s", "\(seconds) 秒")
    }
}

enum PortalConnectionState: Equatable {
    case idle
    case probing
    case connecting
    case reconnecting
    case online
    /// Login was rejected with error 2, which means the account still has a
    /// session on the Portal server. The connected socket is retained so the
    /// user can send an explicit logout for that session.
    case alreadyOnline
    case loggingOut
}

struct PortalLogEntry: Identifiable, Equatable {
    let id = UUID()
    let timestamp: Date
    let time: String
    let message: LocalizedMessage

    func line(_ language: AppLanguage) -> String {
        "\(time)  \(message.text(language))"
    }
}

struct ConnectionProfile: Identifiable, Equatable {
    let id: UUID
    var name: String
    var server: String
    var port: String
    var username: String
    var rememberPassword: Bool
    var uploadClientVersion: Bool
    var autoReconnect: Bool
    var isStockBacked: Bool
}

extension ConnectionProfile: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, name, server, port, username, rememberPassword
        case uploadClientVersion, autoReconnect, isStockBacked
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        server = try container.decode(String.self, forKey: .server)
        port = try container.decode(String.self, forKey: .port)
        username = try container.decode(String.self, forKey: .username)
        rememberPassword = try container.decodeIfPresent(Bool.self, forKey: .rememberPassword) ?? false
        uploadClientVersion = try container.decodeIfPresent(Bool.self, forKey: .uploadClientVersion) ?? true
        autoReconnect = try container.decodeIfPresent(Bool.self, forKey: .autoReconnect) ?? true
        isStockBacked = try container.decodeIfPresent(Bool.self, forKey: .isStockBacked) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(server, forKey: .server)
        try container.encode(port, forKey: .port)
        try container.encode(username, forKey: .username)
        try container.encode(rememberPassword, forKey: .rememberPassword)
        try container.encode(uploadClientVersion, forKey: .uploadClientVersion)
        try container.encode(autoReconnect, forKey: .autoReconnect)
        try container.encode(isStockBacked, forKey: .isStockBacked)
    }
}

private struct PortalSessionContext {
    let server: String
    let port: UInt16
    let user: String
    let password: String
    let domain: String
    let remember: Bool
    let profileID: UUID?
    let uploadVersion: Bool
    let autoRetryEnabled: Bool
}

/// All connection, reconnect and log state owned by one saved profile.
fileprivate final class ProfileSessionRuntime {
    let profileID: UUID
    let operationQueue: DispatchQueue

    var state: PortalConnectionState = .idle
    var gateway: GatewaySummary?
    var lastHeartbeat: Date?
    var statusMessage = LocalizedMessage(
        "Ready — enter the connection details and log in.",
        "已就绪 — 请输入连接信息并登录。"
    )
    var selectedDomain = ""
    var logs: [PortalLogEntry] = []
    var activeHandle: PortalSessionHandle?
    var context: PortalSessionContext?
    var reconnectWorkItem: DispatchWorkItem?
    var reconnectAttempts = 0

    private let generationLock = NSLock()
    private var generation = 0

    init(profileID: UUID) {
        self.profileID = profileID
        self.operationQueue = DispatchQueue(
            label: "dev.inodeportal.app.session.\(profileID.uuidString)",
            qos: .userInitiated
        )
    }

    func beginGeneration() -> Int {
        generationLock.lock()
        generation += 1
        let current = generation
        generationLock.unlock()
        return current
    }

    func isGenerationCurrent(_ value: Int) -> Bool {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generation == value
    }

    func invalidateGeneration() {
        generationLock.lock()
        generation += 1
        generationLock.unlock()
    }
}

final class PortalController: ObservableObject {
    @Published var server: String
    @Published var port: String = "50200"
    @Published var username: String
    @Published var password: String = ""
    @Published var rememberPassword: Bool = false
    @Published var uploadClientVersion: Bool = true
    @Published var autoReconnect: Bool = true
    @Published var selectedDomain: String = "" {
        didSet {
            guard !isLoadingProfile, let selectedProfileID else { return }
            sessions[selectedProfileID]?.selectedDomain = selectedDomain
        }
    }
    @Published var state: PortalConnectionState = .idle
    @Published var statusMessage = LocalizedMessage("Ready — checking the Portal gateway…", "已就绪 — 正在检查 Portal 网关…")
    @Published var gateway: GatewaySummary?
    @Published var lastHeartbeat: Date?
    @Published var logEntries: [PortalLogEntry] = []
    @Published private(set) var hasSavedPassword = false
    @Published private(set) var profiles: [ConnectionProfile] = []
    @Published private(set) var selectedProfileID: UUID?
    @Published private(set) var defaultProfileID: UUID?
    @Published private(set) var sessionStates: [UUID: PortalConnectionState] = [:]
    @Published private(set) var multiSessionUnlocked = false
    @Published private(set) var hasSessionsRequiringLogout = false
    @Published private(set) var hasConnectingSessions = false
    @Published private(set) var appLogEntries: [PortalLogEntry] = []
    @Published var connectionName: String = "default"

    private static let logTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private var logLimit = 200
    private var sessions: [UUID: ProfileSessionRuntime] = [:]
    private var lockedLoginAttempts: [UUID: [Date]] = [:]
    private let lockedLoginWindow: TimeInterval = 3.0
    private let lockedLoginRequiredCount = 5
    private let multiSessionUnlockTimeout: TimeInterval = 5.0
    private var multiSessionUnlockWorkItem: DispatchWorkItem?
    private let defaults = UserDefaults.standard
    private var settingsCancellables = Set<AnyCancellable>()
    private var wakeObserver: NSObjectProtocol?
    private var sessionPasswords: [UUID: String] = [:]
    private var savedPasswordProfileIDs: Set<UUID> = []
    private var keychainDeferredProfileIDs: Set<UUID> = []
    private var vaultLoaded = false
    private var vaultPasswords: [String: String] = [:]
    private var isLoadingProfile = false

    private enum PreferenceKey {
        static let profiles = "savedPortalConnections"
        static let defaultProfile = "savedPortalDefaultConnection"
        static let stockCredentialsImported = "stockPortalCredentialsImportedV2"
        // Pre-profile keys, migrated into the initial "default" connection.
        static let server = "savedPortalServer"
        static let port = "savedPortalPort"
        static let username = "savedPortalUsername"
        static let rememberPassword = "savedPortalRememberPassword"
    }

    init() {
        self.server = ""
        self.username = ""
        #if DEBUG
        if ProcessInfo.processInfo.environment["INODE_SNAPSHOT_OFFLINE"] == "1" {
            // Developer-only fixture for checking the first-launch empty state
            // without reading stock credentials or starting a gateway probe.
            let previewID = UUID()
            self.profiles = [ConnectionProfile(id: previewID,
                                               name: "Portal Connection",
                                               server: "192.0.2.10",
                                               port: "50200",
                                               username: "",
                                               rememberPassword: false,
                                               uploadClientVersion: true,
                                               autoReconnect: true,
                                               isStockBacked: false)]
            self.selectedProfileID = previewID
            self.defaultProfileID = previewID
            self.connectionName = "Portal Connection"
            self.server = "192.0.2.10"
            self.port = "50200"
            self.username = ""
            return
        }
        if ProcessInfo.processInfo.environment["INODE_SNAPSHOT_ONLINE"] == "1" {
            // Developer-only fixture for checking the online layout without
            // touching real credentials or opening a live Portal session.
            let previewID = UUID()
            self.profiles = [ConnectionProfile(id: previewID,
                                               name: "Portal Connection",
                                               server: "192.0.2.10",
                                               port: "50200",
                                               username: "example-user",
                                               rememberPassword: true,
                                               uploadClientVersion: true,
                                               autoReconnect: true,
                                               isStockBacked: false)]
            self.selectedProfileID = previewID
            self.defaultProfileID = previewID
            self.connectionName = "Portal Connection"
            self.server = "192.0.2.10"
            self.username = "example-user"
            self.port = "50200"
            self.password = ""
            self.rememberPassword = true
            let previewDualOnline = ProcessInfo.processInfo.environment["INODE_SNAPSHOT_DUAL_ONLINE"] == "1"
            if ProcessInfo.processInfo.environment["INODE_SNAPSHOT_MULTI"] == "1" || previewDualOnline {
                let secondID = UUID()
                let second = ConnectionProfile(id: secondID,
                                               name: "connection 2",
                                               server: "198.51.100.20",
                                               port: "50200",
                                               username: "example-user-2",
                                               rememberPassword: false,
                                               uploadClientVersion: true,
                                               autoReconnect: true,
                                               isStockBacked: false)
                self.profiles.append(second)
                self.selectedProfileID = secondID
                self.connectionName = second.name
                self.server = second.server
                self.username = second.username
                self.rememberPassword = second.rememberPassword
                if ProcessInfo.processInfo.environment["INODE_SNAPSHOT_UNLOCK_TEST"] == "1" {
                    self.password = "example-password"
                }
            }
            let previewAlreadyOnline = ProcessInfo.processInfo.environment["INODE_SNAPSHOT_ALREADY_ONLINE"] == "1"
            let previewDomains: [DomainOption] = ProcessInfo.processInfo.environment["INODE_SNAPSHOT_DOMAIN"] == "1"
                ? [
                    DomainOption(id: "default", name: "Default Domain"),
                    DomainOption(id: "engineering", name: "Engineering"),
                ]
                : []
            let previewGateway = GatewaySummary(
                address: "192.0.2.10:50200",
                authType: 1,
                passwordEncoding: 1,
                heartbeatIntervalMilliseconds: 600_000,
                heartbeatTimeoutMilliseconds: 1_800_000,
                localIP: "192.0.2.42",
                localInterface: "en0",
                localMAC: "02:00:00:00:00:01",
                domains: previewDomains
            )
            self.lastHeartbeat = Date(timeIntervalSince1970: 1_795_000_000)
            let time = AppTimeFormat.mediumTime(Date())
            let primaryStatus = previewAlreadyOnline
                ? LocalizedMessage(
                    "Already online — log out to end the existing Portal session, then log in again.",
                    "账号仍在线 — 请点击“退出登录”结束现有 Portal 会话，然后重新登录。"
                )
                : LocalizedMessage(
                    "Online — last heartbeat acknowledged at \(time). Portal session is active.",
                    "在线 — 上次心跳确认于 \(time)。Portal 会话保持活跃。"
                )
            let primary = runtime(for: previewID)
            primary.state = previewAlreadyOnline ? .alreadyOnline : .online
            primary.gateway = previewGateway
            primary.lastHeartbeat = Date(timeIntervalSince1970: 1_795_000_000)
            primary.statusMessage = primaryStatus
            primary.selectedDomain = previewDomains.first?.id ?? ""
            if let second = profiles.dropFirst().first {
                let secondary = runtime(for: second.id)
                secondary.selectedDomain = previewDomains.first?.id ?? ""
                if previewDualOnline {
                    secondary.state = .online
                    secondary.gateway = GatewaySummary(
                        address: "198.51.100.20:50200",
                        authType: 1,
                        passwordEncoding: 1,
                        heartbeatIntervalMilliseconds: 600_000,
                        heartbeatTimeoutMilliseconds: 1_800_000,
                        localIP: "198.51.100.42",
                        localInterface: "en1",
                        localMAC: "02:00:00:00:00:02",
                        domains: previewDomains
                    )
                    secondary.lastHeartbeat = Date(timeIntervalSince1970: 1_795_000_010)
                    secondary.statusMessage = LocalizedMessage(
                        "Online — last heartbeat acknowledged at \(time). Portal session is active.",
                        "在线 — 上次心跳确认于 \(time)。Portal 会话保持活跃。"
                    )
                    appendLog(
                        profileID: previewID,
                        "Login accepted; session established at 192.0.2.42",
                        "登录已通过；会话已建立，本地地址 192.0.2.42"
                    )
                    appendLog(
                        profileID: previewID,
                        "Heartbeat acknowledged (round trip 12 ms, status 1)",
                        "心跳已确认（往返 12 ms，状态 1）"
                    )
                    appendLog(
                        profileID: second.id,
                        "Login accepted; session established at 198.51.100.42",
                        "登录已通过；会话已建立，本地地址 198.51.100.42"
                    )
                    appendLog(
                        profileID: second.id,
                        "Heartbeat acknowledged (round trip 18 ms, status 1)",
                        "心跳已确认（往返 18 ms，状态 1）"
                    )
                } else {
                    secondary.state = .idle
                    secondary.gateway = GatewaySummary(
                        address: "198.51.100.20:50200",
                        authType: 1,
                        passwordEncoding: 1,
                        heartbeatIntervalMilliseconds: 600_000,
                        heartbeatTimeoutMilliseconds: 1_800_000,
                        localIP: "198.51.100.42",
                        localInterface: "en1",
                        localMAC: "02:00:00:00:00:02",
                        domains: previewDomains
                    )
                    secondary.statusMessage = LocalizedMessage(
                        "Ready — enter the connection details and log in.",
                        "已就绪 — 请输入连接信息并登录。"
                    )
                }
            }
            publishAllSessions()
            if ProcessInfo.processInfo.environment["INODE_SNAPSHOT_EXERCISE_REMEMBER_OFF"] == "1" {
                // Developer-only regression check for unchecking Remember
                // while the password field is empty. Run this fixture with an
                // isolated bundle identifier so it cannot touch real profiles.
                bindProfilePersistence()
                rememberPassword = true
                rememberPassword = false
            }
            return
        }
        #endif

        let legacy = LegacyConfig.readDefaultPortalProfile()
        loadProfiles(legacy: legacy)
        bindProfilePersistence()
        observeSystemWake()
    }

    deinit {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    private func observeSystemWake() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleSystemWake()
        }
    }

    private func handleSystemWake() {
        for (profileID, runtime) in sessions {
            switch runtime.state {
            case .online:
                if let handle = runtime.activeHandle {
                    appendLog(
                        profileID: profileID,
                        "System woke from sleep; verifying Portal session with an immediate heartbeat.",
                        "系统已从睡眠唤醒；正在立即发送心跳以验证 Portal 会话。"
                    )
                    handle.client.triggerImmediateHeartbeat()
                }
            case .reconnecting:
                if runtime.reconnectWorkItem != nil, runtime.context?.autoRetryEnabled == true {
                    runtime.reconnectWorkItem?.cancel()
                    runtime.reconnectWorkItem = nil
                    connect(profileID: profileID, automatic: true)
                }
            default:
                break
            }
        }
    }

    private func loadProfiles(legacy: LegacyPortalProfile?) {
        var loaded: [ConnectionProfile]
        if let data = defaults.data(forKey: PreferenceKey.profiles),
           let decoded = try? JSONDecoder().decode([ConnectionProfile].self, from: data),
           !decoded.isEmpty {
            loaded = decoded
        } else {
            let savedServer = defaults.string(forKey: PreferenceKey.server)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let savedUsername = defaults.string(forKey: PreferenceKey.username)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let savedPort = defaults.string(forKey: PreferenceKey.port)
            let rememberPreference = defaults.object(forKey: PreferenceKey.rememberPassword) as? Bool
            let fallbackServer = (savedServer?.isEmpty == false) ? savedServer! : ""
            let server = legacy?.server ?? fallbackServer
            let username = legacy?.username ?? savedUsername ?? ""
            let port = (savedPort.flatMap(UInt16.init).map { $0 != 0 } == true) ? savedPort! : "50200"
            loaded = [ConnectionProfile(id: UUID(),
                                        name: "Portal Connection",
                                        server: server,
                                        port: port,
                                        username: username,
                                        rememberPassword: legacy?.savePassword ?? rememberPreference ?? false,
                                        uploadClientVersion: legacy?.uploadClientVersion ?? true,
                                        autoReconnect: legacy?.autoReconnect ?? true,
                                        isStockBacked: legacy != nil)]
        }

        if !defaults.bool(forKey: PreferenceKey.stockCredentialsImported) {
            if let legacy {
                let index = loaded.firstIndex(where: { $0.isStockBacked })
                    ?? loaded.firstIndex(where: { $0.name.lowercased() == "default" })
                    ?? 0
                loaded[index].server = legacy.server
                loaded[index].username = legacy.username
                loaded[index].uploadClientVersion = legacy.uploadClientVersion
                loaded[index].autoReconnect = legacy.autoReconnect
                loaded[index].isStockBacked = true
                if legacy.savePassword, let stockPassword = legacy.password, !stockPassword.isEmpty {
                    loaded[index].rememberPassword = true
                    if saveVaultPassword(stockPassword, profileID: loaded[index].id) {
                        savedPasswordProfileIDs.insert(loaded[index].id)
                        KeychainStore.deletePassword(server: loaded[index].server,
                                                     username: loaded[index].username)
                    } else if KeychainStore.savePassword(stockPassword,
                                                         server: loaded[index].server,
                                                         username: loaded[index].username) {
                        savedPasswordProfileIDs.insert(loaded[index].id)
                    }
                    sessionPasswords[loaded[index].id] = stockPassword
                }
            }
            defaults.set(true, forKey: PreferenceKey.stockCredentialsImported)
        }
        if let index = loaded.firstIndex(where: { $0.isStockBacked && $0.name.lowercased() == "default" }) {
            loaded[index].name = "Portal Connection"
        } else if loaded[0].name.lowercased() == "default" {
            loaded[0].name = "Portal Connection"
        }

        self.profiles = loaded
        if let storedValue = defaults.string(forKey: PreferenceKey.defaultProfile) {
            if storedValue.isEmpty {
                self.defaultProfileID = nil
            } else if let storedDefault = UUID(uuidString: storedValue),
                      loaded.contains(where: { $0.id == storedDefault }) {
                self.defaultProfileID = storedDefault
            } else {
                self.defaultProfileID = loaded.first(where: { $0.isStockBacked })?.id ?? loaded[0].id
            }
        } else {
            self.defaultProfileID = loaded.first(where: { $0.isStockBacked })?.id ?? loaded[0].id
        }
        // Launch on the chosen default connection, or the first profile when
        // auto-connect has been turned off.
        self.selectedProfileID = self.defaultProfileID ?? loaded[0].id
        loadActiveProfile()
        persistProfiles()
    }

    private func loadActiveProfile() {
        guard let id = selectedProfileID,
              let profile = profiles.first(where: { $0.id == id }) else { return }
        isLoadingProfile = true
        defer { isLoadingProfile = false }
        connectionName = profile.name
        server = profile.server
        port = profile.port
        username = profile.username
        rememberPassword = profile.rememberPassword
        uploadClientVersion = profile.uploadClientVersion
        autoReconnect = profile.autoReconnect

        if let cached = sessionPasswords[id] {
            password = cached
            keychainDeferredProfileIDs.remove(id)
        } else if profile.rememberPassword,
                  !profile.server.isEmpty,
                  !profile.username.isEmpty {
            // Do not touch the Keychain merely to view a profile tab. The
            // password is loaded on demand when this profile is logged in.
            password = ""
            keychainDeferredProfileIDs.insert(id)
        } else {
            password = ""
            keychainDeferredProfileIDs.remove(id)
        }
        hasSavedPassword = savedPasswordProfileIDs.contains(id)
    }

    private func cacheCurrentPasswordIfKnown() {
        guard let selectedProfileID else { return }
        if password.isEmpty && keychainDeferredProfileIDs.contains(selectedProfileID) {
            return
        }
        sessionPasswords[selectedProfileID] = password
    }

    private func applyVaultPasswords(preserving profileID: UUID? = nil) {
        for profile in profiles where profile.rememberPassword {
            guard profile.id != profileID else { continue }
            let key = profile.id.uuidString
            guard let stored = vaultPasswords[key], !stored.isEmpty else { continue }
            guard sessionPasswords[profile.id]?.isEmpty ?? true else { continue }
            sessionPasswords[profile.id] = stored
            savedPasswordProfileIDs.insert(profile.id)
            keychainDeferredProfileIDs.remove(profile.id)
        }
        if let selectedProfileID,
           selectedProfileID != profileID,
           let profile = profiles.first(where: { $0.id == selectedProfileID }),
           profile.rememberPassword,
           let stored = sessionPasswords[selectedProfileID],
           !stored.isEmpty,
           password.isEmpty {
            password = stored
        }
        if let selectedProfileID, selectedProfileID != profileID {
            hasSavedPassword = savedPasswordProfileIDs.contains(selectedProfileID)
        }
    }

    /// Load the single password vault once per process. Returns nil on success
    /// (including a not-yet-created vault); otherwise a localized error.
    private func loadVaultIfNeeded(preserving profileID: UUID? = nil) -> LocalizedMessage? {
        if vaultLoaded {
            applyVaultPasswords(preserving: profileID)
            return nil
        }
        switch KeychainStore.loadVault() {
        case .success(let passwords):
            vaultPasswords = passwords
            vaultLoaded = true
            applyVaultPasswords(preserving: profileID)
            return nil
        case .notFound:
            vaultPasswords = [:]
            vaultLoaded = true
            return nil
        case .failure(let status):
            if status == errSecUserCanceled {
                return LocalizedMessage(
                    "Keychain access was cancelled. Click Log in to try again.",
                    "钥匙串访问已取消。请再次点击登录重试。"
                )
            }
            return LocalizedMessage(
                "Could not unlock the saved-password vault (Keychain status \(status)).",
                "无法解锁已保存密码库（钥匙串状态 \(status)）。"
            )
        }
    }

    private func saveVaultPassword(_ newPassword: String, profileID: UUID) -> Bool {
        if let error = loadVaultIfNeeded(preserving: profileID) {
            if let runtime = sessions[profileID] {
                runtime.statusMessage = error
                publish(profileID)
            }
            return false
        }
        let key = profileID.uuidString
        let previous = vaultPasswords[key]
        vaultPasswords[key] = newPassword
        if KeychainStore.saveVault(vaultPasswords) {
            return true
        }
        if let previous {
            vaultPasswords[key] = previous
        } else {
            vaultPasswords.removeValue(forKey: key)
        }
        return false
    }

    private func removeVaultPassword(profileID: UUID) {
        if loadVaultIfNeeded() == nil {
            vaultPasswords.removeValue(forKey: profileID.uuidString)
            _ = KeychainStore.saveVault(vaultPasswords)
        }
    }

    private func bindProfilePersistence() {
        $connectionName.dropFirst().sink { [weak self] value in
            self?.activeFieldsChanged(nameOverride: value)
        }.store(in: &settingsCancellables)
        $server.dropFirst().sink { [weak self] value in
            self?.activeFieldsChanged(serverOverride: value)
        }.store(in: &settingsCancellables)
        $port.dropFirst().sink { [weak self] value in
            self?.activeFieldsChanged(portOverride: value)
        }.store(in: &settingsCancellables)
        $username.dropFirst().sink { [weak self] value in
            self?.activeFieldsChanged(usernameOverride: value)
        }.store(in: &settingsCancellables)
        $rememberPassword.dropFirst().sink { [weak self] value in
            guard let self, !self.isLoadingProfile else { return }
            if !value {
                self.forgetSavedPassword()
            }
            self.activeFieldsChanged(rememberOverride: value)
        }.store(in: &settingsCancellables)
        $uploadClientVersion.dropFirst().sink { [weak self] value in
            self?.activeFieldsChanged(uploadVersionOverride: value)
        }.store(in: &settingsCancellables)
        $autoReconnect.dropFirst().sink { [weak self] value in
            self?.activeFieldsChanged(autoReconnectOverride: value)
        }.store(in: &settingsCancellables)
        $password.dropFirst().sink { [weak self] value in
            guard let self, !self.isLoadingProfile, let id = self.selectedProfileID else { return }
            if !value.isEmpty {
                self.keychainDeferredProfileIDs.remove(id)
            }
            self.sessionPasswords[id] = value
        }.store(in: &settingsCancellables)
    }

    private func activeFieldsChanged(nameOverride: String? = nil,
                                     serverOverride: String? = nil,
                                     portOverride: String? = nil,
                                     usernameOverride: String? = nil,
                                     rememberOverride: Bool? = nil,
                                     uploadVersionOverride: Bool? = nil,
                                     autoReconnectOverride: Bool? = nil) {
        guard !isLoadingProfile, selectedProfileID != nil else { return }
        syncActiveProfileFields(nameOverride: nameOverride,
                                serverOverride: serverOverride,
                                portOverride: portOverride,
                                usernameOverride: usernameOverride,
                                rememberOverride: rememberOverride,
                                uploadVersionOverride: uploadVersionOverride,
                                autoReconnectOverride: autoReconnectOverride)
        persistProfiles()
    }

    private func syncActiveProfileFields(nameOverride: String? = nil,
                                         serverOverride: String? = nil,
                                         portOverride: String? = nil,
                                         usernameOverride: String? = nil,
                                         rememberOverride: Bool? = nil,
                                         uploadVersionOverride: Bool? = nil,
                                         autoReconnectOverride: Bool? = nil) {
        guard let id = selectedProfileID,
              let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        var updated = profiles
        // @Published emits before it stores the new value. Use the value
        // delivered to the sink when one is supplied so persistence never
        // writes the previous checkbox or field value.
        updated[index].name = (nameOverride ?? connectionName).trimmingCharacters(in: .whitespacesAndNewlines)
        updated[index].server = (serverOverride ?? server).trimmingCharacters(in: .whitespacesAndNewlines)
        updated[index].port = (portOverride ?? port).trimmingCharacters(in: .whitespacesAndNewlines)
        updated[index].username = (usernameOverride ?? username).trimmingCharacters(in: .whitespacesAndNewlines)
        updated[index].rememberPassword = rememberOverride ?? rememberPassword
        updated[index].uploadClientVersion = uploadVersionOverride ?? uploadClientVersion
        updated[index].autoReconnect = autoReconnectOverride ?? autoReconnect
        profiles = updated
    }

    private func persistProfiles() {
        if let data = try? JSONEncoder().encode(profiles) {
            defaults.set(data, forKey: PreferenceKey.profiles)
        }
        defaults.set(defaultProfileID?.uuidString ?? "", forKey: PreferenceKey.defaultProfile)
    }

    var canConnect: Bool {
        guard let selectedProfileID else { return false }
        return sessionState(for: selectedProfileID) == .idle
            && hasConnectableFields
            && !isLoginBlockedBySingleSession(for: selectedProfileID)
    }

    var isSelectedKeychainPasswordDeferred: Bool {
        guard let selectedProfileID else { return false }
        return keychainDeferredProfileIDs.contains(selectedProfileID)
            && password.isEmpty
            && rememberPassword
    }

    private var hasConnectableFields: Bool {
        let hasPassword = !password.isEmpty || isSelectedKeychainPasswordDeferred
        let validPort = UInt16(port).map { $0 > 0 } ?? false
        return !trimmedServer.isEmpty
            && !username.trimmingCharacters(in: .whitespaces).isEmpty
            && hasPassword
            && validPort
    }

    func sessionState(for profileID: UUID) -> PortalConnectionState {
        sessions[profileID]?.state ?? .idle
    }

    var onlineProfileIDs: [UUID] {
        sessions.values
            .filter { $0.state == .online }
            .map(\.profileID)
    }

    var loginBlockedBySingleSession: Bool {
        guard let selectedProfileID else { return false }
        return isLoginBlockedBySingleSession(for: selectedProfileID)
    }

    func isLoginBlockedBySingleSession(for profileID: UUID) -> Bool {
        guard !multiSessionUnlocked else { return false }
        return sessions.contains(where: { id, runtime in
            guard id != profileID else { return false }
            switch runtime.state {
            case .online, .connecting, .reconnecting, .alreadyOnline, .loggingOut:
                return true
            case .idle, .probing:
                return false
            }
        })
    }

    /// The disabled Log in button calls this. Five clicks on the same profile
    /// within a sliding three-second window unlock additional connections for
    /// this process only. The fifth click never starts a login by itself.
    func registerLockedLoginAttempt(for profileID: UUID) {
        guard isLoginBlockedBySingleSession(for: profileID) else { return }
        let now = Date()
        var attempts = (lockedLoginAttempts[profileID] ?? []).filter {
            now.timeIntervalSince($0) <= lockedLoginWindow
        }
        attempts.append(now)
        if attempts.count >= lockedLoginRequiredCount {
            lockedLoginAttempts.removeAll()
            multiSessionUnlocked = true
            scheduleMultiSessionLock()
        } else {
            lockedLoginAttempts[profileID] = attempts
        }
    }

    private func scheduleMultiSessionLock() {
        multiSessionUnlockWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.multiSessionUnlockWorkItem = nil
            self.multiSessionUnlocked = false
            self.lockedLoginAttempts.removeAll()
        }
        multiSessionUnlockWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + multiSessionUnlockTimeout, execute: work)
    }

    var canLogout: Bool {
        guard let selectedProfileID else { return false }
        let value = sessionState(for: selectedProfileID)
        return value == .online || value == .alreadyOnline
    }

    var canAutoConnect: Bool {
        guard let selectedProfileID else { return false }
        let hasStoredPassword = hasSavedPassword || keychainDeferredProfileIDs.contains(selectedProfileID)
        return isDefaultProfile && rememberPassword && hasStoredPassword && canConnect
    }

    var selectedProfile: ConnectionProfile? {
        guard let selectedProfileID else { return nil }
        return profiles.first(where: { $0.id == selectedProfileID })
    }

    var isDefaultProfile: Bool {
        selectedProfileID != nil && selectedProfileID == defaultProfileID
    }

    var canModifyProfiles: Bool {
        true
    }

    var canAddProfile: Bool {
        true
    }

    var canEditSelectedProfile: Bool {
        guard let selectedProfileID else { return false }
        return sessionState(for: selectedProfileID) == .idle
    }

    func canDeleteProfile(_ id: UUID) -> Bool {
        guard profiles.count > 1,
              let profile = profiles.first(where: { $0.id == id }),
              !profile.isStockBacked else { return false }
        return sessionState(for: id) == .idle
    }

    func selectProfile(_ id: UUID) {
        guard id != selectedProfileID,
              profiles.contains(where: { $0.id == id }) else { return }
        cacheCurrentPasswordIfKnown()
        syncActiveProfileFields()
        selectedProfileID = id
        let targetRuntime = runtime(for: id)
        loadActiveProfile()
        publishSelectedMirror()
        persistProfiles()
        #if DEBUG
        if ProcessInfo.processInfo.environment["INODE_SNAPSHOT_OFFLINE"] == "1" {
            return
        }
        #endif
        if targetRuntime.state == .idle,
           targetRuntime.gateway == nil,
           NetworkInfo.parseIPv4(trimmedServer) != nil {
            probeGateway()
        }
    }

    func addProfile() {
        guard canAddProfile else { return }
        if selectedProfileID != nil {
            cacheCurrentPasswordIfKnown()
            syncActiveProfileFields()
        }
        var number = profiles.count + 1
        while profiles.contains(where: { $0.name == "connection \(number)" }) { number += 1 }
        let profile = ConnectionProfile(id: UUID(),
                                        name: "connection \(number)",
                                        server: "",
                                        port: "50200",
                                        username: "",
                                        rememberPassword: false,
                                        uploadClientVersion: true,
                                        autoReconnect: true,
                                        isStockBacked: false)
        profiles.append(profile)
        selectedProfileID = profile.id
        _ = runtime(for: profile.id)
        loadActiveProfile()
        publishSelectedMirror()
        persistProfiles()
    }

    func makeSelectedDefault() {
        guard let selectedProfileID else { return }
        defaultProfileID = selectedProfileID
        persistProfiles()
    }

    func setSelectedAsDefault(_ isOn: Bool) {
        if isOn {
            makeSelectedDefault()
        } else if selectedProfileID == defaultProfileID {
            defaultProfileID = nil
            persistProfiles()
        }
    }

    func deleteProfile(_ id: UUID) {
        guard canDeleteProfile(id),
              let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        let removed = profiles[index]
        if savedPasswordProfileIDs.contains(id) || removed.rememberPassword {
            removeVaultPassword(profileID: id)
        }
        if !removed.server.isEmpty, !removed.username.isEmpty {
            KeychainStore.deletePassword(server: removed.server, username: removed.username)
        }
        sessionPasswords.removeValue(forKey: id)
        savedPasswordProfileIDs.remove(id)
        keychainDeferredProfileIDs.remove(id)
        sessions.removeValue(forKey: id)
        sessionStates.removeValue(forKey: id)
        lockedLoginAttempts.removeValue(forKey: id)
        let wasSelected = selectedProfileID == id
        profiles.remove(at: index)
        if defaultProfileID == id {
            defaultProfileID = profiles.first?.id
        }
        if wasSelected {
            selectedProfileID = defaultProfileID ?? profiles.first?.id
            if let selectedProfileID { _ = runtime(for: selectedProfileID) }
            loadActiveProfile()
            publishSelectedMirror()
        }
        persistProfiles()
    }

    private var trimmedServer: String {
        server.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func runtime(for profileID: UUID) -> ProfileSessionRuntime {
        if let existing = sessions[profileID] { return existing }
        let created = ProfileSessionRuntime(profileID: profileID)
        sessions[profileID] = created
        return created
    }

    private func refreshSelectedMirror() {
        guard let selectedProfileID, let profile = sessions[selectedProfileID] else {
            state = .idle
            gateway = nil
            lastHeartbeat = nil
            logEntries = []
            isLoadingProfile = true
            selectedDomain = ""
            isLoadingProfile = false
            statusMessage = LocalizedMessage(
                "Ready — enter the connection details and log in.",
                "已就绪 — 请输入连接信息并登录。"
            )
            return
        }
        let resolvedDomain: String
        if let domains = profile.gateway?.domains, !domains.isEmpty {
            if domains.contains(where: { $0.id == profile.selectedDomain }) {
                resolvedDomain = profile.selectedDomain
            } else {
                resolvedDomain = domains[0].id
                profile.selectedDomain = resolvedDomain
            }
        } else {
            resolvedDomain = ""
        }
        state = profile.state
        lastHeartbeat = profile.lastHeartbeat
        statusMessage = profile.statusMessage
        if profile.gateway?.domains.isEmpty == false {
            isLoadingProfile = true
            selectedDomain = resolvedDomain
            isLoadingProfile = false
            gateway = profile.gateway
        } else {
            gateway = profile.gateway
            isLoadingProfile = true
            selectedDomain = resolvedDomain
            isLoadingProfile = false
        }
        logEntries = profile.logs
    }

    private func publish(_ profileID: UUID) {
        guard let profile = sessions[profileID] else { return }
        sessionStates[profileID] = profile.state
        if profileID == selectedProfileID {
            refreshSelectedMirror()
        }
        updateSessionAggregate()
    }

    private func publishAllSessions() {
        sessionStates = Dictionary(uniqueKeysWithValues: profiles.compactMap { profile in
            guard let runtime = sessions[profile.id] else { return nil }
            return (profile.id, runtime.state)
        })
        refreshSelectedMirror()
        updateSessionAggregate()
    }

    private func publishSelectedMirror() {
        if let selectedProfileID, let profile = sessions[selectedProfileID] {
            sessionStates[selectedProfileID] = profile.state
        }
        refreshSelectedMirror()
        updateSessionAggregate()
    }

    private func updateSessionAggregate() {
        hasSessionsRequiringLogout = sessions.values.contains(where: {
            $0.state == .online || $0.state == .alreadyOnline || $0.state == .loggingOut
        })
        hasConnectingSessions = sessions.values.contains(where: {
            $0.state == .connecting || $0.state == .reconnecting
        })
    }

    private func appendLog(profileID: UUID, _ english: String, _ chinese: String) {
        let runtime = runtime(for: profileID)
        let now = Date()
        let entry = PortalLogEntry(timestamp: now,
                                   time: Self.logTimeFormatter.string(from: now),
                                   message: LocalizedMessage(english, chinese))
        runtime.logs.append(entry)
        if runtime.logs.count > logLimit { runtime.logs.removeFirst(runtime.logs.count - logLimit) }
        if profileID == selectedProfileID {
            logEntries = runtime.logs
        }
    }

    private func appendAppLog(_ message: LocalizedMessage) {
        let now = Date()
        let entry = PortalLogEntry(timestamp: now,
                                   time: Self.logTimeFormatter.string(from: now),
                                   message: message)
        appLogEntries.append(entry)
        if appLogEntries.count > logLimit {
            appLogEntries.removeFirst(appLogEntries.count - logLimit)
        }
    }

    func logs(for profileID: UUID) -> [PortalLogEntry] {
        sessions[profileID]?.logs ?? []
    }

    func allLogEntries() -> [PortalLogEntry] {
        let runtimeEntries = sessions.values.flatMap(\.logs)
        return (runtimeEntries + appLogEntries).sorted { $0.timestamp < $1.timestamp }
    }

    func clearLogs(for profileID: UUID?) {
        if let profileID {
            guard let runtime = sessions[profileID] else { return }
            runtime.logs.removeAll()
            publish(profileID)
        } else {
            appLogEntries.removeAll()
        }
    }

    func clearAllLogs() {
        for runtime in sessions.values {
            runtime.logs.removeAll()
        }
        appLogEntries.removeAll()
        publishAllSessions()
    }

    func recordLog(_ message: LocalizedMessage) {
        appendAppLog(message)
    }

    /// Called once when the window first appears. If the account, server and
    /// saved keychain password are all present, connect immediately; otherwise
    /// fall back to the read-only gateway query.
    func startInitialConnection() {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["INODE_SNAPSHOT_OFFLINE"] != "1" else { return }
        #endif
        guard let selectedProfileID,
              sessionState(for: selectedProfileID) == .idle,
              sessions[selectedProfileID]?.gateway == nil else { return }
        let autoConnectDisabled = ProcessInfo.processInfo.environment["INODE_DISABLE_AUTOCONNECT"] == "1"
        if canAutoConnect && !autoConnectDisabled {
            appendLog(
                profileID: selectedProfileID,
                "Auto-connecting with saved credentials for \(username.trimmingCharacters(in: .whitespacesAndNewlines)) @ \(trimmedServer)",
                "正在使用已保存的凭据自动连接：\(username.trimmingCharacters(in: .whitespacesAndNewlines)) @ \(trimmedServer)"
            )
            connect()
        } else if trimmedServer.isEmpty {
            if let runtime = sessions[selectedProfileID] {
                runtime.statusMessage = LocalizedMessage(
                    "Ready — enter the connection details and log in.",
                    "已就绪 — 请输入连接信息并登录。"
                )
                publish(selectedProfileID)
            }
        } else {
            probeGateway()
        }
    }

    /// Read-only domain query (no credentials). Runs on a background queue.
    func probeGateway() {
        let server = trimmedServer
        guard !server.isEmpty,
              let selectedProfileID,
              let runtime = sessions[selectedProfileID],
              runtime.state == .idle else { return }
        runtime.state = .probing
        runtime.statusMessage = LocalizedMessage(
            "Querying Portal gateway (domain query only)…",
            "正在查询 Portal 网关（仅域查询）…"
        )
        publish(selectedProfileID)
        let portNumber = UInt16(port) ?? 50200
        let profileID = selectedProfileID
        let generation = runtime.beginGeneration()
        runtime.operationQueue.async { [weak self, weak runtime] in
            var client: PortalClient?
            do {
                let newClient = try PortalClient(server: server, port: portNumber)
                client = newClient
                let handle = PortalSessionHandle(client: newClient)
                guard let runtime, runtime.isGenerationCurrent(generation) else {
                    newClient.closeSocket()
                    return
                }
                DispatchQueue.main.async {
                    guard let self, self.sessions[profileID] === runtime,
                          runtime.isGenerationCurrent(generation) else {
                        handle.requestStop()
                        return
                    }
                    runtime.activeHandle = handle
                }
                let info = try newClient.discover()
                newClient.closeSocket()
                client = nil
                let summary = GatewaySummary(address: info.loginEndpoint.address,
                                             authType: info.authType,
                                             passwordEncoding: info.passwordEncodingFlag,
                                             heartbeatIntervalMilliseconds: info.initialResponse.uint64(109),
                                             heartbeatTimeoutMilliseconds: info.initialResponse.uint64(119),
                                             localIP: info.localNetwork.ip,
                                             localInterface: info.localNetwork.interfaceName,
                                             localMAC: info.localNetwork.mac,
                                             domains: info.domains)
                DispatchQueue.main.async {
                    guard let self, self.sessions[profileID] === runtime,
                          runtime.isGenerationCurrent(generation) else { return }
                    runtime.activeHandle = nil
                    runtime.gateway = summary
                    if !summary.domains.contains(where: { $0.id == runtime.selectedDomain }) {
                        if let preferred = info.defaultDomain,
                           summary.domains.contains(where: { $0.id == preferred }) {
                            runtime.selectedDomain = preferred
                        } else {
                            runtime.selectedDomain = summary.domains.first?.id ?? ""
                        }
                    }
                    runtime.state = .idle
                    runtime.statusMessage = LocalizedMessage(
                        "Gateway reachable at \(summary.address). Enter your account and password.",
                        "网关 \(summary.address) 可达。请输入账号和密码。"
                    )
                    self.appendLog(
                        profileID: profileID,
                        "Gateway answered domain query: auth=\(summary.authType), password encoding=\(summary.passwordEncoding)",
                        "网关已响应域查询：认证=\(summary.authType)，密码编码=\(summary.passwordEncoding)"
                    )
                    self.publish(profileID)
                }
            } catch {
                client?.closeSocket()
                let localized = LocalizedMessage.forError(error)
                DispatchQueue.main.async {
                    guard let self, let runtime, self.sessions[profileID] === runtime,
                          runtime.isGenerationCurrent(generation) else { return }
                    runtime.activeHandle = nil
                    runtime.gateway = nil
                    runtime.state = .idle
                    runtime.statusMessage = LocalizedMessage(
                        "Could not reach the Portal gateway: \(localized.english)",
                        "无法连接 Portal 网关：\(localized.chinese)"
                    )
                    self.appendLog(
                        profileID: profileID,
                        "Gateway probe failed: \(localized.english)",
                        "网关探测失败：\(localized.chinese)"
                    )
                    self.publish(profileID)
                }
            }
        }
    }

    func connect() {
        guard let selectedProfileID else { return }
        guard !isLoginBlockedBySingleSession(for: selectedProfileID) else { return }
        if keychainDeferredProfileIDs.contains(selectedProfileID) {
            if let error = loadVaultIfNeeded() {
                if let runtime = sessions[selectedProfileID] {
                    runtime.statusMessage = error
                    publish(selectedProfileID)
                }
                return
            }
            let profile = profiles.first(where: { $0.id == selectedProfileID })
            let savedUsername = profile?.username.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let savedServer = profile?.server.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let key = selectedProfileID.uuidString
            var saved = sessionPasswords[selectedProfileID] ?? vaultPasswords[key]
            if saved == nil,
               let legacy = KeychainStore.loadPassword(server: savedServer, username: savedUsername),
               !legacy.isEmpty {
                // Lazy one-time migration of an old per-profile Keychain item.
                vaultPasswords[key] = legacy
                if KeychainStore.saveVault(vaultPasswords) {
                    KeychainStore.deletePassword(server: savedServer, username: savedUsername)
                }
                sessionPasswords[selectedProfileID] = legacy
                saved = legacy
            }
            if let saved, !saved.isEmpty {
                keychainDeferredProfileIDs.remove(selectedProfileID)
                savedPasswordProfileIDs.insert(selectedProfileID)
                hasSavedPassword = true
                sessionPasswords[selectedProfileID] = saved
                password = saved
            } else {
                keychainDeferredProfileIDs.remove(selectedProfileID)
                savedPasswordProfileIDs.remove(selectedProfileID)
                hasSavedPassword = false
                if let runtime = sessions[selectedProfileID] {
                    runtime.statusMessage = LocalizedMessage(
                        "The saved password is not in the Keychain vault. Enter the password, or uncheck Remember in Keychain and enter it manually.",
                        "钥匙串密码库中没有此连接的已保存密码。请输入密码，或取消勾选“在钥匙串中记住密码”后手动输入。"
                    )
                    publish(selectedProfileID)
                }
                return
            }
        }
        connect(profileID: selectedProfileID, automatic: false)
    }

    private func connect(profileID: UUID, automatic: Bool) {
        let runtime = runtime(for: profileID)
        let context: PortalSessionContext
        if automatic {
            guard runtime.state == .reconnecting || runtime.state == .idle else { return }
            guard let saved = runtime.context else { return }
            context = saved
            runtime.state = .reconnecting
            let attempt = max(1, runtime.reconnectAttempts)
            runtime.statusMessage = LocalizedMessage(
                "Reconnecting to \(context.server):\(context.port)… (attempt \(attempt))",
                "正在重新连接 \(context.server):\(context.port)…（第 \(attempt) 次尝试）"
            )
            appendLog(
                profileID: profileID,
                "Automatic reconnect attempt \(attempt) for \(context.user) @ \(context.server):\(context.port)",
                "自动重连第 \(attempt) 次：\(context.user) @ \(context.server):\(context.port)"
            )
        } else {
            guard runtime.state == .idle else { return }
            guard !isLoginBlockedBySingleSession(for: profileID) else { return }
            guard profileID == selectedProfileID else { return }
            let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
            let pass = password
            guard !user.isEmpty, !pass.isEmpty else {
                runtime.statusMessage = LocalizedMessage("Enter both your account name and password.", "请输入账号和密码。")
                publish(profileID)
                return
            }
            guard let portNumber = UInt16(port), portNumber > 0 else {
                runtime.statusMessage = LocalizedMessage(
                    "The UDP port must be a number between 1 and 65535.",
                    "UDP 端口必须是 1 到 65535 之间的数字。"
                )
                publish(profileID)
                return
            }
            let server = trimmedServer
            guard NetworkInfo.parseIPv4(server) != nil else {
                runtime.statusMessage = LocalizedMessage("The Portal server must be an IPv4 address.", "Portal 服务器必须是 IPv4 地址。")
                publish(profileID)
                return
            }
            context = PortalSessionContext(
                server: server,
                port: portNumber,
                user: user,
                password: pass,
                domain: selectedDomain,
                remember: rememberPassword,
                profileID: profileID,
                uploadVersion: uploadClientVersion,
                autoRetryEnabled: autoReconnect
            )
            runtime.context = context
            runtime.state = .connecting
            runtime.statusMessage = LocalizedMessage("Discovering the Portal gateway…", "正在发现 Portal 网关…")
            appendLog(
                profileID: profileID,
                "Starting Portal session with \(server):\(portNumber) as \(user)",
                "正在启动 Portal 会话：\(server):\(portNumber)，账号 \(user)"
            )
        }
        publish(profileID)

        let server = context.server
        let portNumber = context.port
        let user = context.user
        let pass = context.password
        let domain = context.domain
        let remember = context.remember
        let uploadVersion = context.uploadVersion
        let autoRetryEnabled = context.autoRetryEnabled
        let generation = runtime.beginGeneration()

        runtime.operationQueue.async { [weak self, weak runtime] in
            guard let self, let runtime else { return }
            var client: PortalClient?
            var sessionHandle: PortalSessionHandle?
            do {
                let newClient = try PortalClient(server: server, port: portNumber)
                client = newClient
                let handle = PortalSessionHandle(client: newClient)
                sessionHandle = handle
                guard runtime.isGenerationCurrent(generation),
                      self.sessions[profileID] === runtime else {
                    newClient.closeSocket()
                    return
                }
                DispatchQueue.main.async {
                    guard self.sessions[profileID] === runtime,
                          runtime.isGenerationCurrent(generation) else {
                        handle.requestStop()
                        return
                    }
                    runtime.activeHandle = handle
                }

                let info = try newClient.discover()
                DispatchQueue.main.async {
                    guard self.sessions[profileID] === runtime,
                          runtime.isGenerationCurrent(generation) else { return }
                    let summary = GatewaySummary(
                        address: info.loginEndpoint.address,
                        authType: info.authType,
                        passwordEncoding: info.passwordEncodingFlag,
                        heartbeatIntervalMilliseconds: info.initialResponse.uint64(109),
                        heartbeatTimeoutMilliseconds: info.initialResponse.uint64(119),
                        localIP: info.localNetwork.ip,
                        localInterface: info.localNetwork.interfaceName,
                        localMAC: info.localNetwork.mac,
                        domains: info.domains
                    )
                    runtime.gateway = summary
                    if !summary.domains.contains(where: { $0.id == runtime.selectedDomain }) {
                        if let preferred = info.defaultDomain,
                           summary.domains.contains(where: { $0.id == preferred }) {
                            runtime.selectedDomain = preferred
                        } else {
                            runtime.selectedDomain = summary.domains.first?.id ?? ""
                        }
                    }
                    runtime.statusMessage = LocalizedMessage(
                        "Submitting login to \(info.loginEndpoint.address)…",
                        "正在向 \(info.loginEndpoint.address) 提交登录…"
                    )
                    self.appendLog(
                        profileID: profileID,
                        "Sending Portal login request (version \(PortalCrypto.clientVersion))",
                        "正在发送 Portal 登录请求（版本 \(PortalCrypto.clientVersion)）"
                    )
                    self.publish(profileID)
                }

                let effectiveDomain: String
                if !domain.isEmpty {
                    effectiveDomain = domain
                } else if let preferred = info.defaultDomain,
                          info.domains.contains(where: { $0.id == preferred }) {
                    effectiveDomain = preferred
                } else {
                    effectiveDomain = info.domains.first?.id ?? ""
                }
                _ = try newClient.login(
                    username: user,
                    password: pass,
                    domain: effectiveDomain,
                    uploadClientVersion: uploadVersion
                )
                guard !handle.shouldStop,
                      runtime.isGenerationCurrent(generation),
                      self.sessions[profileID] === runtime else {
                    if handle.wantsLogout { try? newClient.logout() }
                    newClient.closeSocket()
                    return
                }
                DispatchQueue.main.async {
                    guard self.sessions[profileID] === runtime,
                          runtime.isGenerationCurrent(generation) else { return }
                    if runtime.state == .connecting || runtime.state == .reconnecting {
                        runtime.state = .online
                    }
                    runtime.reconnectAttempts = 0
                    runtime.reconnectWorkItem = nil
                    runtime.statusMessage = LocalizedMessage(
                        "Online — Portal login accepted. Keeping the session alive with heartbeats.",
                        "在线 — Portal 登录已通过。正在通过心跳保持会话。"
                    )
                    self.appendLog(
                        profileID: profileID,
                        "Login accepted; session established at \((client?.localInfo.ip ?? "local"))",
                        "登录已通过；会话已建立，本地地址 \((client?.localInfo.ip ?? "local"))"
                    )
                    if remember {
                        if self.saveVaultPassword(pass, profileID: profileID) {
                            self.savedPasswordProfileIDs.insert(profileID)
                            self.keychainDeferredProfileIDs.remove(profileID)
                            if self.selectedProfileID == profileID { self.hasSavedPassword = true }
                            // Clean up any legacy per-profile item now in the vault.
                            KeychainStore.deletePassword(server: server, username: user)
                            self.persistProfiles()
                            self.appendLog(
                                profileID: profileID,
                                "Password saved to the encrypted Keychain vault for \(user) @ \(server)",
                                "已将 \(user) @ \(server) 的密码保存到加密钥匙串密码库"
                            )
                        } else {
                            self.appendLog(
                                profileID: profileID,
                                "Could not save the password to the Keychain vault.",
                                "无法将密码保存到钥匙串密码库。"
                            )
                        }
                    } else {
                        if self.savedPasswordProfileIDs.contains(profileID) || self.vaultLoaded {
                            self.removeVaultPassword(profileID: profileID)
                        }
                        KeychainStore.deletePassword(server: server, username: user)
                        self.savedPasswordProfileIDs.remove(profileID)
                        self.keychainDeferredProfileIDs.remove(profileID)
                        if self.selectedProfileID == profileID { self.hasSavedPassword = false }
                        self.persistProfiles()
                    }
                    self.publish(profileID)
                }

                var heartbeatError: Error?
                do {
                    try newClient.runHeartbeat(stop: { handle.shouldStop }, onHeartbeat: { status in
                        DispatchQueue.main.async {
                            guard self.sessions[profileID] === runtime,
                                  runtime.isGenerationCurrent(generation) else { return }
                            runtime.lastHeartbeat = Date()
                            let now = AppTimeFormat.mediumTime(Date())
                            runtime.statusMessage = LocalizedMessage(
                                "Online — last heartbeat acknowledged at \(now). Portal session is active.",
                                "在线 — 上次心跳确认于 \(now)。Portal 会话保持活跃。"
                            )
                            self.appendLog(
                                profileID: profileID,
                                "Heartbeat acknowledged (round trip \(status.roundTripMilliseconds) ms, status \(status.beatStatus))",
                                "心跳已确认（往返 \(status.roundTripMilliseconds) ms，状态 \(status.beatStatus)）"
                            )
                            self.publish(profileID)
                        }
                    })
                } catch {
                    heartbeatError = error
                }

                if handle.wantsLogout {
                    DispatchQueue.main.async {
                        guard self.sessions[profileID] === runtime,
                              runtime.isGenerationCurrent(generation) else { return }
                        runtime.state = .loggingOut
                        runtime.statusMessage = LocalizedMessage("Logging out…", "正在退出登录…")
                        self.appendLog(
                            profileID: profileID,
                            "Sending Portal logout request",
                            "正在发送 Portal 注销请求"
                        )
                        self.publish(profileID)
                    }
                    do {
                        try newClient.logout()
                        DispatchQueue.main.async {
                            guard self.sessions[profileID] === runtime,
                                  runtime.isGenerationCurrent(generation) else { return }
                            self.finishSession(
                                profileID: profileID,
                                message: LocalizedMessage("Logged out. Session ended cleanly.", "已退出登录。会话已正常结束。"),
                                log: LocalizedMessage("Logout accepted by the Portal server.", "Portal 服务器已接受注销请求。")
                            )
                        }
                    } catch {
                        let localized = LocalizedMessage.forError(error)
                        DispatchQueue.main.async {
                            guard self.sessions[profileID] === runtime,
                                  runtime.isGenerationCurrent(generation) else { return }
                            self.finishSession(
                                profileID: profileID,
                                message: LocalizedMessage(
                                    "Session stopped, but logout failed: \(localized.english)",
                                    "会话已停止，但注销失败：\(localized.chinese)"
                                ),
                                log: LocalizedMessage(
                                    "Logout failed: \(localized.english)",
                                    "注销失败：\(localized.chinese)"
                                )
                            )
                        }
                    }
                } else if let heartbeatError {
                    let localized = LocalizedMessage.forError(heartbeatError)
                    if autoRetryEnabled, Self.shouldReconnect(after: heartbeatError) {
                        DispatchQueue.main.async {
                            guard self.sessions[profileID] === runtime,
                                  runtime.isGenerationCurrent(generation) else { return }
                            self.scheduleReconnect(profileID: profileID, reason: localized)
                        }
                    } else {
                        if case PortalError.forcedOffline = heartbeatError {
                            // already offline server-side
                        } else {
                            _ = try? newClient.logout()
                        }
                        DispatchQueue.main.async {
                            guard self.sessions[profileID] === runtime,
                                  runtime.isGenerationCurrent(generation) else { return }
                            self.finishSession(
                                profileID: profileID,
                                message: LocalizedMessage(
                                    "Session ended: \(localized.english)",
                                    "会话已结束：\(localized.chinese)"
                                ),
                                log: LocalizedMessage(
                                    "Heartbeat loop ended: \(localized.english)",
                                    "心跳循环已结束：\(localized.chinese)"
                                )
                            )
                        }
                    }
                } else {
                    _ = try? newClient.logout()
                    DispatchQueue.main.async {
                        guard self.sessions[profileID] === runtime,
                              runtime.isGenerationCurrent(generation) else { return }
                        self.finishSession(
                            profileID: profileID,
                            message: LocalizedMessage("Disconnected.", "已断开连接。"),
                            log: LocalizedMessage("Session stopped.", "会话已停止。")
                        )
                    }
                }
                newClient.closeSocket()
            } catch {
                if let client, let handle = sessionHandle,
                   case PortalError.authenticationRejected(let code, _) = error,
                   code == 2 {
                    let localized = LocalizedMessage.forError(error)
                    DispatchQueue.main.async {
                        guard self.sessions[profileID] === runtime,
                              runtime.isGenerationCurrent(generation) else { return }
                        runtime.reconnectWorkItem?.cancel()
                        runtime.reconnectWorkItem = nil
                        runtime.reconnectAttempts = 0
                        runtime.activeHandle = handle
                        runtime.state = .alreadyOnline
                        runtime.statusMessage = LocalizedMessage(
                            "Already online — log out to end the existing Portal session, then log in again.",
                            "账号仍在线 — 请点击“退出登录”结束现有 Portal 会话，然后重新登录。"
                        )
                        self.appendLog(
                            profileID: profileID,
                            "Login rejected: \(localized.english) Log out is available to end the existing server session.",
                            "登录被拒绝：\(localized.chinese) 可点击“退出登录”结束服务器上的现有会话。"
                        )
                        self.publish(profileID)
                    }
                    handle.waitForStop()
                    guard runtime.isGenerationCurrent(generation),
                          self.sessions[profileID] === runtime else {
                        client.closeSocket()
                        return
                    }
                    if handle.wantsLogout {
                        DispatchQueue.main.async {
                            guard self.sessions[profileID] === runtime,
                                  runtime.isGenerationCurrent(generation) else { return }
                            runtime.state = .loggingOut
                            runtime.statusMessage = LocalizedMessage(
                                "Logging out of the existing Portal session…",
                                "正在退出服务器上的现有 Portal 会话…"
                            )
                            self.appendLog(
                                profileID: profileID,
                                "Sending Portal logout request for the existing session",
                                "正在为现有会话发送 Portal 注销请求"
                            )
                            self.publish(profileID)
                        }
                        do {
                            try client.logout()
                            DispatchQueue.main.async {
                                guard self.sessions[profileID] === runtime,
                                      runtime.isGenerationCurrent(generation) else { return }
                                self.finishSession(
                                    profileID: profileID,
                                    message: LocalizedMessage(
                                        "Logged out. Existing Portal session ended.",
                                        "已退出登录。现有 Portal 会话已结束。"
                                    ),
                                    log: LocalizedMessage(
                                        "Logout accepted by the Portal server.",
                                        "Portal 服务器已接受注销请求。"
                                    )
                                )
                            }
                        } catch {
                            let logoutError = LocalizedMessage.forError(error)
                            DispatchQueue.main.async {
                                guard self.sessions[profileID] === runtime,
                                      runtime.isGenerationCurrent(generation) else { return }
                                self.finishSession(
                                    profileID: profileID,
                                    message: LocalizedMessage(
                                        "Logged out locally, but ending the existing server session failed: \(logoutError.english)",
                                        "已在本地退出，但结束服务器上的现有会话失败：\(logoutError.chinese)"
                                    ),
                                    log: LocalizedMessage(
                                        "Logout of the existing session failed: \(logoutError.english)",
                                        "注销现有会话失败：\(logoutError.chinese)"
                                    )
                                )
                            }
                        }
                    } else {
                        client.closeSocket()
                        DispatchQueue.main.async {
                            guard self.sessions[profileID] === runtime,
                                  runtime.isGenerationCurrent(generation) else { return }
                            self.finishSession(
                                profileID: profileID,
                                message: LocalizedMessage("Disconnected.", "已断开连接。"),
                                log: LocalizedMessage(
                                    "Pending server session released without logout.",
                                    "已释放待处理的服务器会话，但未发送注销请求。"
                                )
                            )
                        }
                        return
                    }
                    client.closeSocket()
                    return
                }
                client?.closeSocket()
                let localized = LocalizedMessage.forError(error)
                DispatchQueue.main.async {
                    guard self.sessions[profileID] === runtime,
                          runtime.isGenerationCurrent(generation) else { return }
                    if automatic {
                        guard runtime.state == .reconnecting else { return }
                        if autoRetryEnabled, Self.shouldReconnect(after: error) {
                            self.scheduleReconnect(profileID: profileID, reason: localized)
                        } else {
                            runtime.reconnectAttempts = 0
                            runtime.reconnectWorkItem?.cancel()
                            runtime.reconnectWorkItem = nil
                            runtime.activeHandle = nil
                            runtime.context = nil
                            runtime.state = .idle
                            runtime.statusMessage = localized
                            self.appendLog(
                                profileID: profileID,
                                "Reconnect stopped: \(localized.english)",
                                "重连已停止：\(localized.chinese)"
                            )
                            self.publish(profileID)
                        }
                    } else {
                        runtime.activeHandle = nil
                        runtime.context = nil
                        runtime.state = .idle
                        runtime.statusMessage = localized
                        self.appendLog(
                            profileID: profileID,
                            "Login failed: \(localized.english)",
                            "登录失败：\(localized.chinese)"
                        )
                        self.publish(profileID)
                    }
                }
            }
        }
    }

    private func finishSession(profileID: UUID, message: LocalizedMessage, log: LocalizedMessage) {
        guard let runtime = sessions[profileID] else { return }
        runtime.reconnectWorkItem?.cancel()
        runtime.reconnectWorkItem = nil
        runtime.reconnectAttempts = 0
        runtime.state = .idle
        runtime.activeHandle = nil
        runtime.context = nil
        runtime.lastHeartbeat = nil
        runtime.statusMessage = message
        appendLog(profileID: profileID, log.english, log.chinese)
        publish(profileID)
    }

    private static func shouldReconnect(after error: Error) -> Bool {
        if let network = error as? NetworkInfoError {
            if case .invalidIPv4 = network { return false }
            return true
        }
        if error is PortalCrypto.PasswordEncodingError || error is PortalPacketError {
            return false
        }
        guard let portal = error as? PortalError else { return true }
        switch portal {
        case .authenticationRejected, .unsupportedAuthType, .additionalVerificationRequired,
             .emptyCredentials, .invalidServer, .invalidEndpoint, .notAuthenticated,
             .forcedOffline:
            return false
        default:
            return true
        }
    }

    private func scheduleReconnect(profileID: UUID, reason: LocalizedMessage) {
        guard let runtime = sessions[profileID] else { return }
        guard runtime.state == .online || runtime.state == .reconnecting else { return }
        guard let context = runtime.context, context.autoRetryEnabled else {
            finishSession(
                profileID: profileID,
                message: LocalizedMessage("Disconnected.", "已断开连接。"),
                log: LocalizedMessage("Session stopped.", "会话已停止。")
            )
            return
        }
        runtime.reconnectWorkItem?.cancel()
        runtime.reconnectAttempts += 1
        let attempt = runtime.reconnectAttempts
        runtime.activeHandle = nil
        runtime.lastHeartbeat = nil
        runtime.state = .reconnecting
        runtime.statusMessage = LocalizedMessage(
            "Connection lost: \(reason.english) Retrying in 5 seconds (attempt \(attempt))…",
            "连接已断开：\(reason.chinese) 5 秒后重试（第 \(attempt) 次）…"
        )
        appendLog(
            profileID: profileID,
            "Session lost; scheduling reconnect attempt \(attempt) in 5 seconds: \(reason.english)",
            "会话已断开；将在 5 秒后进行第 \(attempt) 次自动重连：\(reason.chinese)"
        )
        publish(profileID)
        let work = DispatchWorkItem { [weak self, weak runtime] in
            guard let self, let runtime,
                  self.sessions[profileID] === runtime,
                  runtime.state == .reconnecting,
                  runtime.context?.autoRetryEnabled == true else { return }
            runtime.reconnectWorkItem = nil
            self.connect(profileID: profileID, automatic: true)
        }
        runtime.reconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    func cancelReconnect() {
        guard let selectedProfileID else { return }
        cancelReconnect(profileID: selectedProfileID)
    }

    private func cancelReconnect(profileID: UUID) {
        guard let runtime = sessions[profileID], runtime.state == .reconnecting else { return }
        runtime.invalidateGeneration()
        runtime.reconnectWorkItem?.cancel()
        runtime.reconnectWorkItem = nil
        runtime.reconnectAttempts = 0
        runtime.activeHandle?.requestStop()
        runtime.activeHandle = nil
        runtime.context = nil
        runtime.state = .idle
        runtime.statusMessage = LocalizedMessage("Reconnect cancelled.", "已取消重连。")
        appendLog(profileID: profileID, "Automatic reconnect cancelled.", "已取消自动重连。")
        publish(profileID)
    }

    func logout() {
        guard let selectedProfileID else { return }
        logout(profileID: selectedProfileID)
    }

    private func logout(profileID: UUID) {
        guard let runtime = sessions[profileID],
              runtime.state == .online || runtime.state == .alreadyOnline,
              let handle = runtime.activeHandle else { return }
        runtime.reconnectWorkItem?.cancel()
        runtime.reconnectWorkItem = nil
        runtime.reconnectAttempts = 0
        runtime.state = .loggingOut
        runtime.statusMessage = LocalizedMessage("Logging out…", "正在退出登录…")
        appendLog(profileID: profileID, "Logout requested", "已请求注销")
        publish(profileID)
        handle.requestLogout()
    }

    /// Called from the app delegate on quit. Returns true when at least one
    /// session requires an asynchronous logout before termination.
    @discardableResult
    func beginLogoutForTermination() -> Bool {
        multiSessionUnlockWorkItem?.cancel()
        multiSessionUnlockWorkItem = nil
        multiSessionUnlocked = false
        lockedLoginAttempts.removeAll()
        let needsLogout = sessions.values.contains(where: {
            $0.state == .online || $0.state == .alreadyOnline || $0.state == .loggingOut
        })
        for (profileID, runtime) in sessions {
            switch runtime.state {
            case .connecting, .reconnecting, .probing:
                runtime.invalidateGeneration()
                runtime.reconnectWorkItem?.cancel()
                runtime.reconnectWorkItem = nil
                runtime.reconnectAttempts = 0
                runtime.activeHandle?.requestStop()
                runtime.activeHandle = nil
                runtime.context = nil
                runtime.state = .idle
                runtime.lastHeartbeat = nil
                runtime.statusMessage = LocalizedMessage("Disconnected.", "已断开连接。")
                publish(profileID)
            case .online, .alreadyOnline:
                logout(profileID: profileID)
            default:
                break
            }
        }
        return needsLogout
    }

    func forgetSavedPassword() {
        let savedUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if let selectedProfileID {
            let mayHaveVaultEntry = savedPasswordProfileIDs.contains(selectedProfileID)
                || keychainDeferredProfileIDs.contains(selectedProfileID)
                || vaultLoaded
            if mayHaveVaultEntry {
                removeVaultPassword(profileID: selectedProfileID)
            }
            savedPasswordProfileIDs.remove(selectedProfileID)
            keychainDeferredProfileIDs.remove(selectedProfileID)
        }
        if !trimmedServer.isEmpty, !savedUsername.isEmpty {
            KeychainStore.deletePassword(server: trimmedServer, username: savedUsername)
        }
        hasSavedPassword = false
        // The Remember sink follows this with activeFieldsChanged(), which
        // syncs the new checkbox value and persists it. Do not assign
        // rememberPassword here: @Published delivers its change while the
        // sink is still running, which previously caused infinite recursion.
    }

}
