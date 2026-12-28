import Testing
import Foundation
import SpellCore
import SpellShared
@testable import SpellInsight

private let me: UInt32 = 501
private let ownPID: Int32 = 777

private func root(_ name: String, pid: Int32 = 5_000, uid: UInt32 = 0, path: String, start: Int = 1_700_000_000) -> ProcessRecord {
    Syn.process(pid, name, uid: uid, path: path, start: start, group: "g")
}
private func adm(_ p: ProcessRecord, label: String? = nil) -> AdminAllowed {
    ActionPolicy.admin(for: p, serviceLabel: label, ownUID: me, ownPID: ownPID)
}

/// Records what it was asked to run; never opens a password dialog.
private final class FakeRunner: AdminRunner, @unchecked Sendable {
    var commands: [String] = []
    var prompts: [String] = []
    var result: AdminRunResult = .ok
    func run(command: String, prompt: String) async -> AdminRunResult { commands.append(command); prompts.append(prompt); return result }
}

// MARK: policy

@Test func adminPolicyMatrix() {
    struct Row { var p: ProcessRecord; var allowed: Bool; var contains: String }
    let rows: [Row] = [
        Row(p: root("vpnd", path: "/Library/PrivilegedHelperTools/com.vendor.vpnd"), allowed: true, contains: "macOS will ask for your password"),
        Row(p: root("agent", uid: 88, path: "/opt/homebrew/opt/postgres/bin/postgres"), allowed: true, contains: "belongs to the system; it may restart by itself"),
        // hard list
        Row(p: root("Spell", pid: ownPID, path: "/Applications/Spell.app/Contents/MacOS/Spell"), allowed: false, contains: "Spell itself"),
        Row(p: root("launchd", pid: 1, path: "/sbin/launchd"), allowed: false, contains: "belongs to macOS"),
        Row(p: root("kernel_task", pid: 0, path: ""), allowed: false, contains: "belongs to macOS"),
        Row(p: root("WindowServer", path: "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer"), allowed: false, contains: "draws your screen"),
        Row(p: root("loginwindow", path: "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow"), allowed: false, contains: "logs you out"),
        Row(p: root("mds", path: "/System/Library/Frameworks/CoreServices.framework/Frameworks/Metadata.framework/Support/mds"), allowed: false, contains: "part of macOS"),
        Row(p: root("trustd", path: "/usr/libexec/trustd"), allowed: false, contains: "part of macOS"),
        Row(p: root("cfprefsd", path: "/usr/sbin/cfprefsd"), allowed: false, contains: "part of macOS"),
        Row(p: root("zsh", path: "/bin/zsh"), allowed: false, contains: "part of macOS"),
        Row(p: root("unknown", path: ""), allowed: false, contains: "not known"),
        // Spell's own helper, by name and by path
        Row(p: root("SpellHelper", path: "/Library/PrivilegedHelperTools/\(SpellIDs.helperLabel)"), allowed: false, contains: "Spell's own helper"),
        Row(p: root("helper", path: "/Applications/Spell.app/Contents/Library/LaunchServices/SpellHelper"), allowed: false, contains: "Spell's own helper"),
        // legacy name, remove after 0.11
        Row(p: root("LucidHelper", path: "/Library/PrivilegedHelperTools/io.github.bentzi259.lucid.helper"), allowed: false, contains: "Spell's own helper"),
        // my own processes use the normal Quit, not the admin path
        Row(p: root("Safari", uid: me, path: "/Applications/Safari.app/Contents/MacOS/Safari"), allowed: false, contains: "Use the normal Quit"),
    ]
    for r in rows {
        let a = adm(r.p)
        #expect(a.isAllowed == r.allowed, "\(r.p.name)")
        #expect((a.reason ?? a.consequence ?? "").contains(r.contains), "\(r.p.name): \(a.reason ?? a.consequence ?? "nil")")
        #expect(a.canQuit == a.canForceQuit)
    }
}

@Test func restartOnlyWithAValidKnownLabel() {
    let p = root("vpnd", path: "/Library/PrivilegedHelperTools/com.vendor.vpnd")
    #expect(adm(p).canRestartService == false)
    #expect(adm(p, label: "com.vendor.vpnd").canRestartService)
    #expect(adm(p, label: "bad label; id").canRestartService == false)
    // a refused process never gets a restart, even with a label
    #expect(adm(root("trustd", path: "/usr/libexec/trustd"), label: "com.apple.trustd").canRestartService == false)
}

