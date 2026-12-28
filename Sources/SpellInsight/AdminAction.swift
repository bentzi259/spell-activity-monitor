import Foundation
import SpellCore
import SpellShared

// Actions on processes that belong to root or another user.
//
// The root helper stays read-only. These actions do not go through it. Each one asks macOS for the administrator
// password (the system's own dialog, one action at a time) and then runs ONE fixed command from the list below:
//   Quit        /bin/kill -15 <pid>
//   Force Quit  /bin/kill -9 <pid>
//   Restart     /bin/launchctl kickstart -k system/<label>
// The command text is built only from an Int32 pid, an Int start time, a signal from a closed enum ({15, 9}) and a
// launchd label that matches ^[A-Za-z0-9._-]{1,200}$ and that `launchctl print system/<label>` (unprivileged) showed
// running as that pid. No process name, path or other text ever enters the shell string.

/// What the admin actions allow for one process, and why not.
public struct AdminAllowed: Sendable, Equatable {
    public var canQuit: Bool
    public var canForceQuit: Bool
    /// Set only when the process maps to a loaded system launchd job (Restart service is then allowed).
    public var serviceLabel: String?
    public var reason: String?
    public var consequence: String?
    public var canRestartService: Bool { serviceLabel != nil }
    public var isAllowed: Bool { canQuit || canForceQuit }
    public init(canQuit: Bool, canForceQuit: Bool, serviceLabel: String? = nil, reason: String? = nil, consequence: String? = nil) {
        self.canQuit = canQuit; self.canForceQuit = canForceQuit; self.serviceLabel = serviceLabel
        self.reason = reason; self.consequence = consequence
    }
}

public enum AdminOutcome: Sendable, Equatable {
    case done
    /// The user closed the password dialog. Not an error: nothing to show.
    case cancelled
    case refused(String)
    case failed(String)
}

/// The two signals the admin path can send. A closed enum, so no other number can reach the command.
public enum AdminSignal: Int32, Sendable { case term = 15, kill = 9 }

extension ActionPolicy {
    /// Folders of SIP-protected or macOS-owned programs: never offered, even with a password.
    static let adminRefusedPrefixes = ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/bin/", "/usr/bin/", "/private/var/db/"]

    /// True for Spell's own root helper (never offered, so Spell cannot be blinded by its own action).
    static func isSpellHelper(_ p: ProcessRecord) -> Bool {
        p.name == "SpellHelper" || p.name.hasPrefix(SpellIDs.helperLabel) || p.path.contains("SpellHelper")
            || p.path.contains(SpellIDs.helperLabel) || p.path.hasSuffix("/Spell.app/Contents/MacOS/Spell")
            || isLegacyLucidProcess(p)
    }

    /// The old name of this app and its helper. Legacy name, remove after 0.11.
    static func isLegacyLucidProcess(_ p: ProcessRecord) -> Bool {
        p.name == "LucidHelper" || p.name.hasPrefix("io.github.bentzi259.lucid.") || p.path.contains("LucidHelper")
            || p.path.contains("io.github.bentzi259.lucid.") || p.path.hasSuffix("/Lucid.app/Contents/MacOS/Lucid")
    }

    /// What the admin actions allow for a process that belongs to root or another user. For the user's own processes
    /// it allows nothing: those use the normal Quit / Force Quit.
    public static func admin(for p: ProcessRecord, serviceLabel: String? = nil,
                             ownUID: UInt32 = getuid(), ownPID: Int32 = getpid()) -> AdminAllowed {
        func refuse(_ why: String) -> AdminAllowed { AdminAllowed(canQuit: false, canForceQuit: false, reason: why) }
        if p.pid == ownPID { return refuse("This is Spell itself. Quit it with \u{2318}Q.") }
        if p.uid == ownUID { return refuse("This process is yours. Use the normal Quit.") }
        if p.pid <= 1 { return refuse(otherUserReason) }
        if let special = critical[p.name] { return refuse(special + " " + otherUserReason) }
        if isSpellHelper(p) { return refuse("This is Spell's own helper. Turn it off in Settings \u{203A} Helper.") }
        if p.path.isEmpty { return refuse("\(p.name) is part of macOS, or its file is not known. Spell does not stop it.") }
        if adminRefusedPrefixes.contains(where: { p.path.hasPrefix($0) }) {
            return refuse("\(p.name) is part of macOS. macOS restarts it at once, so stopping it frees nothing.")
        }
        let label = serviceLabel.flatMap { AdminCommand.isValidLabel($0) ? $0 : nil }
        return AdminAllowed(canQuit: true, canForceQuit: true, serviceLabel: label,
                            consequence: "macOS will ask for your password. \(p.name) belongs to the system; it may restart by itself.")
    }

