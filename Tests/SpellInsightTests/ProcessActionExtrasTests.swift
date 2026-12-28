import Testing
import Foundation
import SpellCore
@testable import SpellInsight

private let me = getuid()

private func rec(_ name: String, pid: Int32 = 5_000, uid: UInt32 = me, path: String) -> ProcessRecord {
    Syn.process(pid, name, uid: uid, path: path, group: "g")
}

private func spawnSleep() throws -> (Process, ProcessRecord) {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/sleep")
    proc.arguments = ["300"]
    try proc.run()
    let pid = proc.processIdentifier
    let start = try #require(ProcessActions.startSeconds(pid: pid))
    return (proc, ProcessRecord(id: "\(pid)-\(start)", pid: pid, ppid: getpid(), uid: me, name: "sleep", path: "/bin/sleep",
                                startSec: start, groupID: "t", source: .own))
}

private func tempDir() -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("spell-samples-\(UUID().uuidString)")
    return u
}

private func stalled(_ r: ProcessRecord) -> ProcessRecord {
    ProcessRecord(id: r.id, pid: r.pid, ppid: r.ppid, uid: r.uid, name: r.name, path: r.path, startSec: r.startSec - 5_000, groupID: r.groupID, source: .own)
}

// MARK: policy matrix

@Test func newActionsPolicyMatrix() {
    struct Row { var p: ProcessRecord; var sample: Bool; var relaunch: Bool; var signal: Bool; var why: String }
    let safari = rec("Safari", path: "/Applications/Safari.app/Contents/MacOS/Safari")
    let rows: [Row] = [
        Row(p: safari, sample: true, relaunch: true, signal: true, why: "app"),
        Row(p: rec("node", path: "/opt/homebrew/bin/node"), sample: true, relaunch: false, signal: true, why: "cli tool is not an app"),
        Row(p: rec("Google Chrome Helper", path: "/Applications/Google Chrome.app/Contents/Frameworks/H.app/Contents/MacOS/Google Chrome Helper"),
            sample: true, relaunch: false, signal: true, why: "helper: not the main executable of one app"),
        Row(p: rec("Finder", path: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"), sample: true, relaunch: false, signal: true, why: "macOS restarts Finder"),
        Row(p: rec("launchd", pid: 1, uid: 0, path: "/sbin/launchd"), sample: false, relaunch: false, signal: false, why: "pid 1"),
        Row(p: rec("mds", uid: 0, path: "/System/Library/x/mds"), sample: false, relaunch: false, signal: false, why: "other uid"),
        Row(p: rec("other", uid: me + 1, path: "/Applications/X.app/Contents/MacOS/X"), sample: false, relaunch: false, signal: false, why: "other user"),
        Row(p: rec("loginwindow", path: "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow"),
            sample: true, relaunch: false, signal: false, why: "critical: read-only sample ok, no quit-like action"),
        Row(p: rec("cfprefsd", path: "/usr/sbin/cfprefsd"), sample: true, relaunch: false, signal: false, why: "macOS restarts it"),
        Row(p: rec("Spell", pid: 777, path: "/Applications/Spell.app/Contents/MacOS/Spell"), sample: false, relaunch: false, signal: false, why: "Spell itself"),
    ]
    for r in rows {
        let own: Int32 = r.p.name == "Spell" ? 777 : getpid()
        #expect(ActionPolicy.verdict(sample: r.p, ownUID: me, ownPID: own).allowed == r.sample, "sample: \(r.why)")
        #expect(ActionPolicy.verdict(relaunch: r.p, ownUID: me, ownPID: own).allowed == r.relaunch, "relaunch: \(r.why)")
        for s in UnixSignal.allCases {
            #expect(ActionPolicy.verdict(signal: s, for: r.p, ownUID: me, ownPID: own).allowed == r.signal, "signal \(s): \(r.why)")
        }
    }
}

@Test func refusalsCarryAPlainReason() {
    let v = ActionPolicy.verdict(signal: .term, for: rec("launchd", pid: 1, uid: 0, path: "/sbin/launchd"))
    #expect(v.reason?.contains("never stops those") == true)
    #expect(ActionPolicy.verdict(relaunch: rec("node", path: "/opt/homebrew/bin/node")).reason?.contains("Only apps") == true)
}

@Test func groupVerdictsUseTheMainProcess() {
    let g = Syn.group("t", "Thing")
    #expect(ActionPolicy.verdict(.relaunch, for: g).allowed)
    #expect(ActionPolicy.verdict(.sample, for: g).allowed)
    let sys = Syn.group("s", "macOS", kind: .system)
    #expect(!ActionPolicy.verdict(.sample, for: sys).allowed)
}

@Test func signalAllowListHasNoKillAndNoStop() {
    let names = Set(UnixSignal.allCases.map(\.rawValue))
    #expect(names == ["HUP", "INT", "USR1", "USR2", "TERM"])
    #expect(!UnixSignal.allCases.map(\.number).contains(SIGKILL) && !UnixSignal.allCases.map(\.number).contains(SIGSTOP))
    #expect(UnixSignal(rawValue: "KILL") == nil && UnixSignal(rawValue: "STOP") == nil)
    #expect(Set(UnixSignal.allCases.filter(\.needsConfirm).map(\.rawValue)) == ["HUP", "INT", "TERM"])
}

@Test func newTextsAvoidSafeToQuitWording() {
    let banned = ["safe to quit", "safe to kill", "safe to force", "you can quit", "kill it"]
    var texts = UnixSignal.allCases.map(\.explanation)
    let app = rec("Safari", path: "/Applications/Safari.app/Contents/MacOS/Safari")
    texts += [ActionPolicy.verdict(sample: app).consequence, ActionPolicy.verdict(relaunch: app).consequence,
              ActionPolicy.verdict(relaunch: rec("node", path: "/x/node")).reason].compactMap { $0 }
    for t in texts { for b in banned { #expect(!t.lowercased().contains(b), "\(t)") } }
}

@Test func bundlePathOfExecutable() {
    #expect(ActionPolicy.bundlePath(ofExecutable: "/Applications/Safari.app/Contents/MacOS/Safari") == "/Applications/Safari.app")
    #expect(ActionPolicy.bundlePath(ofExecutable: "/bin/sleep") == nil)
    #expect(ActionPolicy.bundlePath(ofExecutable: "/A/B.app/Contents/Frameworks/H.app/Contents/MacOS/H") == nil)
}

@Test func sampleFileNameIsSafe() {
    let n = ProcessActions.sampleFileName(for: "../My App/é", date: Date(timeIntervalSince1970: 1_000_000_000))
    #expect(!n.contains("/") && n.hasSuffix(".txt") && n.contains("2001"))
}

// MARK: real processes

@MainActor @Test func termSignalIsDelivered() throws {
    let (proc, rec) = try spawnSleep()
    defer { if proc.isRunning { proc.terminate() } }
    #expect(ProcessActions.send(.term, to: rec) == .done)
    proc.waitUntilExit()
    #expect(proc.terminationReason == .uncaughtSignal && proc.terminationStatus == SIGTERM)
}

@MainActor @Test func hupAndUsr1Delivered() throws {
    for s in [UnixSignal.hup, .usr1] {
        let (proc, rec) = try spawnSleep()
        defer { if proc.isRunning { proc.terminate() } }
        #expect(ProcessActions.send(s, to: rec) == .done)
        proc.waitUntilExit()
        #expect(proc.terminationStatus == s.number)
    }
}

@MainActor @Test func signalRefusedOnPid1AndOtherUID() {
    let launchd = rec("launchd", pid: 1, uid: 0, path: "/sbin/launchd")
    if case .refused = ProcessActions.send(.term, to: launchd) {} else { Issue.record("pid 1 must be refused") }
    let other = rec("x", pid: 99_999, uid: me + 1, path: "/opt/x")
    if case .refused = ProcessActions.send(.hup, to: other) {} else { Issue.record("other uid must be refused") }
}

@MainActor @Test func signalRefusedOnPidReuse() throws {
    let (proc, r) = try spawnSleep()
    defer { if proc.isRunning { proc.terminate() } }
    let stale = stalled(r)
    if case .refused = ProcessActions.send(.term, to: stale) {} else { Issue.record("stale start time must be refused") }
    #expect(proc.isRunning)
}

@Test func sampleWritesANonEmptyFile() async throws {
    let (proc, rec) = try spawnSleep()
    defer { if proc.isRunning { proc.terminate() } }
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let out = await ProcessActions.sample(rec, seconds: 1, directory: dir)
    guard case .saved(let url) = out else { Issue.record("expected a saved report, got \(out)"); return }
    let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    #expect(size > 0)
    #expect(url.path.hasPrefix(dir.path))
    #expect(proc.isRunning, "sampling never stops the process")
}

@Test func sampleRefusedOnPid1OtherUIDAndStale() async throws {
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    if case .refused = await ProcessActions.sample(rec("launchd", pid: 1, uid: 0, path: "/sbin/launchd"), directory: dir) {} else { Issue.record("pid 1") }
    if case .refused = await ProcessActions.sample(rec("x", pid: 99_999, uid: me + 1, path: "/opt/x"), directory: dir) {} else { Issue.record("other uid") }
    let (proc, r) = try spawnSleep()
    defer { if proc.isRunning { proc.terminate() } }
    let stale = stalled(r)
    if case .refused = await ProcessActions.sample(stale, directory: dir) {} else { Issue.record("stale") }
    #expect(!FileManager.default.fileExists(atPath: dir.path), "a refused sample creates nothing")
}

@MainActor @Test func relaunchRefusedForNonApp() async throws {
    let (proc, r) = try spawnSleep()
    defer { if proc.isRunning { proc.terminate() } }
    if case .refused = await ProcessActions.relaunch(r) {} else { Issue.record("a CLI tool cannot be reopened") }
    #expect(proc.isRunning)
}

@MainActor @Test func waitUntilTimesOutAndSucceeds() async {
    #expect(await ProcessActions.waitUntil(timeout: 0.3) { false } == false)
    let start = Date()
    let ok = await ProcessActions.waitUntil(timeout: 5) { Date().timeIntervalSince(start) > 0.3 }
    #expect(ok)
}
