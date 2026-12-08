import Foundation
import ServiceManagement

/// Manages native macOS Launch at Login via `SMAppService.mainApp`.
enum LaunchAtLogin {
    static var status: SMAppService.Status {
        SMAppService.mainApp.status
    }

    static var isEnabled: Bool {
        status == .enabled
    }

    static var statusSummary: String {
        switch status {
        case .enabled:
            return "Enabled — opens MailMCP on login so Touch ID unlocks background sync and overnight processing."
        case .requiresApproval:
            return "Waiting for approval in System Settings › General › Login Items."
        case .notRegistered, .notFound:
            return "Off — MailMCP will not open automatically when you log in."
        @unknown default:
            return "Status unavailable."
        }
    }

    static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            if SMAppService.mainApp.status != .enabled {
                try SMAppService.mainApp.register()
            }
        } else {
            if SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval {
                try SMAppService.mainApp.unregister()
            }
        }
    }
}
