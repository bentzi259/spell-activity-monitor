import Foundation
import AppKit
import SpellCore

/// "Don't start at login" for the user's own launch agents (the gui/<uid> domain). No password: launchd lets a user
/// disable and stop their own agents. Everything runs through argument arrays (never a shell string).

public struct LaunchctlResult: Sendable, Equatable {
    public var status: Int32
    public var output: String
    public init(status: Int32, output: String) { self.status = status; self.output = output }
}

/// Runs /bin/launchctl with exactly these arguments. Injected in tests.
public protocol LaunchctlRunning: Sendable {
    func run(_ arguments: [String]) -> LaunchctlResult
}

public struct SystemLaunchctl: LaunchctlRunning {
    public init() {}
    public func run(_ arguments: [String]) -> LaunchctlResult {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = arguments
        p.standardOutput = out
        p.standardError = out
        do { try p.run() } catch { return LaunchctlResult(status: -1, output: "\(error)") }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return LaunchctlResult(status: p.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }
}

/// One user launch agent as Spell knows it.
public struct LoginAgent: Sendable, Equatable {
    public var label: String
    public var plistPath: String
    /// The app that installed it, in plain words ("Google", "Dropbox").
    public var app: String
    public init(label: String, plistPath: String, app: String) { self.label = label; self.plistPath = plistPath; self.app = app }
}

/// A launch agent Spell turned off. Only labels and paths are stored.
public struct TurnedOffAgent: Codable, Sendable, Equatable {
    public var label: String
    public var plistPath: String
    public var app: String
    public var date: Date
    /// Set when a later check found the agent enabled or loaded again.
    public var turnedBackOn: Bool
    /// Disabled, but it could not be stopped right away: still loaded until the next restart, so being loaded means nothing.
    public var stopPending: Bool?
    public init(label: String, plistPath: String, app: String, date: Date, turnedBackOn: Bool = false, stopPending: Bool? = nil) {
        self.label = label; self.plistPath = plistPath; self.app = app; self.date = date; self.turnedBackOn = turnedBackOn
        self.stopPending = stopPending
    }
}

public enum LoginAgentPolicy {
    /// Spell's own jobs are never offered.
    static let ownLabels: Set<String> = ["io.github.bentzi259.spell", "io.github.bentzi259.spell.roothelper", "io.github.bentzi259.spell.helper",
        // legacy name, remove after 0.11
        "io.github.bentzi259.lucid", "io.github.bentzi259.lucid.roothelper", "io.github.bentzi259.lucid.helper"]

    public static func isValid(label: String) -> Bool {
        guard (1...200).contains(label.utf8.count) else { return false }
        return label.utf8.allSatisfy { c in
            (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x2E || c == 0x5F || c == 0x2D
        }
    }

    /// nil = allowed. Otherwise the plain reason.
    public static func refusal(label: String, plistPath: String, home: String = NSHomeDirectory()) -> String? {
        guard isValid(label: label) else { return "This job has a name Spell cannot pass to macOS safely." }
        if label.lowercased().hasPrefix("com.apple.") { return "This is part of macOS. Spell never turns off Apple's own background jobs." }
        if ownLabels.contains(label) || plistPath.contains("/Spell.app/") || plistPath.contains("/Lucid.app/") /* legacy name, remove after 0.11 */ { return "This is Spell itself." }
        let p = (plistPath as NSString).standardizingPath
        if p.hasPrefix("/System/") || p.hasPrefix("/usr/") || p.hasPrefix("/bin/") || p.hasPrefix("/sbin/") {
            return "This job is inside the protected part of macOS. It cannot be changed."
        }
        guard p.hasPrefix(home + "/Library/LaunchAgents/") || p.hasPrefix("/Library/LaunchAgents/"), p.hasSuffix(".plist") else {
            return "Spell only changes background agents in the LaunchAgents folders."
        }
        return nil
    }
}

public enum LoginAgentControl {
    /// Set by the app: telemetry feature events and failure logging. Never carries a label.
    nonisolated(unsafe) public static var onTurnedOff: (@Sendable () -> Void)?
    nonisolated(unsafe) public static var onTurnedOn: (@Sendable () -> Void)?
    nonisolated(unsafe) public static var onFailure: (@Sendable (String) -> Void)?

    public static func domain(uid: UInt32 = getuid()) -> String { "gui/\(uid)" }

    /// The exact argument arrays.
    public static func disableArgs(label: String, uid: UInt32 = getuid()) -> [String] { ["disable", "\(domain(uid: uid))/\(label)"] }
    public static func bootoutArgs(label: String, uid: UInt32 = getuid()) -> [String] { ["bootout", "\(domain(uid: uid))/\(label)"] }
    public static func enableArgs(label: String, uid: UInt32 = getuid()) -> [String] { ["enable", "\(domain(uid: uid))/\(label)"] }
    public static func bootstrapArgs(plistPath: String, uid: UInt32 = getuid()) -> [String] { ["bootstrap", domain(uid: uid), plistPath] }

