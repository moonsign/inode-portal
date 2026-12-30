import SwiftUI
import AppKit
import Combine

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var controller: PortalController?
    var languageStore: LanguageStore?
    private var terminating = false
    private var isSystemPoweringOff = false
    private var stateObserver: AnyCancellable?
    private var retainedWindow: NSWindow?
    private var closeObserver: NSObjectProtocol?
    private var powerOffObserver: NSObjectProtocol?

    deinit {
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
        }
        if let powerOffObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(powerOffObserver)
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
                    _ = self.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        print("Window test: after reopen hidden=\(NSApp.isHidden) visible=\(window.isVisible)")
                        exit(0)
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

    /// Closing the window must behave like hiding a background chat/VPN app:
    /// the process and Portal session stay alive, and clicking the Dock icon
    /// brings the same window back.
    private func configureMainWindow() {
        guard retainedWindow == nil else { return }
        guard let window = NSApp.windows.first(where: { $0.contentView != nil && $0.frame.height > 200 }) else {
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
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        window.standardWindowButton(.zoomButton)?.isHidden = true
        let compactWindowVersionKey = "compactWindowLayoutVersion"
        if UserDefaults.standard.integer(forKey: compactWindowVersionKey) < 5 {
            UserDefaults.standard.set(5, forKey: compactWindowVersionKey)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak window] in
                window?.setContentSize(NSSize(width: 680, height: 717))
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
    /// Developer aid: render this app's own window to a PNG without needing
    /// Screen Recording permission. Enabled only in DEBUG builds through an
    /// environment variable and used for visual smoke checks.
    private func writeSnapshot(to path: String) {
        let candidates = NSApp.windows.filter { $0.contentView != nil && $0.frame.height > 200 }
        guard let window = NSApp.keyWindow ?? candidates.first ?? NSApp.windows.first(where: { $0.contentView != nil }),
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
        sender.unhide(nil)
        if let window = retainedWindow {
            if window.isMiniaturized { window.deminiaturize(nil) }
            if !window.isVisible { window.makeKeyAndOrderFront(nil) }
        }
        sender.activate(ignoringOtherApps: true)
        return true
    }

    private var isExternalQuitEvent: Bool {
        if isSystemPoweringOff { return true }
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
        // shutdown, overnight auto-update, Dock/scripted Quit) and whenever no
        // connection is active or connecting.
        if !externalQuit && hasLivingConnection {
            let language = languageStore?.language ?? .english
            NSApp.unhide(nil)
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = language.text("Quit iNode Portal?", "退出 iNode Portal？")
            if needsLogout {
                if controller.onlineProfileIDs.count > 1 {
                    alert.informativeText = language.text(
                        "Multiple connections are logged in. Quitting will log out all active Portal sessions. To keep them alive, close the window instead — it only hides the app.",
                        "当前有多个连接在线。退出将注销所有活动 Portal 会话。若要保持连接，请改为关闭窗口 — 关闭只会隐藏应用。"
                    )
                } else {
                    alert.informativeText = language.text(
                        "A Portal connection is active. Quitting will log out all active connections. To keep them alive, close the window instead — it only hides the app.",
                        "当前存在活动 Portal 连接。退出将注销所有活动连接。若要保持连接，请改为关闭窗口 — 关闭只会隐藏应用。"
                    )
                }
            } else {
                alert.informativeText = language.text(
                    "A connection attempt is in progress. Quitting will cancel it.",
                    "正在尝试连接。退出将取消本次连接。"
                )
            }
            let quitTitle = needsLogout
                ? language.text("Quit and Log Out", "退出并注销")
                : language.text("Quit", "退出")
            alert.addButton(withTitle: quitTitle)
            alert.addButton(withTitle: language.text("Cancel", "取消"))
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }

        if controller.hasSessionsRequiringLogout {
            terminating = true
            _ = controller.beginLogoutForTermination()
            stateObserver = controller.$hasSessionsRequiringLogout.sink { [weak self] stillRequiresLogout in
                if !stillRequiresLogout, self?.terminating == true {
                    self?.terminating = false
                    self?.stateObserver = nil
                    NSApp.reply(toApplicationShouldTerminate: true)
                }
            }
            // Keep external/system quits responsive so macOS restarts and
            // overnight auto-updates are never delayed if the network is down.
            let logoutTimeout: TimeInterval = externalQuit ? 3 : 10
            DispatchQueue.main.asyncAfter(deadline: .now() + logoutTimeout) { [weak self] in
                if self?.terminating == true {
                    self?.terminating = false
                    self?.stateObserver = nil
                    NSApp.reply(toApplicationShouldTerminate: true)
                }
            }
            return .terminateLater
        }
        _ = controller.beginLogoutForTermination()
        return .terminateNow
    }
}

@main
struct InodePortalApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var controller = PortalController()
    @StateObject private var languageStore = LanguageStore()

    var body: some Scene {
        WindowGroup("iNode Portal — Apple Silicon") {
            ContentView()
                .environmentObject(controller)
                .environmentObject(languageStore)
                .onAppear {
                    appDelegate.controller = controller
                    appDelegate.languageStore = languageStore
                    if controller.state == .idle, controller.gateway == nil {
                        controller.startInitialConnection()
                    }
                }
        }
        .defaultSize(width: 680, height: 717)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .newItem) { }
        }
    }
}