@Test func normalPolicyUnchangedAndAdminLayeredOnTop() {
    let p = root("vpnd", path: "/Library/PrivilegedHelperTools/com.vendor.vpnd")
    let base = ActionPolicy.allowed(for: p, ownUID: me, ownPID: ownPID)
    #expect(!base.canQuit && !base.needsAdmin)
    let both = ActionPolicy.allowedWithAdmin(for: p, services: SystemServices(), ownUID: me, ownPID: ownPID)
    #expect(both.needsAdmin && both.canQuit && both.canForceQuit)
    let sys = root("trustd", path: "/usr/libexec/trustd")
    #expect(ActionPolicy.allowedWithAdmin(for: sys, ownUID: me, ownPID: ownPID) == ActionPolicy.allowed(for: sys, ownUID: me, ownPID: ownPID))
}

// MARK: command builder: exact strings

@Test func exactCommandStrings() {
    let date = "[ \"$(/bin/date -r 1700000000 '+%a %b %e %T %Y')\" = \"$(/bin/ps -o lstart= -p 5000 | /usr/bin/sed 's/ *$//')\" ] || exit 75"
    #expect(AdminCommand.signal(pid: 5000, startSec: 1_700_000_000, signal: .term) == date + "; /bin/kill -15 5000")
    #expect(AdminCommand.signal(pid: 5000, startSec: 1_700_000_000, signal: .kill) == date + "; /bin/kill -9 5000")
    #expect(AdminCommand.restart(pid: 5000, startSec: 1_700_000_000, label: "com.vendor.vpnd")
            == date + "; /bin/launchctl print system/com.vendor.vpnd | /usr/bin/grep -Eq '^[[:space:]]pid = 5000$' || exit 75; /bin/launchctl kickstart -k system/com.vendor.vpnd")
    #expect(AdminSignal(rawValue: 15) != nil && AdminSignal(rawValue: 9) != nil && AdminSignal(rawValue: 1) == nil && AdminSignal(rawValue: 17) == nil)
    #expect(AdminCommand.signal(pid: 1, startSec: 1, signal: .term) == nil)
    #expect(AdminCommand.signal(pid: 0, startSec: 1, signal: .kill) == nil)
    #expect(AdminCommand.signal(pid: 5000, startSec: 0, signal: .term) == nil)
}

@Test func osascriptArgumentsCarryCommandOutsideTheScript() {
    let a = OsascriptAdminRunner.arguments(command: "CMD", prompt: "P")
    #expect(Array(a.suffix(2)) == ["CMD", "P"])
    #expect(a.dropLast(2).filter { $0 != "-e" }.allSatisfy { !$0.contains("CMD") && !$0.contains("P\"") })
    #expect(OsascriptAdminRunner.classify(status: 1, stderr: "execution error: User canceled. (-128)") == .cancelled)
    #expect(OsascriptAdminRunner.classify(status: 0, stderr: "") == .ok)
    #expect(OsascriptAdminRunner.classify(status: 1, stderr: "execution error: The command exited with a non-zero status. (75)") == .failed(status: 75, note: "changed"))
}

// MARK: injection refusals (before any prompt)

private let badLabels = [
    "", " ", "a b", "x;id", "x; rm -rf /", "$(id)", "`id`", "a|b", "a&b", "a>b", "a'b", "a\"b", "a\\b", "a\nb", "a\tb", "a\u{0}b",
    "../x", "a/b", "a*", "é", "com.apple.x\n; id", String(repeating: "a", count: 201),
]

