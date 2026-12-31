import Foundation
import AppKit
import SpellCore

/// What the user may do with one process or app, and why not.
public struct AllowedActions: Sendable, Equatable {
    public var canQuit: Bool
    public var canForceQuit: Bool
    /// Plain reason shown when an action is not allowed, e.g.
    /// "WindowServer draws your screen. Quitting it logs you out."
    public var reason: String?
    /// Plain consequence shown in the confirmation, e.g. "Unsaved work in this app is lost."
    public var consequence: String?
    /// True when the action runs only after macOS asks for the administrator password (shown with a lock).
    public var needsAdmin: Bool
    /// Loaded system launchd job of this process, when known (Restart service is offered only then).
    public var serviceLabel: String?
    public init(canQuit: Bool, canForceQuit: Bool, reason: String? = nil, consequence: String? = nil,
                needsAdmin: Bool = false, serviceLabel: String? = nil) {
        self.canQuit = canQuit; self.canForceQuit = canForceQuit; self.reason = reason; self.consequence = consequence
        self.needsAdmin = needsAdmin; self.serviceLabel = serviceLabel
    }
}

public enum ActionResult: Sendable, Equatable {
    case done
    case refused(String)
    case failed(String)
}

/// The guard in front of Quit / Force Quit. The app never kills other users' processes
/// (the root helper is read-only by design) and never kills critical macOS processes.
public enum ActionPolicy {
    public static let otherUserReason = "This process belongs to macOS or another user; the app never stops those."

    /// Names that are never allowed, with the plain reason.
    static let critical: [String: String] = [
        "WindowServer": "WindowServer draws your screen. Quitting it logs you out.",
        "loginwindow": "loginwindow runs your login session. Quitting it logs you out.",
        "launchd": "launchd starts and watches every other process. Quitting it would crash the Mac.",
        "kernel_task": "kernel_task is macOS itself (the kernel). It cannot be quit.",
    ]

    /// Folders whose programs macOS starts and restarts by itself.
    static let systemPrefixes = ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/"]

    /// Folders that hold user-facing apps even though they are under /System.
    static let systemAppPrefixes = ["/System/Applications/", "/System/Cryptexes/App/System/Applications/"]

    public static func allowed(for process: ProcessRecord, ownUID: UInt32 = getuid(), ownPID: Int32 = getpid()) -> AllowedActions {
        func refuse(_ why: String) -> AllowedActions { AllowedActions(canQuit: false, canForceQuit: false, reason: why) }

        if process.pid == ownPID {
            return refuse("This is Spell itself. Quit it with \u{2318}Q.")
        }
        if process.pid <= 1 || process.uid != ownUID {
            if let special = critical[process.name] { return refuse(special + " " + otherUserReason) }
            return refuse(otherUserReason)
        }
        if let special = critical[process.name] { return refuse(special) }

        let path = process.path
        if (process.name == "Finder" || process.name == "Dock"), path.hasPrefix("/System/") {
            return AllowedActions(canQuit: true, canForceQuit: true,
                                  consequence: "macOS restarts \(process.name) at once. Its windows and your desktop flicker, and nothing is freed.")
        }
        let inSystem = systemPrefixes.contains { path.hasPrefix($0) }
        let isApp = isMainAppExecutable(path)
        if inSystem && !(isApp && (systemAppPrefixes.contains { path.hasPrefix($0) } || isRegularGUIApp(pid: process.pid))) {
            return refuse("\(process.name) is part of macOS. macOS restarts it at once, so quitting it frees nothing.")
        }
        if isApp {
            return AllowedActions(canQuit: true, canForceQuit: true,
                                  consequence: "Quit asks the app to close and to save its work. Force Quit ends it at once and unsaved work is lost.")
        }
        if let app = enclosingAppName(path) {
            return AllowedActions(canQuit: true, canForceQuit: true,
                                  consequence: "This is a helper of \(app). Quitting it can crash a tab or window of \(app) and loses unsaved work in that part. Quit \(app) instead to close it cleanly.")
        }
        return AllowedActions(canQuit: true, canForceQuit: true,
                              consequence: "Quit sends the program a polite stop request. Force Quit ends it at once and anything it has not saved is lost.")
    }

