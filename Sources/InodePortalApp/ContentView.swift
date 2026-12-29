import SwiftUI
import AppKit
import InodePortalCore

/// Follow the user's system accent color (including custom colors such as pink).
let appAccent = Color.accentColor
let appAccentDeep = Color(nsColor: NSColor.controlAccentColor.blended(withFraction: 0.35, of: .black) ?? .controlAccentColor)
let onlineGreen = Color(red: 0.15, green: 0.64, blue: 0.33)
let destructiveRed = Color(red: 0.80, green: 0.15, blue: 0.17)

enum AppTab: String, CaseIterable, Identifiable {
    case connection
    case activity
    case tools

    var id: String { rawValue }

    func title(_ language: AppLanguage) -> String {
        switch self {
        case .connection: return language.text("Connection", "连接")
        case .activity: return language.text("Activity", "日志")
        case .tools: return language.text("Tools", "工具")
        }
    }

    var systemImage: String {
        switch self {
        case .connection: return "link"
        case .activity: return "list.bullet.rectangle"
        case .tools: return "wrench.and.screwdriver"
        }
    }

    static var initial: AppTab {
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["INODE_SNAPSHOT_TAB"]?.lowercased(),
           let tab = AppTab(rawValue: raw) {
            return tab
        }
        #endif
        return .connection
    }
}

private enum ActivityScope: Hashable {
    case all
    case profile(UUID)
    case general
}

struct ContentView: View {
    @EnvironmentObject private var controller: PortalController
    @EnvironmentObject private var languageStore: LanguageStore
    @StateObject private var autoRun = AutoRunStore()
    @StateObject private var locationRouteStore = LocationRouteStore()
    @Namespace private var mainTabNamespace
    @Namespace private var profileBarNamespace
    @Namespace private var activityScopeNamespace
    @State private var selectedTab: AppTab = AppTab.initial
    @State private var activityScope: ActivityScope = .all
    @State private var pendingDeleteProfileID: UUID?

    private var language: AppLanguage { languageStore.language }

    private var makeDefaultBinding: Binding<Bool> {
        Binding(
            get: { controller.isDefaultProfile },
            set: { controller.setSelectedAsDefault($0) }
        )
    }

    private var autoRunBinding: Binding<Bool> {
        Binding(
            get: { autoRun.isEnabled },
            set: { autoRun.setEnabled($0) }
        )
    }

    private var showAutoRunError: Binding<Bool> {
        Binding(
            get: { autoRun.errorMessage != nil },
            set: { if !$0 { autoRun.errorMessage = nil } }
        )
    }

    private var showDeleteConfirmation: Binding<Bool> {
        Binding(
            get: { pendingDeleteProfileID != nil },
            set: { if !$0 { pendingDeleteProfileID = nil } }
        )
    }

