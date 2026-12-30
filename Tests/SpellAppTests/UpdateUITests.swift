import Testing
import AppKit
import Foundation
@testable import Spell

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private let offer = UpdateOffer(version: "0.11.0", build: "6", highlights: ["A", "B"], hasFixes: true, sizeBytes: 1)

private func suite() -> UserDefaults { UserDefaults(suiteName: "spell-update-ui-\(UUID().uuidString)")! }

private let feedXML = """
<?xml version="1.0"?><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0"><channel>
<item><title>Spell 0.11.0</title><sparkle:version>6</sparkle:version><sparkle:shortVersionString>0.11.0</sparkle:shortVersionString>
<sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion><sparkle:channel>beta</sparkle:channel>
<description><![CDATA[<h3>Added</h3>\n<ul>\n<li><strong>Updates inside Spell.</strong> Long text. More.</li>\n<li>Second thing. And more</li>\n</ul>\n<h3>Fixed</h3>\n<ul><li>A fix</li></ul>]]></description>
<enclosure url="https://example.invalid/Spell-0.11.0.zip" length="4300000" type="application/octet-stream" sparkle:edSignature="x"/></item>
<item><title>Spell 0.10.2</title><sparkle:version>5</sparkle:version><sparkle:shortVersionString>0.10.2</sparkle:shortVersionString><description>old</description></item>
</channel></rss>
"""

@Suite struct UpdatePillLogicTests {
    @Test func showsOnlyWhenTheWindowIsKeyAndNothingElseIsGoingOn() {
        var l = UpdatePillLogic(); l.receive(offer)
        #expect(l.isVisible(now: t0, windowKey: true, busy: false))
        #expect(!l.isVisible(now: t0, windowKey: false, busy: false))
        #expect(!l.isVisible(now: t0, windowKey: true, busy: true))        // a speed test is running
        l.updateWindowOpen = true
        #expect(!l.isVisible(now: t0, windowKey: true, busy: false))       // Sparkle's own window says it already
        #expect(!UpdatePillLogic().isVisible(now: t0, windowKey: true, busy: false))   // no offer
    }

    @Test func neverOverASheetAndWaitsSixtySecondsAfterIt() {
        var l = UpdatePillLogic(); l.receive(offer)
        l.gate.sheetBegan()                                          // the first-launch box or the Lucid offer
        #expect(!l.isVisible(now: t0, windowKey: true, busy: false))
        #expect(!l.isVisible(now: t0 + 500, windowKey: true, busy: false))   // however long it stays up
        l.gate.sheetEnded(now: t0 + 30)
        #expect(!l.isVisible(now: t0 + 89, windowKey: true, busy: false))
        #expect(l.isVisible(now: t0 + 90, windowKey: true, busy: false))
        #expect(l.wakeTime(now: t0 + 40) == t0 + 90)                 // one timer for the end of the quiet minute
        l.gate.sheetBegan()
        #expect(l.wakeTime(now: t0 + 91) == nil)                     // a sheet is open: its end notification is the wake-up
        #expect(UpdatePillLogic.remindInterval == 24 * 3600 && UpdateGate().quietSeconds == 60)
    }

    @Test func gateRepairsItsCountFromTheRealWindow() {
        var g = UpdateGate()
        g.resync(sheetUp: true, now: t0)                 // a sheet was there before anyone listened
        #expect(!g.isQuiet(now: t0 + 1000))
        g.resync(sheetUp: false, now: t0 + 10)           // it ended without a notification
        #expect(!g.isQuiet(now: t0 + 20) && g.isQuiet(now: t0 + 70))
    }

    @Test func oncePillIsShownItStaysThroughFocusSheetsAndBusyWork() {
        var l = UpdatePillLogic(); l.receive(offer)
        #expect(l.isVisible(now: t0, windowKey: true, busy: false))
        l.markShown()
        #expect(l.isVisible(now: t0 + 1, windowKey: false, busy: false))     // the window lost focus: the footer does not jump
        #expect(l.isVisible(now: t0 + 1, windowKey: true, busy: true))
        l.gate.sheetBegan()
        #expect(l.isVisible(now: t0 + 2, windowKey: true, busy: false))      // a sheet opens later: still there
        l.updateWindowOpen = true
        #expect(!l.isVisible(now: t0 + 3, windowKey: true, busy: false))     // Sparkle's own window: hidden
        l.updateWindowOpen = false
        l.skip(); #expect(!l.isVisible(now: t0 + 4, windowKey: true, busy: false))
    }