    public static func allowed(for group: GroupRecord, ownUID: UInt32 = getuid(), ownPID: Int32 = getpid()) -> AllowedActions {
        switch group.kind {
        case .system:
            return AllowedActions(canQuit: false, canForceQuit: false,
                                  reason: "These are macOS processes. The app never stops them as a group; select one process to see whether it can be stopped.")
        case .other:
            return AllowedActions(canQuit: false, canForceQuit: false,
                                  reason: "This row mixes unrelated programs. Open it and choose one process.")
        case .app:
            guard let main = mainProcess(of: group) else {
                return AllowedActions(canQuit: false, canForceQuit: false, reason: "\(group.name) has no running main process to quit.")
            }
            var a = allowed(for: main, ownUID: ownUID, ownPID: ownPID)
            if a.canQuit {
                let helpers = group.processes.count - 1
                let extra = helpers > 0 ? " and its \(helpers) helper process\(helpers == 1 ? "" : "es")" : ""
                a.consequence = "Quits \(group.name)\(extra). Quit asks the app to save its work. Force Quit ends it at once and unsaved work is lost."
            }
            return a
        }
    }

    /// The app's main process: the executable in Contents/MacOS of the group's bundle; else the oldest process.
    public static func mainProcess(of group: GroupRecord) -> ProcessRecord? {
        if let b = group.bundlePath {
            let prefix = b + "/Contents/MacOS/"
            let mains = group.processes.filter { $0.path.hasPrefix(prefix) }
            if let m = mains.min(by: { ($0.startSec, $0.pid) < ($1.startSec, $1.pid) }) { return m }
        }
        let pids = Set(group.processes.map(\.pid))
        let roots = group.processes.filter { !pids.contains($0.ppid) }
        return (roots.isEmpty ? group.processes : roots).min(by: { ($0.startSec, $0.pid) < ($1.startSec, $1.pid) })
    }

    // MARK: helpers

    /// ".../X.app/Contents/MacOS/X" with exactly one .app in the path: the main executable of an app.
    static func isMainAppExecutable(_ path: String) -> Bool {
        path.components(separatedBy: ".app/").count == 2 && path.contains(".app/Contents/MacOS/")
    }

    static func enclosingAppName(_ path: String) -> String? {
        guard let r = path.range(of: ".app/") else { return nil }
        let head = path[..<r.lowerBound]
        return head.split(separator: "/").last.map(String.init)
    }

    static func isRegularGUIApp(pid: Int32) -> Bool {
        NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular
    }
}

/// Performs an allowed action. Re-checks the policy and the pid's start time first (pid reuse).
/// Never touches a process the policy does not allow.
public enum ProcessActions {
    /// Quit = polite (NSRunningApplication.terminate for apps, SIGTERM otherwise).
    @MainActor public static func quit(_ process: ProcessRecord) -> ActionResult { perform(process, force: false) }
    /// Force quit = forceTerminate for apps, SIGKILL otherwise.
    @MainActor public static func forceQuit(_ process: ProcessRecord) -> ActionResult { perform(process, force: true) }

    /// Group quit = quit the app's main process (the app then closes its own helpers).
    @MainActor public static func quit(_ group: GroupRecord) -> ActionResult {
        let a = ActionPolicy.allowed(for: group)
        guard a.canQuit, let main = ActionPolicy.mainProcess(of: group) else {
            return .refused(a.reason ?? "Not allowed.")
        }
        return perform(main, force: false)
    }

    @MainActor public static func forceQuit(_ group: GroupRecord) -> ActionResult {
        let a = ActionPolicy.allowed(for: group)
        guard a.canForceQuit, let main = ActionPolicy.mainProcess(of: group) else {
            return .refused(a.reason ?? "Not allowed.")
        }
        return perform(main, force: true)
    }

    /// Unix start time of a pid in seconds, nil when the pid does not exist.
    public static func startSeconds(pid: Int32) -> Int? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var ki = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &ki, &size, nil, 0) == 0, size > 0 else { return nil }
        return Int(ki.kp_proc.p_starttime.tv_sec)
    }

    @MainActor private static func perform(_ p: ProcessRecord, force: Bool) -> ActionResult {
        // 1. policy, again, at the moment of acting.
        let a = ActionPolicy.allowed(for: p)
        guard force ? a.canForceQuit : a.canQuit else { return .refused(a.reason ?? "Not allowed.") }
        // 2. the pid must still be the same process (pid reuse).
        guard let start = startSeconds(pid: p.pid) else { return .failed("\(p.name) has already ended.") }
        guard start == p.startSec else {
            return .refused("The process list is out of date: pid \(p.pid) now belongs to a different process. Nothing was stopped.")
        }
        // 3. act.
        if ActionPolicy.isMainAppExecutable(p.path), p.name != "Finder", p.name != "Dock",
           let app = NSRunningApplication(processIdentifier: p.pid), app.activationPolicy != .prohibited {
            let ok = force ? app.forceTerminate() : app.terminate()
            return ok ? .done : .failed("\(p.name) did not accept the request.")
        }
        if kill(p.pid, force ? SIGKILL : SIGTERM) == 0 { return .done }
        switch errno {
        case ESRCH: return .failed("\(p.name) has already ended.")
        case EPERM: return .failed("macOS did not allow stopping \(p.name).")
        default: return .failed("Could not stop \(p.name) (error \(errno)).")
        }
    }
}

