import AppKit
import SpellInsight
import SpellHelperKit
import SpellShared

extension Notification.Name {
    static let loginAgentsDidChange = Notification.Name("SpellLoginAgentsDidChange")
}

/// Wires the login-agent events to telemetry and the log, and re-checks the list on launch and once an hour.
/// A check is two small launchctl reads; it never shows an alert (the Settings list says it).
@MainActor
final class LoginAgentWatcher {
    static let shared = LoginAgentWatcher()
    private var timer: Timer?

    func start() {
        LoginAgentControl.onTurnedOff = { Task { @MainActor in TelemetryController.shared.feature(.loginAgentOff) } }
        LoginAgentControl.onTurnedOn = { Task { @MainActor in TelemetryController.shared.feature(.loginAgentOn) } }
        LoginAgentControl.onFailure = { step in SpellLog.warning(.processActionFailed, in: .app, "login agent \(step)") }
        check()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        timer?.tolerance = 300
    }

    func check() {
        guard !TurnedOffStore.shared.all().isEmpty else { return }
        Task.detached(priority: .utility) {
            let changed = LoginAgentControl.checkTurnedBackOn()
            if !changed.isEmpty { await MainActor.run { NotificationCenter.default.post(name: .loginAgentsDidChange, object: nil) } }
        }
    }
}

/// Settings > General > "Turned off by Spell": what Spell stopped from starting at login, with Turn back on.
@MainActor
final class TurnedOffSection {
    let view = NSStackView()
    let store: TurnedOffStore
    let runner: LaunchctlRunning
    var onResize: (() -> Void)?
    private(set) var rowCount = 0

    init(store: TurnedOffStore = .shared, runner: LaunchctlRunning = SystemLaunchctl()) {
        self.store = store; self.runner = runner
        view.orientation = .vertical; view.alignment = .leading; view.spacing = 6
        view.translatesAutoresizingMaskIntoConstraints = false
        refresh()
    }

    static func dateText(_ d: Date) -> String { d.formatted(date: .abbreviated, time: .omitted) }

    func refresh() {
        for v in view.arrangedSubviews { view.removeArrangedSubview(v); v.removeFromSuperview() }
        let list = store.all().sorted { $0.date > $1.date }
        rowCount = list.count
        if list.isEmpty {
            view.addArrangedSubview(SettingsForm.note("Nothing. When you choose \u{201C}Don\u{2019}t Start at Login\u{201D} on a background agent, it is listed here so you can undo it."))
        }
        for e in list { view.addArrangedSubview(row(e)) }
        let link = NSButton(title: "Open Login Items", target: self, action: #selector(openLoginItems))
        link.bezelStyle = .inline
        view.addArrangedSubview(link)
        onResize?()
    }

    private func row(_ e: TurnedOffAgent) -> NSView {
        let title = NSTextField(wrappingLabelWithString: "\(e.app) \u{00B7} \(e.label)")
        title.font = .systemFont(ofSize: 12)
        title.preferredMaxLayoutWidth = SettingsForm.controlWidth - 110
        var detail = "Turned off \(Self.dateText(e.date))"
        if e.turnedBackOn { detail += ". Turned back on by \(e.app) since." }
        let note = SettingsForm.note(detail)
        note.preferredMaxLayoutWidth = SettingsForm.controlWidth - 110
        if e.turnedBackOn { note.textColor = .systemOrange }
        let text = NSStackView(views: [title, note])
        text.orientation = .vertical; text.alignment = .leading; text.spacing = 1
        let button = NSButton(title: "Turn back on", target: self, action: #selector(turnBackOn(_:)))
        button.identifier = NSUserInterfaceItemIdentifier(e.label)
        button.controlSize = .small
        button.setAccessibilityLabel("Turn back on \(e.app) \(e.label)")
        let h = NSStackView(views: [text, button])
        h.orientation = .horizontal; h.alignment = .centerY; h.spacing = 10
        h.setHuggingPriority(.defaultLow, for: .horizontal)
        return h
    }

    @objc private func turnBackOn(_ sender: NSButton) {
        guard let label = sender.identifier?.rawValue, let e = store.all().first(where: { $0.label == label }) else { return }
        sender.isEnabled = false
        let runner = self.runner, store = self.store
        Task { [weak self] in
            let failure = await Task.detached { LoginAgentControl.turnOn(e, store: store, runner: runner) }.value
            guard let self else { return }
            self.refresh()
            if let failure {
                let a = NSAlert(); a.messageText = "Could not turn \(e.app) back on completely"; a.informativeText = failure
                a.alertStyle = .warning; a.runModal()
            }
        }
    }

    @objc private func openLoginItems() { HelperInstaller.openSystemSettings() }
}