@Test func injectionLabelsNeverBuildACommand() {
    for l in badLabels {
        #expect(!AdminCommand.isValidLabel(l), "\(l.debugDescription)")
        #expect(AdminCommand.restart(pid: 5000, startSec: 1_700_000_000, label: l) == nil, "\(l.debugDescription)")
    }
    for l in ["com.apple.mDNSResponder", "a", "A-b_c.1", String(repeating: "a", count: 200)] { #expect(AdminCommand.isValidLabel(l)) }
}

@Test func injectionLabelRefusedBeforeAnyPrompt() async {
    let p = root("vpnd", path: "/Library/PrivilegedHelperTools/com.vendor.vpnd")
    for l in badLabels {
        let runner = FakeRunner()
        let r = await AdminActions.restartService(p, label: l, runner: runner, ownUID: me, ownPID: ownPID,
                                                  startSeconds: { _ in p.startSec }, confirm: { _ in p.pid })
        guard case .refused = r else { Issue.record("not refused: \(l.debugDescription)"); continue }
        #expect(runner.commands.isEmpty)
    }
}

@Test func processNameNeverEntersTheCommand() async {
    let evil = "$(touch /tmp/pwn); \"x\" `id` \n"
    let p = root(evil, path: "/Library/PrivilegedHelperTools/com.vendor.vpnd")
    let runner = FakeRunner()
    let r = await AdminActions.quit(p, force: false, runner: runner, ownUID: me, ownPID: ownPID, startSeconds: { _ in p.startSec })
    #expect(r == .done)
    #expect(runner.commands == [AdminCommand.signal(pid: 5000, startSec: 1_700_000_000, signal: .term)!])
    #expect(!runner.commands[0].contains("touch") && !runner.commands[0].contains("pwn") && !runner.commands[0].contains("`id`"))
    #expect(!runner.prompts[0].contains("\n"))
}

// MARK: executor

@Test func refusedProcessNeverPrompts() async {
    let runner = FakeRunner()
    for p in [root("trustd", path: "/usr/libexec/trustd"), root("launchd", pid: 1, path: "/sbin/launchd"),
              root("Spell", pid: ownPID, path: "/Applications/Spell.app/Contents/MacOS/Spell")] {
        let r = await AdminActions.quit(p, force: true, runner: runner, ownUID: me, ownPID: ownPID, startSeconds: { _ in p.startSec })
        guard case .refused = r else { Issue.record("not refused: \(p.name)"); continue }
    }
    #expect(runner.commands.isEmpty)
}

@Test func reusedPidRefusedBeforePrompt() async {
    let p = root("vpnd", path: "/Library/PrivilegedHelperTools/com.vendor.vpnd")
    let runner = FakeRunner()
    let r = await AdminActions.quit(p, force: false, runner: runner, ownUID: me, ownPID: ownPID, startSeconds: { _ in p.startSec + 5 })
    guard case .refused(let m) = r else { Issue.record("not refused"); return }
    #expect(m.contains("different process"))
    let gone = await AdminActions.quit(p, force: false, runner: runner, ownUID: me, ownPID: ownPID, startSeconds: { _ in nil })
    guard case .failed = gone else { Issue.record("not failed"); return }
    let r2 = await AdminActions.restartService(p, label: "com.vendor.vpnd", runner: runner, ownUID: me, ownPID: ownPID,
                                               startSeconds: { _ in p.startSec }, confirm: { _ in p.pid + 1 })   // label now belongs to another pid
    guard case .refused = r2 else { Issue.record("restart not refused"); return }
    #expect(runner.commands.isEmpty)
}

@Test func pidReuseInsideThePrivilegedShellIsRefused() async {
    let p = root("vpnd", path: "/Library/PrivilegedHelperTools/com.vendor.vpnd")
    let runner = FakeRunner()
    runner.result = .failed(status: AdminCommand.changedStatus, note: "changed")
    let r = await AdminActions.quit(p, force: false, runner: runner, ownUID: me, ownPID: ownPID, startSeconds: { _ in p.startSec })
    guard case .refused(let m) = r else { Issue.record("not refused"); return }
    #expect(m.contains("Nothing was stopped"))
}

@Test func cancelledPromptIsASilentNoOp() async {
    let p = root("vpnd", path: "/Library/PrivilegedHelperTools/com.vendor.vpnd")
    let runner = FakeRunner()
    runner.result = .cancelled
    let r = await AdminActions.quit(p, force: true, runner: runner, ownUID: me, ownPID: ownPID, startSeconds: { _ in p.startSec })
    #expect(r == .cancelled)
    #expect(runner.commands.count == 1)
}

@Test func restartRunsTheFixedCommandOnce() async {
    let p = root("vpnd", path: "/Library/PrivilegedHelperTools/com.vendor.vpnd")
    let runner = FakeRunner()
    let r = await AdminActions.restartService(p, label: "com.vendor.vpnd", runner: runner, ownUID: me, ownPID: ownPID,
                                              startSeconds: { _ in p.startSec }, confirm: { _ in p.pid })
    #expect(r == .done)
    #expect(runner.commands == [AdminCommand.restart(pid: 5000, startSec: 1_700_000_000, label: "com.vendor.vpnd")!])
}

// MARK: launchd parsing

@Test func launchctlParsing() {
    let print = "system = {\n\ttype = system\n\tservices = {\n\t\t  409      -  com.apple.runningboardd\n\t\t    0      -  com.apple.idle\n\t\t  612    0  com.vendor.vpnd\n\t}\n\n\tother = {\n\t\t 9 - nope\n\t}\n}\n"
    #expect(SystemServices.parseServices(print) == [409: "com.apple.runningboardd", 612: "com.vendor.vpnd"])
    #expect(SystemServices.parsePid("system/x = {\n\tstate = running\n\tpid = 409\n\tendpoints = {\n\t\tpid = 7\n\t}\n}\n") == 409)
    #expect(SystemServices.parsePid("system/x = {\n\tstate = waiting\n}\n") == nil)
}
