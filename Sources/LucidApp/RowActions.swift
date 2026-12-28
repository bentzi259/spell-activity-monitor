import LucidShared
import AppKit
import LucidCore
import LucidInsight
import LucidPanels

/// What a table row stands for, looked up in the latest snapshot by id.
enum RowTarget {
    case group(GroupRecord)
    case process(ProcessRecord)

    @MainActor
    static func find(_ id: String, in snap: Snapshot?) -> RowTarget? {
        guard let snap else { return nil }
        for g in snap.groups {
            if g.id == id { return .group(g) }
            if let p = g.processes.first(where: { $0.id == id }) { return .process(p) }
        }
        return nil
    }

    var name: String {
        switch self { case .group(let g): return g.name; case .process(let p): return p.name }
    }
    var allowed: AllowedActions {
        switch self {
        case .group(let g): return ActionPolicy.allowed(for: g)
        case .process(let p): return ActionPolicy.allowedWithAdmin(for: p)
        }
    }
    /// A file the user can reveal: the app bundle for a group, the executable for a process.
    var filePath: String? {
        switch self {
        case .group(let g): return g.bundlePath ?? g.processes.first(where: { !$0.path.isEmpty })?.path
        case .process(let p): return p.path.isEmpty ? nil : p.path
        }
    }
    /// The process the action acts on: the process itself, or an app's main process.
    var actingProcess: ProcessRecord? {
        switch self {
        case .group(let g): return g.kind == .app ? ActionPolicy.mainProcess(of: g) : nil
        case .process(let p): return p
        }
    }
    func verdict(_ action: ProcessAction, signal: UnixSignal = .term) -> ActionVerdict {
        switch self {
        case .group(let g): return ActionPolicy.verdict(action, for: g, signal: signal)
        case .process(let p): return ActionPolicy.verdict(action, for: p, signal: signal)
        }
    }
    var pidText: String? {
        if case .process(let p) = self { return String(p.pid) }
        return nil
    }
}

/// Confirmation + execution of Quit / Force Quit. The policy lives in LucidInsight; this only asks and reports.
@MainActor
enum RowActions {
    static func run(_ target: RowTarget, force: Bool, window: NSWindow?, done: @escaping @MainActor (ActionResult) -> Void) {
        let allowed = target.allowed
        let ok = force ? allowed.canForceQuit : allowed.canQuit
        guard ok else {
            show(NSAlert.make("Cannot \(force ? "force quit" : "quit") \(target.name)", allowed.reason ?? "This is not allowed."), window: window)
            return
        }
        if allowed.needsAdmin, case .process(let p) = target {
            runAdmin(p, kind: force ? .forceQuit : .quit, allowed: allowed, window: window, done: done)
            return
        }
        let alert = NSAlert.make(
            force ? "Force quit \(target.name)?" : "Quit \(target.name)?",
            allowed.consequence ?? (force ? "The app stops at once. Unsaved work is lost." : "The app is asked to close."))
        alert.addButton(withTitle: force ? "Force Quit" : "Quit")
        alert.addButton(withTitle: "Cancel")
        if force {
            // Return must not kill an app: Cancel is the default button of a force quit.
            alert.buttons[0].hasDestructiveAction = true
            alert.buttons[0].keyEquivalent = ""
            alert.buttons[1].keyEquivalent = "\r"
        }
        show(alert, window: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            let result = execute(target, force: force)
            TelemetryController.shared.feature(force ? .processForceQuit : .processQuit)
            if case .failed = result { LucidLog.warning(.processActionFailed, in: .app, "\(force ? "force quit" : "quit")") }
            if case .done = result {} else {
                let msg: String
                switch result {
                case .refused(let m), .failed(let m): msg = m
                case .done: msg = ""
                }
                show(NSAlert.make("\(force ? "Force quit" : "Quit") did not work", msg), window: window)
            }
            done(result)
        }
    }

    static func sample(_ target: RowTarget, thenForceQuit: Bool, window: NSWindow?) {
        guard let p = target.actingProcess else { return }
        var force: (@MainActor () -> ActionResult)?
        if thenForceQuit { force = { execute(target, force: true) } }
        ProcessActionUI.sample(name: target.name, process: p, window: window, thenForceQuit: force)
    }
    static func relaunch(_ target: RowTarget, window: NSWindow?) {
        guard let p = target.actingProcess else { return }
        ProcessActionUI.relaunch(name: target.name, process: p, window: window)
    }
    static func signal(_ sig: UnixSignal, _ target: RowTarget, window: NSWindow?) {
        guard let p = target.actingProcess else { return }
        ProcessActionUI.signal(sig, name: target.name, process: p, window: window)
    }

