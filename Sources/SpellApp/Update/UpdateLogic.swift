import Foundation

// The pure rules of Spell's update experience: no AppKit, no Sparkle, no clock of its own. Each rule is a function or a
// small value type that takes `now`, so the tests can walk through time. The views and the coordinator only call these.

/// What the user is offered: one new version, with the bullets written for people.
struct UpdateOffer: Equatable, Sendable {
    var version: String          // what the user sees: 0.11.0
    var build: String            // CFBundleVersion of the new build
    var critical = false         // appcast item with sparkle:criticalUpdate
    var highlights: [String] = []
    var hasFixes = false
    var sizeBytes: UInt64 = 0
    /// Downloaded (auto-install is on): one click restarts Spell into the new version.
    var readyToRestart = false

    /// A release that only fixes things: no highlights, so no "What's new" sheet (a one-line notice instead).
    var isFixOnly: Bool { highlights.isEmpty }
    var releaseURL: URL { UpdateCopy.releaseURL(version: version) }
}

/// Every string the update UI shows, in one place (docs/audit/SPEC-update-ux.md section 7). \u{2019} is the apostrophe, \u{2026} the ellipsis.
enum UpdateCopy {
    static let repo = "https://github.com/bentzi259/spell-activity-monitor"
    static func releaseURL(version: String) -> URL { URL(string: "\(repo)/releases/tag/v\(version)") ?? URL(string: repo)! }

    static let pillTitle = "Update available"
    static let pillTitleCritical = "Important update"
    static let restartTitle = "Restart to update"
    static let restartTitleCritical = "Restart for important update"
    static func pillAccessibility(version: String, critical: Bool) -> String {
        critical ? "Important update: Spell \(version) is available. Opens update details." : "Spell \(version) is available. Opens update details."
    }
    static func restartAccessibility(version: String) -> String { "Spell \(version) is downloaded. Restarts Spell to finish updating." }
    static let pillDismissAccessibility = "Remind me later"
    static let pillRotor = "Updates"

    static func notice(updatedTo version: String) -> String { "Updated to \(version)" }

    static func whatsNewTitle(version: String, silent: Bool) -> String { silent ? "Spell updated to \(version)" : "Spell is now \(version)" }
    static let seeAllChanges = "See all changes"
    static let gotIt = "Got it"
    static let helperChanged = "This update changed the helper. Switch Spell on again in Login Items."

    static func brewTitle(version: String) -> String { "Spell \(version) is out" }
    static let brewBody = "You installed Spell with Homebrew, so Homebrew updates it. Run this in Terminal:"
    static let brewCommand = "brew upgrade --cask bentzi259/tap/spell"
    static let copyCommand = "Copy"
    static let copyAndOpen = "Copy and Open Terminal"
    static let copied = "Copied"
    static let remindLater = "Remind Me Later"
    static let brewLater = "Later"
    static let skipVersion = "Skip This Version"

    static let menuCheck = "Check for Updates\u{2026}"
    static let menuChecking = "Checking for Updates\u{2026}"

    static let settingsAuto = "Check for updates automatically"
    static let settingsAutoNote = "Spell asks GitHub once a day. Nothing else is sent."
    static let settingsInstall = "Download and install automatically"
    static let settingsInstallNote = "Spell updates itself in the background and tells you after."
    static let settingsInstallBrewNote = "Homebrew updates Spell."
    static let settingsBeta = "Include beta versions"
    static let checkNow = "Check Now"

    static let upToDateTitle = "You\u{2019}re up to date"
    static func upToDateBody(version: String) -> String { "Spell \(version) is the newest version." }
    static let offlineTitle = "Couldn\u{2019}t check for updates"
    static let offlineBody = "You seem to be offline. Spell will try again later."

    static let consentCheckbox = "Check for updates automatically"
    static let consentHeading = "Updates"
    static let consentLine = "Spell checks GitHub once a day for a newer version. GitHub sees your IP address and Spell version. No install ID. This is separate from sharing, so \u{201C}Don\u{2019}t share\u{201D} doesn\u{2019}t turn it off."
    static let cardTitle = "Get updates in Spell"
    static let cardBody = "Spell checks GitHub once a day. GitHub sees only your IP address and Spell version."
    static let cardOn = "Turn on"
    static let cardNotNow = "No thanks"
}

