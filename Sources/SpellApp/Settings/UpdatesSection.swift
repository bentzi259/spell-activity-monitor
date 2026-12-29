import AppKit

/// Settings › General › Updates (the top section), and the same "check automatically" switch in Settings › Privacy: one preference, two doors.
@MainActor
final class UpdatesSettingsSection: NSObject {
    let version = NSTextField(labelWithString: "")
    let auto = NSButton(checkboxWithTitle: UpdateCopy.settingsAuto, target: nil, action: nil)
    let install = NSButton(checkboxWithTitle: UpdateCopy.settingsInstall, target: nil, action: nil)
    let installNote = SettingsForm.note(UpdateCopy.settingsInstallNote)
    let beta = NSButton(checkboxWithTitle: UpdateCopy.settingsBeta, target: nil, action: nil)
    let lastChecked = NSTextField(labelWithString: "")
    let checkNow = NSButton(title: UpdateCopy.checkNow, target: nil, action: nil)
    private let updater: Updater
    private var observer: NSObjectProtocol?

    init(updater: Updater = .shared) {
        self.updater = updater
        super.init()
        version.font = .systemFont(ofSize: 13)
        version.setAccessibilityLabel("Installed version")
        lastChecked.font = .systemFont(ofSize: 11)
        lastChecked.textColor = .secondaryLabelColor
        auto.target = self; auto.action = #selector(autoToggled)
        auto.setAccessibilityLabel(UpdateCopy.settingsAuto)
        install.target = self; install.action = #selector(installToggled)
        install.setAccessibilityLabel(UpdateCopy.settingsInstall)
        beta.target = self; beta.action = #selector(betaToggled)
        beta.setAccessibilityLabel(UpdateCopy.settingsBeta)
        checkNow.bezelStyle = .rounded
        checkNow.target = self; checkNow.action = #selector(checkNowPressed)
        checkNow.setAccessibilityLabel(UpdateCopy.checkNow)
        observer = NotificationCenter.default.addObserver(forName: Updater.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }
    isolated deinit { if let o = observer { NotificationCenter.default.removeObserver(o) } }

    /// The rows for the top of the General tab (a separator follows).
    var items: [SettingsForm.Item] {
        let checkRow = NSStackView(views: [checkNow, lastChecked])
        checkRow.spacing = 10; checkRow.alignment = .centerY
        return [
            .row(.init("Updates", version)),
            .row(.init(nil, auto, note: SettingsForm.note(UpdateCopy.settingsAutoNote))),
            .row(.init(nil, install, note: installNote)),
            .row(.init(nil, beta)),
            .row(.init(nil, checkRow)),
            .separator,
        ]
    }

    func refresh() {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "?", b = info?["CFBundleVersion"] as? String ?? "?"
        version.stringValue = "Spell \(v) (build \(b))"
        auto.state = updater.hasConsent ? .on : .off
        install.state = updater.autoInstall && updater.autoInstallAvailable ? .on : .off
        install.isEnabled = updater.autoInstallAvailable
        installNote.stringValue = updater.isHomebrew ? UpdateCopy.settingsInstallBrewNote : UpdateCopy.settingsInstallNote
        beta.state = updater.includeBetas ? .on : .off
        lastChecked.stringValue = UpdateCopy.lastChecked(updateLastCheckedText(updater.lastChecked))
        checkNow.isEnabled = updater.canCheck
    }

    @objc private func autoToggled() { updater.setConsent(auto.state == .on) }
    @objc private func installToggled() { updater.autoInstall = install.state == .on }
    @objc private func betaToggled() { updater.includeBetas = beta.state == .on }
    @objc private func checkNowPressed() { UpdateCoordinator.shared.checkNow() }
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
