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
        case .connection: return language.localized("ui.connection")
        case .activity: return language.localized("ui.activity")
        case .tools: return language.localized("ui.tools")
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
    @EnvironmentObject private var autoRun: AutoRunStore
    @EnvironmentObject private var updateStore: AppUpdateStore
    @EnvironmentObject private var commandBus: AppCommandBus
    @StateObject private var locationRouteStore = LocationRouteStore()
    @Namespace private var mainTabNamespace
    @Namespace private var profileBarNamespace
    @Namespace private var profileBarScrollNamespace
    @Namespace private var activityScopeNamespace
    @Namespace private var activityScopeScrollNamespace
    private struct ProfileHoverToken: Equatable {
        let profileID: UUID
        let source: ObjectIdentifier
    }

    @State private var activityScope: ActivityScope = .all
    @State private var pendingDeleteProfileID: UUID?
    @State private var hoveredProfile: ProfileHoverToken?
    @State private var hoveredCloseProfile: ProfileHoverToken?

    private var language: AppLanguage { languageStore.language }

    private var makeDefaultBinding: Binding<Bool> {
        Binding(
            get: { controller.isDefaultProfile },
            set: { controller.setSelectedAsDefault($0) }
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
        case .idle: return controller.gateway == nil && !controller.statusMessage.text(.english).hasPrefix("Ready") ? .red : appAccent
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
        .padding(.vertical, 18)
        .frame(width: 680, height: 696, alignment: .topLeading)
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
        .onChange(of: commandBus.toolsRefreshTick) { _ in
            if !locationRouteStore.isApplying {
                locationRouteStore.refresh(showProgress: true, triggerAutoApply: false)
            }
        }
        .environmentObject(locationRouteStore)
    }

    @ViewBuilder
    private var tabContent: some View {
        switch commandBus.selectedTab {
        case .connection:
            VStack(alignment: .leading, spacing: 14) {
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
            ViewThatFits(in: .horizontal) {
                profileBarGroup
                ScrollView(.horizontal, showsIndicators: false) {
                    profileBarItems(in: profileBarScrollNamespace)
                }
                .padding(3)
                .appGlassGroup(cornerRadius: 15, fallbackCornerRadius: 15, fallbackOpacity: 0.055)
                .animation(.spring(response: 0.32, dampingFraction: 0.82), value: controller.selectedProfileID)
            }
            Spacer(minLength: 0)
        }
        .alert(
            language.localized("ui.remove_this_connection"),
            isPresented: showDeleteConfirmation,
            presenting: pendingDeleteProfileID
        ) { profileID in
            Button(language.localized("ui.remove"), role: .destructive) {
                controller.deleteProfile(profileID)
                if hoveredProfile?.profileID == profileID {
                    hoveredProfile = nil
                }
                if hoveredCloseProfile?.profileID == profileID {
                    hoveredCloseProfile = nil
                }
                pendingDeleteProfileID = nil
            }
            Button(language.localized("common.cancel"), role: .cancel) { }
        } message: { _ in
            Text(language.localized("ui.only_this_app_s_saved"))
        }
    }

    private var profileBarGroup: some View {
        profileBarItems(in: profileBarNamespace)
            .padding(3)
            .appGlassGroup(cornerRadius: 15, fallbackCornerRadius: 15, fallbackOpacity: 0.055)
            .animation(.spring(response: 0.32, dampingFraction: 0.82), value: controller.selectedProfileID)
    }

    private func profileBarItems(in namespace: Namespace.ID) -> some View {
        HStack(spacing: 3) {
            ForEach(controller.profiles) { profile in
                let isSelected = controller.selectedProfileID == profile.id
                let canDelete = controller.canDeleteProfile(profile.id)
                let showClose = canDelete && hoveredProfile?.profileID == profile.id
                let isHoveringClose = hoveredCloseProfile?.profileID == profile.id
                HStack(spacing: 0) {
                    ZStack {
                        if showClose {
                            Button {
                                pendingDeleteProfileID = profile.id
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundStyle(isHoveringClose ? destructiveRed : Color.secondary)
                                    .frame(width: 16, height: 16)
                                    .background(
                                        Circle().fill(
                                            isHoveringClose
                                                ? destructiveRed.opacity(0.16)
                                                : Color.primary.opacity(0.10)
                                        )
                                    )
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                            .appOnHoverSource { hovering, source in
                                if hovering {
                                    hoveredCloseProfile = ProfileHoverToken(profileID: profile.id, source: source)
                                } else if hoveredCloseProfile == ProfileHoverToken(profileID: profile.id, source: source) {
                                    hoveredCloseProfile = nil
                                }
                            }
                            .help(language.localized("ui.remove_this_connection_2"))
                            .accessibilityLabel(language.localized("ui.remove_this_connection_2"))
                            .transition(.opacity.combined(with: .scale(scale: 0.85)))
                        } else {
                            Button {
                                controller.selectProfile(profile.id)
                            } label: {
                                Group {
                                    if profile.id == controller.defaultProfileID {
                                        Image(systemName: "star.fill")
                                            .font(.system(size: 9))
                                            .foregroundStyle(profileStatusColor(profile.id))
                                    } else {
                                        Circle()
                                            .fill(profileStatusColor(profile.id))
                                            .frame(width: 6, height: 6)
                                    }
                                }
                                .frame(width: 16, height: 24)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                            .accessibilityHidden(true)
                            .disabled(!controller.canModifyProfiles && !isSelected)
                        }
                    }
                    .frame(width: 16, height: 24)

                    Button {
                        controller.selectProfile(profile.id)
                    } label: {
                        Text(profile.name.isEmpty ? language.localized("routes.unnamed") : profile.name)
                            .font(.system(size: 11.5, weight: .semibold))
                            .lineLimit(1)
                            .padding(.leading, 5)
                            .padding(.trailing, 10)
                            .frame(maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .disabled(!controller.canModifyProfiles && !isSelected)
                    .accessibilityValue(profile.id == controller.defaultProfileID ? language.localized("ui.default_connection") : "")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .modifier(OptionalRemoveAccessibilityAction(
                        enabled: canDelete,
                        label: language.localized("ui.remove_this_connection_2")
                    ) {
                        pendingDeleteProfileID = profile.id
                    })
                }
                .frame(height: 24)
                .padding(.leading, 4)
                .foregroundStyle(appGlassTabForeground(
                    selected: isSelected,
                    unselected: Color.secondary,
                    legacySelected: Color.primary
                ))
                .background {
                    GlassTabSelectionBackground(
                        selected: isSelected,
                        namespace: namespace,
                        id: "profile-tab",
                        cornerRadius: appInnerPillRadius(glassOuter: 15, padding: 3, legacyRadius: 6),
                        legacyFill: appAccent.opacity(0.12),
                        legacyRadius: 6,
                        capsule: true
                    )
                }
                .contentShape(Capsule())
                .appOnHoverSource { hovering, source in
                    withAnimation(.easeOut(duration: 0.14)) {
                        let token = ProfileHoverToken(profileID: profile.id, source: source)
                        if hovering {
                            hoveredProfile = token
                        } else if hoveredProfile == token {
                            hoveredProfile = nil
                            if hoveredCloseProfile?.profileID == profile.id {
                                hoveredCloseProfile = nil
                            }
                        }
                    }
                }
                .contextMenu {
                    Button(language.localized("ui.remove_this_connection_2"), role: .destructive) {
                        pendingDeleteProfileID = profile.id
                    }
                    .disabled(!canDelete)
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
            .help(language.localized("ui.add_connection"))
            .disabled(!controller.canAddProfile)
        }
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(AppTab.allCases) { tab in
                Button {
                    commandBus.selectedTab = tab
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
                    selected: commandBus.selectedTab == tab,
                    unselected: Color.primary,
                    legacySelected: .white
                ))
                .background {
                    GlassTabSelectionBackground(
                        selected: commandBus.selectedTab == tab,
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
        .appGlassGroup(cornerRadius: 20, fallbackCornerRadius: 11, fallbackOpacity: 0.07, prominence: .primary)
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: commandBus.selectedTab)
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
                Text(language.localized("ui.for_apple_silicon_native_arm64"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            SettingsButton(language: language, showBadge: updateStore.hasAvailableUpdate)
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
                profileBar
                Divider()
                HStack(spacing: 10) {
                    Text(language.localized("ui.connection_name"))
                        .frame(width: 116, alignment: .leading)
                        .foregroundStyle(.secondary)
                    TextField("Portal Connection", text: $controller.connectionName)
                        .textFieldStyle(.roundedBorder)
                        .disabled(!controller.canEditSelectedProfile)
                    Toggle(language.localized("ui.make_default"), isOn: makeDefaultBinding)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .tint(appAccent)
                        .fixedSize()
                        .disabled(!controller.canEditSelectedProfile)
                }
                HStack(spacing: 10) {
                    Text(language.localized("ui.server"))
                        .frame(width: 116, alignment: .leading)
                        .foregroundStyle(.secondary)
                    TextField(language.localized("ui.portal_server_address"), text: $controller.server)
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
                    Text(language.localized("ui.user"))
                        .frame(width: 116, alignment: .leading)
                        .foregroundStyle(.secondary)
                    TextField(language.localized("ui.account_or_phone_number"), text: $controller.username)
                        .textFieldStyle(.roundedBorder)
                        .disabled(!controller.canEditSelectedProfile)
                    if let gateway = controller.gateway, !gateway.domains.isEmpty {
                        let activeDomainID = effectiveDomainID(for: gateway)
                        Text(language.localized("ui.domain"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize()
                        Picker(language.localized("ui.domain"), selection: domainSelection(for: gateway)) {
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
                    Text(language.localized("ui.password"))
                        .frame(width: 116, alignment: .leading)
                        .foregroundStyle(.secondary)
                    SecureField(
                        controller.isSelectedKeychainPasswordDeferred
                            ? language.localized("ui.saved_in_keychain_click_log")
                            : language.localized("ui.portal_password"),
                        text: $controller.password
                    )
                        .textFieldStyle(.roundedBorder)
                        .disabled(!controller.canEditSelectedProfile || controller.hasSavedPassword)
                        .onSubmit {
                            if controller.canConnect { controller.connect() }
                        }
                }
                HStack(spacing: 8) {
                    Toggle(language.localized("ui.remember_in_keychain"), isOn: $controller.rememberPassword)
                        .toggleStyle(.checkbox)
                        .disabled(!controller.canEditSelectedProfile)
                        .fixedSize()
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Toggle(language.localized("ui.upload_client_version"), isOn: $controller.uploadClientVersion)
                        .toggleStyle(.checkbox)
                        .disabled(!controller.canEditSelectedProfile)
                        .fixedSize()
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Toggle(language.localized("ui.auto_reconnect"), isOn: $controller.autoReconnect)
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
                    Text(language.localized("ui.if_saving_is_enabled_macos"))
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
                        Label(language.localized("ui.log_in"), systemImage: "lock.open.fill")
                            .frame(maxWidth: .infinity)
                            .foregroundStyle(appProminentLabelColor())
                    }
                    .appProminentButton(tint: Color.gray)
                    .controlSize(.large)
                    .opacity(0.42)
                    .accessibilityIdentifier("login-button-locked")
                    .help(language.localized("ui.log_in_is_disabled_while"))
                } else {
                    Button {
                        controller.connect()
                    } label: {
                        Label(language.localized("ui.log_in"), systemImage: "lock.open.fill")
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
                        Text(language.localized("ui.checking_gateway"))
                    }
                    .frame(maxWidth: .infinity)
                }
                .appSecondaryButton()
                .controlSize(.large)
                .disabled(true)
            case .connecting:
                Button {
                } label: {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(language.localized("ui.logging_in"))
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
                        Text(language.localized("ui.reconnecting"))
                    }
                    .frame(maxWidth: .infinity)
                }
                .appSecondaryButton()
                .controlSize(.large)
                .help(language.localized("ui.cancel_automatic_reconnect"))
            case .online, .alreadyOnline:
                Button {
                    controller.logout()
                } label: {
                    Label(language.localized("ui.log_out"), systemImage: "rectangle.portrait.and.arrow.right")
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
                        Text(language.localized("ui.logging_out"))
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
            .help(language.localized("ui.re_run_the_read_only"))
            .disabled(controller.state != .idle || controller.server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 14)
    }

    private var statusCard: some View {
        Card(fillHeight: true) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 10) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 10, height: 10)
                        .padding(.top, 4)
                    Text(controller.statusMessage.text(language))
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                if let gateway = controller.gateway {
                    Divider()
                    VStack(alignment: .leading, spacing: 7) {
                        infoRow(language.localized("ui.login_server"), gateway.address)
                        infoRow(language.localized("ui.authentication"), authDescription(gateway.authType))
                        infoRow(language.localized("ui.password_field"), passwordFieldDescription(gateway.passwordEncoding))
                        infoRow(language.localized("ui.heartbeat_interval"), gateway.heartbeatDescription(language))
                        infoRow(language.localized("ui.local_interface"), "\(gateway.localIP)\(gateway.localInterface.map { " · \($0)" } ?? "")")
                        if let mac = gateway.localMAC { infoRow(language.localized("ui.local_mac"), mac) }
                        infoRow(
                            language.localized("ui.last_heartbeat"),
                            controller.lastHeartbeat.map {
                                AppTimeFormat.mediumTime($0)
                            } ?? language.localized("ui.not_yet")
                        )
                    }
                } else {
                    Divider()
                    gatewayEmptyState
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
            Text(language.localized("ui.no_gateway_details_yet"))
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(language.localized("ui.server_authentication_and_local_interface"))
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
        case 0: return language.localized("ui.pap_style_portal_v2_type")
        case 1: return language.localized("ui.portal_v2_challenge_auth_flow")
        default: return language.localized("ui.type", String(describing: type))
        }
    }

    private func passwordFieldDescription(_ encoding: UInt8) -> String {
        if encoding == 0 {
            return language.localized("ui.plain_protocol_encoding_flag_0")
        }
        return language.localized("ui.tea_obfuscated_flag", String(describing: encoding))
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
            return language.localized("ui.all")
        case .general:
            return language.localized("ui.general")
        case .profile(let id):
            let name = controller.profiles.first(where: { $0.id == id })?.name ?? ""
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? language.localized("routes.unnamed") : trimmed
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
                    sectionTitle(language.localized("ui.activity_2"), systemImage: "list.bullet.rectangle")
                    Spacer()
                    Text(entries.count == 1
                         ? language.localized("activity.count.one")
                         : language.localized("activity.count.other", entries.count))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Button {
                        clearActivityForEffectiveScope()
                    } label: {
                        Label(language.localized("ui.clear"), systemImage: "trash")
                    }
                    .buttonStyle(.borderless)
                    .disabled(entries.isEmpty)
                }
                Text(language.localized("ui.session_events_are_recorded_per"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if activityScopes.count > 1 {
                    HStack(spacing: 0) {
                        ViewThatFits(in: .horizontal) {
                            activityScopeItems(in: activityScopeNamespace)
                                .padding(3)
                                .appGlassGroup(cornerRadius: 16, fallbackCornerRadius: 14, fallbackOpacity: 0)
                                .animation(.spring(response: 0.32, dampingFraction: 0.82), value: activityScope)
                            ScrollView(.horizontal, showsIndicators: false) {
                                activityScopeItems(in: activityScopeScrollNamespace)
                            }
                            .padding(3)
                            .appGlassGroup(cornerRadius: 16, fallbackCornerRadius: 14, fallbackOpacity: 0)
                            .animation(.spring(response: 0.32, dampingFraction: 0.82), value: activityScope)
                        }
                        Spacer(minLength: 0)
                    }
                }
                if entries.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "text.alignleft")
                            .font(.system(size: 24))
                            .foregroundStyle(.tertiary)
                        Text(language.localized("ui.no_activity_yet"))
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

    private func activityScopeItems(in namespace: Namespace.ID) -> some View {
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
                        namespace: namespace,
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
    }

}

private struct ToolsView: View {
    @EnvironmentObject private var controller: PortalController
    @EnvironmentObject private var languageStore: LanguageStore
    @EnvironmentObject private var commandBus: AppCommandBus
    @State private var isWorking = false
    @State private var statusMessage: LocalizedMessage?
    @State private var statusIsError = false
    @State private var showStockUninstallConfirm = false
    @State private var stockStatus: StockInstallationStatus? = ToolsView.snapshotStockStatus()
    @State private var isScanning = false
    @State private var scanGeneration = 0

    private var language: AppLanguage { languageStore.language }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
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
        .onChange(of: commandBus.toolsRefreshTick) { _ in
            if !isScanning && !isWorking {
                scanStockStatus()
            }
        }
        .alert(language.localized("ui.uninstall_stock_inodeclient"), isPresented: $showStockUninstallConfirm) {
            Button(language.localized("ui.uninstall"), role: .destructive) { performStockUninstall() }
            Button(language.localized("common.cancel"), role: .cancel) { }
        } message: {
            Text(uninstallConfirmationMessage)
        }
    }

    private var stockUninstallerCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle(language.localized("ui.uninstall_stock_inodeclient_2"), systemImage: "shippingbox")
                HStack(alignment: .center, spacing: 12) {
                    scanSummary
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 8) {
                        Button {
                            scanStockStatus(clearMessage: true)
                        } label: {
                            Label(
                                isScanning
                                    ? language.localized("ui.scanning")
                                    : language.localized("ui.rescan"),
                                systemImage: "arrow.clockwise"
                            )
                        }
                        .appSecondaryButton()
                        .controlSize(.small)
                        .help(language.localized("ui.rescan_the_stock_installation_and"))

                        if stockStatus?.isClean == true {
                            Button { } label: {
                                Label(language.localized("ui.not_found"), systemImage: "checkmark.circle.fill")
                                    .foregroundStyle(appProminentLabelColor())
                            }
                            .appProminentButton(tint: onlineGreen)
                            .controlSize(.small)
                            .disabled(true)
                        } else {
                            Button {
                                showStockUninstallConfirm = true
                            } label: {
                                Label(language.localized("ui.uninstall"), systemImage: "trash")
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
                        Text(language.localized("routes.waiting_for_administrator_authorization"))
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
                    language.localized("ui.installation"),
                    installationScanSummary(status)
                )
                scanLine(
                    language.localized("ui.services"),
                    serviceScanSummary(status)
                )
                scanLine(
                    language.localized("ui.leftovers"),
                    leftoverScanSummary(status)
                )
            } else {
                let scanning = language.localized("ui.scanning")
                scanLine(language.localized("ui.installation"), scanning)
                scanLine(language.localized("ui.services"), scanning)
                scanLine(language.localized("ui.leftovers"), scanning)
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
            return language.localized("ui.app_and_uninstaller_found")
        case (true, false):
            return language.localized("ui.app_found_uninstaller_missing")
        case (false, true):
            return language.localized("ui.app_missing_uninstaller_found")
        case (false, false):
            return language.localized("ui.app_and_uninstaller_not_found")
        }
    }

    private func serviceScanSummary(_ status: StockInstallationStatus) -> String {
        var parts: [String] = []
        if status.launchDaemonPresent {
            parts.append(language.localized("cleanup.item.launch_daemon"))
        }
        if status.startupItemPresent {
            parts.append(language.localized("cleanup.item.startup_item"))
        }
        let listSep = language.localized("common.list_separator")
        if !status.loadedDaemonLabels.isEmpty {
            parts.append(language.localized(
                "tools.services.loaded",
                status.loadedDaemonLabels.joined(separator: listSep)
            ))
        }
        if !status.runningProcesses.isEmpty {
            parts.append(language.localized(
                "tools.services.running",
                status.runningProcesses.joined(separator: listSep)
            ))
        }
        return parts.isEmpty
            ? language.localized("ui.no_launchdaemon_startupitem_loaded_services")
            : parts.joined(separator: language.localized("common.semicolon_separator"))
    }

    private func leftoverScanSummary(_ status: StockInstallationStatus) -> String {
        var parts: [String] = []
        if !status.libraryPaths.isEmpty {
            let key = status.libraryPaths.count == 1 ? "tools.leftovers.library_one" : "tools.leftovers.library_other"
            parts.append(language.localized(key, status.libraryPaths.count))
        }
        if !status.receiptPaths.isEmpty {
            let key = status.receiptPaths.count == 1 ? "tools.leftovers.receipt_one" : "tools.leftovers.receipt_other"
            parts.append(language.localized(key, status.receiptPaths.count))
        }
        if status.configPresent {
            parts.append(language.localized("cleanup.item.etc_config"))
        }
        return parts.isEmpty
            ? language.localized("ui.no_libraries_receipts_or_config")
            : parts.joined(separator: language == .english ? ", " : "、")
    }

    private var uninstallConfirmationMessage: String {
        language.localized("ui.this_uses_native_administrator_cleanup")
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
                statusMessage = LocalizedMessage(key: "tools.uninstall.finished", .message(detail))
                controller.recordLog(LocalizedMessage(key: "tools.log.uninstall_clean"))
            case .failure(let error):
                statusIsError = true
                let localized = LocalizedMessage.forError(error)
                statusMessage = LocalizedMessage(key: "tools.uninstall.failed", .message(localized))
                controller.recordLog(LocalizedMessage(key: "tools.log.uninstall_failed", .message(localized)))
            }
            stockStatus = nil
            scanStockStatus()
        }
    }
}

/// Opens the native macOS Settings window (`⌘,`) from the main header bar.
private struct SettingsButton: View {
    let language: AppLanguage
    let showBadge: Bool

    var body: some View {
        if #available(macOS 14.0, *) {
            ModernSettingsButton(language: language, showBadge: showBadge)
        } else {
            Button {
                NSApp.activate(ignoringOtherApps: true)
                if !NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) {
                    NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
                }
            } label: {
                SettingsCogIcon(showBadge: showBadge)
            }
            .appSecondaryButton()
            .controlSize(.regular)
            .help(language.localized("header.settings.help"))
            .accessibilityLabel(language.localized("header.settings.accessibility"))
        }
    }
}

@available(macOS 14.0, *)
private struct ModernSettingsButton: View {
    @Environment(\.openSettings) private var openSettings
    let language: AppLanguage
    let showBadge: Bool

    var body: some View {
        Button {
            NSApp.activate(ignoringOtherApps: true)
            openSettings()
        } label: {
            SettingsCogIcon(showBadge: showBadge)
        }
        .appSecondaryButton()
        .controlSize(.regular)
        .help(language.localized("header.settings.help"))
        .accessibilityLabel(language.localized("header.settings.accessibility"))
        .onAppear {
            #if DEBUG
            if ProcessInfo.processInfo.environment["INODE_SNAPSHOT_OPEN_SETTINGS"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                    NSApp.activate(ignoringOtherApps: true)
                    openSettings()
                }
            }
            #endif
        }
    }
}

private struct SettingsCogIcon: View {
    let showBadge: Bool

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Image(systemName: "gearshape")
                .font(.system(size: 13.5, weight: .medium))
            if showBadge {
                Circle()
                    .fill(appAccent)
                    .frame(width: 6, height: 6)
                    .offset(x: 3, y: -2)
            }
        }
    }
}

func sectionTitle(_ text: String, systemImage: String) -> some View {
    Label(text, systemImage: systemImage)
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(.secondary)
        .kerning(0.8)
}

private struct OptionalRemoveAccessibilityAction: ViewModifier {
    let enabled: Bool
    let label: String
    let action: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.accessibilityAction(named: label, action)
        } else {
            content
        }
    }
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
                .overlay(
                    shape
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                        .allowsHitTesting(false)
                )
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
                    .allowsHitTesting(false)
            )
    }
}
