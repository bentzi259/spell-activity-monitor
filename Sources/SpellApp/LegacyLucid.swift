import AppKit
import SpellInsight

// One-time offer to remove the old app, Lucid (Spell's former name), and its helper. The logic is in
// `LegacyLucidRemover`, which gets every outside effect (files, processes, Trash, password dialog) injected, so the
// tests never touch a real app. Legacy name, remove after 0.11.

/// Where the old app and its helper live. Injectable for tests.
struct LegacyLucidPaths: Sendable {
    var appFolders: [URL]
    var supportFolder: URL
    var cacheFolder: URL
    var helperPlist: String
    var helperTool: String

    static let bundleID = "io.github.bentzi259.lucid"
    static let helperLabel = "io.github.bentzi259.lucid.helper"

    static func standard(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> LegacyLucidPaths {
        LegacyLucidPaths(
            appFolders: [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")],
            supportFolder: home.appendingPathComponent("Library/Application Support/Lucid"),
            cacheFolder: home.appendingPathComponent("Library/Caches/\(bundleID)"),
            helperPlist: "/Library/LaunchDaemons/\(helperLabel).plist",
            helperTool: "/Library/PrivilegedHelperTools/\(helperLabel)")
    }
}

/// What is installed from the old app.
struct LegacyLucidFound: Sendable, Equatable {
    var apps: [URL]
    var sudoHelperFiles: [String]
    var isEmpty: Bool { apps.isEmpty && sudoHelperFiles.isEmpty }
}

/// Every outside effect of the removal, in one place.
protocol LegacyLucidSystem: Sendable {
    func quitRunning(bundleID: String, timeout: TimeInterval) async
    /// Runs `<app>/Contents/MacOS/Lucid --unregister-helper`. True when it exited with status 0 within the timeout.
    func runUnregister(executable: URL, timeout: TimeInterval) async -> Bool
    func trash(_ url: URL) async -> Bool
    func removeDefaults(domain: String)
}

struct LegacyLucidResult: Sendable, Equatable {
    var declined = false
    var failures: [String] = []
    var adminCancelled = false
    var removedSomething = false

    var message: String {
        if declined { return "" }
        var s = failures.isEmpty && removedSomething ? "Lucid removed. It\u{2019}s in the Trash." : "Lucid was not fully removed."
        if !failures.isEmpty { s += " Did not work: " + failures.joined(separator: "; ") + "." }
        if adminCancelled { s += " The old system helper is still installed (the password dialog was closed)." }
        return s
    }
}

struct LegacyLucidRemover: @unchecked Sendable {
    static let suppressKey = "legacyLucidOfferSuppressed"
    /// The one command the password dialog runs. Fixed text: no input reaches it.
    static let adminCommand = "/bin/launchctl bootout system/\(LegacyLucidPaths.helperLabel); "
        + "rm -f /Library/LaunchDaemons/\(LegacyLucidPaths.helperLabel).plist /Library/PrivilegedHelperTools/\(LegacyLucidPaths.helperLabel)"

    var paths: LegacyLucidPaths = .standard()
    var fileManager: FileManager = .default
    var system: any LegacyLucidSystem = RealLegacyLucidSystem()
    var admin: any AdminRunner = OsascriptAdminRunner()

    /// Lucid.app copies whose Info.plist has Lucid's bundle id, plus the old sudo-installed helper files.
    func detect() -> LegacyLucidFound {
        var apps: [URL] = []
        for folder in paths.appFolders {
            let app = folder.appendingPathComponent("Lucid.app")
            let plist = app.appendingPathComponent("Contents/Info.plist")
            guard let data = fileManager.contents(atPath: plist.path),
                  let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  obj["CFBundleIdentifier"] as? String == LegacyLucidPaths.bundleID else { continue }
            apps.append(app)
        }
        let helpers = [paths.helperPlist, paths.helperTool].filter { fileManager.fileExists(atPath: $0) }
        return LegacyLucidFound(apps: apps, sudoHelperFiles: helpers)
    }

    /// True when the offer should be shown: something is installed and the user did not tick "Don't ask again".
    func shouldOffer(defaults: UserDefaults) -> Bool {
        !defaults.bool(forKey: Self.suppressKey) && !detect().isEmpty
    }

    func remove(_ found: LegacyLucidFound, defaultsDomain: String = LegacyLucidPaths.bundleID) async -> LegacyLucidResult {
        var r = LegacyLucidResult()
        if !found.apps.isEmpty { await system.quitRunning(bundleID: LegacyLucidPaths.bundleID, timeout: 5) }
        for app in found.apps {
            // Must run before the app is deleted: it unregisters the SMAppService helper.
            let exe = app.appendingPathComponent("Contents/MacOS/Lucid")
            if fileManager.isExecutableFile(atPath: exe.path), !(await system.runUnregister(executable: exe, timeout: 10)) {
                // Keep the app: deleting it now would leave a Login Items entry nothing can remove.
                r.failures.append("Lucid did not answer, so it was kept: try again later, or switch its helper off in Login Items")
                continue
            }
            if await system.trash(app) { r.removedSomething = true } else { r.failures.append("could not move \(app.lastPathComponent) to the Trash") }
        }
        for extra in [paths.supportFolder, paths.cacheFolder] where fileManager.fileExists(atPath: extra.path) {
            if !(await system.trash(extra)) { r.failures.append("could not move \(extra.lastPathComponent) to the Trash") }
        }
        system.removeDefaults(domain: defaultsDomain)
        if !found.sudoHelperFiles.isEmpty {
            switch await admin.run(command: Self.adminCommand, prompt: "Spell wants to remove the old Lucid helper.") {
            case .ok: r.removedSomething = true
            case .cancelled: r.adminCancelled = true
            case .failed(_, let note): r.failures.append("the old system helper: \(note)")
            }
        }
        return r
    }
}

struct RealLegacyLucidSystem: LegacyLucidSystem {
    func quitRunning(bundleID: String, timeout: TimeInterval) async {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        guard !running.isEmpty else { return }
        running.forEach { $0.terminate() }
        let end = Date().addingTimeInterval(timeout)
        while Date() < end, running.contains(where: { !$0.isTerminated }) { try? await Task.sleep(for: .milliseconds(200)) }
    }

    func runUnregister(executable: URL, timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = executable
                p.arguments = ["--unregister-helper"]
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                let done = DispatchSemaphore(value: 0)
                p.terminationHandler = { _ in done.signal() }
                do { try p.run() } catch { cont.resume(returning: false); return }
                if done.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); cont.resume(returning: false); return }
                cont.resume(returning: p.terminationStatus == 0)
            }
        }
    }

    @MainActor private func recycle(_ url: URL) async -> Bool {
        await withCheckedContinuation { cont in
            NSWorkspace.shared.recycle([url]) { _, error in cont.resume(returning: error == nil) }
        }
    }
    func trash(_ url: URL) async -> Bool { await recycle(url) }

    func removeDefaults(domain: String) { UserDefaults.standard.removePersistentDomain(forName: domain) }
}

