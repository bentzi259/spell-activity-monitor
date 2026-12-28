import AppKit
import SpellCore
import SpellInsight

/// Ask-and-report flows for Sample, Quit & Reopen and Send Signal. The policy and the work live in SpellInsight
/// (ActionPolicy, ProcessActions); this only asks, shows progress and reports. Shared by the row menu, the inspector and the Process menu.
@MainActor
public enum ProcessActionUI {
    public enum Event: Sendable, Equatable { case sampled, relaunched, signalled, failed(String) }
    /// Set by the app: feature counting and logging. Panels know nothing about either.
    public static var onEvent: (@MainActor (Event) -> Void)?

    // MARK: Sample

    /// Samples for 3 s with a countdown in the window subtitle (the window stays usable), then offers Reveal in Finder.
    /// `thenForceQuit` adds a "Force Quit" button to the finished sheet: Sample, then Force Quit.
    public static func sample(name: String, process: ProcessRecord, window: NSWindow?,
                              thenForceQuit: (@MainActor () -> ActionResult)? = nil,
                              done: @escaping @MainActor (ActionResult) -> Void = { _ in }) {
        let v = ActionPolicy.verdict(sample: process)
        guard v.allowed else {
            show(NSAlert.plain("Cannot sample \(name)", v.reason ?? "This is not allowed."), window: window)
            return
        }
        let oldSubtitle = window?.subtitle ?? ""
        let ticker = Task { @MainActor in
            for s in stride(from: 3, through: 1, by: -1) {
                window?.subtitle = "Sampling \(name)\u{2026} \(s) s"
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            }
            window?.subtitle = "Saving the report\u{2026}"
        }
        Task { @MainActor in
            let outcome = await ProcessActions.sample(process)
            ticker.cancel()
            window?.subtitle = oldSubtitle
            switch outcome {
            case .saved(let url):
                onEvent?(.sampled)
                let alert = NSAlert.plain("Sampled \(name)",
                                          "The report is saved on this Mac only:\n\(url.path.abbreviatingHome)\n\nIt shows where \(name) spent its time. It can contain file names and paths, so check it before you share it.")
                alert.alertStyle = .informational
                alert.addButton(withTitle: "Reveal in Finder")
                alert.addButton(withTitle: thenForceQuit == nil ? "Done" : "Cancel")
                if thenForceQuit != nil {
                    let fq = alert.addButton(withTitle: "Force Quit \(name)")
                    fq.hasDestructiveAction = true
                }
                show(alert, window: window) { r in
                    if r == .alertFirstButtonReturn { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    if r == .alertThirdButtonReturn, let fq = thenForceQuit {
                        let result = fq()
                        report(result, what: "Force Quit", name: name, window: window)
                        done(result)
                        return
                    }
                    done(.done)
                }
            case .refused(let m):
                show(NSAlert.plain("Sample did not work", m), window: window); done(.refused(m))
            case .failed(let m):
                onEvent?(.failed("sample"))
                show(NSAlert.plain("Sample did not work", m), window: window); done(.failed(m))
            }
        }
    }

    // MARK: Quit & Reopen

    public static func relaunch(name: String, process: ProcessRecord, window: NSWindow?,
                                done: @escaping @MainActor (ActionResult) -> Void = { _ in }) {
        let v = ActionPolicy.verdict(relaunch: process)
        guard v.allowed else {
            show(NSAlert.plain("Cannot reopen \(name)", v.reason ?? "This is not allowed."), window: window)
            return
        }
        let alert = NSAlert.plain("Quit and reopen \(name)?", v.consequence ?? "")
        alert.addButton(withTitle: "Quit & Reopen")
        alert.addButton(withTitle: "Cancel")
        show(alert, window: window) { r in
            guard r == .alertFirstButtonReturn else { return }
            let oldSubtitle = window?.subtitle ?? ""
            window?.subtitle = "Reopening \(name)\u{2026}"
            Task { @MainActor in
                let result = await ProcessActions.relaunch(process)
                window?.subtitle = oldSubtitle
                if case .done = result { onEvent?(.relaunched) }
                report(result, what: "Quit & Reopen", name: name, window: window)
                done(result)
            }
        }
    }

    // MARK: Send Signal

    public static func signal(_ sig: UnixSignal, name: String, process: ProcessRecord, window: NSWindow?,
                              done: @escaping @MainActor (ActionResult) -> Void = { _ in }) {
        let v = ActionPolicy.verdict(signal: sig, for: process)
        guard v.allowed else {
            show(NSAlert.plain("Cannot send \(sig.rawValue) to \(name)", v.reason ?? "This is not allowed."), window: window)
            return
        }
        func send() {
            let result = ProcessActions.send(sig, to: process)
            if case .done = result { onEvent?(.signalled) }
            if case .done = result {} else { report(result, what: "Send \(sig.rawValue)", name: name, window: window) }
            done(result)
        }
        guard sig.needsConfirm else { send(); return }
        let alert = NSAlert.plain("Send \(sig.rawValue) to \(name)?", sig.explanation + "\n\nUnsaved work in \(name) may be lost.")
        alert.addButton(withTitle: "Send \(sig.rawValue)")
        alert.addButton(withTitle: "Cancel")
        show(alert, window: window) { r in if r == .alertFirstButtonReturn { send() } }
    }

    /// The Advanced submenu: one item per allowed signal, each with its one-line explanation as tooltip.
    public static func signalMenu(target: AnyObject, action: Selector, enabled: Bool, reason: String?) -> NSMenu {
        let m = NSMenu(title: "Send Signal")
        for s in UnixSignal.allCases {
            let it = NSMenuItem(title: "\(s.rawValue)  \u{2013}  \(s.explanation)", action: enabled ? action : nil, keyEquivalent: "")
            it.target = target
            it.representedObject = s.rawValue
            it.isEnabled = enabled
            it.toolTip = enabled ? s.explanation : reason
            m.addItem(it)
        }
        return m
    }

    // MARK: shared

    private static func report(_ result: ActionResult, what: String, name: String, window: NSWindow?) {
        switch result {
        case .done: return
        case .refused(let m): show(NSAlert.plain("\(what) did not work", m), window: window)
        case .failed(let m): onEvent?(.failed(what)); show(NSAlert.plain("\(what) did not work", m), window: window)
        }
    }

    private static func show(_ alert: NSAlert, window: NSWindow?, _ handler: (@MainActor (NSApplication.ModalResponse) -> Void)? = nil) {
        if let window {
            alert.beginSheetModal(for: window) { r in MainActor.assumeIsolated { handler?(r) } }
        } else {
            handler?(alert.runModal())
        }
    }
}

extension NSAlert {
    @MainActor
    static func plain(_ title: String, _ info: String) -> NSAlert {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        a.alertStyle = .warning
        return a
    }
}

private extension String {
    var abbreviatingHome: String { (self as NSString).abbreviatingWithTildeInPath }
}
