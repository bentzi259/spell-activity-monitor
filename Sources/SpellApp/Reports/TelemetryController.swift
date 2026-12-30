import AppKit
import Darwin
import SpellCore
import SpellDesign
import SpellReports
import SpellShared
import Network

/// The app's side of anonymous usage statistics (docs/PRIVACY.md): owns the engine, records the daily ping, page views and feature use,
/// counts `SpellLog` warnings and errors, measures a few performance buckets, and sends in batches every hour and at quit.
/// Nothing is recorded in diagnostics / test runs, and nothing is sent before the first-launch answer, with a switch off, or to the placeholder relay.
@MainActor
final class TelemetryController {
    static let shared = TelemetryController()

    let engine: TelemetryEngine
    private var timer: Timer?
    private var knownHelper: Telemetry.Helper?
    private var started = false
    private var startedAt = Date()
    private var perfDay = ""
    private var retry: DispatchWorkItem?
    private var lastEnsure = Date.distantPast
    private var pathMonitor: NWPathMonitor?
    private var pathWasUp = true

    private init() {
        // Same defaults as the reports (test runs may use their own suite).
        TelemetrySettings.current = TelemetrySettings(defaults: ReportsController.shared.settings.defaults)
        let env = ProcessInfo.processInfo.environment
        let dir = Diagnostics.enabled ? (env["SPELL_TELEMETRY_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? TelemetryStore.defaultDir) : TelemetryStore.defaultDir
        engine = TelemetryEngine(store: TelemetryStore(dir: dir), settings: .current)
    }

    /// Sending must not depend on one hourly timer: a Mac asleep or an app napping skips timers, and a send that failed right after wake
    /// (no network yet) used to wait for the next hour. So: a 15-minute check, a send shortly after wake, a send when the network comes
    /// back, and a retry timed to the back-off of a failed send. The engine itself decides whether anything may be sent.
    func start() {
        guard !started else { return }
        started = true; startedAt = Date()
        engine.attachLog()
        let t = Timer(timeInterval: 900, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        t.tolerance = 60
        RunLoop.main.add(t, forMode: .common); timer = t
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { MainActor.assumeIsolated { self?.tick() } }
        }
        NotificationCenter.default.addObserver(forName: TelemetrySettings.didChange, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self else { return }
                let came = up && !self.pathWasUp; self.pathWasUp = up
                if came { self.tick() }
            } }
        }
        m.start(queue: .global(qos: .utility)); pathMonitor = m
        // A performance sample once the app has settled (it needs the first-launch answer too, so `tick` tries again later).
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak self] in self?.tick() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.tick() }
        flushNow()
    }

    /// The latest helper state that is known; the daily ping waits for one (see `ensureDaily`).
    func observe(helper h: HelperHealth) {
        let m: Telemetry.Helper
        switch h {
        case .running: m = .running
        case .notRegistered: m = .notRegistered
        case .needsApproval: m = .needsApproval
        case .enabledNotAnswering: m = .notAnswering
        case .unknown: return
        }
        knownHelper = m
        // Samples come every second or two: look at the disk at most once a minute.
        if Date().timeIntervalSince(lastEnsure) > 60 { ensureDaily() }
    }

    private func tick() { ensureDaily(); ensurePerf(); flushNow() }

    /// Records today's daily ping once it can be: after the first-launch answer, and with the helper state known (or after 5 minutes without one).
    /// Called often and cheap; the store keeps it to one per UTC day, so a Mac that stays on for days sends one every day.
    private func ensureDaily() {
        lastEnsure = Date()
        guard started, engine.needsDaily(),
              let h = TelemetryEngine.helperForDaily(known: knownHelper, uptime: Date().timeIntervalSince(startedAt)) else { return }
        let motion = Telemetry.Motion(rawValue: MotionSetting.current.rawValue) ?? .full
        let picture = Telemetry.Picture(rawValue: OverviewPicture.current.rawValue) ?? .neuralCosmos
        let appearance = Telemetry.Appearance(rawValue: AppearanceSetting.resolve(stored: UserDefaults.standard.string(forKey: AppearanceSetting.key)).rawValue) ?? .system
        engine.recordDaily(helper: h, motion: motion, picture: picture, appearance: appearance)
    }

    /// One performance sample a day (the engine samples half of the days), tried once the app has settled and statistics are allowed.
    private func ensurePerf() {
        guard started, Date().timeIntervalSince(startedAt) > 85, TelemetrySettings.current.usageEnabled else { return }
        let day = TelemetryStore.utcDay(Date())
        guard perfDay != day else { return }
        perfDay = day
        recordPerf()
    }

    /// Sends now; after a failure, tries again when the back-off ends (not at the next hourly tick).
    private func flushNow() {
        Task.detached { [engine] in
            let outcome = await engine.flush()
            await MainActor.run { TelemetryController.shared.scheduleRetry(after: outcome, engine: engine) }
        }
    }
    private func scheduleRetry(after outcome: TelemetryEngine.Outcome, engine: TelemetryEngine) {
        guard case .retryLater = outcome, let at = engine.retryAt() else { return }
        retry?.cancel()
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.flushNow() } }
        retry = w
        DispatchQueue.main.asyncAfter(deadline: .now() + max(5, at.timeIntervalSinceNow + 1), execute: w)
    }

    func page(_ kind: ViewKind) { if let p = Telemetry.Page(rawValue: kind.rawValue) { engine.page(p) } }
    func settingsOpened() { engine.page(.settings); engine.feature(.settingsOpened) }
    func feature(_ f: Telemetry.Feature) { engine.feature(f) }

    /// A hero picture stopped presenting frames for `ms`: a bucket per picture, never the picture's contents. The watchdog gives the host's
    /// type name; the Overview picture is one class for all styles, so an unspecific name means the picture now selected.
    func stall(ownerTypeName: String, ms: Double) {
        let current = Telemetry.Picture(rawValue: OverviewPicture.current.rawValue) ?? .neuralCosmos
        engine.recordStall(picture: Telemetry.picture(forOwner: ownerTypeName, current: current), ms: ms)
    }

    // MARK: launch context

    static let lastVersionKey = "telemetryLastLaunchVersion"
    private(set) var launchContext: LaunchContext = .normal

    /// Call once, first thing in applicationDidFinishLaunching (the Apple event that launched the app is only current there).
    /// Login detection: macOS marks an app opened by a login item with `keyAELaunchedAsLogInItem` in the "open application" event, for
    /// SMAppService items too; that is exact, so it comes first. Fallback, when the event says nothing: the process began within three
    /// minutes of boot while Spell's "Open at login" item is on. "First" = the version differs from the one that last ran.
    func captureLaunchContext() {
        let defaults = ReportsController.shared.settings.defaults
        let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        let previous = defaults.string(forKey: Self.lastVersionKey)
        defaults.set(current, forKey: Self.lastVersionKey)
        let event = NSAppleEventManager.shared().currentAppleEvent
        var atLogin = event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        if !atLogin, let boot = Self.bootTime() {
            atLogin = LaunchContext.looksLikeLoginLaunch(secondsSinceBoot: Self.processStart().map { $0 - boot } ?? -1,
                                                         loginItemOn: LoginItem.isOn(LoginItem.makeDefault().status))
        }
        launchContext = LaunchContext.classify(previousVersion: previous, currentVersion: current, launchedAtLogin: atLogin)
        previousVersion = previous
    }
    /// The version that ran before this one (nil on a first install); the helper invitation uses it too.
    private(set) var previousVersion: String?
    private static func bootTime() -> Double? {
        var tv = timeval(); var size = MemoryLayout<timeval>.stride
        guard sysctlbyname("kern.boottime", &tv, &size, nil, 0) == 0 else { return nil }
        return Double(tv.tv_sec) + Double(tv.tv_usec) / 1e6
    }
    private static func processStart() -> Double? {
        var kp = kinfo_proc(); var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &kp, &size, nil, 0) == 0 else { return nil }
        return Double(kp.kp_proc.p_un.__p_starttime.tv_sec) + Double(kp.kp_proc.p_un.__p_starttime.tv_usec) / 1e6
    }

    /// Launch time (process start to now) and the peak memory so far, as buckets. Frame-drop rate is not measured (see `recordPerf`).
    private func recordPerf() {
        var info = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &info) { p in p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) } } == 0
        let peakMB = ok ? Double(info.ri_lifetime_max_phys_footprint) / 1_048_576 : nil
        // frameDropPercent stays nil: the only frame measurement is PerfLog, which is debug-only (it hooks every drawable's presented handler);
        // doing that for every user would cost more than the number is worth. HeroWatchdog reports stalls instead (`stall`).
        engine.recordPerf(launchMs: launchMilliseconds, frameDropPercent: nil, memoryMB: peakMB, launch: launchContext)
    }

    /// Time from process start to the first window, measured once at launch by `markWindowShown`.
    private var launchMilliseconds: Double?
    func markWindowShown() {
        var kp = kinfo_proc(); var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &kp, &size, nil, 0) == 0 else { return }
        let start = Double(kp.kp_proc.p_un.__p_starttime.tv_sec) + Double(kp.kp_proc.p_un.__p_starttime.tv_usec) / 1e6
        launchMilliseconds = max(0, (Date().timeIntervalSince1970 - start) * 1000)
    }

    /// At quit: a short last send (the process ends soon after, so this waits at most 2 s).
    func flushAtQuit() {
        guard !Diagnostics.enabled || ReportsSettings.localRelayOverride() != nil else { return }
        let sem = DispatchSemaphore(value: 0)
        Task.detached { [engine] in await engine.flush(); sem.signal() }
        _ = sem.wait(timeout: .now() + 2)
    }
}
