import SwiftUI
import AppKit
import Combine

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var controller: PortalController?
    var languageStore: LanguageStore?
    var skipQuitConfirmationForUpdate = false
    private var terminating = false
    private var isShowingQuitAlert = false
    private var isSystemPoweringOff = false
    private var stateObserver: AnyCancellable?
    private var terminateTimeoutTimer: Timer?
    private var finishDeferredTermination: (() -> Void)?
    var idleAutoInstallObserver: AnyCancellable?
    private var retainedWindow: NSWindow?
    private var closeObserver: NSObjectProtocol?
    private var powerOffObserver: NSObjectProtocol?

    deinit {
        terminateTimeoutTimer?.invalidate()
        finishDeferredTermination = nil
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
        }
        if let powerOffObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(powerOffObserver)
        }
    }

    func prepareToTerminateForUpdate() {
        skipQuitConfirmationForUpdate = true
        if isShowingQuitAlert {
            NSApp.stopModal(withCode: .alertFirstButtonReturn)
        } else if terminating {
            finishDeferredTermination?()
        } else if NSApp.modalWindow != nil {
            NSApp.abortModal()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        powerOffObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.isSystemPoweringOff = true
        }
        #if DEBUG
        if ProcessInfo.processInfo.environment["INODE_SNAPSHOT_DARK"] == "1" {
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
        #endif
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.configureMainWindow()
        }
        #if DEBUG
        if let size = ProcessInfo.processInfo.environment["INODE_SNAPSHOT_SIZE"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                let parts = size.lowercased().split(separator: "x").compactMap { Double($0) }
                guard parts.count == 2, let window = self?.retainedWindow else { return }
                window.setContentSize(NSSize(width: parts[0], height: parts[1]))
            }
        }
        if ProcessInfo.processInfo.environment["INODE_WINDOW_TEST"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self, let window = self.retainedWindow else {
                    fputs("Window test: no window\n", stderr)
                    exit(2)
                }
                window.performClose(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    print("Window test: after close hidden=\(NSApp.isHidden) visible=\(window.isVisible)")
                    var pid = ProcessInfo.processInfo.processIdentifier
                    let target = NSAppleEventDescriptor(
                        descriptorType: typeKernelProcessID,
                        bytes: &pid,
                        length: MemoryLayout<pid_t>.size
                    )
                    let reopenEvent = NSAppleEventDescriptor.appleEvent(
                        withEventClass: AEEventClass(kCoreEventClass),
                        eventID: AEEventID(kAEReopenApplication),
                        targetDescriptor: target,
                        returnID: AEReturnID(kAutoGenerateReturnID),
                        transactionID: AETransactionID(kAnyTransactionID)
                    )
                    _ = AESendMessage(reopenEvent.aeDesc, nil, AESendMode(kAENoReply), kAEDefaultTimeout)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        let mainWindows = NSApp.windows.filter { self.isMainPortalWindow($0) }
                        let visibleMain = mainWindows.filter(\.isVisible)
                        print("Window test: after reopen hidden=\(NSApp.isHidden) visible=\(window.isVisible) mainWindows=\(mainWindows.count) visibleMain=\(visibleMain.count)")
                        exit(mainWindows.count == 1 && visibleMain.count == 1 ? 0 : 1)
                    }
                }
            }
        }
        if ProcessInfo.processInfo.environment["INODE_WINDOW_STYLE_TEST"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self, let window = self.retainedWindow else {
                    fputs("Window style test: no window\n", stderr)
                    exit(2)
                }
                let zoom = window.standardWindowButton(.zoomButton)
                print(
                    "Window style test: resizable=\(window.styleMask.contains(.resizable)) " +
                    "fullScreen=\(window.styleMask.contains(.fullScreen)) " +
                    "zoomEnabled=\(zoom?.isEnabled ?? false) zoomHidden=\(zoom?.isHidden ?? false) " +
                    "content=\(Int(window.contentView?.bounds.width ?? 0))x\(Int(window.contentView?.bounds.height ?? 0))"
                )
                exit(0)
            }
        }
        if let snapshotPath = ProcessInfo.processInfo.environment["INODE_SNAPSHOT_PATH"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                self?.writeSnapshot(to: snapshotPath)
                exit(0)
            }
        }
        #endif
    }

    private func isMainPortalWindow(_ window: NSWindow) -> Bool {
        guard window.contentView != nil, !(window is NSPanel) else { return false }
        if window.identifier?.rawValue == "com_apple_SwiftUI_Settings_window" {
            return false
        }
        return window.frame.width >= 600 && window.frame.height >= 500
    }

    /// Closing the window must behave like hiding a background chat/VPN app:
    /// the process and Portal session stay alive, and clicking the Dock icon
    /// brings the same window back.
    private func configureMainWindow() {
        guard retainedWindow == nil else { return }
        guard let window = NSApp.windows.first(where: { isMainPortalWindow($0) }) else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.configureMainWindow()
            }
            return
        }
        retainedWindow = window
        // Keep the compact layout fixed: no drag-resize, zoom or full-screen
        // mode. Programmatic setContentSize remains available for the
        // one-time compact-window migration below.
        window.styleMask.remove(.resizable)
        window.styleMask.remove(.fullScreen)
        window.collectionBehavior.remove(.fullScreenPrimary)
        // Keep the disabled zoom traffic light visible rather than hidden so
        // macOS 26's left-aligned window title stays clear of the button slot.
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        let compactWindowVersionKey = "compactWindowLayoutVersion"
        if UserDefaults.standard.integer(forKey: compactWindowVersionKey) < 7 {
            UserDefaults.standard.set(7, forKey: compactWindowVersionKey)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak window] in
                window?.setContentSize(NSSize(width: 680, height: 696))
            }
        }
        window.isReleasedWhenClosed = false
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.retainedWindow === window, !self.terminating else { return }
                NSApp.hide(nil)
            }
        }
    }

    #if DEBUG
    private func writeSnapshot(to path: String) {
        let candidates = NSApp.windows.filter { isMainPortalWindow($0) }
        guard let window = retainedWindow ?? candidates.first ?? NSApp.keyWindow ?? NSApp.windows.first(where: { $0.contentView != nil }),
              let view = window.contentView,
              let representation = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            fputs("Snapshot: no window/content view available\n", stderr)
            return
        }
        view.cacheDisplay(in: view.bounds, to: representation)
        guard let data = representation.representation(using: .png, properties: [:]) else {
            fputs("Snapshot: PNG encoding failed\n", stderr)
            return
        }
        do {
            try data.write(to: URL(fileURLWithPath: path))
            print("Snapshot written to \(path) (\(Int(representation.pixelsWide))x\(Int(representation.pixelsHigh)))")
        } catch {
            fputs("Snapshot: write failed: \(error)\n", stderr)
        }
    }
    #endif

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Activate before unhiding/ordering front so Liquid Glass renders
        // immediately in its active appearance instead of flashing its
        // dimmer inactive tint first.
        sender.activate(ignoringOtherApps: true)
        sender.unhide(nil)
        if let window = retainedWindow {
            if window.isMiniaturized { window.deminiaturize(nil) }
            if !window.isVisible { window.makeKeyAndOrderFront(nil) }
            // Return false so AppKit/SwiftUI does not also run its default
            // reopen handler and spawn a second main window.
            return false
        }
        return true
    }

    private var isExternalQuitEvent: Bool {
        if isSystemPoweringOff || skipQuitConfirmationForUpdate { return true }
        guard let event = NSAppleEventManager.shared().currentAppleEvent else { return false }
        return event.eventClass == AEEventClass(kCoreEventClass)
            && event.eventID == AEEventID(kAEQuitApplication)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller else { return .terminateNow }
        if terminating { return .terminateLater }

        let externalQuit = isExternalQuitEvent
        let needsLogout = controller.hasSessionsRequiringLogout
        let hasConnecting = controller.hasConnectingSessions
        let hasLivingConnection = needsLogout || hasConnecting

        // Skip confirmation for system/external quit events (macOS restart,
        // shutdown, overnight auto-update, Dock/scripted Quit, self-update) and
        // whenever no connection is active or connecting.
        if !externalQuit && hasLivingConnection {
            let language = languageStore?.language ?? .english
            NSApp.unhide(nil)
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = language.localized("quit.alert.title")
            if needsLogout {
                if controller.onlineProfileIDs.count > 1 {
                    alert.informativeText = language.localized("quit.alert.multiple_online")
                } else {
                    alert.informativeText = language.localized("quit.alert.single_online")
                }
            } else {
                alert.informativeText = language.localized("quit.alert.connecting")
            }
            let quitTitle = needsLogout
                ? language.localized("quit.alert.quit_and_logout")
                : language.localized("quit.alert.quit")
            alert.addButton(withTitle: quitTitle)
            alert.addButton(withTitle: language.localized("common.cancel"))
            isShowingQuitAlert = true
            let response = alert.runModal()
            isShowingQuitAlert = false
            guard response == .alertFirstButtonReturn else {
                skipQuitConfirmationForUpdate = false
                return .terminateCancel
            }
        }

        // Self-update already ran its bounded logout in prepareForRelaunch;
        // terminate immediately so apply-update.sh can swap the bundle without
        // waiting on a second logout cycle.
        if skipQuitConfirmationForUpdate {
            _ = controller.beginLogoutForTermination()
            return .terminateNow
        }

        _ = controller.beginLogoutForTermination()
        guard controller.hasSessionsRequiringLogout else {
            return .terminateNow
        }

        terminating = true
        let finishTermination: () -> Void = { [weak self] in
            guard let self, self.terminating else { return }
            self.terminating = false
            self.stateObserver = nil
            self.terminateTimeoutTimer?.invalidate()
            self.terminateTimeoutTimer = nil
            self.finishDeferredTermination = nil
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        finishDeferredTermination = finishTermination
        stateObserver = controller.$hasSessionsRequiringLogout
            .dropFirst()
            .sink { stillRequiresLogout in
                if !stillRequiresLogout {
                    finishTermination()
                }
            }
        // Keep external/system quits responsive so macOS restarts and
        // overnight auto-updates are never delayed if the network is down.
        // Schedule on RunLoop.main (.common) rather than DispatchQueue.main
        // so the timeout still fires during AppKit's modal termination loop.
        let logoutTimeout: TimeInterval = externalQuit ? 3 : 10
        let timer = Timer(timeInterval: logoutTimeout, repeats: false) { _ in
            finishTermination()
        }
        terminateTimeoutTimer?.invalidate()
        terminateTimeoutTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        return .terminateLater
    }
}

