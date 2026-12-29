import Testing
import Foundation
@testable import Spell

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

@Suite struct UpdaterTests {
    @Test func homebrewDetectionUsesTheInjectedPaths() {
        #expect(Updater.detectHomebrew(caskroomPaths: ["/a/spell", "/b/spell"], exists: { $0 == "/b/spell" }))
        #expect(Updater.detectHomebrew(caskroomPaths: ["/a/spell"], exists: { _ in true }))
        #expect(!Updater.detectHomebrew(caskroomPaths: ["/a/spell", "/b/spell"], exists: { _ in false }))
        #expect(!Updater.detectHomebrew(caskroomPaths: [], exists: { _ in true }))
        #expect(Updater.defaultCaskroomPaths == ["/opt/homebrew/Caskroom/spell", "/usr/local/Caskroom/spell"])
    }

    @Test func homebrewDetectionNeedsAFolderNotAFile() throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("spell-caskroom-\(UUID().uuidString)")
        let folder = d.appendingPathComponent("spell"), file = d.appendingPathComponent("file")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: d) }
        #expect(Updater.detectHomebrew(caskroomPaths: [folder.path]))
        #expect(!Updater.detectHomebrew(caskroomPaths: [file.path]))
        #expect(!Updater.detectHomebrew(caskroomPaths: [d.appendingPathComponent("missing").path]))
    }

    @MainActor @Test func homebrewInstallNeverStartsSparkle() {
        let defaults = UserDefaults(suiteName: "spell-updater-\(UUID().uuidString)")!
        defaults.set(true, forKey: Updater.consentKey)
        let u = Updater(defaults: defaults, caskroomPaths: ["/x"], exists: { _ in true })
        #expect(u.isHomebrew)
        u.startIfAllowed(diagnostics: false, testHooks: false)
        #expect(!u.isRunning)
        u.checkForUpdates()      // a user-asked check on Homebrew does nothing either
        #expect(!u.isRunning)
        u.runDebugCheckIfRequested(env: ["SPELL_UPDATE_CHECK": "1"], diagnostics: true)
        #expect(!u.isRunning)
    }

    @MainActor @Test func noConsentNoStart() {
        let defaults = UserDefaults(suiteName: "spell-updater-\(UUID().uuidString)")!
        let u = Updater(defaults: defaults, caskroomPaths: ["/x"], exists: { _ in false })
        #expect(!u.isHomebrew && !u.hasConsent)
        u.startIfAllowed(diagnostics: false, testHooks: false)
        #expect(!u.isRunning)
    }

    @Test func startRule() {
        #expect(Updater.mayStart(consent: true, isHomebrew: false, diagnostics: false, testHooks: false))
        #expect(!Updater.mayStart(consent: false, isHomebrew: false, diagnostics: false, testHooks: false))
        #expect(!Updater.mayStart(consent: true, isHomebrew: true, diagnostics: false, testHooks: false))
        #expect(!Updater.mayStart(consent: true, isHomebrew: false, diagnostics: true, testHooks: false))
        #expect(!Updater.mayStart(consent: true, isHomebrew: false, diagnostics: false, testHooks: true))
    }

    @Test func infoPlistHasTheSparkleKeys() throws {
        let d = try Data(contentsOf: root.appendingPathComponent("Resources/Info.plist"))
        let info = try #require(try PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any])
        #expect(info["SUFeedURL"] as? String == "https://github.com/bentzi259/spell-activity-monitor/releases/download/appcast/appcast.xml")
        let key = try #require(info["SUPublicEDKey"] as? String)
        #expect(Data(base64Encoded: key)?.count == 32)             // an Ed25519 public key
        #expect(info["SUEnableAutomaticChecks"] as? Bool == false)  // consent comes with the UI
        #expect(info["SUAllowsAutomaticUpdates"] as? Bool == true)   // the Settings option needs it; the default stays off (SUAutomaticallyUpdate)
        #expect(info["SUVerifyUpdateBeforeExtraction"] as? Bool == true)
    }

    @Test func onlyTheAppGetsTheLibraryValidationEntitlement() throws {
        let ent = try String(contentsOf: root.appendingPathComponent("Resources/Spell.entitlements"), encoding: .utf8)
        #expect(ent.contains("com.apple.security.cs.disable-library-validation"))
        let build = try String(contentsOf: root.appendingPathComponent("scripts/build-app.sh"), encoding: .utf8)
        let lines = build.split(separator: "\n").filter { $0.contains("codesign -f") }
        #expect(lines.filter { $0.contains("--entitlements") }.count == 1)
        #expect(lines.first { $0.contains("--entitlements") }?.contains("\"$APP\"") == true)
        #expect(lines.first { $0.contains("$HELPER_BIN") }?.contains("--entitlements") == false)
        #expect(!build.contains("--deep -s") && !build.contains("--deep \"$SIGN"))
    }
}