    @Test func remindMeLaterReturnsAfterTwentyFourHoursWithoutARelaunch() {
        var l = UpdatePillLogic(); l.receive(offer); l.markShown()
        l.dismiss(now: t0)
        #expect(!l.isVisible(now: t0 + 3600, windowKey: true, busy: false))
        #expect(l.wakeTime(now: t0 + 3600) == t0 + 24 * 3600)
        #expect(!l.isVisible(now: t0 + 24 * 3600 - 1, windowKey: true, busy: false))
        #expect(l.isVisible(now: t0 + 25 * 3600, windowKey: true, busy: false))   // 25 h later, same session
        var c = offer; c.critical = true
        var k = UpdatePillLogic(); k.receive(c); k.dismiss(now: t0)
        #expect(k.isVisible(now: t0 + 24 * 3600, windowKey: true, busy: false))  // a critical offer is never held longer than 24 h
        var next = UpdatePillLogic(); next.remindAfter = l.remindAfter; next.remindVersion = l.remindVersion; next.receive(offer)   // a new launch restores the date
        #expect(!next.isVisible(now: t0 + 23 * 3600, windowKey: true, busy: false))
        #expect(next.isVisible(now: t0 + 24 * 3600, windowKey: true, busy: false))
    }

    @Test func aNewerVersionClearsAnOldRemindAndSkipSticksToItsVersion() {
        var l = UpdatePillLogic(); l.receive(offer); l.dismiss(now: t0)
        var newer = offer; newer.version = "0.11.1"; newer.build = "7"
        l.receive(newer)
        #expect(l.isVisible(now: t0 + 1, windowKey: true, busy: false))
        l.skip()
        #expect(l.offer == nil && l.skippedVersion == "0.11.1")
        l.receive(newer); #expect(l.offer == nil)                    // skipped: ignored
        var third = newer; third.version = "0.11.2"; l.receive(third); #expect(l.offer?.version == "0.11.2")
    }

    @Test func aCriticalUpdateCannotBeSkippedAndIsAmber() {
        var l = UpdatePillLogic(); var c = offer; c.critical = true
        l.receive(c); l.skip()
        #expect(l.offer != nil && l.skippedVersion == nil)
        l.skippedVersion = c.version; l.receive(c)
        #expect(l.offer != nil)
    }
}

@Suite struct UpdateConsentMigrationTests {
    @Test func newUsersAreAskedInTheBoxAndExistingUsersGetOneCard() {
        #expect(UpdateConsentState.resolve(answer: nil, firstLaunchAnswered: false) == .askInFirstLaunchBox)
        #expect(UpdateConsentState.resolve(answer: nil, firstLaunchAnswered: true) == .needsCard)
        #expect(UpdateConsentState.resolve(answer: true, firstLaunchAnswered: true) == .on)
        #expect(UpdateConsentState.resolve(answer: false, firstLaunchAnswered: false) == .off)
        #expect(!UpdateConsentState.needsCard.allowsAutomaticChecks && !UpdateConsentState.askInFirstLaunchBox.allowsAutomaticChecks && !UpdateConsentState.off.allowsAutomaticChecks)
        #expect(UpdateConsentState.on.allowsAutomaticChecks)
    }

    @MainActor @Test func noAnswerMeansNoAutomaticCheck() {
        let d = suite()
        let u = Updater(defaults: d, caskroomPaths: [], exists: { _ in false })
        #expect(u.consentAnswer == nil && !u.hasConsent)
        u.configure(diagnostics: false, testHooks: false)
        u.scheduleLaunchChecks()
        u.startIfAllowed(diagnostics: false, testHooks: false)
        #expect(!u.isRunning)
        u.setConsent(false)
        #expect(u.consentAnswer == false && !u.hasConsent)
    }

