import Foundation
import ServiceManagement

/// Launch-at-login via SMAppService — no helper bundle, no hand-written
/// launchd plist. Requires the app to be in a stable location (/Applications).
enum LoginItem {

    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// Registered, but macOS is holding it until the user approves it in
    /// System Settings ▸ General ▸ Login Items. Registering again does nothing
    /// visible, so a menu that only knows on/off would look broken here.
    static var needsApproval: Bool {
        SMAppService.mainApp.status == .requiresApproval
    }

    /// Takes the user to the Login Items pane, where the approval lives.
    static func openApprovalSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /// Returns nil on success, or a human-readable reason on failure.
    @discardableResult
    static func setEnabled(_ enabled: Bool) -> String? {
        do {
            if enabled {
                // Re-registering an already-registered app throws; treat as success.
                guard SMAppService.mainApp.status != .enabled else { return nil }
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
