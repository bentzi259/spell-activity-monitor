import AppKit
import SpellCore
import SpellInsight

/// Ask-and-report flows for Sample, Quit & Reopen and Send Signal. The policy and the work live in SpellInsight
/// (ActionPolicy, ProcessActions); this only asks, shows progress and reports. Shared by the row menu, the inspector and the Process menu.
@MainActor
public enum ProcessActionUI {
    public enum Event: Sendable, Equatable { case sampled, relaunched, signalled, failed(String), claudeOpened, leftoversQuit }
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

    // MARK: Claude Code: Quit leftovers, Quit session

    /// The lines of the confirm sheet: one per program with its name, how long it has run and its memory. At most 12, then "and N more".
    public static func leftoverLines(_ items: [ClaudeLeftover]) -> [String] {
        var lines = items.prefix(12).map { "\u{2022} \($0.name) \u{2014} running \(ClaudeWords.age(TimeInterval($0.ageSec))) \u{00B7} \(IdentityFormat.bytes($0.bytes))\($0.reason == .orphan ? " \u{00B7} orphaned" : "")" }
        if items.count > 12 { lines.append("and \(items.count - 12) more") }
        return lines
    }

    /// Asks, then sends each listed program a polite stop (SIGTERM, the same as Quit), and says what happened. Only the user's own programs.
    /// `programs` are the records behind `items` (same order is not required: they are matched by pid).
    public static func quitLeftovers(sessionTitle: String, items: [ClaudeLeftover], programs: [ProcessRecord], window: NSWindow?,
                                     done: @escaping @MainActor (ActionResult) -> Void = { _ in }) {
        guard !items.isEmpty else { return }
        let total = items.reduce(UInt64(0)) { $0 + $1.bytes }
        let n = items.count
        let alert = NSAlert.plain("Quit \(n) leftover \(n == 1 ? "program" : "programs")?",
                                  "These started from \u{201C}\(sessionTitle)\u{201D} and are still running while it is not working. Quitting asks each one to stop; frees about \(IdentityFormat.bytes(total)). Some may be something you started on purpose, such as a dev server. Unsaved work in them is lost.")
        alert.alertStyle = .informational
        let lines = leftoverLines(items)
        let list = NSTextField(labelWithString: lines.joined(separator: "\n"))
        list.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        list.textColor = .secondaryLabelColor
        list.maximumNumberOfLines = lines.count
        list.lineBreakMode = .byTruncatingTail
        list.frame = NSRect(x: 0, y: 0, width: 380, height: CGFloat(lines.count) * 15 + 6)
        alert.accessoryView = list
        alert.addButton(withTitle: "Quit \(n == 1 ? "Program" : "Programs")")
        alert.addButton(withTitle: "Cancel")
        show(alert, window: window) { r in
            guard r == .alertFirstButtonReturn else { return }
            let wanted = Set(items.map(\.pid))
            let out = ProcessActions.quitLeftovers(programs.filter { wanted.contains($0.pid) })
            onEvent?(.leftoversQuit)
            show(NSAlert.plain("Quit leftovers", out.summary).withStyle(.informational), window: window)
            done(out.result)
        }
    }

    /// Quits a Claude Code session: its `claude` process. The conversation is saved and can be opened again with `claude --resume`.
    public static func quitSession(title: String, process: ProcessRecord, memory: UInt64, resumeKnown: Bool, window: NSWindow?,
                                   done: @escaping @MainActor (ActionResult) -> Void = { _ in }) {
        let v = ActionPolicy.allowed(for: process)
        guard v.canQuit else { show(NSAlert.plain("Cannot quit this session", v.reason ?? "This is not allowed."), window: window); return }
        let resume = resumeKnown ? " The conversation is saved and can be opened again with claude --resume." : " The conversation is saved."
        let alert = NSAlert.plain("Quit the session \u{201C}\(title)\u{201D}?",
                                  "It is asked to stop; this frees about \(IdentityFormat.bytes(memory)) with everything it started.\(resume)")
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Quit Session")
        alert.addButton(withTitle: "Cancel")
        show(alert, window: window) { r in
            guard r == .alertFirstButtonReturn else { return }
            let result = ProcessActions.quit(process)
            report(result, what: "Quit", name: title, window: window)
            done(result)
        }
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
    func withStyle(_ s: NSAlert.Style) -> NSAlert { alertStyle = s; return self }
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