    @MainActor @Test func theBoxAnswersUpdatesSeparatelyFromStatistics() {
        var share: [Bool] = [], updates: [Bool] = []
        let s = ConsentSheet(parent: nil, onAnswer: { share.append($0) }, onUpdates: { updates.append($0) }, example: { "{}" })
        #expect(s.updatesBox.state == .on && s.updatesBox.title == "Check for updates automatically")
        s.press(false)                       // "Don't share" with the box ticked: updates stay on
        s.updatesBox.state = .off
        s.press(true)                        // "Share anonymously" with it cleared: updates off
        #expect(share == [false, true] && updates == [true, false])
        #expect(UpdateCopy.consentLine.contains("No install ID") && UpdateCopy.consentLine.contains("separate"))
    }
}

@Suite struct WhatsNewPolicyTests {
    @Test func decisions() {
        func d(_ last: String?, _ cur: String = "0.11.0", existing: Bool = true, hl: [String] = ["x"], installed: Bool = true) -> WhatsNewDecision {
            WhatsNewPolicy.decide(lastSeen: last, current: cur, isExistingUser: existing, highlights: hl, userInstalled: installed)
        }
        #expect(d("0.11.0") == .nothing)
        #expect(d(nil, existing: false) == .nothing)                      // first install
        #expect(d("0.10.2") == .sheet(silent: false))
        #expect(d("0.10.2", installed: false) == .sheet(silent: true))     // auto-install: "Spell updated to"
        #expect(d("0.10.2", hl: []) == .notice)                                // fix-only release
        #expect(d(nil, existing: true) == .sheet(silent: false))           // an existing user's first run of this build
        #expect(d("0.12.0") == .nothing)                                   // a downgrade
        #expect(WhatsNewPolicy.shimmers(effective: "full") && !WhatsNewPolicy.shimmers(effective: "calm") && !WhatsNewPolicy.shimmers(effective: "still"))
    }

    @MainActor @Test func theSheetFollowsTheCopyTable() {
        let s = WhatsNewSheet(parent: nil, version: "0.11.0", silent: false, bullets: ["1", "2", "3", "4", "5"], helperChanged: true, shimmer: false, onSeeAll: {})
        #expect(s.bulletTexts.count == 4)
        #expect(s.gotIt.keyEquivalent == "\r" && s.gotIt.title == "Got it" && s.seeAll.title == "See all changes")
        #expect(UpdateCopy.whatsNewTitle(version: "0.11.0", silent: false) == "Spell is now 0.11.0")
        #expect(UpdateCopy.whatsNewTitle(version: "0.11.0", silent: true) == "Spell updated to 0.11.0")
        #expect(UpdateCopy.notice(updatedTo: "0.10.3") == "Updated to 0.10.3")
        var escaped = false; s.panel.onCancel = { escaped = true }; s.panel.cancelOperation(nil)
        #expect(escaped)
    }
}

@Suite struct ReleaseNotesTests {
    @Test func headlinesAreShortAndUserFacing() {
        let n = ReleaseNotes.parse(html: "<h3>Added</h3>\n<ul>\n<li><strong>Remove the old Lucid.</strong> If Lucid is installed, Spell offers.</li>\n<li>Install with <code>brew</code>. More text here.</li>\n</ul>\n<h3>Fixed</h3><ul><li>Don&#x27;t crash</li></ul>")
        #expect(n.highlights == ["Remove the old Lucid", "Install with brew"])
        #expect(n.fixes == ["Don\u{2019}t crash"])
        #expect(ReleaseNotes.parse(html: "<h3>Fixed</h3><ul><li>One</li></ul>").highlights.isEmpty)   // fix-only
        #expect(ReleaseNotes.parse(html: "<ul>" + (1...9).map { "<li>n\($0)</li>" }.joined() + "</ul>").highlights.count == 4)
        #expect(ReleaseNotes.clip(String(repeating: "word ", count: 40)).count <= 91)
    }
    @Test func versionsCompareByNumber() {
        #expect(UpdateVersion.isNewer("0.11.0", than: "0.10.2") && UpdateVersion.isNewer("0.10", than: "0.9") && !UpdateVersion.isNewer("1.0", than: "1.0.0"))
        #expect(UpdateVersion.isNewer("10", than: "9"))
    }
}

