import Testing
import Foundation
import SpellInsight
@testable import Spell

private actor Log { var items: [String] = []; func add(_ s: String) { items.append(s) } }

private struct FakeSystem: LegacyLucidSystem {
    let log: Log
    var unregisterOK = true
    func quitRunning(bundleID: String, timeout: TimeInterval) async { await log.add("quit") }
    func runUnregister(executable: URL, timeout: TimeInterval) async -> Bool { await log.add("unregister"); return unregisterOK }
    func trash(_ url: URL) async -> Bool { await log.add("trash:" + url.lastPathComponent); return true }
    func removeDefaults(domain: String) { Task { await log.add("defaults:" + domain) } }
}

private struct FakeAdmin: AdminRunner {
    let log: Log
    var result: AdminRunResult = .ok
    func run(command: String, prompt: String) async -> AdminRunResult { await log.add("admin:" + command); return result }
}

@Suite struct LegacyLucidTests {
    private func temp() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("lucid-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private func fakeApp(in dir: URL, id: String) throws {
        let c = dir.appendingPathComponent("Lucid.app/Contents")
        try FileManager.default.createDirectory(at: c.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id], format: .xml, options: 0)
        try data.write(to: c.appendingPathComponent("Info.plist"))
        let exe = c.appendingPathComponent("MacOS/Lucid")
        try Data("#!/bin/sh\n".utf8).write(to: exe)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
    }
    private func remover(_ root: URL, log: Log, helper: Bool = false, admin: AdminRunResult = .ok, unregisterOK: Bool = true) -> LegacyLucidRemover {
        let plist = root.appendingPathComponent("helper.plist").path
        let tool = root.appendingPathComponent("helper").path
        if helper { FileManager.default.createFile(atPath: plist, contents: Data()) }
        return LegacyLucidRemover(
            paths: LegacyLucidPaths(appFolders: [root.appendingPathComponent("A"), root.appendingPathComponent("B")],
                                    supportFolder: root.appendingPathComponent("support"), cacheFolder: root.appendingPathComponent("cache"),
                                    helperPlist: plist, helperTool: tool),
            system: FakeSystem(log: log, unregisterOK: unregisterOK), admin: FakeAdmin(log: log, result: admin))
    }

    @Test func detectsByBundleIdAndIgnoresOtherLucid() throws {
        let root = try temp(); defer { try? FileManager.default.removeItem(at: root) }
        try fakeApp(in: root.appendingPathComponent("A"), id: "com.other.lucid")
        try fakeApp(in: root.appendingPathComponent("B"), id: LegacyLucidPaths.bundleID)
        let found = remover(root, log: Log()).detect()
        #expect(found.apps.map { $0.deletingLastPathComponent().lastPathComponent } == ["B"])
        #expect(found.sudoHelperFiles.isEmpty)
    }

    @Test func nothingFoundMeansNoOffer() throws {
        let root = try temp(); defer { try? FileManager.default.removeItem(at: root) }
        try fakeApp(in: root.appendingPathComponent("A"), id: "com.other.lucid")
        let d = UserDefaults(suiteName: "lucid-test-\(UUID().uuidString)")!
        #expect(!remover(root, log: Log()).shouldOffer(defaults: d))
    }

    @Test func unregisterRunsBeforeTheAppIsTrashed() async throws {
        let root = try temp(); defer { try? FileManager.default.removeItem(at: root) }
        try fakeApp(in: root.appendingPathComponent("A"), id: LegacyLucidPaths.bundleID)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("support"), withIntermediateDirectories: true)
        let log = Log()
        let r = remover(root, log: log)
        let result = await r.remove(r.detect())
        let items = await log.items.filter { !$0.hasPrefix("defaults") }
        #expect(items == ["quit", "unregister", "trash:Lucid.app", "trash:support"])
        #expect(result.failures.isEmpty && result.message == "Lucid removed. It\u{2019}s in the Trash.")
    }

    @Test func appIsKeptWhenUnregisterFails() async throws {
        let root = try temp(); defer { try? FileManager.default.removeItem(at: root) }
        try fakeApp(in: root.appendingPathComponent("A"), id: LegacyLucidPaths.bundleID)
        let log = Log()
        let r = remover(root, log: log, unregisterOK: false)
        let result = await r.remove(r.detect())
        #expect(!(await log.items).contains("trash:Lucid.app"))
        #expect(!result.failures.isEmpty)
    }

    @Test func declineDoesNothingAndSuppressionSticks() throws {
        let root = try temp(); defer { try? FileManager.default.removeItem(at: root) }
        try fakeApp(in: root.appendingPathComponent("A"), id: LegacyLucidPaths.bundleID)
        let d = UserDefaults(suiteName: "lucid-test-\(UUID().uuidString)")!
        let r = remover(root, log: Log())
        #expect(r.shouldOffer(defaults: d))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("A/Lucid.app").path))   // detecting removes nothing
        d.set(true, forKey: LegacyLucidRemover.suppressKey)
        #expect(!r.shouldOffer(defaults: d))
    }

    @Test func adminStepRunsOnlyWithHelperFilesAndUsesTheFixedCommand() async throws {
        let root = try temp(); defer { try? FileManager.default.removeItem(at: root) }
        try fakeApp(in: root.appendingPathComponent("A"), id: LegacyLucidPaths.bundleID)
        let none = Log()
        let r1 = remover(root, log: none)
        _ = await r1.remove(r1.detect())
        #expect(await none.items.allSatisfy { !$0.hasPrefix("admin:") })

        let log = Log()
        let r2 = remover(root, log: log, helper: true)
        let result = await r2.remove(r2.detect())
        let admin = await log.items.filter { $0.hasPrefix("admin:") }
        #expect(admin == ["admin:/bin/launchctl bootout system/io.github.bentzi259.lucid.helper; rm -f /Library/LaunchDaemons/io.github.bentzi259.lucid.helper.plist /Library/PrivilegedHelperTools/io.github.bentzi259.lucid.helper"])
        #expect(result.failures.isEmpty)
    }

    @Test func cancelledPasswordSkipsOnlyThatStep() async throws {
        let root = try temp(); defer { try? FileManager.default.removeItem(at: root) }
        try fakeApp(in: root.appendingPathComponent("A"), id: LegacyLucidPaths.bundleID)
        let log = Log()
        let r = remover(root, log: log, helper: true, admin: .cancelled)
        let result = await r.remove(r.detect())
        #expect(result.adminCancelled && result.failures.isEmpty)
        #expect(await log.items.contains("trash:Lucid.app"))
        #expect(result.message.contains("still installed"))
    }
}
