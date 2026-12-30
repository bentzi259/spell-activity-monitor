import AppKit
import Sparkle
import SpellShared

/// In-app updates. Sparkle 2 does the downloading, the signature check and the install; this class decides when it may run,
/// keeps the settings, and hands what it finds to `UpdateCoordinator` (the sidebar pill and the sheets).
///
/// Rules (each is a method or a test so it cannot drift):
/// - No automatic check before the user has said yes (`consentKey`). The Info.plist has `SUEnableAutomaticChecks` = false, so
///   Sparkle never asks by itself either. A check the user asks for (menu, Settings) needs no earlier answer.
/// - Never started in diagnostics or test-hook runs (`configure` says which run this is; until then nothing starts).
/// - A Homebrew install (a Caskroom folder for the cask exists) is updated by `brew upgrade --cask spell`. Sparkle is never
///   created there: `checkHomebrew` reads the appcast with XMLParser and only reports. It has no download or install code, so
///   it cannot install; a Sparkle updater whose delegate "blocks" the install would still carry the whole install path.
/// - Updates are trusted by their EdDSA signature (`SUPublicEDKey`); the app itself is ad-hoc signed.
@MainActor
final class Updater {
    /// SPELL_UPDATE_BREW=0|1 (diagnostics only) forces the Homebrew answer: a test copy on a Mac that has the cask installed.
    static let shared: Updater = {
        let forced = Diagnostics.enabled ? ProcessInfo.processInfo.environment["SPELL_UPDATE_BREW"] : nil
        return Updater(exists: forced.map { v in { _ in v == "1" } })
    }()

    /// UserDefaults key: the user said yes (true) or no (false) to automatic update checks. Absent = not asked yet.
    nonisolated static let consentKey = "updateChecksConsent"
    nonisolated static let betaKey = "updateIncludeBetas"
    nonisolated static let lastCheckedKey = "updateLastChecked"
    /// The version a Homebrew user chose to skip (Sparkle keeps its own list for the other installs).
    nonisolated static let skippedKey = "updateSkippedVersion"
    /// Sparkle's own key for "download and install automatically" (read and written by Sparkle too).
    nonisolated static let autoInstallKey = "SUAutomaticallyUpdate"
    /// Set when the user pressed Install, so the next launch says "is now" and not "updated to".
    nonisolated static let userInstalledKey = "updateUserInstalled"
    static let didChange = Notification.Name("SpellUpdaterSettingsDidChange")
    /// First check after launch; then Sparkle's own daily schedule (and the daily timer on Homebrew).
    static let firstCheckDelay: TimeInterval = 10
    static let interval: TimeInterval = 24 * 3600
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

    /// Releases are on the default channel (scripts/appcast.py marks one beta only on request), so the beta switch starts off.
    nonisolated static let betasDefault = false
    /// Set when a feed holds a beta-channel item newer than this build: only then does Settings show "Include beta versions".
    nonisolated static let betaSeenKey = "updateBetaSeen"
    nonisolated static func allowedChannels(defaults: UserDefaults) -> Set<String> {
        (defaults.object(forKey: betaKey) as? Bool ?? betasDefault) ? ["beta"] : []
    }

    typealias FeedFetch = @Sendable (URL) async throws -> Data

    enum HomebrewResult: Equatable { case update(UpdateOffer), upToDate, failed }
    enum Choice { case install, skip, dismiss }

    let isHomebrew: Bool
    private let defaults: UserDefaults
    private let feedFetch: FeedFetch
    private let currentBuild: String
    private var updater: SPUUpdater?
    private var started = false
    private var suppressed = true          // until `configure` says this is a normal run
    private let delegate = UpdaterDelegate()
    private var brewTimer: Timer?
    private(set) var isCheckingHomebrew = false
    private(set) var lastStartError: String?

    /// The coordinator listens here (set once at launch).
    var onOffer: ((UpdateOffer) -> Void)?
    /// Auto-install: the update is downloaded and waits for a restart (the closure installs it at once).
    var onReadyToRestart: ((UpdateOffer) -> Void)?
    private var restartBlock: (() -> Void)?
    var onUpdateWindow: ((Bool) -> Void)?
    var onChoice: ((Choice) -> Void)?

    init(defaults: UserDefaults = .standard, caskroomPaths: [String] = defaultCaskroomPaths, exists: ((String) -> Bool)? = nil, feedFetch: FeedFetch? = nil, currentBuild: String? = nil) {
        self.defaults = defaults
        self.currentBuild = currentBuild ?? Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        self.feedFetch = feedFetch ?? Updater.fetchFeed
        self.isHomebrew = exists.map { Updater.detectHomebrew(caskroomPaths: caskroomPaths, exists: $0) } ?? Updater.detectHomebrew(caskroomPaths: caskroomPaths)
        delegate.owner = self
    }

    // MARK: settings