/// The alert, shown once per launch when the old app is found.
enum LegacyLucidOffer {
    @MainActor static func showIfNeeded(on window: NSWindow?, remover: LegacyLucidRemover = LegacyLucidRemover(),
                                        defaults: UserDefaults = .standard) {
        guard remover.shouldOffer(defaults: defaults) else { return }
        let found = remover.detect()
        TelemetryController.shared.feature(.legacyLucidOffered)
        let alert = NSAlert.make("Remove the old Lucid?", "Spell replaces Lucid. This removes Lucid and its helper.")
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Remove Lucid")
        alert.addButton(withTitle: "Not Now")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don\u{2019}t ask again"
        let finish: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            if alert.suppressionButton?.state == .on { defaults.set(true, forKey: LegacyLucidRemover.suppressKey) }
            guard response == .alertFirstButtonReturn else { TelemetryController.shared.feature(.legacyLucidDeclined); return }
            TelemetryController.shared.feature(.legacyLucidAccepted)
            Task { @MainActor in
                let result = await remover.remove(found)
                let a = NSAlert.make(result.failures.isEmpty && !result.adminCancelled ? "Lucid removed" : "Lucid was not fully removed", result.message)
                a.alertStyle = result.failures.isEmpty ? .informational : .warning
                if let window { a.beginSheetModal(for: window) { _ in } } else { a.runModal() }
            }
        }
        if let window { alert.beginSheetModal(for: window) { r in MainActor.assumeIsolated { finish(r) } } } else { finish(alert.runModal()) }
    }

    /// Waits for the first-launch consent sheet (if any) to be answered, then offers.
    @MainActor static func showAfterConsent(on window: NSWindow?) {
        guard LegacyLucidRemover().shouldOffer(defaults: .standard) else { return }
        func attempt(_ tries: Int) {
            if let window, window.attachedSheet != nil, tries > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { attempt(tries - 1) }
            } else { showIfNeeded(on: window) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { attempt(300) }
    }
}