    /// Turns the agent off for good: disable (survives restarts), then stop it now. nil = done, else the plain failure.
    @discardableResult
    public static func turnOff(_ agent: LoginAgent, store: TurnedOffStore = .shared, runner: LaunchctlRunning = SystemLaunchctl(),
                               uid: UInt32 = getuid(), now: Date = Date(), home: String = NSHomeDirectory()) -> String? {
        if let why = LoginAgentPolicy.refusal(label: agent.label, plistPath: agent.plistPath, home: home) { return why }
        let d = runner.run(disableArgs(label: agent.label, uid: uid))
        guard d.status == 0 else { onFailure?("disable"); return "macOS did not accept the change (launchctl disable, code \(d.status))." }
        let b = runner.run(bootoutArgs(label: agent.label, uid: uid))
        // Already not loaded (3 = no such process, 113 = could not find service) still counts: it is off.
        let notLoaded = [3, 113].contains(b.status) || b.output.contains("No such process") || b.output.contains("Could not find")
        if b.status != 0 && !notLoaded {
            onFailure?("bootout")
            store.add(TurnedOffAgent(label: agent.label, plistPath: agent.plistPath, app: agent.app, date: now, stopPending: true))
            return "It will not start at login now, but it could not be stopped right away (code \(b.status)). It stops at the next restart."
        }
        store.add(TurnedOffAgent(label: agent.label, plistPath: agent.plistPath, app: agent.app, date: now))
        onTurnedOff?()
        return nil
    }

    /// Undo: enable + load again. nil = done.
    @discardableResult
    public static func turnOn(_ entry: TurnedOffAgent, store: TurnedOffStore = .shared, runner: LaunchctlRunning = SystemLaunchctl(),
                              uid: UInt32 = getuid(), home: String = NSHomeDirectory()) -> String? {
        if let why = LoginAgentPolicy.refusal(label: entry.label, plistPath: entry.plistPath, home: home) { return why }
        let e = runner.run(enableArgs(label: entry.label, uid: uid))
        guard e.status == 0 else { onFailure?("enable"); return "macOS did not accept the change (launchctl enable, code \(e.status))." }
        let b = runner.run(bootstrapArgs(plistPath: entry.plistPath, uid: uid))
        // 5 / 37 = already loaded: fine.
        if b.status != 0 && !([5, 37].contains(b.status) || b.output.contains("already") || isLoaded(entry.label, runner: runner)) {
            onFailure?("bootstrap")
            store.remove(label: entry.label)
            return "It is allowed again, but could not be started right now (code \(b.status)). It starts at your next login."
        }
        store.remove(label: entry.label)
        onTurnedOn?()
        return nil
    }

    static func isLoaded(_ label: String, runner: LaunchctlRunning) -> Bool { loadedLabels(runner: runner)[label] != nil }

    /// Labels in the user's domain right now (`launchctl list`: PID, status, label). The value is the pid, 0 when not running.
    public static func loadedLabels(runner: LaunchctlRunning) -> [String: Int32] {
        var r: [String: Int32] = [:]
        for line in runner.run(["list"]).output.split(separator: "\n").dropFirst() {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard f.count >= 3 else { continue }
            r[String(f[2])] = Int32(f[0]) ?? 0
        }
        return r
    }

    /// The labels the user's domain has switched off (`launchctl print-disabled`).
    /// nil when launchctl failed or printed no entries: then nothing is known, and nothing may be concluded.
    public static func disabledLabels(runner: LaunchctlRunning, uid: UInt32 = getuid()) -> Set<String>? {
        var out = Set<String>()
        let r = runner.run(["print-disabled", domain(uid: uid)])
        guard r.status == 0 else { return nil }
        var entries = 0
        for line in r.output.split(separator: "\n") {
            guard let eq = line.range(of: "=>") else { continue }
            entries += 1
            let state = line[eq.upperBound...].trimmingCharacters(in: .whitespaces)
            guard state == "disabled" || state == "true" else { continue }
            let name = line[..<eq.lowerBound].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            out.insert(name)
        }
        return entries == 0 ? nil : out
    }

    /// Marks every listed agent that is enabled again, or loaded again after a clean stop; clears the mark when it is off
    /// again. Returns the labels newly marked. Skips when the disabled list cannot be read. Cheap: two launchctl reads.
    @discardableResult
    public static func checkTurnedBackOn(store: TurnedOffStore = .shared, runner: LaunchctlRunning = SystemLaunchctl(), uid: UInt32 = getuid()) -> [String] {
        let list = store.all()
        guard !list.isEmpty else { return [] }
        guard let disabled = disabledLabels(runner: runner, uid: uid) else { return [] }
        let loaded = loadedLabels(runner: runner)
        var changed: [String] = []
        for e in list {
            let on = !disabled.contains(e.label) || (loaded[e.label] != nil && e.stopPending != true)
            if on && !e.turnedBackOn {
                store.markTurnedBackOn(label: e.label)
                changed.append(e.label)
            } else if !on && e.turnedBackOn {
                store.markTurnedBackOn(label: e.label, false)
            }
        }
        return changed
    }