    /// The normal policy, extended: when the process is root's or another user's and an admin action is allowed,
    /// the result says so (`needsAdmin`, shown with a lock). Looks up the launchd label only in that case.
    public static func allowedWithAdmin(for p: ProcessRecord, services: SystemServices = .shared,
                                        ownUID: UInt32 = getuid(), ownPID: Int32 = getpid()) -> AllowedActions {
        let base = allowed(for: p, ownUID: ownUID, ownPID: ownPID)
        guard !base.canQuit, p.uid != ownUID, p.pid != ownPID else { return base }
        let first = admin(for: p, ownUID: ownUID, ownPID: ownPID)
        guard first.isAllowed else { return base }
        let a = admin(for: p, serviceLabel: services.label(forPid: p.pid), ownUID: ownUID, ownPID: ownPID)
        return AllowedActions(canQuit: a.canQuit, canForceQuit: a.canForceQuit, reason: nil, consequence: a.consequence,
                              needsAdmin: true, serviceLabel: a.serviceLabel)
    }
}

/// The only place the shell text is made. Every function returns nil instead of building anything doubtful.
public enum AdminCommand {
    /// Exit status of the privileged shell when the process is no longer the one the user chose.
    public static let changedStatus: Int32 = 75

    public static func isValidLabel(_ s: String) -> Bool {
        guard (1...200).contains(s.utf8.count) else { return false }
        return s.unicodeScalars.allSatisfy { c in
            (c.value >= 0x30 && c.value <= 0x39) || (c.value >= 0x41 && c.value <= 0x5A) || (c.value >= 0x61 && c.value <= 0x7A)
                || c == "." || c == "_" || c == "-"
        }
    }

    /// Same process? The start time of `pid` must equal `startSec`, checked by the privileged shell itself.
    private static func sameProcess(_ pid: Int32, _ startSec: Int) -> String {
        "[ \"$(/bin/date -r \(startSec) '+%a %b %e %T %Y')\" = \"$(/bin/ps -o lstart= -p \(pid) | /usr/bin/sed 's/ *$//')\" ] || exit \(changedStatus)"
    }

    public static func signal(pid: Int32, startSec: Int, signal: AdminSignal) -> String? {
        guard pid > 1, startSec > 0 else { return nil }
        return "\(sameProcess(pid, startSec)); /bin/kill -\(signal.rawValue) \(pid)"
    }

    public static func restart(pid: Int32, startSec: Int, label: String) -> String? {
        guard pid > 1, startSec > 0, isValidLabel(label) else { return nil }
        return "\(sameProcess(pid, startSec)); "
            + "/bin/launchctl print system/\(label) | /usr/bin/grep -Eq '^[[:space:]]pid = \(pid)$' || exit \(changedStatus); "
            + "/bin/launchctl kickstart -k system/\(label)"
    }
}

/// Reads the system launchd domain without privileges (`launchctl print system` is readable by any user).
public final class SystemServices: @unchecked Sendable {
    public static let shared = SystemServices()
    private let lock = NSLock()
    private var cache: (at: Date, map: [Int32: String])?
    private let ttl: TimeInterval = 15

    public init() {}

    /// The label of the loaded system job whose process is `pid`, confirmed by `launchctl print system/<label>`.
    public func label(forPid pid: Int32) -> String? {
        guard pid > 1, let label = table()[pid], AdminCommand.isValidLabel(label) else { return nil }
        return Self.confirmedPid(label: label) == pid ? label : nil
    }

    private func table() -> [Int32: String] {
        lock.lock(); defer { lock.unlock() }
        if let c = cache, Date().timeIntervalSince(c.at) < ttl { return c.map }
        let map = Self.parseServices(Self.launchctl(["print", "system"]) ?? "")
        cache = (Date(), map)
        return map
    }