@MainActor
final class AppCommandBus: ObservableObject {
    @Published var selectedTab: AppTab = AppTab.initial
    @Published var toolsRefreshTick: Int = 0
    @Published var isModalSheetPresented = false

    func canRefresh(controller: PortalController) -> Bool {
        guard !isModalSheetPresented else { return false }
        switch selectedTab {
        case .connection:
            return controller.state == .idle
                && !controller.server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .tools:
            return true
        case .activity:
            return false
        }
    }

    func triggerRefresh(controller: PortalController) {
        guard !isModalSheetPresented else { return }
        switch selectedTab {
        case .connection:
            guard canRefresh(controller: controller) else { return }
            controller.probeGateway()
        case .tools:
            toolsRefreshTick &+= 1
        case .activity:
            break
        }
    }
}

private struct PortalViewCommands: Commands {
    @FocusedObject private var commandBus: AppCommandBus?
    @ObservedObject var controller: PortalController
    @ObservedObject var languageStore: LanguageStore

    private var canSwitchTabs: Bool {
        guard let commandBus else { return false }
        return !commandBus.isModalSheetPresented
    }

    private var canRefresh: Bool {
        guard let commandBus else { return false }
        return commandBus.canRefresh(controller: controller)
    }

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Button(languageStore.language.localized("ui.connection")) {
                commandBus?.selectedTab = .connection
            }
            .keyboardShortcut("1", modifiers: .command)
            .disabled(!canSwitchTabs)