// MARK: Sample, Quit & Reopen, Send Signal (additive; the Quit / Force Quit policy above is unchanged)

/// The other things the user may do with a process. Quit and Force Quit keep their own entry points above.
public enum ProcessAction: String, CaseIterable, Sendable {
    case sample, relaunch, signal
}

/// The answer of the policy for one action on one process.
public struct ActionVerdict: Sendable, Equatable {
    public var allowed: Bool
    /// Plain reason when not allowed.
    public var reason: String?
    /// Plain text for the confirm sheet or the tooltip.
    public var consequence: String?
    public init(allowed: Bool, reason: String? = nil, consequence: String? = nil) {
        self.allowed = allowed; self.reason = reason; self.consequence = consequence
    }
}

/// The Unix signals Spell offers under Advanced. No KILL and no STOP: Force Quit covers KILL, and a frozen process is not offered.
public enum UnixSignal: String, CaseIterable, Sendable {
    case hup = "HUP", int = "INT", usr1 = "USR1", usr2 = "USR2", term = "TERM"

    public var number: Int32 {
        switch self { case .hup: SIGHUP; case .int: SIGINT; case .usr1: SIGUSR1; case .usr2: SIGUSR2; case .term: SIGTERM }
    }
    /// One plain line.
    public var explanation: String {
        switch self {
        case .hup: "Asks the program to reload its settings. Some programs quit instead."
        case .int: "Same as pressing Control-C: asks a command-line program to stop what it is doing."
        case .usr1: "A custom nudge. What it does depends on the program, and some programs quit."
        case .usr2: "A second custom nudge. What it does depends on the program, and some programs quit."
        case .term: "Asks the program to quit. The program may ignore it or clean up first."
        }
    }
    /// HUP, INT and TERM can end the program, so they ask first.
    public var needsConfirm: Bool { self == .hup || self == .int || self == .term }
}

extension ActionPolicy {
    /// The .app folder of a main app executable ("/Applications/X.app/Contents/MacOS/X" -> "/Applications/X.app"); nil otherwise.
    public static func bundlePath(ofExecutable path: String) -> String? {
        guard isMainAppExecutable(path), let r = path.range(of: ".app/") else { return nil }
        return String(path[..<r.lowerBound]) + ".app"
    }

    /// Sample is read-only, so it is allowed on every process of this user except Spell itself (sampling oneself would stall the sample).
    public static func verdict(sample process: ProcessRecord, ownUID: UInt32 = getuid(), ownPID: Int32 = getpid()) -> ActionVerdict {
        if process.pid == ownPID { return ActionVerdict(allowed: false, reason: "This is Spell itself. It cannot sample itself.") }
        if process.pid <= 1 || process.uid != ownUID { return ActionVerdict(allowed: false, reason: otherUserReason) }
        return ActionVerdict(allowed: true, consequence: "Looks at what \(process.name) is doing for 3 seconds and saves a report on this Mac. Nothing is changed.")
    }

    /// Quit & Reopen: an app with a bundle, that Quit is allowed on. Finder and Dock are restarted by macOS already.
    public static func verdict(relaunch process: ProcessRecord, ownUID: UInt32 = getuid(), ownPID: Int32 = getpid()) -> ActionVerdict {
        let q = allowed(for: process, ownUID: ownUID, ownPID: ownPID)
        guard q.canQuit else { return ActionVerdict(allowed: false, reason: q.reason) }
        if process.name == "Finder" || process.name == "Dock" {
            return ActionVerdict(allowed: false, reason: "macOS restarts \(process.name) by itself. Use Quit instead.")
        }
        guard bundlePath(ofExecutable: process.path) != nil else {
            return ActionVerdict(allowed: false, reason: "Only apps can be reopened. \(process.name) is not an app.")
        }
        return ActionVerdict(allowed: true, consequence: "Asks \(process.name) to quit and save its work, waits up to 10 seconds, then opens it again. If it does not quit, Spell leaves it alone.")
    }

