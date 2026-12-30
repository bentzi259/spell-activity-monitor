import AppKit
import SpellCore
import SpellHelperKit
import SpellReports
import SpellShared

/// Ties the rules (UpdateLogic.swift), Sparkle / the Homebrew check (Updater.swift) and the views together.
///
/// No polling: it looks at the window when something happens (a sheet begins or ends, the window becomes key, an offer arrives, a
/// button is pressed) and, when a time-based block is running (the quiet minute, "remind me later"), sets ONE timer for the moment it ends.
/// What it never does: open a window by itself at launch (the pill waits until the user clicks it), show anything new while a sheet is
/// on the window or within 60 s after one, or ask Sparkle anything before the user has answered the consent question.
@MainActor
final class UpdateCoordinator {
    static let shared = UpdateCoordinator()

    nonisolated static let remindKey = "updateRemindAfter"
    nonisolated static let remindVersionKey = "updateRemindVersion"
    nonisolated static let lastSeenKey = "updateLastSeenVersion"
    nonisolated static let notesKey = "updateNotes"
    static let noticeSeconds: TimeInterval = 6
    static let whatsNewDelay: TimeInterval = 1.5
    static let busyRetry: TimeInterval = 30

    private(set) var logic = UpdatePillLogic()
    private var whatsNewGate = UpdateGate(quietSeconds: 3)
    private let updater: Updater
    private let defaults: UserDefaults
    private weak var window: NSWindow?
    private weak var banner: UpdateBannerView?
    private var wake: Timer?
    private var cardPending = false
    private var cardShown = false
    private var whatsNew: (decision: WhatsNewDecision, version: String, bullets: [String])?
    private var keySince: Date?
    private var noticeUntil: Date?
    private var noticeText: String?
    private var forced = false
    /// The end-to-end test: the window is never key, so act as if it were.
    private var keyOverride = false
    private var observers: [NSObjectProtocol] = []

    var helperHealth: () -> HelperHealth = { .unknown }
    var isBusy: () -> Bool = { SpeedTestController.shared.state == .running }
    var now: () -> Date = { Date() }

    init(updater: Updater = .shared, defaults: UserDefaults = .standard) {
        self.updater = updater
        self.defaults = defaults
    }

    var versionProvider: () -> String = { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }
    var bundleVersion: String { versionProvider() }
    /// What's new / the notice waiting to be shown on this run (nil = nothing, or already shown for this version).
    var pendingWhatsNew: (decision: WhatsNewDecision, version: String)? { whatsNew.map { ($0.decision, $0.version) } }
    /// Shown (and so closed or dismissed in any way): never again for this version.
    func markWhatsNewSeen(_ version: String) { defaults.set(version, forKey: Self.lastSeenKey) }

    // MARK: start

