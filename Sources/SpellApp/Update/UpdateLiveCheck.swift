import AppKit
import SpellShared

/// Diagnostics-only helper for the end-to-end update test (SPELL_UPDATE_LIVE=1, needs the diagnostics switch): the real update flow runs
/// (consent, delayed check, pill, Sparkle's window, install, relaunch, What's new) and this clicks the buttons a person would, keeps
/// every window but the main one off screen, and writes one line per step to SPELL_UPDATE_LOG. Nothing here exists in a normal run.
@MainActor
final class UpdateLiveCheck {
    private var timer: Timer?
    private var seen: Set<String> = []
    private let logPath: String?
    private weak var banner: UpdateBannerView?
    private weak var main: NSWindow?
    private weak var settings: NSWindow?
    private let started = Date()

    init(logPath: String?, banner: UpdateBannerView, main: NSWindow) {
        self.logPath = logPath; self.banner = banner; self.main = main
    }

    func log(_ s: String) {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let line = String(format: "%@ [v%@ pid %d +%.1fs] %@\n", ISO8601DateFormatter().string(from: Date()), ver, getpid(), Date().timeIntervalSince(started), s)
        guard let logPath else { return }
        if let h = FileHandle(forWritingAtPath: logPath) { h.seekToEndOfFile(); h.write(Data(line.utf8)); h.closeFile() } else { try? line.write(toFile: logPath, atomically: false, encoding: .utf8) }
    }

    func start() {
        log("live check started, bundle=\(Bundle.main.bundleURL.lastPathComponent)")
        NotificationCenter.default.addObserver(forName: NSApplication.didUpdateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.hideOthers() }
        }
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.step() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Any window that is not the main window (Sparkle's, alerts) is made transparent and moved far away the moment it exists.
    private func hideOthers() {
        for w in NSApp.windows where w !== main && w.alphaValue != 0 && w.frame.origin.x < 8000 && w.attachedSheetParentIsNil {
            w.alphaValue = 0; w.ignoresMouseEvents = true
            w.setFrameOrigin(NSPoint(x: 9000, y: 9000))
        }
    }

    private func once(_ key: String, _ message: String) { if seen.insert(key).inserted { log(message) } }

    private func step() {
        if let b = banner, !b.isHidden, let c = b.content {
            switch c {
            case .pill(let v, let critical):
                once("pill", "pill shown: \"\(b.testing.title)\" / \(v) critical=\(critical)")
                if seen.insert("pill-click").inserted { log("clicking the pill"); b.testing.open.performClick(nil) }
            case .restart(let v, _): once("restart", "restart pill shown: \(v)")
            case .notice(let t): once("notice-" + t, "notice shown: \(t)")
            case .card: once("card", "consent card shown")
            }
        }
        if let sheet = main?.attachedSheet { once("sheet-" + (sheet.accessibilityLabel() ?? "?"), "sheet on the main window: \(sheet.accessibilityLabel() ?? "?")")
            if (sheet.accessibilityLabel() ?? "").hasPrefix("Spell is now") || (sheet.accessibilityLabel() ?? "").hasPrefix("Spell updated to") {
                if let panel = sheet as? UpdateSheetPanel { logWhatsNew(panel) }
            }
        }
        for w in NSApp.windows where w !== main {
            for b in buttons(in: w.contentView) {
                let t = b.title
                if t.localizedCaseInsensitiveContains("install"), !t.localizedCaseInsensitiveContains("future"), b.isEnabled, !b.isHidden {   // not the "in the future" checkbox
                    let key = "click-" + t
                    if seen.insert(key).inserted { log("Sparkle window: clicking \"\(t)\""); b.performClick(nil) }
                    else if t != "Install Update", Date().timeIntervalSince(lastClick) > 3 { lastClick = Date(); b.performClick(nil) }
                    lastClick = Date()
                }
            }
        }
    }
    private var lastClick = Date.distantPast

    private func logWhatsNew(_ panel: UpdateSheetPanel) {
        guard seen.insert("whatsnew-text").inserted else { return }
        let labels = textFields(in: panel.contentView).map(\.stringValue).filter { !$0.isEmpty }
        log("What's new sheet text: " + labels.joined(separator: " | "))
    }

    private func buttons(in v: NSView?) -> [NSButton] {
        guard let v else { return [] }
        return ((v as? NSButton).map { [$0] } ?? []) + v.subviews.flatMap { buttons(in: $0) }
    }
    private func textFields(in v: NSView?) -> [NSTextField] {
        guard let v else { return [] }
        return ((v as? NSTextField).map { [$0] } ?? []) + v.subviews.flatMap { textFields(in: $0) }
    }
}

private extension NSWindow {
    /// Sheets are drawn by their parent; they must not be moved.
    var attachedSheetParentIsNil: Bool { sheetParent == nil }
}