    /// nil = not asked yet.
    var consentAnswer: Bool? { defaults.object(forKey: Self.consentKey) as? Bool }
    var hasConsent: Bool { consentAnswer == true }
    var isRunning: Bool { started }
    var includeBetas: Bool {
        get { defaults.object(forKey: Self.betaKey) as? Bool ?? Self.betasDefault }
        set { defaults.set(newValue, forKey: Self.betaKey); NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }
    /// Sparkle reads and writes the same key; the live property is set too when Sparkle is running.
    var autoInstall: Bool {
        get { defaults.bool(forKey: Self.autoInstallKey) }
        set { defaults.set(newValue, forKey: Self.autoInstallKey); updater?.automaticallyDownloadsUpdates = newValue; NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }
    /// The beta row is shown when a beta is on offer, or when the user already switched betas on.
    var showsBetaRow: Bool { includeBetas || defaults.bool(forKey: Self.betaSeenKey) }
    func noteBetaItems(_ versions: [(channel: String?, build: String)]) {
        let seen = versions.contains { $0.channel == "beta" && UpdateVersion.isNewer($0.build, than: currentBuild) }
        if seen != defaults.bool(forKey: Self.betaSeenKey) { defaults.set(seen, forKey: Self.betaSeenKey); NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }
    /// Installs the downloaded update now and relaunches (auto-install mode).
    func restartNow() { restartBlock?() }

    /// The option is greyed out without automatic checks and on a Homebrew install.
    var autoInstallAvailable: Bool { hasConsent && !isHomebrew }
    var lastChecked: Date? { (defaults.object(forKey: Self.lastCheckedKey) as? Double).map { Date(timeIntervalSince1970: $0) } }
    var canCheck: Bool { isHomebrew ? !isCheckingHomebrew : (updater?.canCheckForUpdates ?? true) }
    var skippedHomebrewVersion: String? { defaults.string(forKey: Self.skippedKey) }
    func skipHomebrew(version: String) { defaults.set(version, forKey: Self.skippedKey) }

    func recordCheck(now: Date = Date()) {
        defaults.set(now.timeIntervalSince1970, forKey: Self.lastCheckedKey)
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    /// The user's answer (first-launch box, the one-time card, either Settings switch).
    /// `checkAfter`: seconds until the first check. The first-launch box passes 60 so the check never lands on the box's quiet minute.
    func setConsent(_ on: Bool, checkAfter: TimeInterval = 1) {
        defaults.set(on, forKey: Self.consentKey)
        if on {
            if isHomebrew { armHomebrewTimer(firstAfter: checkAfter) }
            else if started { updater?.automaticallyChecksForUpdates = true }
            else if !suppressed {
                startIfAllowed(diagnostics: false, testHooks: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + checkAfter) { [weak self] in self?.checkInBackground() }
            }
        } else {
            updater?.automaticallyChecksForUpdates = false
            brewTimer?.invalidate(); brewTimer = nil
        }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    // MARK: start

    /// Call once at launch with what kind of run this is. Nothing starts before this.
    func configure(diagnostics: Bool, testHooks: Bool) { suppressed = diagnostics || testHooks }

    /// The first check runs `firstCheckDelay` s after launch (never at launch), then daily. Without consent nothing happens at all.
    func scheduleLaunchChecks() {
        guard !suppressed, hasConsent else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.firstCheckDelay) { [weak self] in
            guard let self, self.hasConsent else { return }
            if self.isHomebrew { self.armHomebrewTimer(firstAfter: 0) }
            else { self.startIfAllowed(diagnostics: false, testHooks: false); self.checkInBackground() }
        }
    }

    /// Starts Sparkle (scheduled checks) only when `mayStart` allows it.
    func startIfAllowed(diagnostics: Bool, testHooks: Bool) {
        guard !started, Self.mayStart(consent: hasConsent, isHomebrew: isHomebrew, diagnostics: diagnostics, testHooks: testHooks) else { return }
        start(driver: SPUStandardUserDriver(hostBundle: .main, delegate: delegate))
    }

    private func checkInBackground() {
        guard let u = updater, started, !u.sessionInProgress else { return }
        u.checkForUpdatesInBackground()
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
        u.updateCheckInterval = Self.interval
        u.automaticallyChecksForUpdates = hasConsent
        u.sendsSystemProfile = false
        u.userAgentString = "Spell/\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0")"   // plain: no Sparkle version, no system profile
        do { try u.start(); updater = u; started = true } catch { lastStartError = "\(error)" }   // no SpellLog code on purpose: a new code is a new telemetry word
    }

    /// A user-asked check (menu item, Settings). Starts Sparkle if it is not running; never on Homebrew (use `checkHomebrew`).
    func checkForUpdates() {
        guard !isHomebrew else { return }
        if !started { start(driver: SPUStandardUserDriver(hostBundle: .main, delegate: delegate)) }
        updater?.checkForUpdates()
    }

    // MARK: Homebrew

    /// Fetches and reads the feed. Never downloads, never installs.
    func checkHomebrew() async -> HomebrewResult {
        isCheckingHomebrew = true
        defer { isCheckingHomebrew = false }
        guard let s = Bundle.main.infoDictionary?["SUFeedURL"] as? String ?? defaultFeed, let url = URL(string: s), url.scheme == "https" else { return .failed }
        guard let data = try? await feedFetch(url) else { return .failed }
        recordCheck()
        let entries = AppcastReader.parse(data)
        noteBetaItems(entries.map { ($0.channel, $0.build) })
        guard !entries.isEmpty else { return .failed }
        let build = currentBuild
        let os = ProcessInfo.processInfo.operatingSystemVersion
        guard let best = HomebrewFeed.best(entries, currentBuild: build, osVersion: "\(os.majorVersion).\(os.minorVersion)", allowBeta: includeBetas, skipped: skippedHomebrewVersion) else { return .upToDate }
        return .update(HomebrewFeed.offer(from: best))
    }
    private var defaultFeed: String? { "https://github.com/bentzi259/spell-activity-monitor/releases/download/appcast/appcast.xml" }

    private func armHomebrewTimer(firstAfter: TimeInterval) {
        brewTimer?.invalidate()
        DispatchQueue.main.asyncAfter(deadline: .now() + firstAfter) { [weak self] in
            guard let self, self.hasConsent, self.isHomebrew else { return }
            Task { @MainActor in if case .update(let o) = await self.checkHomebrew() { self.onOffer?(o) } }
        }
        let t = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.hasConsent else { return }
                Task { @MainActor in if case .update(let o) = await self.checkHomebrew() { self.onOffer?(o) } }
            }
        }
        t.tolerance = 600
        RunLoop.main.add(t, forMode: .common)
        brewTimer = t
    }

    /// Plain GET of the feed: no cookies, no cache, a plain user agent, no ID.
    nonisolated static func fetchFeed(_ url: URL) async throws -> Data {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        var req = URLRequest(url: url)
        req.setValue("Spell/\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0")", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession(configuration: cfg).data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    // MARK: Sparkle callbacks (from UpdaterDelegate, main thread)

    fileprivate func sparkleWillShow(_ item: SUAppcastItem, handledBySparkle: Bool, userInitiated: Bool) {
        let n = ReleaseNotes.parse(html: item.itemDescription ?? "")
        let offer = UpdateOffer(version: item.displayVersionString, build: item.versionString, critical: item.isCriticalUpdate,
                                highlights: n.highlights, hasFixes: !n.fixes.isEmpty, sizeBytes: item.contentLength)
        onOffer?(offer)
        if handledBySparkle { onUpdateWindow?(true) }
    }
    fileprivate func sparkleLoaded(_ items: [SUAppcastItem]) { recordCheck(); noteBetaItems(items.map { ($0.channel, $0.versionString) }) }
    fileprivate func sparkleWillInstallOnQuit(_ item: SUAppcastItem, now install: @escaping () -> Void) {
        restartBlock = install
        let n = ReleaseNotes.parse(html: item.itemDescription ?? "")
        var o = UpdateOffer(version: item.displayVersionString, build: item.versionString, critical: item.isCriticalUpdate, highlights: n.highlights, hasFixes: !n.fixes.isEmpty, sizeBytes: item.contentLength)
        o.readyToRestart = true
        onReadyToRestart?(o)
    }
    fileprivate func sparkleSessionEnded() { onUpdateWindow?(false) }
    fileprivate func sparkleChoice(_ c: SPUUserUpdateChoice) {
        switch c {
        case .install: defaults.set(true, forKey: Self.userInstalledKey); onChoice?(.install)
        case .skip: onChoice?(.skip)
        case .dismiss: onChoice?(.dismiss)
        @unknown default: onChoice?(.dismiss)
        }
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

/// Sparkle's two delegates in one object. Gentle reminders: a scheduled update is never shown by Sparkle (no window at launch); the
/// sidebar pill shows it, and a click on the pill asks Sparkle for its standard window.
@MainActor
final class UpdaterDelegate: NSObject, @MainActor SPUUpdaterDelegate, @MainActor SPUStandardUserDriverDelegate {
    weak var owner: Updater?

    func allowedChannels(for updater: SPUUpdater) -> Set<String> { Updater.allowedChannels(defaults: .standard) }

    var supportsGentleScheduledUpdateReminders: Bool { true }
    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool { false }
    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        owner?.sparkleWillShow(update, handledBySparkle: handleShowingUpdate, userInitiated: state.userInitiated)
    }
    func standardUserDriverWillFinishUpdateSession() { owner?.sparkleSessionEnded() }
    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate updateItem: SUAppcastItem, state: SPUUserUpdateState) {
        owner?.sparkleChoice(choice)
    }
    func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) { owner?.sparkleLoaded(appcast.items) }
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        owner?.sparkleWillInstallOnQuit(item, now: immediateInstallHandler)
        return true   // we own the restart: the pill offers it; Sparkle still installs on quit either way
    }
}