/// "2 hours ago", or "never". `now` is injected for tests.
func updateLastCheckedText(_ date: Date?, now: Date = Date()) -> String {
    guard let date else { return "never" }
    if now.timeIntervalSince(date) < 60 { return "just now" }
    let f = RelativeDateTimeFormatter()
    f.unitsStyle = .full
    f.locale = Locale(identifier: "en_US")
    return f.localizedString(for: date, relativeTo: now)
}

/// The Settings status line under "Updates".
func updateStatusText(lastChecked: Date?, offerVersion: String?, now: Date = Date()) -> String {
    if let v = offerVersion { return "Update available \u{00B7} \(v)" }
    guard let lastChecked else { return "Not checked yet" }
    return "\u{2713} Up to date \u{00B7} checked \(updateLastCheckedText(lastChecked, now: now))"
}

// MARK: - release notes

/// Turns the appcast `<description>` (the CHANGELOG section as simple HTML, see scripts/appcast.py) into short bullets.
enum ReleaseNotes {
    static let maxHighlights = 4
    static let maxLength = 90

    struct Parsed: Equatable { var highlights: [String]; var fixes: [String] }

    static func parse(html: String) -> Parsed {
        var highlights: [String] = [], fixes: [String] = []
        var heading = ""
        let ns = html as NSString
        let re = try! NSRegularExpression(pattern: "<h3>(.*?)</h3>|<li>(.*?)</li>", options: [.dotMatchesLineSeparators, .caseInsensitive])
        for m in re.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            if m.range(at: 1).location != NSNotFound { heading = plain(ns.substring(with: m.range(at: 1))).lowercased(); continue }
            let li = ns.substring(with: m.range(at: 2))
            let text = headline(li)
            guard !text.isEmpty else { continue }
            if heading.hasPrefix("fix") { fixes.append(text) } else { highlights.append(text) }
        }
        return Parsed(highlights: Array(highlights.prefix(maxHighlights)), fixes: fixes)
    }

    /// One bullet as one short line: the bold lead if there is one ("<strong>Remove the old Lucid.</strong> ..."), else the first sentence.
    static func headline(_ li: String) -> String {
        if let r = li.range(of: "<strong>"), let e = li.range(of: "</strong>"), r.lowerBound == li.startIndex || li[..<r.lowerBound].allSatisfy(\.isWhitespace), r.upperBound <= e.lowerBound {
            let lead = plain(String(li[r.upperBound..<e.lowerBound])).trimmingCharacters(in: CharacterSet(charactersIn: ".:\u{2014}- "))
            if !lead.isEmpty { return clip(lead) }
        }
        let t = plain(li)
        if let dot = t.range(of: ". ") { return clip(String(t[..<dot.lowerBound])) }
        return clip(t.trimmingCharacters(in: CharacterSet(charactersIn: ".")))
    }

    static func clip(_ s: String) -> String {
        guard s.count > maxLength else { return s }
        let cut = s.prefix(maxLength)
        let atWord = cut.lastIndex(of: " ").map { String(cut[..<$0]) } ?? String(cut)
        return atWord + "\u{2026}"
    }

    /// Tags removed, the few entities appcast.py writes decoded.
    static func plain(_ html: String) -> String {
        var s = html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#x27;", with: "\u{2019}").replacingOccurrences(of: "&#39;", with: "\u{2019}")
            .replacingOccurrences(of: "&amp;", with: "&")
        return s.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - versions

enum UpdateVersion {
    /// Numeric, part by part: 0.10.2 < 0.11.0, 0.9 < 0.10. Missing parts count as 0.
    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }
    private static func parts(_ s: String) -> [Int] { s.split(whereSeparator: { !$0.isNumber }).map { Int($0) ?? 0 } }
}

// MARK: - consent

/// The three situations around the update-check answer (docs/audit/SPEC-update-ux.md section 5).
enum UpdateConsentState: Equatable {
    case on, off
    /// New user: the first-launch box is (or will be) on screen and carries the checkbox.
    case askInFirstLaunchBox
    /// Existing 0.10.x user: both older answers exist but this one does not. A one-time card asks; no check until they answer.
    case needsCard

