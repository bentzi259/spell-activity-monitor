import Testing
import Foundation
@testable import SpellInsight
import SpellCore

final class FakeLaunchctl: LaunchctlRunning, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var calls: [[String]] = []
    var handler: @Sendable ([String]) -> LaunchctlResult = { _ in LaunchctlResult(status: 0, output: "") }
    func run(_ arguments: [String]) -> LaunchctlResult {
        lock.lock(); calls.append(arguments); lock.unlock()
        return handler(arguments)
    }
}

private func store() -> TurnedOffStore {
    let name = "spell.loginagents.test.\(UUID().uuidString)"
    let d = UserDefaults(suiteName: name)!
    d.removePersistentDomain(forName: name)
    return TurnedOffStore(defaults: d)
}

private let home = "/Users/tester"
private func agent(_ label: String = "com.example.helper", path: String? = nil) -> LoginAgent {
    LoginAgent(label: label, plistPath: path ?? "\(home)/Library/LaunchAgents/\(label).plist", app: "Example")
}

@Suite struct LoginAgentTests {
    @Test func labelValidation() {
        for ok in ["com.example.helper", "a", "A_b-c.1", String(repeating: "a", count: 200)] { #expect(LoginAgentPolicy.isValid(label: ok), "\(ok)") }
        for bad in ["", String(repeating: "a", count: 201), "a b", "a/b", "a;b", "a\nb", "$(x)", "é", "a\u{0}b", "../x", "a\"b"] { #expect(!LoginAgentPolicy.isValid(label: bad), "\(bad)") }
    }

    @Test func argumentArraysAreExact() {
        #expect(LoginAgentControl.disableArgs(label: "com.x.y", uid: 501) == ["disable", "gui/501/com.x.y"])
        #expect(LoginAgentControl.bootoutArgs(label: "com.x.y", uid: 501) == ["bootout", "gui/501/com.x.y"])
        #expect(LoginAgentControl.enableArgs(label: "com.x.y", uid: 501) == ["enable", "gui/501/com.x.y"])
        #expect(LoginAgentControl.bootstrapArgs(plistPath: "/p/a b.plist", uid: 501) == ["bootstrap", "gui/501", "/p/a b.plist"])
    }

    @Test func turnOffRunsDisableThenBootoutAndRecords() {
        let r = FakeLaunchctl(), s = store()
        let a = agent()
        #expect(LoginAgentControl.turnOff(a, store: s, runner: r, uid: 501, now: Date(timeIntervalSince1970: 100), home: home) == nil)
        #expect(r.calls == [["disable", "gui/501/com.example.helper"], ["bootout", "gui/501/com.example.helper"]])
        #expect(s.all() == [TurnedOffAgent(label: a.label, plistPath: a.plistPath, app: "Example", date: Date(timeIntervalSince1970: 100))])
    }

    @Test func disableFailureStopsAndRecordsNothing() {
        let r = FakeLaunchctl(), s = store()
        r.handler = { _ in LaunchctlResult(status: 1, output: "nope") }
        #expect(LoginAgentControl.turnOff(agent(), store: s, runner: r, uid: 501, home: home) != nil)
        #expect(r.calls.count == 1)
        #expect(s.all().isEmpty)
    }

    @Test func bootoutOfAnAgentThatIsNotLoadedStillCounts() {
        let r = FakeLaunchctl(), s = store()
        r.handler = { $0[0] == "bootout" ? LaunchctlResult(status: 3, output: "Boot-out failed: 3: No such process") : LaunchctlResult(status: 0, output: "") }
        #expect(LoginAgentControl.turnOff(agent(), store: s, runner: r, uid: 501, home: home) == nil)
        #expect(s.all().count == 1)
    }

    @Test func refusesAppleSystemAndOwnAndOddPlaces() {
        let r = FakeLaunchctl(), s = store()
        #expect(LoginAgentPolicy.refusal(label: "com.apple.Siri.agent", plistPath: "/System/Library/LaunchAgents/com.apple.Siri.agent.plist", home: home) != nil)
        #expect(LoginAgentPolicy.refusal(label: "COM.APPLE.x", plistPath: "\(home)/Library/LaunchAgents/x.plist", home: home) != nil)
        #expect(LoginAgentPolicy.refusal(label: "com.example.x", plistPath: "/System/Library/LaunchAgents/x.plist", home: home) != nil)
        #expect(LoginAgentPolicy.refusal(label: "com.example.x", plistPath: "/Library/LaunchDaemons/x.plist", home: home) != nil)
        #expect(LoginAgentPolicy.refusal(label: "com.example.x", plistPath: "/tmp/x.plist", home: home) != nil)
        #expect(LoginAgentPolicy.refusal(label: "io.github.bentzi259.spell", plistPath: "\(home)/Library/LaunchAgents/x.plist", home: home) != nil)
        #expect(LoginAgentPolicy.refusal(label: "io.github.bentzi259.spell.roothelper", plistPath: "/Library/LaunchAgents/x.plist", home: home) != nil)
        // legacy name, remove after 0.11
        #expect(LoginAgentPolicy.refusal(label: "io.github.bentzi259.lucid.roothelper", plistPath: "/Library/LaunchAgents/x.plist", home: home) != nil)
        #expect(LoginAgentPolicy.refusal(label: "com.example.x", plistPath: "/Applications/Spell.app/Contents/Library/LaunchAgents/x.plist", home: home) != nil)
        #expect(LoginAgentPolicy.refusal(label: "com.example.x", plistPath: "/Library/LaunchAgents/x.plist", home: home) == nil)
        #expect(LoginAgentPolicy.refusal(label: "com.example.x", plistPath: "\(home)/Library/LaunchAgents/x.plist", home: home) == nil)
        let apple = agent("com.apple.Siri.agent")
        #expect(LoginAgentControl.turnOff(apple, store: s, runner: r, uid: 501, home: home) != nil)
        #expect(LoginAgentControl.turnOn(TurnedOffAgent(label: "com.apple.x", plistPath: apple.plistPath, app: "Apple", date: Date()), store: s, runner: r, uid: 501, home: home) != nil)
        #expect(r.calls.isEmpty)
    }

    @Test func storeRoundTripKeepsOnlyLabelsAndPaths() throws {
        let s = store()
        let e = TurnedOffAgent(label: "com.example.a", plistPath: "/Library/LaunchAgents/a.plist", app: "Example", date: Date(timeIntervalSince1970: 5))
        s.add(e); s.add(TurnedOffAgent(label: "com.example.b", plistPath: "/Library/LaunchAgents/b.plist", app: "B", date: Date(timeIntervalSince1970: 6)))
        s.add(e)   // same label again replaces
        #expect(s.all().map(\.label).sorted() == ["com.example.a", "com.example.b"])
        s.markTurnedBackOn(label: "com.example.a")
        #expect(s.all().first { $0.label == "com.example.a" }?.turnedBackOn == true)
        s.remove(label: "com.example.b")
        #expect(s.all().map(\.label) == ["com.example.a"])
        let json = String(decoding: try JSONEncoder().encode(s.all()), as: UTF8.self)
        #expect(!json.contains(NSHomeDirectory()))
    }

    @Test func turnOnEnablesThenBootstrapsAndForgets() {
        let r = FakeLaunchctl(), s = store()
        let e = TurnedOffAgent(label: "com.example.helper", plistPath: "\(home)/Library/LaunchAgents/com.example.helper.plist", app: "Example", date: Date())
        s.add(e)
        #expect(LoginAgentControl.turnOn(e, store: s, runner: r, uid: 501, home: home) == nil)
        #expect(r.calls == [["enable", "gui/501/com.example.helper"], ["bootstrap", "gui/501", e.plistPath]])
        #expect(s.all().isEmpty)
    }

    @Test func detectsAnAgentThatTurnedItselfBackOn() {
        let r = FakeLaunchctl(), s = store()
        for l in ["com.example.stays", "com.example.enabled", "com.example.loaded"] {
            s.add(TurnedOffAgent(label: l, plistPath: "/Library/LaunchAgents/\(l).plist", app: "X", date: Date()))
        }
        r.handler = { args in
            switch args[0] {
            case "print-disabled":
                return LaunchctlResult(status: 0, output: "disabled services = {\n\t\"com.example.stays\" => disabled\n\t\"com.example.enabled\" => enabled\n\t\"com.example.loaded\" => disabled\n}\n")
            case "list":
                return LaunchctlResult(status: 0, output: "PID\tStatus\tLabel\n-\t0\tcom.other\n4242\t0\tcom.example.loaded\n")
            default: return LaunchctlResult(status: 0, output: "")
            }
        }
        let changed = LoginAgentControl.checkTurnedBackOn(store: s, runner: r, uid: 501)
        #expect(Set(changed) == ["com.example.enabled", "com.example.loaded"])
        #expect(s.all().first { $0.label == "com.example.stays" }?.turnedBackOn == false)
        #expect(s.all().filter(\.turnedBackOn).count == 2)
        #expect(LoginAgentControl.checkTurnedBackOn(store: s, runner: r, uid: 501).isEmpty)   // not reported twice
        #expect(r.calls.allSatisfy { ["print-disabled", "list"].contains($0[0]) })              // reads only
    }

    @Test func unreadableDisabledListMarksNothing() {
        for (status, out) in [(Int32(1), ""), (Int32(0), ""), (Int32(0), "disabled services = {\n}\n")] {
            let r = FakeLaunchctl(), s = store()
            s.add(TurnedOffAgent(label: "com.example.a", plistPath: "/Library/LaunchAgents/com.example.a.plist", app: "X", date: Date()))
            r.handler = { args in args[0] == "print-disabled" ? LaunchctlResult(status: status, output: out)
                                                              : LaunchctlResult(status: 0, output: "PID\tStatus\tLabel\n") }
            #expect(LoginAgentControl.checkTurnedBackOn(store: s, runner: r, uid: 501).isEmpty)
            #expect(s.all().allSatisfy { !$0.turnedBackOn })
        }
    }

    @Test func stillLoadedAfterAFailedStopIsNotTurnedBackOnAndTheMarkClears() {
        let r = FakeLaunchctl(), s = store()
        s.add(TurnedOffAgent(label: "com.example.pending", plistPath: "/Library/LaunchAgents/com.example.pending.plist", app: "X", date: Date(), stopPending: true))
        s.add(TurnedOffAgent(label: "com.example.flip", plistPath: "/Library/LaunchAgents/com.example.flip.plist", app: "X", date: Date()))
        func answer(_ flipState: String) -> @Sendable ([String]) -> LaunchctlResult {
            { args in
                switch args[0] {
                case "print-disabled":
                    return LaunchctlResult(status: 0, output: "disabled services = {\n\t\"com.example.pending\" => disabled\n\t\"com.example.flip\" => \(flipState)\n}\n")
                case "list":
                    return LaunchctlResult(status: 0, output: "PID\tStatus\tLabel\n4242\t0\tcom.example.pending\n")
                default: return LaunchctlResult(status: 0, output: "")
                }
            }
        }
        r.handler = answer("enabled")
        #expect(LoginAgentControl.checkTurnedBackOn(store: s, runner: r, uid: 501) == ["com.example.flip"])
        #expect(s.all().first { $0.label == "com.example.pending" }?.turnedBackOn == false)
        r.handler = answer("disabled")
        _ = LoginAgentControl.checkTurnedBackOn(store: s, runner: r, uid: 501)
        #expect(s.all().allSatisfy { !$0.turnedBackOn })
    }

    @Test func emptyListCostsNoLaunchctlCall() {
        let r = FakeLaunchctl()
        #expect(LoginAgentControl.checkTurnedBackOn(store: store(), runner: r).isEmpty)
        #expect(r.calls.isEmpty)
    }

    @Test func ownerAppFallsBackToVendor() {
        #expect(LoginAgentControl.vendor(of: "com.google.keystone.agent") == "Google")
        #expect(LoginAgentControl.ownerApp(plistPath: "/nonexistent.plist", label: "com.dropbox.helper") == "Dropbox")
    }

    @Test func startedLineAndConfirmTextSayTheImportantThings() {
        let a = agent()
        #expect(LoginAgentControl.startedLine(a) == "Started at login by Example (com.example.helper)")
        let t = LoginAgentControl.confirmText(a)
        #expect(t.info.contains("stop") && t.info.contains("undo") && t.info.contains("Login Items") && t.info.contains("still show it as allowed"))
    }

    /// Needs a process whose pid launchctl reports for this label; the fake says it does.
    @Test func agentLookupRequiresTheSamePid() {
        let r = FakeLaunchctl()
        r.handler = { _ in LaunchctlResult(status: 0, output: "PID\tStatus\tLabel\n77\t0\tcom.example.helper\n") }
        let job = LaunchdJob(label: "com.example.helper", plistPath: NSHomeDirectory() + "/Library/LaunchAgents/com.example.helper.plist", domain: "user agent")
        func proc(_ pid: Int32) -> ProcessRecord { Syn.process(pid, "x", uid: getuid(), group: "g") }
        #expect(LoginAgentControl.agent(for: proc(77), job: job, runner: r)?.label == "com.example.helper")
        #expect(LoginAgentControl.agent(for: proc(78), job: job, runner: r) == nil)
        #expect(LoginAgentControl.agent(for: proc(77), job: LaunchdJob(label: job.label, plistPath: job.plistPath, domain: "system daemon"), runner: r) == nil)
        let apple = LaunchdJob(label: "com.apple.x", plistPath: "/System/Library/LaunchAgents/com.apple.x.plist", domain: "system agent")
        #expect(LoginAgentControl.agent(for: proc(77), job: apple, runner: r) == nil)
    }
}

/// Real launchd, with ONE throwaway agent this test creates and removes. Off unless SPELL_E2E_LOGIN_AGENT=1.
@Suite struct LoginAgentRealE2E {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SPELL_E2E_LOGIN_AGENT"] == "1"))
    func throwawayAgentRoundTrip() throws {
        let label = "io.github.bentzi259.spell.testagent"
        let uid = getuid()
        let plist = NSHomeDirectory() + "/Library/LaunchAgents/\(label).plist"
        let sys = SystemLaunchctl()
        let s = store()
        func state() -> (loaded: Bool, disabled: Bool) {
            (LoginAgentControl.loadedLabels(runner: sys)[label] != nil, LoginAgentControl.disabledLabels(runner: sys, uid: uid)?.contains(label) == true)
        }
        defer {   // leave no trace
            _ = sys.run(["bootout", "gui/\(uid)/\(label)"])
            try? FileManager.default.removeItem(atPath: plist)
            _ = sys.run(["enable", "gui/\(uid)/\(label)"])
        }
        let body: [String: Any] = ["Label": label, "ProgramArguments": ["/bin/sleep", "600"], "RunAtLoad": true]
        try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0).write(to: URL(fileURLWithPath: plist))
        #expect(sys.run(["bootstrap", "gui/\(uid)", plist]).status == 0)
        #expect(state().loaded)

        let a = LoginAgent(label: label, plistPath: plist, app: "Spell test")
        #expect(LoginAgentControl.turnOff(a, store: s, runner: sys) == nil)
        #expect(state() == (loaded: false, disabled: true))
        #expect(s.all().count == 1)
        #expect(LoginAgentControl.checkTurnedBackOn(store: s, runner: sys).isEmpty)

        #expect(LoginAgentControl.turnOn(s.all()[0], store: s, runner: sys) == nil)
        #expect(state().loaded && !state().disabled)
        #expect(s.all().isEmpty)
    }
}
