import AppKit
import Sparkle
import SpellShared

/// In-app updates through Sparkle 2. Plumbing only: no window, menu item or switch uses it yet.
///
/// Rules (each is a method or a test so it cannot drift):
/// - Nothing starts until the user has consented (`consentKey`); the consent screen comes with the UI.
///   The Info.plist has `SUEnableAutomaticChecks` = false, so Sparkle never asks by itself either.
/// - Never started in diagnostics or test-hook runs.
/// - A Homebrew install (a Caskroom folder for the cask exists) is updated by `brew upgrade --cask spell`, so Sparkle
///   is not started at all and `isHomebrew` tells the UI to say so.
/// - Updates are trusted by their EdDSA signature (`SUPublicEDKey`); the app itself is ad-hoc signed.
@MainActor
final class Updater {
    static let shared = Updater()

    /// UserDefaults key: the user said yes to update checks (set by the consent UI later).
    nonisolated static let consentKey = "updateChecksConsent"
    /// Where Homebrew keeps an installed cask: Apple silicon prefix first, then the Intel one.
    nonisolated static let defaultCaskroomPaths = ["/opt/homebrew/Caskroom/spell", "/usr/local/Caskroom/spell"]

    /// Pure rule, for tests: is any of the Caskroom folders there?
    nonisolated static func detectHomebrew(caskroomPaths: [String] = defaultCaskroomPaths,
                                           exists: (String) -> Bool = { var d: ObjCBool = false; return FileManager.default.fileExists(atPath: $0, isDirectory: &d) && d.boolValue }) -> Bool {
        caskroomPaths.contains(where: exists)
    }

    /// Pure rule, for tests: may Sparkle be started now?
    nonisolated static func mayStart(consent: Bool, isHomebrew: Bool, diagnostics: Bool, testHooks: Bool) -> Bool {
        consent && !isHomebrew && !diagnostics && !testHooks
    }

    let isHomebrew: Bool
    private let defaults: UserDefaults
    private var updater: SPUUpdater?
    private var started = false
    private let delegate = UpdaterDelegate()
    private(set) var lastStartError: String?

    init(defaults: UserDefaults = .standard, caskroomPaths: [String] = defaultCaskroomPaths, exists: ((String) -> Bool)? = nil) {
        self.defaults = defaults
        self.isHomebrew = exists.map { Updater.detectHomebrew(caskroomPaths: caskroomPaths, exists: $0) } ?? Updater.detectHomebrew(caskroomPaths: caskroomPaths)
    }

    var hasConsent: Bool { defaults.bool(forKey: Self.consentKey) }
    var isRunning: Bool { started }

    /// Call once at launch. Starts Sparkle (scheduled checks) only when `mayStart` allows it.
    func startIfAllowed(diagnostics: Bool, testHooks: Bool) {
        guard !started, Self.mayStart(consent: hasConsent, isHomebrew: isHomebrew, diagnostics: diagnostics, testHooks: testHooks) else { return }
        start(driver: SPUStandardUserDriver(hostBundle: .main, delegate: nil))
    }

    /// Hidden debug path (needs the diagnostics switch): SPELL_UPDATE_CHECK=1 (or =force) starts Sparkle with a headless
    /// driver that accepts and installs the update it finds and logs each step to SPELL_UPDATE_LOG. Used by the
    /// end-to-end test with local feeds; the update is still checked against SUPublicEDKey.
    func runDebugCheckIfRequested(env: [String: String], diagnostics: Bool) {
        // "1" respects the Homebrew rule; "force" ignores it (a test copy on a Mac whose real Spell came from brew).
        let mode = env["SPELL_UPDATE_CHECK"]
        guard diagnostics, !started, mode == "force" || (mode == "1" && !isHomebrew) else { return }
        let driver = HeadlessUpdateDriver(logPath: env["SPELL_UPDATE_LOG"])
        driver.log("debug check, bundle=\(Bundle.main.bundlePath)")
        start(driver: driver)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.updater?.checkForUpdates() }
    }

    private func start(driver: any SPUUserDriver) {
        let u = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: delegate)
        do { try u.start(); updater = u; started = true } catch { lastStartError = "\(error)" }   // no SpellLog code on purpose: a new code is a new telemetry word
    }

    /// A user-asked check (the "Check for Updates…" item, later). Starts Sparkle if it is not running; never on Homebrew.
    func checkForUpdates() {
        guard !isHomebrew else { return }
        if !started { start(driver: SPUStandardUserDriver(hostBundle: .main, delegate: nil)) }
        updater?.checkForUpdates()
    }
}

/// A user driver without a window, for the debug path only: says yes to everything and writes one line per step.
final class HeadlessUpdateDriver: NSObject, SPUUserDriver {
    private let path: String?
    init(logPath: String?) { path = logPath; super.init() }

    func log(_ s: String) {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let line = "\(ISO8601DateFormatter().string(from: Date())) [v\(ver) pid \(getpid())] \(s)\n"
        guard let path else { return }
        if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(Data(line.utf8)); h.closeFile() }
        else { try? line.write(toFile: path, atomically: false, encoding: .utf8) }
    }
    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) { log("permission request"); reply(SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false)) }
    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) { log("checking") }
    func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) { log("update found \(appcastItem.displayVersionString) build \(appcastItem.versionString)"); reply(.install) }
    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}
    func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) { log("no update: \(error.localizedDescription)"); acknowledgement() }
    func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) { let e = error as NSError; log("UPDATER ERROR \(e.domain) \(e.code): \(e.localizedDescription)"); acknowledgement() }
    func showDownloadInitiated(cancellation: @escaping () -> Void) { log("download started") }
    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) { log("expected length \(expectedContentLength)") }
    func showDownloadDidReceiveData(ofLength length: UInt64) {}
    func showDownloadDidStartExtractingUpdate() { log("extracting") }
    func showExtractionReceivedProgress(_ progress: Double) {}
    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) { log("ready to install and relaunch"); reply(.install) }
    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) { log("installing") }
    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) { log("installed, relaunched=\(relaunched)"); acknowledgement() }
    func showUpdateInFocus() {}
    func dismissUpdateInstallation() { log("dismiss") }
}

/// Every Spell release is a beta (pre-release) for now, and the appcast marks such items with the beta channel; an updater
/// that does not allow the channel would never see them. When a stable release exists, the UI decides which channels to allow.
final class UpdaterDelegate: NSObject, SPUUpdaterDelegate {
    static let channels: Set<String> = ["beta"]
    func allowedChannels(for updater: SPUUpdater) -> Set<String> { Self.channels }
}
