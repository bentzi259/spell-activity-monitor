import AppKit
import SpellCore
import SpellHelperKit
import SpellReports
import SpellShared

/// One quiet question about the optional root helper: the first time, and once more after an upgrade (rule: `HelperInvitePolicy`).
/// The sidebar card and Settings > Helper stay as they are; this only asks once, as a sheet, and never while another sheet is up.
@MainActor
enum HelperInvite {
    static let countKey = "helperInviteCount"
    static let versionKey = "helperInviteVersion"
    static let declinedKey = "helperInviteDeclinedForever"

    static let title = "See every process?"
    static let body = "Without the helper, macOS hides the numbers for about 30% of processes, such as WindowServer and kernel_task. "
        + "The helper is a small read-only program that fills them in. macOS asks you to approve it once in Login Items."

    static func shouldShow(health: HelperHealth, defaults: UserDefaults = .standard, version: String) -> Bool {
        HelperInvitePolicy.shouldShow(helperNotRegistered: health == .notRegistered, canRegister: HelperInstaller.runsFromApplications(),
                                      declinedForever: defaults.bool(forKey: declinedKey), invitesShown: defaults.integer(forKey: countKey),
                                      lastInvitedVersion: defaults.string(forKey: versionKey), currentVersion: version)
    }

    /// Looks every few seconds (up to ten minutes) for a quiet moment: no sheet, the first-launch question answered, the helper state known.
    static func scheduleWhenQuiet(window: NSWindow?, health: @escaping () -> HelperHealth) {
        func attempt(_ tries: Int) {
            guard tries > 0, let window else { return }
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
            let h = health()
            if h == .unknown || window.attachedSheet != nil || !window.isKeyWindow || TelemetrySettings.current.needsAnswer {
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { MainActor.assumeIsolated { attempt(tries - 1) } }
                return
            }
            guard shouldShow(health: h, version: version) else { return }
            present(on: window, version: version)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { MainActor.assumeIsolated { attempt(120) } }
    }

    static func present(on window: NSWindow, version: String, defaults: UserDefaults = .standard) {
        defaults.set(defaults.integer(forKey: countKey) + 1, forKey: countKey)
        defaults.set(version, forKey: versionKey)
        TelemetryController.shared.feature(.helperInviteShown)
        let alert = NSAlert.make(title, body)
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Enable helper")
        alert.addButton(withTitle: "Not now")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don\u{2019}t ask again"
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                if alert.suppressionButton?.state == .on { defaults.set(true, forKey: declinedKey) }
                guard response == .alertFirstButtonReturn else { TelemetryController.shared.feature(.helperInviteDeclined); return }
                switch HelperInstaller.registerOutcome() {
                case .registered, .needsApproval:
                    TelemetryController.shared.feature(.helperEnabled)
                    HelperInstaller.openSystemSettings()
                case .failed(let error):
                    SpellLog.error(.helperRegisterFailed, in: .helper, "\(error)")
                }
            }
        }
    }
}