    /// Once, when the window exists. `quietRun` = a diagnostics or test-hook run: no card, no What's new, no pill unless a hook forces one.
    func start(window: NSWindow, banner: UpdateBannerView, quietRun: Bool, keyOverride: Bool = false) {
        self.keyOverride = keyOverride
        self.window = window
        self.banner = banner
        logic.remindAfter = (defaults.object(forKey: Self.remindKey) as? Double).map { Date(timeIntervalSince1970: $0) }
        logic.remindVersion = defaults.string(forKey: Self.remindVersionKey)
        banner.onOpen = { [weak self] in self?.openOffer() }
        banner.onDismiss = { [weak self] in self?.dismissPill() }
        banner.onCardAnswer = { [weak self] yes in self?.answerCard(yes) }
        updater.onOffer = { [weak self] o in self?.received(o) }
        updater.onReadyToRestart = { [weak self] o in self?.received(o) }
        updater.onUpdateWindow = { [weak self] open in self?.logic.updateWindowOpen = open; self?.tick() }
        updater.onChoice = { [weak self] c in self?.chose(c) }
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: NSWindow.willBeginSheetNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sheetBegan() }
            },
            nc.addObserver(forName: NSWindow.didEndSheetNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sheetEnded() }
            },
            nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.keySince = self?.now(); self?.tick() }
            },
            nc.addObserver(forName: Updater.didChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            },
        ]
        // The first-launch box is presented before this runs: count a sheet that is already there.
        logic.gate.resync(sheetUp: window.attachedSheet != nil, now: now())
        whatsNewGate.resync(sheetUp: window.attachedSheet != nil, now: now())
        guard !quietRun else { return }
        let firstLaunchAnswered = !TelemetrySettings.current.needsAnswer
        cardPending = UpdateConsentState.resolve(answer: updater.consentAnswer, firstLaunchAnswered: firstLaunchAnswered) == .needsCard
        planWhatsNew(isExistingUser: firstLaunchAnswered)
        if window.isKeyWindow || keyOverride { keySince = now() }
        tick()
    }

    private func sheetBegan() {
        logic.gate.sheetBegan(); whatsNewGate.sheetBegan()
    }
    private func sheetEnded() {
        let t = now()
        logic.gate.sheetEnded(now: t); whatsNewGate.sheetEnded(now: t)
        tick()
    }

    /// Compares this run's version with the last one stored and queues the sheet or the one-line notice.
    func planWhatsNew(isExistingUser: Bool) {
        let current = bundleVersion
        let notes = (defaults.dictionary(forKey: Self.notesKey) as? [String: [String]])?[current] ?? []
        let userInstalled = defaults.bool(forKey: Updater.userInstalledKey)
        let d = WhatsNewPolicy.decide(lastSeen: defaults.string(forKey: Self.lastSeenKey), current: current, isExistingUser: isExistingUser, highlights: notes, userInstalled: userInstalled)
        if d == .nothing { defaults.set(current, forKey: Self.lastSeenKey) } else { whatsNew = (d, current, notes) }
    }

    // MARK: events

    private func received(_ offer: UpdateOffer) {
        saveNotes(offer)
        logic.receive(offer)
        tick()
    }

    private func chose(_ c: Updater.Choice) {
        switch c {
        case .install: TelemetryController.shared.feature(.updateStarted); logic.clear()
        case .skip: logic.skip()
        case .dismiss: dismissPill(); return
        }
        tick()
    }

    func dismissPill() {
        logic.dismiss(now: now())
        defaults.set(logic.remindAfter?.timeIntervalSince1970, forKey: Self.remindKey)
        defaults.set(logic.remindVersion, forKey: Self.remindVersionKey)
        tick()
    }

    /// "Turn on" = yes; "Not now" and the card's x = no. Either way it is saved, the card never returns, and Settings can change it.
    func answerCard(_ yes: Bool) {
        cardPending = false; cardShown = false
        TelemetryController.shared.feature(yes ? .updateCardOn : .updateCardDeclined)
        updater.setConsent(yes)
        tick()
    }

    /// The pill was clicked: Sparkle's standard window (Install & Relaunch / Remind Me Later / Skip This Version), on Homebrew our sheet,
    /// and for a finished auto-install download the restart itself.
    func openOffer() {
        guard let offer = logic.offer else { return }
        TelemetryController.shared.feature(.updateStarted)
        if offer.readyToRestart { updater.restartNow() }
        else if updater.isHomebrew { presentHomebrew(offer, on: window) }
        else { updater.checkForUpdates() }
    }

    /// "Check for Updates…" and Settings > Check Now. The answer to a question the user asked is shown at once (no quiet period), on the
    /// window that asked, and after a sheet that window already has.
    func checkNow(from asking: NSWindow? = nil) {
        guard updater.canCheck else { return }
        guard updater.isHomebrew else { updater.checkForUpdates(); return }
        let target = Self.hostWindow(asking) ?? window
        Task { @MainActor [weak target] in
            switch await updater.checkHomebrew() {
            case .update(let o):
                saveNotes(o); logic.receive(o)
                Self.whenFree(target) { w in self.presentHomebrew(o, on: w) }
            case .upToDate: Self.whenFree(target) { w in self.info(UpdateCopy.upToDateTitle, UpdateCopy.upToDateBody(version: self.bundleVersion), on: w) }
            case .failed: Self.whenFree(target) { w in self.info(UpdateCopy.offlineTitle, UpdateCopy.offlineBody, on: w) }
            }
        }
    }

    /// A sheet's own window is not a host: use the window it hangs from.
    static func hostWindow(_ w: NSWindow?) -> NSWindow? { (w ?? NSApp.keyWindow).map { $0.sheetParent ?? $0 } }

    /// Runs `body` now, or when the window's current sheet ends.
    static func whenFree(_ w: NSWindow?, _ body: @escaping @MainActor (NSWindow?) -> Void) {
        guard let w, w.attachedSheet != nil else { body(w); return }
        let box = TokenBox()
        box.token = NotificationCenter.default.addObserver(forName: NSWindow.didEndSheetNotification, object: w, queue: .main) { _ in
            MainActor.assumeIsolated {
                if let t = box.token { NotificationCenter.default.removeObserver(t) }
                whenFree(w, body)
            }
        }
    }

    private func info(_ title: String, _ body: String, on w: NSWindow?) {
        let a = NSAlert.make(title, body)
        a.alertStyle = .informational
        if let w { a.beginSheetModal(for: w) { _ in } } else { a.runModal() }
    }

    func presentHomebrew(_ offer: UpdateOffer, on host: NSWindow?) {
        guard let host else { return }
        HomebrewSheet(parent: host, offer: offer, onRemind: { [weak self] in self?.dismissPill() }, onSkip: { [weak self] in
            self?.updater.skipHomebrew(version: offer.version); self?.logic.skippedVersion = offer.version; self?.logic.clear(); self?.tick()
        }).present()
    }

    // MARK: looking at the window

    /// One look: what may be on screen now, then one timer for the next time-based change (if any).
    func tick() {
        let t = now()
        if cardPending, updater.consentAnswer != nil, !forced { cardPending = false; cardShown = false }   // answered in Settings or the first-launch box
        let sheetUp = window?.attachedSheet != nil || NSApp.modalWindow != nil
        logic.gate.resync(sheetUp: sheetUp, now: t)
        whatsNewGate.resync(sheetUp: sheetUp, now: t)
        let key = forced || keyOverride || (window?.isKeyWindow ?? false)
        let content = bannerContent(now: t, key: key, sheetUp: sheetUp)
        switch content {
        case .pill, .restart:
            if !logic.shown { TelemetryController.shared.feature(.updatePillShown) }
            logic.markShown()
        case .card: cardShown = true
        default: break
        }
        banner?.set(content)
        showWhatsNewIfReady(now: t, key: key, sheetUp: sheetUp)
        scheduleWake(now: t, key: key)
    }

    func receiveOfferForTesting(_ o: UpdateOffer) { logic.receive(o) }

    func bannerContent(now t: Date, key: Bool, sheetUp: Bool) -> UpdateBannerContent? {
        if let until = noticeUntil {
            if t < until, let v = noticeText { return .notice(v) }
            noticeUntil = nil; noticeText = nil
        }
        if cardPending, cardShown || (key && !sheetUp && logic.gate.isQuiet(now: t)) { return .card }
        if let o = logic.offer, logic.isVisible(now: t, windowKey: key, busy: isBusy()) {
            return o.readyToRestart ? .restart(version: o.version, critical: o.critical) : .pill(version: o.version, critical: o.critical)
        }
        return nil
    }

    private func showWhatsNewIfReady(now t: Date, key: Bool, sheetUp: Bool) {
        guard let w = whatsNew, key, !sheetUp, whatsNewGate.isQuiet(now: t) else { return }
        if !forced { guard let since = keySince, t.timeIntervalSince(since) >= Self.whatsNewDelay else { return } }
        whatsNew = nil
        markWhatsNewSeen(w.version)
        defaults.removeObject(forKey: Updater.userInstalledKey)
        switch w.decision {
        case .sheet(let silent): presentWhatsNew(version: w.version, bullets: w.bullets, silent: silent)
        case .notice:
            noticeText = UpdateCopy.notice(updatedTo: w.version)
            noticeUntil = t.addingTimeInterval(Self.noticeSeconds)
            banner?.set(.notice(noticeText!))
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [.announcement: noticeText!, .priority: NSAccessibilityPriorityLevel.low.rawValue])
        case .nothing: break
        }
    }

    func presentWhatsNew(version: String, bullets: [String], silent: Bool) {
        let effective = MotionSetting.effective.rawValue
        WhatsNewSheet(parent: window, version: version, silent: silent, bullets: bullets, helperChanged: helperHealth() == .needsApproval,
                      shimmer: WhatsNewPolicy.shimmers(effective: effective), fadeBullets: WhatsNewPolicy.fadesBullets(effective: effective),
                      onSeeAll: { NSWorkspace.shared.open(UpdateCopy.releaseURL(version: version)) }).present()
    }

    /// The earliest moment something waiting could change by time alone. One-shot; nothing runs while there is nothing to wait for.
    private func scheduleWake(now t: Date, key: Bool) {
        wake?.invalidate(); wake = nil
        var next: [Date] = []
        if let d = logic.wakeTime(now: t) { next.append(d) }
        if cardPending, !cardShown, let d = logic.gate.wakeTime(now: t) { next.append(d) }
        if whatsNew != nil, let d = whatsNewGate.wakeTime(now: t) { next.append(d) }
        if whatsNew != nil, key, let since = keySince, t.timeIntervalSince(since) < Self.whatsNewDelay { next.append(since.addingTimeInterval(Self.whatsNewDelay)) }
        if let n = noticeUntil, n > t { next.append(n) }
        if logic.offer != nil, !logic.shown, key, isBusy() { next.append(t.addingTimeInterval(Self.busyRetry)) }
        guard let at = next.min() else { return }
        let w = Timer(fireAt: at.addingTimeInterval(0.05), interval: 0, target: self, selector: #selector(wakeFired), userInfo: nil, repeats: false)
        w.tolerance = 0.5
        RunLoop.main.add(w, forMode: .common)
        wake = w
    }
    @objc private func wakeFired() { wake = nil; tick() }

    /// For tests: is a wake-up timer set?
    var hasWake: Bool { wake != nil }

    private func saveNotes(_ o: UpdateOffer) {
        guard !o.highlights.isEmpty else { return }
        var all = (defaults.dictionary(forKey: Self.notesKey) as? [String: [String]]) ?? [:]
        all[o.version] = o.highlights
        if all.count > 5 { for k in all.keys.sorted(by: { UpdateVersion.isNewer($1, than: $0) }).prefix(all.count - 5) { all.removeValue(forKey: k) } }
        defaults.set(all, forKey: Self.notesKey)
    }

    // MARK: test hook (diagnostics only): SPELL_UPDATE_UI=pill|critical|restart|restart-critical|brew|whatsnew|whatsnew-silent|notice|card

    static let sampleOffer = UpdateOffer(version: "0.11.0", build: "6", critical: false,
                                         highlights: ["Check for updates from inside Spell", "Battery page shows the cycle count", "Memory page opens 40% faster"],
                                         hasFixes: true, sizeBytes: 4_300_000)

    func applyHook(_ name: String) {
        forced = true
        switch name {
        case "pill": logic.receive(Self.sampleOffer)
        case "critical": var o = Self.sampleOffer; o.critical = true; logic.receive(o)
        case "restart": var o = Self.sampleOffer; o.readyToRestart = true; logic.receive(o)
        case "restart-critical": var o = Self.sampleOffer; o.critical = true; o.readyToRestart = true; logic.receive(o)
        case "brew": presentHomebrew(Self.sampleOffer, on: window)
        case "whatsnew": presentWhatsNew(version: "0.11.0", bullets: Self.sampleOffer.highlights, silent: false)
        case "whatsnew-silent": presentWhatsNew(version: "0.11.0", bullets: Self.sampleOffer.highlights, silent: true)
        case "notice": whatsNew = (.notice, "0.10.3", [])
        case "card": cardPending = true
        default: break
        }
        tick()
    }
}

private final class TokenBox: @unchecked Sendable { var token: NSObjectProtocol? }
