import Combine
import Foundation
import ServiceManagement

/// Owns the macOS "launch at login" registration shown in Settings.
///
/// `SMAppService.mainApp` stores the registration with the system, so closing
/// the app does not clear it. The app only registers or unregisters itself;
/// it does not install or modify any other login item.
final class AutoRunStore: ObservableObject {
    @Published private(set) var isEnabled: Bool
    @Published var errorMessage: LocalizedMessage?

    private var lastStatus: SMAppService.Status

    init() {
        let status = SMAppService.mainApp.status
        lastStatus = status
        isEnabled = Self.isAutomaticallyStarted(status)
    }

    func refresh() {
        // When macOS reports `.notFound` (for example on a quarantined or
        // unlocated bundle outside `/Applications`), avoid re-querying on
        // every window activation and flooding unified logs with `status: 3`.
        // Toggling Auto run in `setEnabled(_:)` always queries live.
        guard lastStatus != .notFound else { return }
        let status = SMAppService.mainApp.status
        lastStatus = status
        isEnabled = Self.isAutomaticallyStarted(status)
        if status == .enabled || status == .notRegistered {
            errorMessage = nil
        }
    }

    func setEnabled(_ enabled: Bool) {
        errorMessage = nil
        let service = SMAppService.mainApp
        let initialStatus = service.status
        lastStatus = initialStatus
        do {
            if enabled {
                if initialStatus != .enabled && initialStatus != .requiresApproval {
                    try service.register()
                }
            } else if initialStatus == .enabled || initialStatus == .requiresApproval {
                try service.unregister()
            }
        } catch {
            let currentStatus = service.status
            lastStatus = currentStatus
            isEnabled = Self.isAutomaticallyStarted(currentStatus)
            if enabled && currentStatus == .notFound {
                errorMessage = LocalizedMessage(key: "autorun.error.not_found")
            } else {
                errorMessage = LocalizedMessage(key: "autorun.error.update_failed", .string(error.localizedDescription))
            }
            return
        }

        let updatedStatus = service.status
        lastStatus = updatedStatus
        isEnabled = Self.isAutomaticallyStarted(updatedStatus)
        if enabled && updatedStatus == .requiresApproval {
            errorMessage = LocalizedMessage(key: "autorun.error.requires_approval")
        } else if enabled && updatedStatus == .notFound {
            errorMessage = LocalizedMessage(key: "autorun.error.not_found")
        }
    }

    private static func isAutomaticallyStarted(_ status: SMAppService.Status) -> Bool {
        status == .enabled || status == .requiresApproval
    }
}