@Suite struct HomebrewUpdateTests {
    @Test func feedReadingPicksTheNewestAllowedItem() {
        let e = AppcastReader.parse(Data(feedXML.utf8))
        #expect(e.map(\.version) == ["0.11.0", "0.10.2"] && e[0].channel == "beta" && e[0].length == 4_300_000)
        #expect(HomebrewFeed.best(e, currentBuild: "5", osVersion: "26.1", allowBeta: true, skipped: nil)?.version == "0.11.0")
        #expect(HomebrewFeed.best(e, currentBuild: "5", osVersion: "26.1", allowBeta: false, skipped: nil) == nil)    // beta switched off
        #expect(HomebrewFeed.best(e, currentBuild: "5", osVersion: "25.0", allowBeta: true, skipped: nil) == nil)     // needs macOS 26
        #expect(HomebrewFeed.best(e, currentBuild: "5", osVersion: "26.1", allowBeta: true, skipped: "0.11.0") == nil)
        #expect(HomebrewFeed.best(e, currentBuild: "6", osVersion: "26.1", allowBeta: true, skipped: nil) == nil)
        let o = HomebrewFeed.offer(from: e[0])
        #expect(o.highlights == ["Updates inside Spell", "Second thing"] && o.hasFixes && !o.isFixOnly)
    }

    @MainActor @Test func aHomebrewCheckReportsButNeverStartsSparkleOrInstalls() async {
        let d = suite()
        d.set(true, forKey: Updater.consentKey); d.set(true, forKey: Updater.betaKey)   // the fixture item is on the beta channel
        let u = Updater(defaults: d, caskroomPaths: ["/x"], exists: { _ in true }, feedFetch: { _ in Data(feedXML.utf8) }, currentBuild: "5")
        u.configure(diagnostics: false, testHooks: false)
        #expect(u.isHomebrew)
        guard case .update(let o) = await u.checkHomebrew() else { Issue.record("expected an update"); return }
        #expect(o.version == "0.11.0" && u.lastChecked != nil)
        u.startIfAllowed(diagnostics: false, testHooks: false); u.checkForUpdates(); u.setConsent(true)
        #expect(!u.isRunning)                                              // no SPUUpdater exists: there is no install path to block
        let same = Updater(defaults: d, caskroomPaths: ["/x"], exists: { _ in true }, feedFetch: { _ in Data(feedXML.utf8) }, currentBuild: "6")
        #expect(await same.checkHomebrew() == .upToDate)
        let down = Updater(defaults: d, caskroomPaths: ["/x"], exists: { _ in true }, feedFetch: { _ in throw URLError(.notConnectedToInternet) }, currentBuild: "5")
        #expect(await down.checkHomebrew() == .failed)
        #expect(!UpdateCopy.brewCommand.contains(";") && UpdateCopy.brewCommand == "brew upgrade --cask bentzi259/tap/spell")
    }

    @MainActor @Test func theSheetCopiesTheCommandAndCriticalCannotBeSkipped() {
        let pb = NSPasteboard(name: NSPasteboard.Name("spell-test-\(UUID().uuidString)"))
        var reminded = false
        let s = HomebrewSheet(parent: nil, offer: offer, pasteboard: pb, onRemind: { reminded = true }, onSkip: {})
        s.copyCommand()
        #expect(pb.string(forType: .string) == "brew upgrade --cask bentzi259/tap/spell" && s.copyButton.title == "Copied")
        s.panel.cancelOperation(nil); #expect(reminded)
        #expect(s.remind.title == "Later" && s.skip.title == "Skip This Version" && s.copyOpen.title == "Copy and Open Terminal")
        var c = offer; c.critical = true
        #expect(HomebrewSheet(parent: nil, offer: c, pasteboard: pb, onRemind: {}, onSkip: {}).skip.superview == nil)
        #expect(UpdateCopy.brewTitle(version: "0.11.0") == "Spell 0.11.0 is out")
    }
}