    /// Send Signal: the same refusals as Quit.
    public static func verdict(signal: UnixSignal, for process: ProcessRecord, ownUID: UInt32 = getuid(), ownPID: Int32 = getpid()) -> ActionVerdict {
        let q = allowed(for: process, ownUID: ownUID, ownPID: ownPID)
        guard q.canQuit else { return ActionVerdict(allowed: false, reason: q.reason) }
        return ActionVerdict(allowed: true, consequence: signal.explanation)
    }

    /// The same verdicts for an app group: they act on its main process.
    public static func verdict(_ action: ProcessAction, for group: GroupRecord, signal: UnixSignal = .term,
                               ownUID: UInt32 = getuid(), ownPID: Int32 = getpid()) -> ActionVerdict {
        let g = allowed(for: group, ownUID: ownUID, ownPID: ownPID)
        guard let main = mainProcess(of: group), group.kind == .app else { return ActionVerdict(allowed: false, reason: g.reason) }
        return verdict(action, for: main, signal: signal, ownUID: ownUID, ownPID: ownPID)
    }

    public static func verdict(_ action: ProcessAction, for process: ProcessRecord, signal: UnixSignal = .term,
                               ownUID: UInt32 = getuid(), ownPID: Int32 = getpid()) -> ActionVerdict {
        switch action {
        case .sample: verdict(sample: process, ownUID: ownUID, ownPID: ownPID)
        case .relaunch: verdict(relaunch: process, ownUID: ownUID, ownPID: ownPID)
        case .signal: verdict(signal: signal, for: process, ownUID: ownUID, ownPID: ownPID)
        }
    }
}

/// What a finished sample gives back.
public enum SampleOutcome: Sendable, Equatable {
    case saved(URL)
    case refused(String)
    case failed(String)
}

extension ProcessActions {
    /// ~/Library/Logs/Spell/Samples
    public static var samplesDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Spell/Samples", isDirectory: true)
    }

    /// File name "<name>-<yyyy-MM-dd-HHmmss>.txt" with anything but letters, digits, dot, dash and underscore replaced.
    static func sampleFileName(for name: String, date: Date = Date()) -> String {
        let safe = String(name.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0) ? Character($0) : "-" })
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd-HHmmss"
        return "\(safe.isEmpty ? "process" : safe)-\(f.string(from: date)).txt"
    }

    /// Runs /usr/bin/sample on an own-uid process and saves the report. Off the main thread; the caller shows the progress.
    public static func sample(_ p: ProcessRecord, seconds: Int = 3, directory: URL = samplesDirectory,
                              ownUID: UInt32 = getuid(), ownPID: Int32 = getpid()) async -> SampleOutcome {
        let v = ActionPolicy.verdict(sample: p, ownUID: ownUID, ownPID: ownPID)
        guard v.allowed else { return .refused(v.reason ?? "Not allowed.") }
        guard let start = startSeconds(pid: p.pid) else { return .failed("\(p.name) has already ended.") }
        guard start == p.startSec else {
            return .refused("The process list is out of date: pid \(p.pid) now belongs to a different process. Nothing was sampled.")
        }
        let file = directory.appendingPathComponent(sampleFileName(for: p.name))
        let pid = p.pid, name = p.name
        return await Task.detached(priority: .utility) { () -> SampleOutcome in
            do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
            catch { return .failed("Could not create the folder for the report.") }
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            task.arguments = [String(pid), String(seconds), "-file", file.path]
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            do { try task.run() } catch { return .failed("Could not start the sampling tool.") }
            task.waitUntilExit()
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
            if task.terminationStatus == 0, size > 0 {
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                return .saved(file)
            }
            try? FileManager.default.removeItem(at: file)
            return .failed("Could not sample \(name). It may have ended, or macOS did not allow it.")
        }.value
    }

    /// Sends one allow-listed signal. Policy and start time are checked again here.
    @MainActor public static func send(_ signal: UnixSignal, to p: ProcessRecord, ownUID: UInt32 = getuid(), ownPID: Int32 = getpid()) -> ActionResult {
        let v = ActionPolicy.verdict(signal: signal, for: p, ownUID: ownUID, ownPID: ownPID)
        guard v.allowed else { return .refused(v.reason ?? "Not allowed.") }
        guard let start = startSeconds(pid: p.pid) else { return .failed("\(p.name) has already ended.") }
        guard start == p.startSec else {
            return .refused("The process list is out of date: pid \(p.pid) now belongs to a different process. Nothing was sent.")
        }
        if kill(p.pid, signal.number) == 0 { return .done }
        switch errno {
        case ESRCH: return .failed("\(p.name) has already ended.")
        case EPERM: return .failed("macOS did not allow sending the signal to \(p.name).")
        default: return .failed("Could not send the signal to \(p.name) (error \(errno)).")
        }
    }

    @MainActor public static func send(_ signal: UnixSignal, to group: GroupRecord) -> ActionResult {
        let v = ActionPolicy.verdict(.signal, for: group, signal: signal)
        guard v.allowed, let main = ActionPolicy.mainProcess(of: group) else { return .refused(v.reason ?? "Not allowed.") }
        return send(signal, to: main)
    }

    /// Quit & Reopen. Asks the app to quit, waits up to `timeout` seconds, then opens it again. Never forces: if the app
    /// does not exit (for example it asks to save), says so and leaves it running.
    @MainActor public static func relaunch(_ p: ProcessRecord, timeout: TimeInterval = 10, ownUID: UInt32 = getuid(), ownPID: Int32 = getpid()) async -> ActionResult {
        let v = ActionPolicy.verdict(relaunch: p, ownUID: ownUID, ownPID: ownPID)
        guard v.allowed, let bundle = ActionPolicy.bundlePath(ofExecutable: p.path) else { return .refused(v.reason ?? "Not allowed.") }
        guard let start = startSeconds(pid: p.pid) else { return .failed("\(p.name) has already ended.") }
        guard start == p.startSec else {
            return .refused("The process list is out of date: pid \(p.pid) now belongs to a different process. Nothing was quit.")
        }
        guard let app = NSRunningApplication(processIdentifier: p.pid), app.terminate() else {
            return .failed("\(p.name) did not accept the request to quit.")
        }
        let exited = await waitUntil(timeout: timeout) { startSeconds(pid: p.pid) != start }
        guard exited else {
            return .failed("\(p.name) did not quit within \(Int(timeout)) seconds, so it was not reopened. It may be asking you to save. Spell does not force it.")
        }
        let cfg = NSWorkspace.OpenConfiguration()
        do { _ = try await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: bundle), configuration: cfg); return .done }
        catch { return .failed("\(p.name) quit but could not be reopened.") }
    }

    @MainActor public static func relaunch(_ g: GroupRecord, timeout: TimeInterval = 10) async -> ActionResult {
        let v = ActionPolicy.verdict(.relaunch, for: g)
        guard v.allowed, let main = ActionPolicy.mainProcess(of: g) else { return .refused(v.reason ?? "Not allowed.") }
        return await relaunch(main, timeout: timeout)
    }

    /// Polls `condition` every 0.1 s until it is true or the time is up.
    @MainActor static func waitUntil(timeout: TimeInterval, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return condition()
    }
}