    private var statusColor: Color {
        switch controller.state {
        case .online: return onlineGreen
        case .connecting, .alreadyOnline, .loggingOut, .probing, .reconnecting: return .orange
        case .idle: return controller.gateway == nil && !controller.statusMessage.english.hasPrefix("Ready") ? .red : appAccent
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            tabBar
            tabContent
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 20)
        .frame(width: 680, height: 717)
        .background {
            if #available(macOS 26.0, *) {
                LiquidGlassBackdrop()
            } else {
                Color(nsColor: .windowBackgroundColor)
            }
        }
        .onAppear {
            locationRouteStore.language = language
            let portalController = controller
            locationRouteStore.onLog = { [weak portalController] message in
                portalController?.recordLog(message)
            }
            locationRouteStore.start()
            #if DEBUG
            if ProcessInfo.processInfo.environment["INODE_SNAPSHOT_EXERCISE_UNLOCK"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [controller] in
                    guard let selectedID = controller.selectedProfileID else { return }
                    for _ in 0..<5 {
                        controller.registerLockedLoginAttempt(for: selectedID)
                    }
                    print("UNLOCK_GESTURE_TEST after_five=\(controller.multiSessionUnlocked) state=\(controller.state)")
                }
                if ProcessInfo.processInfo.environment["INODE_UNLOCK_TIMEOUT_TEST"] == "1" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 6.5) { [controller] in
                        print("UNLOCK_GESTURE_TIMEOUT_TEST after_timeout=\(controller.multiSessionUnlocked) state=\(controller.state)")
                        exit(0)
                    }
                }
            }
            #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            autoRun.refresh()
        }
        .onChange(of: languageStore.language) { newLanguage in
            locationRouteStore.language = newLanguage
        }
        .alert(language.text("Auto run", "自动运行"), isPresented: showAutoRunError) {
            Button(language.text("OK", "好")) { autoRun.errorMessage = nil }
        } message: {
            Text(autoRun.errorMessage?.text(language) ?? "")
        }
        .environmentObject(locationRouteStore)
    }

    @ViewBuilder
    private var tabContent: some View {
        switch selectedTab {
        case .connection:
            VStack(alignment: .leading, spacing: 16) {
                profileBar
                connectionCard
                primaryAction
                statusCard
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        case .activity:
            activityCard
        case .tools:
            ToolsView()
        }
    }

    private var profileBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(controller.profiles) { profile in
                        Button {
                            controller.selectProfile(profile.id)
                        } label: {
                            HStack(spacing: 5) {
                                if profile.id == controller.defaultProfileID {
                                    Image(systemName: "star.fill")
                                        .font(.system(size: 9))
                                        .foregroundStyle(profileStatusColor(profile.id))
                                        .frame(width: 8, height: 8)
                                        .accessibilityLabel(language.text("Default connection", "默认连接"))
                                } else {
                                    Circle()
                                        .fill(profileStatusColor(profile.id))
                                        .frame(width: 6, height: 6)
                                        .accessibilityHidden(true)
                                }
                                Text(profile.name.isEmpty ? language.text("Unnamed", "未命名") : profile.name)
                                    .lineLimit(1)
                            }
                            .font(.system(size: 11.5, weight: .semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .disabled(!controller.canModifyProfiles && controller.selectedProfileID != profile.id)
                        .foregroundStyle(appGlassTabForeground(
                            selected: controller.selectedProfileID == profile.id,
                            unselected: Color.secondary,
                            legacySelected: Color.primary
                        ))
                        .background {
                            GlassTabSelectionBackground(
                                selected: controller.selectedProfileID == profile.id,
                                namespace: profileBarNamespace,
                                id: "profile-tab",
                                cornerRadius: appInnerPillRadius(glassOuter: 16, padding: 3, legacyRadius: 6),
                                legacyFill: appAccent.opacity(0.12),
                                legacyRadius: 6
                            )
                        }
                    }
                    Button {
                        controller.addProfile()
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help(language.text("Add connection", "添加连接"))
                    .disabled(!controller.canAddProfile)
                }
                .padding(3)
                .appGlassGroup(cornerRadius: 16, fallbackCornerRadius: 8, fallbackOpacity: 0.055)
                .animation(.spring(response: 0.32, dampingFraction: 0.82), value: controller.selectedProfileID)
            }
            Spacer(minLength: 4)
        }
        .alert(language.text("Remove this connection?", "移除此连接？"), isPresented: showDeleteConfirmation) {
            Button(language.text("Remove", "移除"), role: .destructive) {
                if let id = pendingDeleteProfileID {
                    controller.deleteProfile(id)
                }
                pendingDeleteProfileID = nil
            }
            Button(language.text("Cancel", "取消"), role: .cancel) { }
        } message: {
            Text(language.text(
                "Only this app's saved connection is removed. The installed iNodeClient profile is not touched.",
                "只会移除此应用中保存的连接，不会影响已安装的 iNodeClient 配置。"
            ))
        }
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(AppTab.allCases) { tab in
                Button {
                    selectedTab = tab
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: tab.systemImage)
                        Text(tab.title(language))
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .foregroundStyle(appGlassTabForeground(
                    selected: selectedTab == tab,
                    unselected: Color.primary,
                    legacySelected: .white
                ))
                .background {
                    GlassTabSelectionBackground(
                        selected: selectedTab == tab,
                        namespace: mainTabNamespace,
                        id: "main-tab",
                        cornerRadius: appInnerPillRadius(glassOuter: 20, padding: 4, legacyRadius: 8),
                        legacyFill: appAccent,
                        legacyRadius: 8
                    )
                }
            }
        }
        .padding(4)
        .appGlassGroup(cornerRadius: 20, fallbackCornerRadius: 11, fallbackOpacity: 0.07)
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: selectedTab)
    }

    private var header: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(LinearGradient(colors: [appAccent, appAccentDeep], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 42, height: 42)
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .center, spacing: 8) {
                    Text("iNode Portal")
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                    versionBadge
                }
                Text(language.text(
                    "for Apple Silicon · native arm64 Portal client",
                    "Apple Silicon 原生 arm64 Portal 客户端"
                ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            languageSwitch
            autoRunToggle
        }
    }

    private var versionBadge: some View {
        Text(PortalCrypto.clientVersion)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.primary.opacity(0.07)))
            .foregroundStyle(.secondary)
            .fixedSize()
    }

    private var autoRunToggle: some View {
        Toggle(isOn: autoRunBinding) {
            Text(language.text("Auto run", "自动运行"))
                .font(.system(size: 12, weight: .medium))
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .tint(appAccent)
        .fixedSize()
        .help(language.text(
            "Start iNode Portal automatically when you log in",
            "登录 macOS 时自动启动 iNode Portal"
        ))
        .accessibilityLabel(language.text("Auto run at login", "登录时自动运行"))
    }

    private var languageSwitch: some View {
        Picker(language.text("Language", "语言"), selection: $languageStore.language) {
            ForEach(AppLanguage.allCases) { language in
                Text(language.shortTitle).tag(language)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 108)
        .help(language.text("Switch interface language", "切换界面语言"))
        .accessibilityLabel(language.text("Interface language", "界面语言"))
    }

    private var canDeleteSelectedProfile: Bool {
        guard let selectedID = controller.selectedProfileID else { return false }
        return controller.canDeleteProfile(selectedID)
    }

    private func profileStatusColor(_ profileID: UUID) -> Color {
        switch controller.sessionState(for: profileID) {
        case .online:
            return onlineGreen
        case .connecting, .reconnecting, .alreadyOnline, .loggingOut:
            return .orange
        case .idle, .probing:
            return Color.secondary.opacity(0.65)
        }
    }

    private var connectionCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    sectionTitle(language.text("CONNECTION", "连接"), systemImage: "network")
                    Spacer(minLength: 8)
                    // Always keep the slot: hiding the icon conditionally changed
                    // the card header height and shifted the form rows.
                    Button {
                        guard canDeleteSelectedProfile,
                              let selectedID = controller.selectedProfileID else { return }
                        pendingDeleteProfileID = selectedID
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 12, weight: .medium))
                            .frame(width: 24, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .foregroundStyle(.secondary)
                    .opacity(canDeleteSelectedProfile ? 1 : 0)
                    .disabled(!canDeleteSelectedProfile)
                    .allowsHitTesting(canDeleteSelectedProfile)
                    .accessibilityHidden(!canDeleteSelectedProfile)
                    .help(language.text("Remove this connection", "移除此连接"))
                    .accessibilityLabel(language.text("Remove this connection", "移除此连接"))
                }
                .frame(height: 22)
                HStack(spacing: 10) {
                    Text(language.text("Connection name", "连接名称"))
                        .frame(width: 116, alignment: .leading)
                        .foregroundStyle(.secondary)
                    TextField("Portal Connection", text: $controller.connectionName)
                        .textFieldStyle(.roundedBorder)
                        .disabled(!controller.canEditSelectedProfile)
                    Toggle(language.text("Make Default", "设为默认"), isOn: makeDefaultBinding)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .tint(appAccent)
                        .fixedSize()
                        .disabled(!controller.canEditSelectedProfile)
                }
                HStack(spacing: 10) {
                    Text(language.text("Server", "服务器"))
                        .frame(width: 116, alignment: .leading)
                        .foregroundStyle(.secondary)
                    TextField(language.text("Portal server address", "Portal 服务器地址"), text: $controller.server)
                        .textFieldStyle(.roundedBorder)
                        .disabled(!controller.canEditSelectedProfile)
                    Text("UDP")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("50200", text: $controller.port)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 72)
                        .disabled(!controller.canEditSelectedProfile)
                }
                HStack(spacing: 10) {
                    Text(language.text("User", "用户名"))
                        .frame(width: 116, alignment: .leading)
                        .foregroundStyle(.secondary)
                    TextField(language.text("Account or phone number", "账号或手机号"), text: $controller.username)
                        .textFieldStyle(.roundedBorder)
                        .disabled(!controller.canEditSelectedProfile)
                    if let gateway = controller.gateway, !gateway.domains.isEmpty {
                        let activeDomainID = effectiveDomainID(for: gateway)
                        Text(language.text("Domain", "域"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize()
                        Picker(language.text("Domain", "域"), selection: domainSelection(for: gateway)) {
                            ForEach(gateway.domains) { domain in
                                Text(domain.name).tag(domain.id)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 150)
                        .help(gateway.domains.first(where: { $0.id == activeDomainID }).map { "\($0.name) (\($0.id))" } ?? "")
                        .disabled(controller.state != .idle)
                    }
                }
                HStack(spacing: 10) {
                    Text(language.text("Password", "密码"))
                        .frame(width: 116, alignment: .leading)
                        .foregroundStyle(.secondary)
                    SecureField(
                        controller.isSelectedKeychainPasswordDeferred
                            ? language.text("Saved in Keychain — click Log in to unlock", "已保存在钥匙串 — 点击登录后解锁")
                            : language.text("Portal password", "Portal 密码"),
                        text: $controller.password
                    )
                        .textFieldStyle(.roundedBorder)
                        .disabled(!controller.canEditSelectedProfile || controller.hasSavedPassword)
                        .onSubmit {
                            if controller.canConnect { controller.connect() }
                        }
                }
                HStack(spacing: 8) {
                    Toggle(language.text("Remember in Keychain", "在钥匙串中记住密码"), isOn: $controller.rememberPassword)
                        .toggleStyle(.checkbox)
                        .disabled(!controller.canEditSelectedProfile)
                        .fixedSize()
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Toggle(language.text("Upload client version", "上传客户端版本号"), isOn: $controller.uploadClientVersion)
                        .toggleStyle(.checkbox)
                        .disabled(!controller.canEditSelectedProfile)
                        .fixedSize()
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Toggle(language.text("Auto reconnect", "网络恢复后自动重连"), isOn: $controller.autoReconnect)
                        .toggleStyle(.checkbox)
                        .disabled(!controller.canEditSelectedProfile)
                        .fixedSize()
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.system(size: 12))
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "key.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .padding(.top, 1)
                    Text(language.text(
                        "If saving is enabled, macOS may ask for Keychain access. Choose “Always Allow” once to stop future prompts.",
                        "启用保存后，macOS 可能会请求访问钥匙串。首次选择“始终允许”，之后不会再重复询问。"
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var primaryAction: some View {
        HStack(spacing: 12) {
            switch controller.state {
            case .idle:
                if controller.loginBlockedBySingleSession {
                    // Visually disabled, but still receives the secret gesture.
                    Button {
                        guard let selectedID = controller.selectedProfileID else { return }
                        controller.registerLockedLoginAttempt(for: selectedID)
                    } label: {
                        Label(language.text("Log in", "登录"), systemImage: "lock.open.fill")
                            .frame(maxWidth: .infinity)
                            .foregroundStyle(appProminentLabelColor())
                    }
                    .appProminentButton(tint: Color.gray)
                    .controlSize(.large)
                    .opacity(0.42)
                    .accessibilityIdentifier("login-button-locked")
                    .help(language.text(
                        "Log in is disabled while another connection is online.",
                        "已有其他连接在线时，登录按钮不可用。"
                    ))
                } else {
                    Button {
                        controller.connect()
                    } label: {
                        Label(language.text("Log in", "登录"), systemImage: "lock.open.fill")
                            .frame(maxWidth: .infinity)
                            .foregroundStyle(appProminentLabelColor())
                    }
                    .appProminentButton(tint: onlineGreen)
                    .controlSize(.large)
                    .disabled(!controller.canConnect)
                    .accessibilityIdentifier("login-button-enabled")
                }
            case .probing:
                Button {
                } label: {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(language.text("Checking gateway…", "正在检查网关…"))
                    }
                    .frame(maxWidth: .infinity)
                    .foregroundStyle(appProminentLabelColor())
                }
                .appSecondaryButton()
                .controlSize(.large)
                .disabled(true)
            case .connecting:
                Button {
                } label: {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(language.text("Logging in…", "正在登录…"))
                    }
                    .frame(maxWidth: .infinity)
                    .foregroundStyle(appProminentLabelColor())
                }
                .appProminentButton(tint: onlineGreen)
                .controlSize(.large)
                .disabled(true)
            case .reconnecting:
                Button {
                    controller.cancelReconnect()
                } label: {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(language.text("Reconnecting…", "正在重连…"))
                    }
                    .frame(maxWidth: .infinity)
                }
                .appSecondaryButton()
                .controlSize(.large)
                .help(language.text("Cancel automatic reconnect", "取消自动重连"))
            case .online, .alreadyOnline:
                Button {
                    controller.logout()
                } label: {
                    Label(language.text("Log out", "退出登录"), systemImage: "rectangle.portrait.and.arrow.right")
                        .frame(maxWidth: .infinity)
                        .foregroundStyle(appProminentLabelColor())
                }
                .appProminentButton(tint: destructiveRed)
                .controlSize(.large)
            case .loggingOut:
                Button {
                } label: {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(language.text("Logging out…", "正在退出登录…"))
                    }
                    .frame(maxWidth: .infinity)
                }
                .appSecondaryButton()
                .controlSize(.large)
                .disabled(true)
            }

            Button {
                controller.probeGateway()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .appSecondaryButton()
            .controlSize(.large)
            .fixedSize()
            .layoutPriority(1)
            .help(language.text("Re-run the read-only gateway domain query", "重新运行只读网关域查询"))
            .disabled(controller.state != .idle || controller.server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 14)
    }

    private var statusCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 10, height: 10)
                        .padding(.top, 4)
                    Text(controller.statusMessage.text(language))
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                if let gateway = controller.gateway {
                    Divider()
                    infoRow(language.text("Login server", "登录服务器"), gateway.address)
                    infoRow(language.text("Authentication", "认证方式"), authDescription(gateway.authType))
                    infoRow(language.text("Password field", "密码字段"), passwordFieldDescription(gateway.passwordEncoding))
                    infoRow(language.text("Heartbeat interval", "心跳间隔"), gateway.heartbeatDescription(language))
                    infoRow(language.text("Local interface", "本地接口"), "\(gateway.localIP)\(gateway.localInterface.map { " · \($0)" } ?? "")")
                    if let mac = gateway.localMAC { infoRow(language.text("Local MAC", "本地 MAC"), mac) }
                    infoRow(
                        language.text("Last heartbeat", "上次心跳"),
                        controller.lastHeartbeat.map {
                            AppTimeFormat.mediumTime($0)
                        } ?? language.text("Not yet", "尚未收到")
                    )
                } else {
                    Divider()
                    gatewayEmptyState
                }
            }
            .frame(maxWidth: .infinity, minHeight: 202, alignment: .topLeading)
        }
    }

    private func effectiveDomainID(for gateway: GatewaySummary) -> String {
        if gateway.domains.contains(where: { $0.id == controller.selectedDomain }) {
            return controller.selectedDomain
        }
        return gateway.domains.first?.id ?? ""
    }

    private func domainSelection(for gateway: GatewaySummary) -> Binding<String> {
        Binding(
            get: { effectiveDomainID(for: gateway) },
            set: { newValue in
                controller.selectedDomain = newValue
            }
        )
    }

    private var gatewayEmptyState: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .fill(Color.primary.opacity(0.045))
                    .frame(width: 40, height: 40)
                Image(systemName: "network")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.secondary.opacity(0.8))
            }
            Text(language.text("No gateway details yet", "尚无网关详情"))
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(language.text(
                "Server, authentication and local interface details will appear here after the gateway query or login.",
                "网关查询或登录后，服务器、认证方式和本地接口详情将显示在这里。"
            ))
                .font(.caption)
                .foregroundStyle(.secondary.opacity(0.8))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .accessibilityElement(children: .combine)
    }

    private func authDescription(_ type: UInt8) -> String {
        switch type {
        case 0: return language.text("PAP-style Portal v2 (type 0)", "PAP 风格 Portal v2（类型 0）")
        case 1: return language.text("Portal v2 challenge/auth flow (type 1)", "Portal v2 质询/认证流程（类型 1）")
        default: return language.text("Type \(type)", "类型 \(type)")
        }
    }

    private func passwordFieldDescription(_ encoding: UInt8) -> String {
        if encoding == 0 {
            return language.text("Plain (protocol encoding flag 0)", "明文（协议编码标志 0）")
        }
        return language.text(
            "TEA-obfuscated (flag \(encoding))",
            "TEA 混淆（标志 \(encoding)）"
        )
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 128, alignment: .leading)
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private var profilesWithActivity: [ConnectionProfile] {
        controller.profiles.filter { profile in
            controller.sessionState(for: profile.id) != .idle
                || !controller.logs(for: profile.id).isEmpty
        }
    }

    private var activityScopes: [ActivityScope] {
        let profiles = profilesWithActivity
        let generalCount = controller.appLogEntries.isEmpty ? 0 : 1
        var scopes: [ActivityScope] = []
        if profiles.count + generalCount > 1 {
            scopes.append(.all)
        }
        scopes.append(contentsOf: profiles.map { ActivityScope.profile($0.id) })
        if generalCount == 1 {
            scopes.append(.general)
        }
        return scopes
    }

    private var effectiveActivityScope: ActivityScope {
        if activityScopes.contains(activityScope) { return activityScope }
        return activityScopes.first ?? .all
    }

    private var activityEntries: [PortalLogEntry] {
        switch effectiveActivityScope {
        case .all:
            return controller.allLogEntries()
        case .profile(let id):
            return controller.logs(for: id)
        case .general:
            return controller.appLogEntries
        }
    }

    private func activityScopeTitle(_ scope: ActivityScope) -> String {
        switch scope {
        case .all:
            return language.text("All", "全部")
        case .general:
            return language.text("General", "通用")
        case .profile(let id):
            let name = controller.profiles.first(where: { $0.id == id })?.name ?? ""
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? language.text("Unnamed", "未命名") : trimmed
        }
    }

    private func clearActivityForEffectiveScope() {
        switch effectiveActivityScope {
        case .all:
            controller.clearAllLogs()
        case .profile(let id):
            controller.clearLogs(for: id)
        case .general:
            controller.clearLogs(for: nil)
        }
    }

    private var activityCard: some View {
        Card(fillHeight: true) {
            let entries = activityEntries
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    sectionTitle(language.text("ACTIVITY", "活动日志"), systemImage: "list.bullet.rectangle")
                    Spacer()
                    Text(language.text(
                        entries.count == 1 ? "1 entry" : "\(entries.count) entries",
                        "\(entries.count) 条记录"
                    ))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Button {
                        clearActivityForEffectiveScope()
                    } label: {
                        Label(language.text("Clear", "清除"), systemImage: "trash")
                    }
                    .buttonStyle(.borderless)
                    .disabled(entries.isEmpty)
                }
                Text(language.text(
                    "Session events are recorded per connection in memory for this run only. Passwords and verification codes are never logged.",
                    "会话事件会按连接分别记录，仅在本次运行的内存中保留。密码和验证码绝不会写入日志。"
                ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if activityScopes.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(activityScopes, id: \.self) { scope in
                                let selected = scope == effectiveActivityScope
                                Button {
                                    activityScope = scope
                                } label: {
                                    Text(activityScopeTitle(scope))
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .lineLimit(1)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 4)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .focusable(false)
                                .foregroundStyle(appGlassTabForeground(
                                    selected: selected,
                                    unselected: Color.secondary,
                                    legacySelected: .white
                                ))
                                .background {
                                    GlassTabSelectionBackground(
                                        selected: selected,
                                        namespace: activityScopeNamespace,
                                        id: "activity-scope",
                                        cornerRadius: 13,
                                        legacyFill: appAccent,
                                        legacyUnselectedFill: Color.primary.opacity(0.06),
                                        legacyRadius: 13,
                                        capsule: true
                                    )
                                }
                            }
                        }
                        .padding(3)
                        .appGlassGroup(cornerRadius: 16, fallbackCornerRadius: 14, fallbackOpacity: 0)
                        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: activityScope)
                    }
                    .frame(height: 32)
                }
                if entries.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "text.alignleft")
                            .font(.system(size: 24))
                            .foregroundStyle(.tertiary)
                        Text(language.text("No activity yet.", "暂无活动记录。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(entries) { entry in
                                    Text(entry.line(language))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .id(entry.id)
                                }
                            }
                            .padding(10)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.primary.opacity(0.035))
                        )
                        .onAppear {
                            if let last = entries.last {
                                proxy.scrollTo(last.id, anchor: .bottom)
                            }
                        }
                        .onChange(of: entries.count) { _ in
                            if let last = entries.last {
                                proxy.scrollTo(last.id, anchor: .bottom)
                            }
                        }
                        .onChange(of: effectiveActivityScope) { _ in
                            if let last = entries.last {
                                proxy.scrollTo(last.id, anchor: .bottom)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

}

private struct ToolsView: View {
    @EnvironmentObject private var controller: PortalController
    @EnvironmentObject private var languageStore: LanguageStore
    @State private var isWorking = false
    @State private var statusMessage: LocalizedMessage?
    @State private var statusIsError = false
    @State private var showStockUninstallConfirm = false
    @State private var stockStatus: StockInstallationStatus? = ToolsView.snapshotStockStatus()
    @State private var isScanning = false
    @State private var scanGeneration = 0

    private var language: AppLanguage { languageStore.language }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            stockUninstallerCard
            RouteToolsView()
                .frame(maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            // Never block the first Tools frame with synchronous process
            // probes. Scan only after Tools is visible, off the main thread.
            scanStockStatus()
        }
        .alert(language.text("Uninstall stock iNodeClient?", "卸载原版 iNodeClient？"), isPresented: $showStockUninstallConfirm) {
            Button(language.text("Uninstall", "卸载"), role: .destructive) { performStockUninstall() }
            Button(language.text("Cancel", "取消"), role: .cancel) { }
        } message: {
            Text(uninstallConfirmationMessage)
        }
    }

    private var stockUninstallerCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle(language.text("UNINSTALL STOCK iNODECLIENT", "卸载原版 iNodeClient"), systemImage: "shippingbox")
                HStack(alignment: .center, spacing: 12) {
                    scanSummary
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 8) {
                        Button {
                            scanStockStatus(clearMessage: true)
                        } label: {
                            Label(
                                isScanning
                                    ? language.text("Scanning…", "正在扫描…")
                                    : language.text("Rescan", "重新扫描"),
                                systemImage: "arrow.clockwise"
                            )
                        }
                        .appSecondaryButton()
                        .controlSize(.small)
                        .help(language.text(
                            "Rescan the stock installation and services",
                            "重新扫描原版安装和服务状态"
                        ))

                        if stockStatus?.isClean == true {
                            Button { } label: {
                                Label(language.text("Not found", "未发现"), systemImage: "checkmark.circle.fill")
                                    .foregroundStyle(appProminentLabelColor())
                            }
                            .appProminentButton(tint: onlineGreen)
                            .controlSize(.small)
                            .disabled(true)
                        } else {
                            Button {
                                showStockUninstallConfirm = true
                            } label: {
                                Label(language.text("Uninstall", "卸载"), systemImage: "trash")
                                    .foregroundStyle(appProminentLabelColor())
                            }
                            .appProminentButton(tint: destructiveRed)
                            .controlSize(.small)
                            .disabled(stockStatus == nil || isWorking)
                        }
                    }
                }
                if isWorking {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(language.text("Waiting for administrator authorization…", "正在等待管理员授权…"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if let statusMessage {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: statusIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(statusIsError ? Color.red : onlineGreen)
                            .font(.caption)
                        Text(statusMessage.text(language))
                            .font(.caption)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill((statusIsError ? Color.red : onlineGreen).opacity(0.10))
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var scanSummary: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let status = stockStatus {
                scanLine(
                    language.text("Installation", "安装状态"),
                    installationScanSummary(status)
                )
                scanLine(
                    language.text("Services", "服务状态"),
                    serviceScanSummary(status)
                )
                scanLine(
                    language.text("Leftovers", "残留"),
                    leftoverScanSummary(status)
                )
            } else {
                let scanning = language.text("Scanning…", "正在扫描…")
                scanLine(language.text("Installation", "安装状态"), scanning)
                scanLine(language.text("Services", "服务状态"), scanning)
                scanLine(language.text("Leftovers", "残留"), scanning)
            }
        }
        .font(.caption2)
        .accessibilityElement(children: .combine)
    }

    private func scanLine(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(label)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)
                .frame(width: 66, alignment: .leading)
            Text(value)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func installationScanSummary(_ status: StockInstallationStatus) -> String {
        switch (status.appPresent, status.uninstallerPresent) {
        case (true, true):
            return language.text("App and uninstaller found", "已发现应用和卸载脚本")
        case (true, false):
            return language.text("App found; uninstaller missing", "发现应用；缺少卸载脚本")
        case (false, true):
            return language.text("App missing; uninstaller found", "缺少应用；发现卸载脚本")
        case (false, false):
            return language.text("App and uninstaller not found", "未发现应用和卸载脚本")
        }
    }

    private func serviceScanSummary(_ status: StockInstallationStatus) -> String {
        var parts: [String] = []
        if status.launchDaemonPresent {
            parts.append(language.text("LaunchDaemon file", "LaunchDaemon 文件"))
        }
        if status.startupItemPresent {
            parts.append(language.text("StartupItem", "StartupItem"))
        }
        if !status.loadedDaemonLabels.isEmpty {
            parts.append(language.text(
                "loaded: \(status.loadedDaemonLabels.joined(separator: ", "))",
                "已加载：\(status.loadedDaemonLabels.joined(separator: "、"))"
            ))
        }
        if !status.runningProcesses.isEmpty {
            parts.append(language.text(
                "running: \(status.runningProcesses.joined(separator: ", "))",
                "运行中：\(status.runningProcesses.joined(separator: "、"))"
            ))
        }
        return parts.isEmpty
            ? language.text("No LaunchDaemon, StartupItem, loaded services or processes", "未发现 LaunchDaemon、StartupItem、已加载服务或进程")
            : parts.joined(separator: language == .english ? "; " : "；")
    }

    private func leftoverScanSummary(_ status: StockInstallationStatus) -> String {
        var parts: [String] = []
        if !status.libraryPaths.isEmpty {
            parts.append(language.text(
                "\(status.libraryPaths.count) \(status.libraryPaths.count == 1 ? "library" : "libraries")",
                "\(status.libraryPaths.count) 个库"
            ))
        }
        if !status.receiptPaths.isEmpty {
            parts.append(language.text(
                "\(status.receiptPaths.count) \(status.receiptPaths.count == 1 ? "receipt" : "receipts")",
                "\(status.receiptPaths.count) 个安装收据"
            ))
        }
        if status.configPresent {
            parts.append(language.text("/etc/iNode config", "/etc/iNode 配置"))
        }
        return parts.isEmpty
            ? language.text("No libraries, receipts or config", "未发现相关库、安装收据或配置")
            : parts.joined(separator: language == .english ? ", " : "、")
    }

    private var uninstallConfirmationMessage: String {
        language.text(
            "This uses native administrator cleanup to stop the known stock services and remove every detected stock app, service file, library, receipt and config item (without executing vendor scripts or touching generic libraries). Your Portal connections and saved Keychain passwords are kept.",
            "此操作会以管理员权限直接清理：停止已知原版服务，并移除检测到的原版应用、服务文件、相关库、安装收据和配置（不会执行厂商脚本，也不会触碰通用库）。本应用保存的 Portal 连接和钥匙串密码会保留。"
        )
    }

    private func scanStockStatus(clearMessage: Bool = false) {
        if clearMessage {
            statusMessage = nil
        }
        if let fixture = Self.snapshotStockStatus() {
            stockStatus = fixture
            isScanning = false
            return
        }
        scanGeneration &+= 1
        let generation = scanGeneration
        isScanning = true
        DispatchQueue.global(qos: .userInitiated).async {
            let scanned = LegacyCleanup.scanStockInstallation()
            DispatchQueue.main.async {
                guard scanGeneration == generation else { return }
                stockStatus = scanned
                isScanning = false
            }
        }
    }

    /// Snapshot-only fixtures for rendering the clean and fully populated
    /// scan states without modifying the Mac's installation.
    private static func snapshotStockStatus() -> StockInstallationStatus? {
        #if DEBUG
        switch ProcessInfo.processInfo.environment["INODE_SNAPSHOT_STOCK_STATUS"] {
        case "clean":
            return StockInstallationStatus(
                appPresent: false,
                uninstallerPresent: false,
                launchDaemonPresent: false,
                startupItemPresent: false,
                loadedDaemonLabels: [],
                runningProcesses: [],
                libraryPaths: [],
                receiptPaths: [],
                configPresent: false
            )
        case "full":
            return StockInstallationStatus(
                appPresent: true,
                uninstallerPresent: true,
                launchDaemonPresent: true,
                startupItemPresent: true,
                loadedDaemonLabels: ["com.h3c.inodeclient.backend"],
                runningProcesses: ["iNodeMon", "AuthenMngService"],
                libraryPaths: [
                    "/usr/local/lib/libCoreUtils.dylib",
                    "/usr/local/lib/libOesisCore.dylib",
                    "/usr/local/lib/libiNodePortal.dylib",
                    "/usr/local/lib/libiNodeSecurity.dylib",
                ],
                receiptPaths: ["/private/var/db/receipts/com.h3c.inodeclient.backend.bom"],
                configPresent: true
            )
        default:
            return nil
        }
        #else
        return nil
        #endif
    }

    private func performStockUninstall() {
        guard let status = stockStatus, !status.isClean else { return }
        isWorking = true
        statusMessage = nil
        LegacyCleanup.runStockUninstall(status: status) { result in
            isWorking = false
            switch result {
            case .success(let detail):
                statusIsError = false
                statusMessage = LocalizedMessage(
                    "Stock iNodeClient cleanup finished. \(detail.english)",
                    "原版 iNodeClient 清理已完成。\(detail.chinese)"
                )
                controller.recordLog(LocalizedMessage(
                    "Tools: stock iNodeClient cleanup finished; final scan is clean.",
                    "工具：原版 iNodeClient 清理已完成；最终扫描未发现残留。"
                ))
            case .failure(let error):
                statusIsError = true
                let localized = LocalizedMessage.forError(error)
                statusMessage = LocalizedMessage(
                    "Stock iNodeClient uninstall failed: \(localized.english)",
                    "原版 iNodeClient 卸载失败：\(localized.chinese)"
                )
                controller.recordLog(LocalizedMessage(
                    "Tools: stock iNodeClient uninstall failed: \(localized.english)",
                    "工具：原版 iNodeClient 卸载失败：\(localized.chinese)"
                ))
            }
            stockStatus = nil
            scanStockStatus()
        }
    }
}

func sectionTitle(_ text: String, systemImage: String) -> some View {
    Label(text, systemImage: systemImage)
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(.secondary)
        .kerning(0.8)
}

struct Card<Content: View>: View {
    private let content: Content
    private let fillHeight: Bool

    init(fillHeight: Bool = false, @ViewBuilder content: () -> Content) {
        self.fillHeight = fillHeight
        self.content = content()
    }

    @ViewBuilder
    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
            content
                .padding(14)
                .frame(maxWidth: .infinity, maxHeight: fillHeight ? .infinity : nil, alignment: .topLeading)
                .background {
                    shape
                        .fill(Color.clear)
                        .glassEffect(.regular, in: shape)
                        .clipShape(shape)
                }
                .overlay(shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
        } else {
            legacyCard
        }
        #else
        legacyCard
        #endif
    }

    private var legacyCard: some View {
        content
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: fillHeight ? .infinity : nil, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
    }
}