@MainActor @Suite struct UpdateBannerTests {
    @Test func pillHasTheExactCopyAndLabels() {
        let b = UpdateBannerView(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
        #expect(b.fittingHeight(width: 240) == 0)
        var opened = 0, dismissed = 0
        b.onOpen = { opened += 1 }; b.onDismiss = { dismissed += 1 }
        b.set(.pill(version: "0.11.0", critical: false), animated: false)
        let t = b.testing
        #expect(t.title == "Update available" && t.subtitle == "0.11.0" && b.fittingHeight(width: 240) > 0)
        #expect(t.open.accessibilityLabel() == "Spell 0.11.0 is available. Opens update details.")
        #expect(t.dismiss.accessibilityLabel() == "Remind me later")
        t.open.performClick(nil); t.dismiss.performClick(nil)
        #expect(opened == 1 && dismissed == 1)
        b.set(.pill(version: "0.11.0", critical: true), animated: false)
        #expect(b.testing.title == "Important update")                    // the word, not only the colour
        b.set(nil, animated: false)
        #expect(b.fittingHeight(width: 240) == 0)
    }
    @Test func theOneTimeCardAnswersYesOrNo() {
        let b = UpdateBannerView(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
        var answers: [Bool] = []
        b.onCardAnswer = { answers.append($0) }
        b.set(.card, animated: false)
        b.testing.turnOn.performClick(nil); b.testing.notNow.performClick(nil)
        #expect(answers == [true, false] && b.testing.title == "Get updates in Spell" && b.testing.turnOn.keyEquivalent == "\r" && b.testing.notNow.keyEquivalent == "")
        #expect(UpdateCopy.cardBody == "Spell checks GitHub once a day. GitHub sees only your IP address and Spell version.")
    }
    @Test func settingsSectionMirrorsTheUpdater() {
        let d = suite()
        let u = Updater(defaults: d, caskroomPaths: [], exists: { _ in false })
        let s = UpdatesSettingsSection(updater: u)
        s.refresh()
        #expect(s.auto.state == .off && !s.install.isEnabled && s.install.state == .off)      // greyed without automatic checks
        #expect(s.beta.state == .off && s.beta.isHidden)                                       // no beta on offer: the row is hidden
        #expect(s.status.stringValue == "Not checked yet" && s.checkNow.title == "Check Now")
        u.noteBetaItems([(channel: "beta", build: "99")]); s.refresh()
        #expect(!s.beta.isHidden)                                                              // a newer beta item exists: the row appears
        u.recordCheck(now: Date()); s.refresh()
        #expect(s.status.stringValue.hasPrefix("\u{2713} Up to date \u{00B7} checked "))
        u.configure(diagnostics: true, testHooks: false)
        u.setConsent(true); s.refresh()
        #expect(s.auto.state == .on && s.install.isEnabled && s.install.state == .off)         // auto-install stays off by default
        let brew = Updater(defaults: d, caskroomPaths: ["/x"], exists: { _ in true })
        let sb = UpdatesSettingsSection(updater: brew); sb.refresh()
        #expect(!sb.install.isEnabled && sb.installNote.stringValue == "Homebrew updates Spell.")
        #expect(updateLastCheckedText(t0 - 7200, now: t0) == "2 hours ago" && updateLastCheckedText(nil) == "never")
        #expect(updateStatusText(lastChecked: t0 - 7200, offerVersion: nil, now: t0) == "\u{2713} Up to date \u{00B7} checked 2 hours ago")
        #expect(updateStatusText(lastChecked: nil, offerVersion: nil, now: t0) == "Not checked yet")
        #expect(updateStatusText(lastChecked: t0, offerVersion: "0.11.0", now: t0) == "Update available \u{00B7} 0.11.0")
        #expect(UpdatesSettingsSection.versionText(info: ["CFBundleShortVersionString": "0.10.2", "CFBundleVersion": "5"]) == "Spell 0.10.2 (5)")
        #expect(UpdatesSettingsSection.versionText(info: [:]) == nil && UpdatesSettingsSection.versionText(info: nil) == nil)   // never "Spell ? (build ?)"
    }
}

@Suite struct ChangelogGuardTests {
    private func run(_ version: String, changelog: String) throws -> Int32 {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("changelog-\(UUID().uuidString).md")
        try changelog.write(to: f, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: f) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = [root.appendingPathComponent("scripts/check-changelog.sh").path, version, f.path]
        p.standardError = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        return p.terminationStatus
    }
    @Test func refusesAVersionWithoutASection() throws {
        let log = "# Changelog\n\n## [Unreleased]\n\n## [0.11.0] - 2026-12-30\n\n### Added\n- Thing\n\n## [0.10.2] - x\n\n## [0.10.1] - y\n- Old\n"
        #expect(try run("0.11.0", changelog: log) == 0)
        #expect(try run("0.11.1", changelog: log) != 0)          // missing
        #expect(try run("0.10.2", changelog: log) != 0)          // heading only, no text
        #expect(try run("0.1", changelog: log) != 0)             // 0.1 is not a prefix match for 0.10.x
        #expect(try run("0.10.1", changelog: log) == 0)
    }
    @Test func releaseScriptRunsTheGuardBeforeBuilding() throws {
        let s = try String(contentsOf: root.appendingPathComponent("scripts/release.sh"), encoding: .utf8)
        let guardAt = try #require(s.range(of: "check-changelog.sh")), buildAt = try #require(s.range(of: "CONFIG=release ./scripts/build-app.sh"))
        #expect(guardAt.lowerBound < buildAt.lowerBound)
    }
    @Test func docsAndPlistAreConsistent() throws {
        let p = try String(contentsOf: root.appendingPathComponent("docs/PRIVACY.md"), encoding: .utf8)
        #expect(p.contains("## Update check") && p.contains("the speed test and the update check") && !p.contains("Apart from those two and the speed test"))
        let d = try Data(contentsOf: root.appendingPathComponent("Resources/Info.plist"))
        let info = try #require(try PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any])
        #expect(info["SUAllowsAutomaticUpdates"] as? Bool == true && info["SUEnableAutomaticChecks"] as? Bool == false)
    }
}

@MainActor @Suite struct UpdateReviewFixesTests {
    @Test func betaRowAndChannelDefaults() {
        #expect(!Updater.betasDefault)
        let d = suite()
        #expect(Updater.allowedChannels(defaults: d).isEmpty)
        d.set(true, forKey: Updater.betaKey)
        #expect(Updater.allowedChannels(defaults: d) == ["beta"])
    }

    @Test func restartPillAndNoticeContent() {
        let b = UpdateBannerView(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
        b.set(.restart(version: "0.11.0"), animated: false)
        #expect(b.testing.title == "Restart to update" && b.testing.subtitle == "0.11.0")
        #expect(b.testing.open.accessibilityLabel() == "Spell 0.11.0 is downloaded. Restarts Spell to finish updating.")
    }

    @Test func criticalDownloadedUpdateKeepsTheAmberPill() {
        let b = UpdateBannerView(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
        b.set(.restart(version: "0.11.0", critical: true), animated: false)
        #expect(b.testing.title == "Restart for important update")
        let d = UserDefaults(suiteName: "restart-crit-\(UUID())")!
        let c = UpdateCoordinator(updater: Updater(defaults: d, caskroomPaths: [], exists: { _ in false }), defaults: d)
        var o = UpdateCoordinator.sampleOffer; o.critical = true; o.readyToRestart = true
        c.receiveOfferForTesting(o)
        if case .restart(_, let crit)? = c.bannerContent(now: Date(), key: true, sheetUp: false) { #expect(crit) } else { Issue.record("expected the restart pill") }
    }

    @Test func cardAnswerWordingIsNoThanks() {
        let b = UpdateBannerView(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
        b.set(.card, animated: false)
        #expect(b.testing.dismiss.accessibilityLabel() == "No thanks" && b.testing.dismiss.toolTip == "No thanks")
        #expect(b.testing.notNow.title == "No thanks")
    }

    @Test func linkButtonsLookLikeLinksAndTheDefaultIsAccent() throws {
        let s = WhatsNewSheet(parent: nil, version: "0.11.0", silent: false, bullets: ["a", "b"], helperChanged: false, shimmer: false, onSeeAll: {})
        #expect(!s.seeAll.isBordered && s.seeAll.contentTintColor == .linkColor)
        let font = try #require(s.seeAll.attributedTitle.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        #expect(font.pointSize == 13)
        #expect(s.gotIt.keyEquivalent == "\r" && s.gotIt.bezelColor == .controlAccentColor && s.panel.defaultButtonCell === s.gotIt.cell)
        let c = ConsentSheet(parent: nil, onAnswer: { _ in }, example: { "{}" })
        _ = c   // the example link is built by the same helper
        #expect(UpdateSheetKit.linkButton("See an example").contentTintColor == .linkColor)
    }

    @Test func whatsNewBulletsFadeOnlyWhenMotionAllows() {
        #expect(WhatsNewPolicy.fadesBullets(effective: "full") && WhatsNewPolicy.fadesBullets(effective: "calm") && !WhatsNewPolicy.fadesBullets(effective: "still"))
        #expect(WhatsNewPolicy.bulletStagger == 0.04)
        let on = WhatsNewSheet(parent: nil, version: "1", silent: false, bullets: ["a", "b", "c"], helperChanged: false, shimmer: false, fadeBullets: true, onSeeAll: {})
        #expect(on.bulletLabels.map(\.alphaValue) == [0, 0, 0])
        let off = WhatsNewSheet(parent: nil, version: "1", silent: false, bullets: ["a", "b", "c"], helperChanged: false, shimmer: false, fadeBullets: false, onSeeAll: {})
        #expect(off.bulletLabels.map(\.alphaValue) == [1, 1, 1])
    }

    @Test func homebrewBoxIsFullWidthWithAFixedCopyButton() {
        let pb = NSPasteboard(name: NSPasteboard.Name("spell-test-\(UUID().uuidString)"))
        var opened = 0
        let s = HomebrewSheet(parent: nil, offer: offer, pasteboard: pb, openTerminal: { opened += 1 }, onRemind: {}, onSkip: {})
        #expect(s.box.command.stringValue == "brew upgrade --cask bentzi259/tap/spell")
        #expect(s.copyButton.title == "Copy" && s.copyButton.bezelColor == .controlAccentColor && s.copyButton.keyEquivalent == "\r")
        s.panel.contentView?.layoutSubtreeIfNeeded()
        let w = s.copyButton.frame.width
        s.copyCommand(); s.panel.contentView?.layoutSubtreeIfNeeded()
        #expect(s.copyButton.title == "Copied" && s.copyButton.frame.width == w && w == CommandBox.copyWidth)   // "Copied" does not resize it
        s.copyAndOpen()
        #expect(opened == 1 && pb.string(forType: .string) == UpdateCopy.brewCommand)
    }

    @Test func firstLaunchBoxKeepsTheExampleUnderStatisticsAndUpdatesBelowARule() throws {
        let c = ConsentSheet(parent: nil, onAnswer: { _ in }, example: { "{}" })
        let stack = try #require(c.panelContentStack)
        let views = stack.arrangedSubviews
        let ex = try #require(views.firstIndex { ($0 as? NSButton)?.title == "See an example" })
        let turnOff = try #require(views.firstIndex { ($0 as? NSTextField)?.stringValue.hasPrefix("Turn each one off") == true })
        #expect(ex == turnOff + 1)
        #expect((views[ex + 1] as? NSBox)?.boxType == .separator)
        let heading = try #require(views[ex + 2] as? NSTextField)
        #expect(heading.stringValue == "Updates" && heading.font?.pointSize == 13)
        #expect((views[ex + 3] as? NSTextField)?.stringValue == UpdateCopy.consentLine)
        #expect(views[ex + 4] === c.updatesBox)
        #expect(UpdateCopy.consentLine == "Spell checks GitHub once a day for a newer version. GitHub sees your IP address and Spell version. No install ID. This is separate from sharing, so \u{201C}Don\u{2019}t share\u{201D} doesn\u{2019}t turn it off.")
    }

    @Test func checkNowAnswersOnTheWindowThatAskedAndWaitsForItsSheet() {
        let a = NSWindow(contentRect: .init(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        let sheet = NSWindow(contentRect: .init(x: 0, y: 0, width: 50, height: 50), styleMask: [.titled], backing: .buffered, defer: false)
        a.isReleasedWhenClosed = false; sheet.isReleasedWhenClosed = false
        #expect(UpdateCoordinator.hostWindow(a) === a)
        var ran = 0
        UpdateCoordinator.whenFree(a) { w in #expect(w === a); ran += 1 }
        #expect(ran == 1)                                   // no sheet: at once
        a.beginSheet(sheet) { _ in }
        var later = 0
        UpdateCoordinator.whenFree(a) { _ in later += 1 }
        #expect(later == 0)                                 // waits while the window has a sheet
        a.endSheet(sheet)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        #expect(later == 1)
        #expect(UpdateCoordinator.hostWindow(sheet) === sheet)   // a sheet that is not attached is its own host
    }
}

@MainActor @Suite struct UpdateRelaunchTests {
    @Test func whatsNewIsNeverShownTwiceForTheSameVersion() {
        let d = suite()
        d.set(["0.11.0": ["A", "B"]], forKey: UpdateCoordinator.notesKey)
        d.set("0.10.2", forKey: UpdateCoordinator.lastSeenKey)
        func launch() -> UpdateCoordinator {
            let c = UpdateCoordinator(updater: Updater(defaults: d, caskroomPaths: [], exists: { _ in false }), defaults: d)
            c.versionProvider = { "0.11.0" }
            c.planWhatsNew(isExistingUser: true)
            return c
        }
        let first = launch()
        #expect(first.pendingWhatsNew?.version == "0.11.0")
        first.markWhatsNewSeen("0.11.0")                    // shown, then closed any way (Got it, Esc, x)
        #expect(launch().pendingWhatsNew == nil)            // a relaunch with fresh objects: nothing
        // the one-line notice follows the same rule
        let n = suite()
        n.set("0.10.2", forKey: UpdateCoordinator.lastSeenKey)
        let c1 = UpdateCoordinator(updater: Updater(defaults: n, caskroomPaths: [], exists: { _ in false }), defaults: n); c1.versionProvider = { "0.10.3" }
        c1.planWhatsNew(isExistingUser: true)
        #expect(c1.pendingWhatsNew?.decision == .notice)
        c1.markWhatsNewSeen("0.10.3")
        let c2 = UpdateCoordinator(updater: Updater(defaults: n, caskroomPaths: [], exists: { _ in false }), defaults: n); c2.versionProvider = { "0.10.3" }
        c2.planWhatsNew(isExistingUser: true)
        #expect(c2.pendingWhatsNew == nil)
        c2.versionProvider = { "0.10.4" }; c2.planWhatsNew(isExistingUser: true)   // a later version is new again
        #expect(c2.pendingWhatsNew?.version == "0.10.4")
    }

    @Test func closingTheCardWithXIsNotNowAndItNeverComesBack() {
        let d = suite()
        let u1 = Updater(defaults: d, caskroomPaths: [], exists: { _ in false })
        #expect(UpdateConsentState.resolve(answer: u1.consentAnswer, firstLaunchAnswered: true) == .needsCard)
        let c1 = UpdateCoordinator(updater: u1, defaults: d)
        let b = UpdateBannerView(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
        var answers: [Bool] = []
        b.onCardAnswer = { answers.append($0); c1.answerCard($0) }
        b.set(.card, animated: false)
        #expect(!b.testing.dismiss.isHidden)
        b.testing.dismiss.performClick(nil)                  // the x
        #expect(answers == [false])
        let u2 = Updater(defaults: d, caskroomPaths: [], exists: { _ in false })   // relaunch
        #expect(u2.consentAnswer == false && !u2.hasConsent)  // updates stay off
        #expect(UpdateConsentState.resolve(answer: u2.consentAnswer, firstLaunchAnswered: true) == .off)   // no card again
        u2.configure(diagnostics: true, testHooks: false); u2.setConsent(true)   // Settings can still turn it on
        #expect(u2.hasConsent)
    }
}