    /// "services = {" block: lines "   <pid or 0>  <status or ->  <label>".
    static func parseServices(_ text: String) -> [Int32: String] {
        var map: [Int32: String] = [:]
        var inBlock = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if !inBlock { if t == "services = {" { inBlock = true }; continue }
            if t == "}" { break }
            let f = t.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard f.count == 3, let pid = Int32(f[0]), pid > 1 else { continue }
            map[pid] = String(f[2])
        }
        return map
    }

    /// The pid that `launchctl print system/<label>` reports (the first `pid = N` at one tab of indent), if running.
    public static func confirmedPid(label: String) -> Int32? {
        guard AdminCommand.isValidLabel(label), let out = launchctl(["print", "system/\(label)"]) else { return nil }
        return parsePid(out)
    }

    static func parsePid(_ text: String) -> Int32? {
        for line in text.split(separator: "\n") where line.hasPrefix("\tpid = ") {
            return Int32(line.dropFirst("\tpid = ".count).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    private static func launchctl(_ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
    }
}

/// Runs one privileged shell command after macOS asks for the password. Injected in tests: no test ever prompts.
public protocol AdminRunner: Sendable {
    func run(command: String, prompt: String) async -> AdminRunResult
}

public enum AdminRunResult: Sendable, Equatable {
    case ok
    case cancelled
    /// Exit status of the command (or nil when osascript itself failed) and a short plain note.
    case failed(status: Int32?, note: String)
}

/// `osascript` with `do shell script ... with administrator privileges`: the system's own password dialog.
/// The command and the dialog text travel as arguments (argv), never inside AppleScript source, so no quoting is involved.
public struct OsascriptAdminRunner: AdminRunner {
    public init() {}

    public func run(command: String, prompt: String) async -> AdminRunResult {
        await withCheckedContinuation { (cont: CheckedContinuation<AdminRunResult, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { cont.resume(returning: Self.runBlocking(command: command, prompt: prompt)) }
        }
    }

    static func arguments(command: String, prompt: String) -> [String] {
        ["-e", "on run argv",
         "-e", "do shell script (item 1 of argv) with prompt (item 2 of argv) with administrator privileges",
         "-e", "end run",
         command, prompt]
    }

    static func classify(status: Int32, stderr: String) -> AdminRunResult {
        if status == 0 { return .ok }
        if stderr.contains("(-128)") { return .cancelled }   // "User canceled."
        if stderr.contains("(\(AdminCommand.changedStatus))") { return .failed(status: AdminCommand.changedStatus, note: "changed") }
        return .failed(status: status, note: "macOS did not allow it, or the password was wrong.")
    }

    static func runBlocking(command: String, prompt: String) -> AdminRunResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = arguments(command: command, prompt: prompt)
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        do { try p.run() } catch { return .failed(status: nil, note: "Could not ask macOS for your password.") }
        let data = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return classify(status: p.terminationStatus, stderr: String(decoding: data, as: UTF8.self))
    }
}

/// Performs an allowed admin action. Re-checks the policy, the label and the start time before asking for the password.
public enum AdminActions {
    /// Plain text for the password dialog. Name only for display (it travels as an argument, never in the command).
    static func prompt(_ verb: String, _ name: String) -> String {
        let clean = String(name.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }.prefix(60))
        return "Spell wants to \(verb) \(clean)."
    }

    public static func quit(_ p: ProcessRecord, force: Bool, runner: AdminRunner = OsascriptAdminRunner(),
                            ownUID: UInt32 = getuid(), ownPID: Int32 = getpid(),
                            startSeconds: (Int32) -> Int? = ProcessActions.startSeconds(pid:)) async -> AdminOutcome {
        let a = ActionPolicy.admin(for: p, ownUID: ownUID, ownPID: ownPID)
        guard force ? a.canForceQuit : a.canQuit else { return .refused(a.reason ?? "Not allowed.") }
        if let r = checkStart(p, startSeconds) { return r }
        guard let cmd = AdminCommand.signal(pid: p.pid, startSec: p.startSec, signal: force ? .kill : .term) else {
            return .refused("Not allowed.")
        }
        return await finish(runner.run(command: cmd, prompt: prompt(force ? "force quit" : "quit", p.name)), p)
    }

    /// `label` must be one `SystemServices.confirmedPid` returned this pid for. `confirm` is injectable for tests.
    public static func restartService(_ p: ProcessRecord, label: String, runner: AdminRunner = OsascriptAdminRunner(),
                                      ownUID: UInt32 = getuid(), ownPID: Int32 = getpid(),
                                      startSeconds: (Int32) -> Int? = ProcessActions.startSeconds(pid:),
                                      confirm: (String) -> Int32? = SystemServices.confirmedPid(label:)) async -> AdminOutcome {
        guard AdminCommand.isValidLabel(label) else { return .refused("That service name is not valid. Nothing was changed.") }
        let a = ActionPolicy.admin(for: p, serviceLabel: label, ownUID: ownUID, ownPID: ownPID)
        guard a.canRestartService else { return .refused(a.reason ?? "Not allowed.") }
        if let r = checkStart(p, startSeconds) { return r }
        guard confirm(label) == p.pid else {
            return .refused("\(p.name) is no longer that service. Nothing was changed.")
        }
        guard let cmd = AdminCommand.restart(pid: p.pid, startSec: p.startSec, label: label) else { return .refused("Not allowed.") }
        return await finish(runner.run(command: cmd, prompt: prompt("restart the service of", p.name)), p)
    }

    private static func checkStart(_ p: ProcessRecord, _ startSeconds: (Int32) -> Int?) -> AdminOutcome? {
        guard let start = startSeconds(p.pid) else { return .failed("\(p.name) has already ended.") }
        guard start == p.startSec else {
            return .refused("The process list is out of date: pid \(p.pid) now belongs to a different process. Nothing was stopped.")
        }
        return nil
    }

    private static func finish(_ r: AdminRunResult, _ p: ProcessRecord) -> AdminOutcome {
        switch r {
        case .ok: return .done
        case .cancelled: return .cancelled
        case .failed(let status, let note):
            if status == AdminCommand.changedStatus {
                return .refused("\(p.name) changed while the password dialog was open. Nothing was stopped.")
            }
            return .failed(note)
        }
    }
}
