import Combine
import Foundation
import ServiceManagement

/// Owns the macOS "launch at login" registration shown by the header toggle.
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
                errorMessage = Self.notFoundMessage
            } else {
                let detail = error.localizedDescription
                errorMessage = LocalizedMessage(
                    "Could not update Auto run: \(detail). You can manage iNode Portal in System Settings → General → Login Items & Extensions.",
                    "无法更新自动运行：\(detail)。可在“系统设置”→“通用”→“登录项与扩展”中管理 iNode Portal。"
                )
            }
            return
        }

        let updatedStatus = service.status
        lastStatus = updatedStatus
        isEnabled = Self.isAutomaticallyStarted(updatedStatus)
        if enabled && updatedStatus == .requiresApproval {
            errorMessage = LocalizedMessage(
                "Auto run is registered, but macOS still needs permission. Allow iNode Portal in System Settings → General → Login Items & Extensions.",
                "自动运行已登记，但 macOS 仍需授权。请在“系统设置”→“通用”→“登录项与扩展”中允许 iNode Portal。"
            )
        } else if enabled && updatedStatus == .notFound {
            errorMessage = Self.notFoundMessage
        }
    }

    private static let notFoundMessage = LocalizedMessage(
        "macOS could not register this app bundle for Auto run (status: not found). Move iNode Portal.app to /Applications, clear any quarantine attribute if downloaded, and try again.",
        "macOS 无法将当前应用包登记为自动运行（状态：未找到）。请将 iNode Portal.app 移至 /Applications，如为下载文件请先清除隔离属性（quarantine），然后重试。"
    )

    private static func isAutomaticallyStarted(_ status: SMAppService.Status) -> Bool {
        status == .enabled || status == .requiresApproval
    }
}