    /// `answer` is the stored Bool (nil = the key is absent); `firstLaunchAnswered` = usage statistics and problem reports both have an answer.
    static func resolve(answer: Bool?, firstLaunchAnswered: Bool) -> UpdateConsentState {
        if let answer { return answer ? .on : .off }
        return firstLaunchAnswered ? .needsCard : .askInFirstLaunchBox
    }
    /// Automatic checks (and the daily timer) may run only for this.
    var allowsAutomaticChecks: Bool { self == .on }
}

// MARK: - when the pill may show

/// Quiet period: nothing from the update UI while a sheet is on the window, nor for `quietSeconds` after the last one went away.
/// Fed by the window's willBeginSheet / didEndSheet notifications (no polling); `resync` repairs the count from what is really attached.
struct UpdateGate: Equatable {
    var quietSeconds: TimeInterval
    private(set) var openSheets = 0
    private(set) var quietUntil: Date?
    init(quietSeconds: TimeInterval = 60) { self.quietSeconds = quietSeconds }
    mutating func sheetBegan() { openSheets += 1 }
    mutating func sheetEnded(now: Date) { openSheets = max(0, openSheets - 1); quietUntil = now.addingTimeInterval(quietSeconds) }
    /// `sheetUp` = a sheet or alert is really attached right now (first look at the window, and a safety check on every tick).
    mutating func resync(sheetUp: Bool, now: Date) {
        if sheetUp && openSheets == 0 { openSheets = 1 }
        if !sheetUp && openSheets > 0 { openSheets = 0; quietUntil = now.addingTimeInterval(quietSeconds) }
    }
    func isQuiet(now: Date) -> Bool { openSheets == 0 && (quietUntil.map { now >= $0 } ?? true) }
    /// When the quiet period ends, if it is running out (nil while a sheet is open: its end notification is the wake-up).
    func wakeTime(now: Date) -> Date? { openSheets == 0 ? quietUntil.flatMap { $0 > now ? $0 : nil } : nil }
}

/// The sidebar pill: one offer, and when it may be seen. Pure value; the coordinator keeps one and persists `remindAfter` and `remindVersion`.
/// "Window is key", "no sheet" and "not busy" decide only when the pill FIRST appears; once shown it stays until Install, Skip, x or Sparkle's window.
struct UpdatePillLogic: Equatable {
    static let remindInterval: TimeInterval = 24 * 3600

    var offer: UpdateOffer?
    var gate = UpdateGate()
    /// "x" or Remind Me Later: hidden until this time, with no relaunch needed. A critical offer is held no longer than this either.
    var remindAfter: Date?
    /// The version "remind me later" was pressed for: a different, newer version is worth a new look at once.
    var remindVersion: String?
    var skippedVersion: String?
    /// Sparkle's own update window is open: the pill would say the same thing twice.
    var updateWindowOpen = false
    private(set) var shown = false

    mutating func markShown() { shown = true }

    /// A new offer. A skipped version is ignored (a critical one never is); a different version than before clears an old "remind me later".
    mutating func receive(_ new: UpdateOffer) {
        if let s = skippedVersion, s == new.version, !new.critical { return }
        if let r = remindVersion, r != new.version { remindAfter = nil; remindVersion = nil }
        if offer?.version != new.version { shown = false }
        offer = new
    }
    mutating func dismiss(now: Date) { remindAfter = now.addingTimeInterval(Self.remindInterval); remindVersion = offer?.version; shown = false }
    mutating func skip() { if let o = offer, !o.critical { skippedVersion = o.version; offer = nil; shown = false } }
    mutating func clear() { offer = nil; shown = false }

    /// May the pill be on screen now? `windowKey`: the main window is key; `busy`: a speed test (or any long job) is running.
    func isVisible(now: Date, windowKey: Bool, busy: Bool) -> Bool {
        guard offer != nil, !updateWindowOpen else { return false }
        if let r = remindAfter, now < r { return false }
        if shown { return true }
        return windowKey && !busy && gate.isQuiet(now: now)
    }

    /// The next moment a time-based block ends (remind or quiet period), so the coordinator can wake once instead of polling.
    func wakeTime(now: Date) -> Date? {
        guard offer != nil else { return nil }
        if let r = remindAfter, r > now { return r }
        return gate.wakeTime(now: now)
    }
}

// MARK: - what's new after an update