    enum AdminKind { case quit, forceQuit, restartService }

    /// Restart the system service of a process (only when its launchd job is known).
    static func restartService(_ target: RowTarget, window: NSWindow?, done: @escaping @MainActor (ActionResult) -> Void) {
        guard case .process(let p) = target, let label = target.allowed.serviceLabel else { return }
        runAdmin(p, kind: .restartService, allowed: target.allowed, label: label, window: window, done: done)
    }

    /// Admin actions: confirm (Force Quit and Restart default to Cancel), then macOS asks for the password.
    /// A closed password dialog is a no-op: no message.
    private static func runAdmin(_ p: ProcessRecord, kind: AdminKind, allowed: AllowedActions, label: String? = nil, window: NSWindow?,
                                 done: @escaping @MainActor (ActionResult) -> Void) {
        let title: String, button: String, destructive: Bool
        switch kind {
        case .quit: title = "Quit \(p.name)?"; button = "Quit"; destructive = false
        case .forceQuit: title = "Force quit \(p.name)?"; button = "Force Quit"; destructive = true
        case .restartService: title = "Restart the service of \(p.name)?"; button = "Restart"; destructive = true
        }
        var info = allowed.consequence ?? "macOS will ask for your password."
        if kind == .forceQuit { info += " It stops at once and cannot clean up." }
        if kind == .restartService { info += " Whatever it is doing is interrupted." }
        let alert = NSAlert.make(title, info)
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "Needs your password")
        alert.buttons[0].imagePosition = .imageLeading
        if destructive {
            alert.buttons[0].hasDestructiveAction = true
            alert.buttons[0].keyEquivalent = ""
            alert.buttons[1].keyEquivalent = "\r"
        }
        show(alert, window: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            Task { @MainActor in
                let outcome: AdminOutcome
                switch kind {
                case .quit: outcome = await AdminActions.quit(p, force: false)
                case .forceQuit: outcome = await AdminActions.quit(p, force: true)
                case .restartService: outcome = await AdminActions.restartService(p, label: label ?? "")
                }
                let what = kind == .restartService ? "service restart" : (kind == .forceQuit ? "admin force quit" : "admin quit")
                switch outcome {
                case .cancelled:
                    done(.done)   // password dialog closed: nothing happened, nothing to say
                    return
                case .done:
                    TelemetryController.shared.feature(kind == .restartService ? .serviceRestart : (kind == .forceQuit ? .adminForceQuit : .adminQuit))
                    done(.done)
                case .refused(let m):
                    show(NSAlert.make("\(what.capitalized) did not run", m), window: window)
                    done(.refused(m))
                case .failed(let m):
                    LucidLog.warning(.processActionFailed, in: .app, what)
                    show(NSAlert.make("\(what.capitalized) did not work", m), window: window)
                    done(.failed(m))
                }
            }
        }
    }

    private static func execute(_ target: RowTarget, force: Bool) -> ActionResult {
        switch target {
        case .process(let p):
            return force ? ProcessActions.forceQuit(p) : ProcessActions.quit(p)
        case .group(let g):
            if !force { return ProcessActions.quit(g) }
            // Force quit of an app = force quit of each of its processes the policy allows.
            // A helper that ended by itself (its main process was killed first) is not a failure.
            var last: ActionResult = .refused("No process of \(g.name) may be force quit.")
            for p in g.processes where ActionPolicy.allowed(for: p).canForceQuit {
                guard isAlive(p.pid) else { last = .done; continue }
                let r = ProcessActions.forceQuit(p)
                if case .failed = r, isAlive(p.pid) { return r }
                last = isAlive(p.pid) ? r : .done
            }
            return last
        }
    }

    /// kill(pid, 0) only checks that the process exists.
    private static func isAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno != ESRCH }

    private static func show(_ alert: NSAlert, window: NSWindow?, _ handler: (@MainActor (NSApplication.ModalResponse) -> Void)? = nil) {
        if let window {
            alert.beginSheetModal(for: window) { r in MainActor.assumeIsolated { handler?(r) } }
        } else {
            let r = alert.runModal()
            handler?(r)
        }
    }

    static func reveal(_ target: RowTarget) {
        guard let p = target.filePath else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

extension NSAlert {
    @MainActor
    static func make(_ title: String, _ info: String) -> NSAlert {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        a.alertStyle = .warning
        return a
    }
}
