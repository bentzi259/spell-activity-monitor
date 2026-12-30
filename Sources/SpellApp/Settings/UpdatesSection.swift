import AppKit

/// Settings › General › Updates (the top section), and the same "check automatically" switch in Settings › Privacy: one preference, two doors.
@MainActor
final class UpdatesSettingsSection: NSObject {
    let version = NSTextField(labelWithString: "")
    let auto = NSButton(checkboxWithTitle: UpdateCopy.settingsAuto, target: nil, action: nil)
    let install = NSButton(checkboxWithTitle: UpdateCopy.settingsInstall, target: nil, action: nil)
    let installNote = SettingsForm.note(UpdateCopy.settingsInstallNote)
    let beta = NSButton(checkboxWithTitle: UpdateCopy.settingsBeta, target: nil, action: nil)
    let status = NSTextField(labelWithString: "")
    let checkNow = NSButton(title: UpdateCopy.checkNow, target: nil, action: nil)
    private let updater: Updater
    private var observer: NSObjectProtocol?

    init(updater: Updater = .shared) {
        self.updater = updater
        super.init()
        version.font = .systemFont(ofSize: 13)
        version.setAccessibilityLabel("Installed version")
        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        status.setAccessibilityLabel("Update status")
        auto.target = self; auto.action = #selector(autoToggled)
        auto.setAccessibilityLabel(UpdateCopy.settingsAuto)
        install.target = self; install.action = #selector(installToggled)
        install.setAccessibilityLabel(UpdateCopy.settingsInstall)
        beta.target = self; beta.action = #selector(betaToggled)
        beta.setAccessibilityLabel(UpdateCopy.settingsBeta)
        checkNow.bezelStyle = .rounded
        // The note's final text, set before the tab measures itself: a longer first text leaves spare height that the grid spreads as a gap.
        installNote.stringValue = updater.isHomebrew ? UpdateCopy.settingsInstallBrewNote : UpdateCopy.settingsInstallNote
        checkNow.target = self; checkNow.action = #selector(checkNowPressed)
        checkNow.setAccessibilityLabel(UpdateCopy.checkNow)
        observer = NotificationCenter.default.addObserver(forName: Updater.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }
    isolated deinit { if let o = observer { NotificationCenter.default.removeObserver(o) } }

    /// The rows for the top of the General tab (a separator follows).
    var items: [SettingsForm.Item] {
        refresh()   // hidden rows (no version, no beta) must be hidden before the tab measures itself, or their height stays as a gap
        let top = NSStackView(views: [version, status])
        top.orientation = .vertical; top.alignment = .leading; top.spacing = 3
        // The beta switch shares the Check Now row: a hidden arranged view collapses in a stack, a hidden grid row would leave a gap.
        let checkRow = NSStackView(views: [checkNow, beta])
        checkRow.spacing = 14; checkRow.alignment = .centerY
        return [
            .row(.init("Updates", top)),
            .row(.init(nil, auto, note: SettingsForm.note(UpdateCopy.settingsAutoNote))),
            .row(.init(nil, install, note: installNote)),
            .row(.init(nil, checkRow)),
            .separator,
        ]
    }

    func refresh() {
        let text = Self.versionText(info: Bundle.main.infoDictionary)
        version.stringValue = text ?? ""
        version.isHidden = text == nil      // an unbundled run has no version: say nothing rather than "?"
        auto.state = updater.hasConsent ? .on : .off
        install.state = updater.autoInstall && updater.autoInstallAvailable ? .on : .off
        install.isEnabled = updater.autoInstallAvailable
        installNote.stringValue = updater.isHomebrew ? UpdateCopy.settingsInstallBrewNote : UpdateCopy.settingsInstallNote
        beta.state = updater.includeBetas ? .on : .off
        beta.isHidden = !updater.showsBetaRow
        status.stringValue = updateStatusText(lastChecked: updater.lastChecked, offerVersion: offerVersion())
        checkNow.isEnabled = updater.canCheck
    }

    /// "Spell 0.10.2 (5)", or nil when the bundle has no version.
    static func versionText(info: [String: Any]?) -> String? {
        guard let v = info?["CFBundleShortVersionString"] as? String, !v.isEmpty else { return nil }
        if let b = info?["CFBundleVersion"] as? String, !b.isEmpty { return "Spell \(v) (\(b))" }
        return "Spell \(v)"
    }
    private func offerVersion() -> String? { UpdateCoordinator.shared.logic.offer?.version }

    @objc private func autoToggled() { updater.setConsent(auto.state == .on) }
    @objc private func installToggled() { updater.autoInstall = install.state == .on }
    @objc private func betaToggled() { updater.includeBetas = beta.state == .on }
    @objc private func checkNowPressed() { UpdateCoordinator.shared.checkNow(from: checkNow.window) }
}

/// The Privacy tab's copy of the "check automatically" switch.
@MainActor
final class UpdateCheckSwitch: NSObject {
    let toggle = NSButton(checkboxWithTitle: UpdateCopy.settingsAuto, target: nil, action: nil)
    private let updater: Updater
    private var observer: NSObjectProtocol?

    init(updater: Updater = .shared) {
        self.updater = updater
        super.init()
        toggle.target = self; toggle.action = #selector(toggled)
        toggle.setAccessibilityLabel(UpdateCopy.settingsAuto)
        observer = NotificationCenter.default.addObserver(forName: Updater.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }
    isolated deinit { if let o = observer { NotificationCenter.default.removeObserver(o) } }

    func refresh() { toggle.state = updater.hasConsent ? .on : .off }
    @objc private func toggled() { updater.setConsent(toggle.state == .on) }
}