enum WhatsNewDecision: Equatable {
    case nothing
    /// The sheet; `silent` = nobody pressed Install (auto-install, Homebrew, a manual download): the title says "updated".
    case sheet(silent: Bool)
    /// Only fixes (or no notes): a one-line notice that fades.
    case notice
}

enum WhatsNewPolicy {
    /// `lastSeen`: the version the previous run stored (nil = never stored). `isExistingUser`: both first-launch answers existed before this build.
    static func decide(lastSeen: String?, current: String, isExistingUser: Bool, highlights: [String], userInstalled: Bool) -> WhatsNewDecision {
        if lastSeen == current { return .nothing }
        if let last = lastSeen, !UpdateVersion.isNewer(current, than: last) { return .nothing }   // a downgrade or same number
        if lastSeen == nil && !isExistingUser { return .nothing }   // first install: nothing is "new"
        return highlights.isEmpty ? .notice : .sheet(silent: !userInstalled)
    }

    /// The Metal shimmer plays once only when the effective motion is Full (Reduce Motion and Low Power already turned it down).
    static func shimmers(effective: String) -> Bool { effective == "full" }
    /// The bullets fade in one after the other unless motion is Still (which Reduce Motion forces).
    static func fadesBullets(effective: String) -> Bool { effective != "still" }
    static let bulletStagger: TimeInterval = 0.04
}

// MARK: - Homebrew: read the feed ourselves, never install

/// One `<item>` of the appcast, as much as the notice needs.
struct AppcastEntry: Equatable, Sendable {
    var version = "", build = "", minOS = "", channel: String?, critical = false, descriptionHTML = "", length: UInt64 = 0
}

/// Reads the Sparkle appcast with XMLParser. A Homebrew install uses this instead of Sparkle: the code that checks cannot install,
/// because it has no download and no install code at all (a Sparkle updater with a delegate that "blocks" would still hold the install path).
enum AppcastReader {
    static func parse(_ data: Data) -> [AppcastEntry] {
        let d = Delegate()
        let p = XMLParser(data: data)
        p.shouldProcessNamespaces = false
        p.delegate = d
        _ = p.parse()
        return d.items
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var items: [AppcastEntry] = [], cur: AppcastEntry?, text = ""
        func parser(_ p: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName q: String?, attributes a: [String: String]) {
            text = ""
            if e == "item" { cur = AppcastEntry() }
            if e == "enclosure", cur != nil { cur!.length = UInt64(a["length"] ?? "") ?? 0 }
        }
        func parser(_ p: XMLParser, foundCharacters s: String) { text += s }
        func parser(_ p: XMLParser, foundCDATA b: Data) { text += String(decoding: b, as: UTF8.self) }
        func parser(_ p: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName q: String?) {
            guard cur != nil else { return }
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch q ?? e {
            case "sparkle:version": cur!.build = t
            case "sparkle:shortVersionString": cur!.version = t
            case "sparkle:minimumSystemVersion": cur!.minOS = t
            case "sparkle:channel": cur!.channel = t
            case "sparkle:criticalUpdate": cur!.critical = true
            case "description": cur!.descriptionHTML = text
            case "item": if !cur!.version.isEmpty { items.append(cur!) }; cur = nil
            default: break
            }
        }
    }
}

enum HomebrewFeed {
    /// The newest entry that is newer than this build, runs on this macOS, is on an allowed channel and not skipped. Nil = up to date.
    static func best(_ entries: [AppcastEntry], currentBuild: String, osVersion: String, allowBeta: Bool, skipped: String?) -> AppcastEntry? {
        entries
            .filter { UpdateVersion.isNewer($0.build, than: currentBuild) }
            .filter { $0.minOS.isEmpty || !UpdateVersion.isNewer($0.minOS, than: osVersion) }
            .filter { $0.channel == nil || ($0.channel == "beta" && allowBeta) }
            .filter { $0.critical || $0.version != skipped }
            .max { UpdateVersion.isNewer($1.build, than: $0.build) }
    }

    static func offer(from e: AppcastEntry) -> UpdateOffer {
        let n = ReleaseNotes.parse(html: e.descriptionHTML)
        return UpdateOffer(version: e.version, build: e.build, critical: e.critical, highlights: n.highlights, hasFixes: !n.fixes.isEmpty, sizeBytes: e.length)
    }
}