// MARK: Claude Code leftovers

/// The outcome of "Quit leftovers": how many programs were asked to stop and what could not be.
public struct LeftoversOutcome: Sendable, Equatable {
    public var asked = 0
    public var alreadyEnded = 0
    public var refused: [String] = []
    public var failed: [String] = []
    /// One plain sentence for the result line.
    public var summary: String {
        var parts = ["Asked \(asked) \(asked == 1 ? "program" : "programs") to quit."]
        if alreadyEnded > 0 { parts.append("\(alreadyEnded) had already ended.") }
        if !refused.isEmpty { parts.append("Not allowed: " + refused.joined(separator: ", ") + ".") }
        if !failed.isEmpty { parts.append("Could not stop: " + failed.joined(separator: ", ") + ".") }
        parts.append("The list updates in a moment.")
        return parts.joined(separator: " ")
    }
    public var result: ActionResult { asked > 0 || (refused.isEmpty && failed.isEmpty) ? .done : .failed(summary) }
}

extension ProcessActions {
    /// Sends SIGTERM (a polite stop, the same as Quit) to the programs of a session's leftovers. Only the user's own programs: each one goes through
    /// the Quit policy and the pid-reuse check on its own, so a program that ended or whose pid was reused is never touched.
    @MainActor public static func quitLeftovers(_ programs: [ProcessRecord], ownUID: UInt32 = getuid()) -> LeftoversOutcome {
        var out = LeftoversOutcome()
        for p in programs {
            guard p.uid == ownUID else { out.refused.append(p.name); continue }
            switch quit(p) {
            case .done: out.asked += 1
            case .refused(let m): if m.contains("different process") || m.contains("out of date") { out.alreadyEnded += 1 } else { out.refused.append(p.name) }
            case .failed(let m): if m.contains("already ended") { out.alreadyEnded += 1 } else { out.failed.append(p.name) }
            }
        }
        return out
    }
}