    // MARK: finding the job of a process

    /// The user launch agent that started this process, or nil. Needs the plist Spell already found for its path and
    /// confirms with `launchctl list` that this very job has this pid, so a program shared by two plists cannot pick the wrong one.
    public static func agent(for process: ProcessRecord, job: LaunchdJob?, runner: LaunchctlRunning = SystemLaunchctl(),
                             uid: UInt32 = getuid()) -> LoginAgent? {
        guard let job, job.domain == "user agent" || job.domain == "third-party agent", process.uid == uid else { return nil }
        guard LoginAgentPolicy.refusal(label: job.label, plistPath: job.plistPath) == nil else { return nil }
        guard let entry = loadedLabels(runner: runner)[job.label], entry == process.pid else { return nil }
        return LoginAgent(label: job.label, plistPath: job.plistPath, app: ownerApp(plistPath: job.plistPath, label: job.label))
    }

    /// The app that installed an agent: the .app that holds its program, else the app named by AssociatedBundleIdentifiers,
    /// else the vendor part of the label ("com.google.keystone" -> "Google").
    public static func ownerApp(plistPath: String, label: String) -> String {
        if let data = FileManager.default.contents(atPath: plistPath),
           let d = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] {
            var progs: [String] = []
            if let p = d["Program"] as? String { progs.append(p) }
            if let a = d["ProgramArguments"] as? [String], let f = a.first { progs.append(f) }
            for p in progs { if let app = ActionPolicy.enclosingAppName(p) { return app } }
            let ids: [String] = (d["AssociatedBundleIdentifiers"] as? [String]) ?? (d["AssociatedBundleIdentifiers"] as? String).map { [$0] } ?? []
            for id in ids {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) { return url.deletingPathExtension().lastPathComponent }
            }
        }
        return vendor(of: label)
    }

    static func vendor(of label: String) -> String {
        let parts = label.split(separator: ".")
        if parts.count >= 2 { let v = String(parts[1]); return v.prefix(1).uppercased() + v.dropFirst() }
        return label
    }

    /// One plain sentence for the inspector, e.g. "Started at login by Google (com.google.keystone.agent)".
    public static func startedLine(_ a: LoginAgent) -> String { "Started at login by \(a.app) (\(a.label))" }

    /// What the agent does, from the KB when it knows the process.
    public static func whatItDoes(_ process: ProcessRecord) -> String? { KB.entry(for: process)?.oneLiner }

    /// The text of the confirm sheet.
    public static func confirmText(_ a: LoginAgent) -> (title: String, info: String) {
        ("Don\u{2019}t start \(a.app)\u{2019}s background agent at login?",
         "Spell will stop \u{201C}\(a.label)\u{201D} now and keep it from starting when you log in. \(a.app) itself is not changed and stays installed. "
         + "You can undo this any time in Spell \u{203A} Settings \u{203A} General \u{203A} Turned off by Spell. "
         + "System Settings \u{203A} General \u{203A} Login Items may still show it as allowed.")
    }
}

/// The list "Turned off by Spell", kept in UserDefaults (labels, paths, app names and dates only).
public final class TurnedOffStore: @unchecked Sendable {
    public static let shared = TurnedOffStore()
    public static let key = "loginAgentsTurnedOff"
    private let defaults: UserDefaults
    private let lock = NSLock()
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func all() -> [TurnedOffAgent] {
        lock.lock(); defer { lock.unlock() }
        return load()
    }
    private func load() -> [TurnedOffAgent] {
        guard let d = defaults.data(forKey: Self.key), let l = try? JSONDecoder().decode([TurnedOffAgent].self, from: d) else { return [] }
        return l
    }
    private func save(_ l: [TurnedOffAgent]) {
        if let d = try? JSONEncoder().encode(l) { defaults.set(d, forKey: Self.key) }
    }
    public func add(_ e: TurnedOffAgent) {
        lock.lock(); defer { lock.unlock() }
        var l = load().filter { $0.label != e.label }
        l.append(e)
        save(l)
    }
    public func remove(label: String) {
        lock.lock(); defer { lock.unlock() }
        save(load().filter { $0.label != label })
    }
    public func markTurnedBackOn(label: String, _ value: Bool = true) {
        lock.lock(); defer { lock.unlock() }
        var l = load()
        for i in l.indices where l[i].label == label { l[i].turnedBackOn = value }
        save(l)
    }
}