            Button(languageStore.language.localized("ui.activity")) {
                commandBus?.selectedTab = .activity
            }
            .keyboardShortcut("2", modifiers: .command)
            .disabled(!canSwitchTabs)

            Button(languageStore.language.localized("ui.tools")) {
                commandBus?.selectedTab = .tools
            }
            .keyboardShortcut("3", modifiers: .command)
            .disabled(!canSwitchTabs)

            Divider()

            Button(languageStore.language.localized("routes.refresh")) {
                commandBus?.triggerRefresh(controller: controller)
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(!canRefresh)
        }
    }
}

@main
struct InodePortalApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var controller = PortalController()
    @StateObject private var languageStore = LanguageStore()
    @StateObject private var autoRun = AutoRunStore()
    @StateObject private var updateStore = AppUpdateStore()
    @StateObject private var commandBus = AppCommandBus()

    var body: some Scene {
        Window("iNode Portal — Apple Silicon", id: "main") {
            ContentView()
                .environmentObject(controller)
                .environmentObject(languageStore)
                .environmentObject(autoRun)
                .environmentObject(updateStore)
                .environmentObject(commandBus)
                .focusedSceneObject(commandBus)
                .environment(\.locale, languageStore.language.locale)
                .onAppear {
                    wireAppLifecycle()
                }
        }
        .defaultSize(width: 680, height: 696)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .newItem) { }
            PortalViewCommands(controller: controller, languageStore: languageStore)
        }

        Settings {
            SettingsView()
                .environmentObject(languageStore)
                .environmentObject(autoRun)
                .environmentObject(updateStore)
        }
    }

    private func wireAppLifecycle() {
        appDelegate.controller = controller
        appDelegate.languageStore = languageStore

        let portalController = controller
        updateStore.onLog = { [weak portalController] message in
            portalController?.recordLog(message)
        }
        updateStore.isIdleForAutoInstall = { [weak portalController] in
            guard let portalController else { return false }
            return !portalController.hasSessionsRequiringLogout && !portalController.hasConnectingSessions
        }
        let delegate = appDelegate
        let updater = updateStore
        delegate.idleAutoInstallObserver = Publishers.CombineLatest(
            portalController.$hasSessionsRequiringLogout,
            portalController.$hasConnectingSessions
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak updater] requiresLogout, connecting in
            if !requiresLogout && !connecting {
                updater?.installAvailableUpdateIfIdle()
            }
        }
        updateStore.onWillTerminateForUpdate = { [weak delegate] in
            delegate?.prepareToTerminateForUpdate()
        }
        updateStore.prepareForRelaunch = { [weak portalController] proceed in
            guard let portalController else {
                proceed()
                return
            }
            _ = portalController.beginLogoutForTermination()
            guard portalController.hasSessionsRequiringLogout else {
                proceed()
                return
            }
            var finished = false
            var cancellable: AnyCancellable?
            let finish = {
                guard !finished else { return }
                finished = true
                cancellable?.cancel()
                cancellable = nil
                proceed()
            }
            cancellable = portalController.$hasSessionsRequiringLogout
                .dropFirst()
                .sink { stillRequiresLogout in
                    if !stillRequiresLogout {
                        finish()
                    }
                }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                finish()
            }
        }
        updateStore.start()

        if controller.state == .idle, controller.gateway == nil {
            controller.startInitialConnection()
        }
    }
}
