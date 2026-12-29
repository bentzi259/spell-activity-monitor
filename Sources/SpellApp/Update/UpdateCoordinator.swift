import AppKit
import SpellCore
import SpellHelperKit
import SpellReports
import SpellShared

/// Ties the rules (UpdateLogic.swift), Sparkle / the Homebrew check (Updater.swift) and the views together. It owns the one
/// `UpdatePillLogic`, looks at the window once every 2 s while there is something to show, and stops looking when there is not.
///
/// What it never does: open a window by itself at launch (the pill waits until the user clicks it), show anything while a sheet is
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

    private(set) var logic = UpdatePillLogic()
    private var whatsNewGate = UpdateGate(quietSeconds: 3)
    private let updater: Updater
    private let defaults: UserDefaults
    private weak var window: NSWindow?
    private weak var banner: UpdateBannerView?
    private var timer: Timer?
    private var cardPending = false
    private var whatsNew: (decision: WhatsNewDecision, version: String, bullets: [String])?
    private var keySince: Date?
    private var noticeUntil: Date?
    private var forced = false
    private var observer: NSObjectProtocol?

    var helperHealth: () -> HelperHealth = { .unknown }
    var isBusy: () -> Bool = { SpeedTestController.shared.state == .running }
    var now: () -> Date = { Date() }

    init(updater: Updater = .shared, defaults: UserDefaults = .standard) {
        self.updater = updater
        self.defaults = defaults
    }

    var bundleVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }

    // MARK: start

    /// Once, when the window exists. `quietRun` = a diagnostics or test-hook run: no card, no What's new, no pill unless a hook forces one.
    func start(window: NSWindow, banner: UpdateBannerView, quietRun: Bool) {
        self.window = window
        self.banner = banner
        logic.remindAfter = (defaults.object(forKey: Self.remindKey) as? Double).map { Date(timeIntervalSince1970: $0) }
        logic.remindVersion = defaults.string(forKey: Self.remindVersionKey)
        banner.onOpen = { [weak self] in self?.openOffer() }
        banner.onDismiss = { [weak self] in self?.dismissPill() }
        banner.onCardAnswer = { [weak self] yes in self?.answerCard(yes) }
        updater.onOffer = { [weak self] o in self?.received(o) }
        updater.onUpdateWindow = { [weak self] open in self?.logic.updateWindowOpen = open; self?.tick() }
        updater.onChoice = { [weak self] c in self?.chose(c) }
        observer = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.keySince = self?.now(); self?.tick() }
        }
        guard !quietRun else { return }
        let firstLaunchAnswered = !TelemetrySettings.current.needsAnswer
        cardPending = UpdateConsentState.resolve(answer: updater.consentAnswer, firstLaunchAnswered: firstLaunchAnswered) == .needsCard
        planWhatsNew(isExistingUser: firstLaunchAnswered)
        if window.isKeyWindow { keySince = now() }
        ensureTimer()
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
        ensureTimer(); tick()
    }

    private func chose(_ c: Updater.Choice) {
        switch c {
        case .install: logic.clear()
        case .skip: logic.skip()
        case .dismiss: dismissPill()
        }
        tick()
    }

    func dismissPill() {
        logic.dismiss(now: now())
        defaults.set(logic.remindAfter?.timeIntervalSince1970, forKey: Self.remindKey)
        defaults.set(logic.remindVersion, forKey: Self.remindVersionKey)
        tick()
    }

    private func answerCard(_ yes: Bool) {
        cardPending = false
        updater.setConsent(yes)
        tick()
    }

    /// The pill was clicked: Sparkle's standard window (Install & Relaunch / Remind Me Later / Skip This Version), or on Homebrew our sheet.
    func openOffer() {
        guard let offer = logic.offer else { return }
        if updater.isHomebrew { presentHomebrew(offer) } else { updater.checkForUpdates() }
    }

    /// "Check for Updates…" and Settings > Check Now. The answer to a question the user asked is shown at once (no quiet period).
    func checkNow() {
        guard updater.canCheck else { return }
        guard updater.isHomebrew else { updater.checkForUpdates(); return }
        Task { @MainActor in
            switch await updater.checkHomebrew() {
            case .update(let o): saveNotes(o); logic.receive(o); presentHomebrew(o)
            case .upToDate: info(UpdateCopy.upToDateTitle, UpdateCopy.upToDateBody(version: bundleVersion))
            case .failed: info(UpdateCopy.offlineTitle, UpdateCopy.offlineBody)
            }
        }
    }

    private func info(_ title: String, _ body: String) {
        let a = NSAlert.make(title, body)
        a.alertStyle = .informational
        if let window { a.beginSheetModal(for: window) { _ in } } else { a.runModal() }
    }

    func presentHomebrew(_ offer: UpdateOffer) {
        guard let window else { return }
        HomebrewSheet(parent: window, offer: offer, onRemind: { [weak self] in self?.dismissPill() }, onSkip: { [weak self] in
            self?.updater.skipHomebrew(version: offer.version); self?.logic.skippedVersion = offer.version; self?.logic.clear(); self?.tick()
        }).present()
    }

    // MARK: looking at the window

    private var isIdle: Bool { logic.offer == nil && !cardPending && whatsNew == nil && noticeUntil == nil && !forced }

    private func ensureTimer() {
        guard timer == nil, !isIdle else { return }
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// One look: what may be on screen now. Cheap, and the timer stops when there is nothing left to show.
    func tick() {
        let t = now()
        if cardPending, updater.consentAnswer != nil, !forced { cardPending = false }   // answered in Settings or the first-launch box
        let sheetUp = window?.attachedSheet != nil || NSApp.modalWindow != nil
        logic.gate.observe(sheetUp: sheetUp, now: t)
        whatsNewGate.observe(sheetUp: sheetUp, now: t)
        let key = forced || (window?.isKeyWindow ?? false)
        banner?.set(bannerContent(now: t, key: key, sheetUp: sheetUp))
        showWhatsNewIfReady(now: t, key: key, sheetUp: sheetUp)
        if isIdle { timer?.invalidate(); timer = nil }
    }

    func bannerContent(now t: Date, key: Bool, sheetUp: Bool) -> UpdateBannerContent? {
        if let until = noticeUntil {
            if t < until, let v = noticeText { return .notice(v) }
            noticeUntil = nil; noticeText = nil
        }
        if cardPending, key, !sheetUp, logic.gate.isQuiet(now: t) { return .card }
        if let o = logic.offer, logic.isVisible(now: t, windowKey: key, busy: isBusy()), !sheetUp { return .pill(version: o.version, critical: o.critical) }
        return nil
    }
    private var noticeText: String?

    private func showWhatsNewIfReady(now t: Date, key: Bool, sheetUp: Bool) {
        guard let w = whatsNew, key, !sheetUp, whatsNewGate.isQuiet(now: t) else { return }
        if !forced { guard let since = keySince, t.timeIntervalSince(since) >= Self.whatsNewDelay else { return } }
        whatsNew = nil
        defaults.set(w.version, forKey: Self.lastSeenKey)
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
        WhatsNewSheet(parent: window, version: version, silent: silent, bullets: bullets, helperChanged: helperHealth() == .needsApproval,
                      shimmer: WhatsNewPolicy.shimmers(effective: MotionSetting.effective.rawValue),
                      onSeeAll: { NSWorkspace.shared.open(UpdateCopy.releaseURL(version: version)) }).present()
    }

    private func saveNotes(_ o: UpdateOffer) {
        guard !o.highlights.isEmpty else { return }
        var all = (defaults.dictionary(forKey: Self.notesKey) as? [String: [String]]) ?? [:]
        all[o.version] = o.highlights
        if all.count > 5 { for k in all.keys.sorted(by: { UpdateVersion.isNewer($1, than: $0) }).prefix(all.count - 5) { all.removeValue(forKey: k) } }
        defaults.set(all, forKey: Self.notesKey)
    }

    // MARK: test hook (diagnostics only): SPELL_UPDATE_UI=pill|critical|brew|whatsnew|whatsnew-silent|notice|card

    static let sampleOffer = UpdateOffer(version: "0.11.0", build: "6", critical: false,
                                         highlights: ["Check for updates from inside Spell", "Battery page shows the cycle count", "Memory page opens 40% faster"],
                                         hasFixes: true, sizeBytes: 4_300_000)

    func applyHook(_ name: String) {
        forced = true
        switch name {
        case "pill": logic.receive(Self.sampleOffer)
        case "critical": var o = Self.sampleOffer; o.critical = true; logic.receive(o)
        case "brew": presentHomebrew(Self.sampleOffer)
        case "whatsnew": presentWhatsNew(version: "0.11.0", bullets: Self.sampleOffer.highlights, silent: false)
        case "whatsnew-silent": presentWhatsNew(version: "0.11.0", bullets: Self.sampleOffer.highlights, silent: true)
        case "notice": whatsNew = (.notice, "0.10.3", [])
        case "card": cardPending = true
        default: break
        }
        tick()
    }
}
