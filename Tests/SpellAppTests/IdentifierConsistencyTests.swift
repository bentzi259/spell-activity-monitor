import Testing
import Foundation
import SpellShared
@testable import Spell

/// The identifiers live in four places that must agree: Resources/Info.plist, the helper plist, Shared.swift and
/// the scripts. The build script reads the plists, so these tests are what keeps a rename from going half way.
private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private func plist(_ rel: String) throws -> [String: Any] {
    let d = try Data(contentsOf: root.appendingPathComponent(rel))
    return try #require(try PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any])
}
private func text(_ rel: String) throws -> String { try String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8) }

@Suite struct IdentifierConsistencyTests {
    @Test func infoPlistMatchesCode() throws {
        let info = try plist("Resources/Info.plist")
        #expect(info["CFBundleIdentifier"] as? String == SpellIDs.appBundleID)
        #expect(info["CFBundleExecutable"] as? String == SpellIDs.appName)
        #expect(info["CFBundleName"] as? String == SpellIDs.appName)
        #expect(info["CFBundleDisplayName"] as? String == SpellIDs.appName)
    }

    @Test func helperPlistMatchesCode() throws {
        let rel = "Resources/" + SpellIDs.helperPlistName
        let h = try plist(rel)    // the file name itself is checked by loading it
        #expect(h["Label"] as? String == SpellIDs.helperLabel)
        #expect(h["BundleProgram"] as? String == "Contents/MacOS/SpellHelper")
        #expect(Array((h["MachServices"] as? [String: Any] ?? [:]).keys) == [SpellIDs.helperMachService])
        #expect(h["AssociatedBundleIdentifiers"] as? [String] == [SpellIDs.appBundleID])
        // The launchd keys that would restart the on-demand helper in a loop must not be there.
        #expect(h["KeepAlive"] == nil && h["RunAtLoad"] == nil)
        let others = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Resources").path).filter { $0.hasSuffix(".roothelper.plist") }
        #expect(others == [SpellIDs.helperPlistName])
    }

    @Test func derivedConstants() {
        #expect(SpellIDs.clientRequirement == "identifier \"\(SpellIDs.appBundleID)\"")
        #expect(SpellIDs.clientExecutablePath == "/Applications/\(SpellIDs.appName).app/Contents/MacOS/\(SpellIDs.appName)")
        #expect(SpellIDs.helperSudoPath == "/Library/PrivilegedHelperTools/" + SpellIDs.helperMachService)
        #expect(SpellIDs.helperCodeID == SpellIDs.helperMachService)
        #expect(SpellIDs.probeCodeID == SpellIDs.appBundleID + ".probe")
        #expect(SpellIDs.appBundleID.hasPrefix("io.github.") && SpellIDs.helperLabel.hasPrefix(SpellIDs.appBundleID + "."))
    }

    @Test func packageProductIsTheBundleExecutable() throws {
        let pkg = try text("Package.swift")
        #expect(pkg.contains(".executableTarget(name: \"\(SpellIDs.appName)\""))
    }

    @Test func scriptsAgree() throws {
        let build = try text("scripts/build-app.sh")
        // Identifiers come from the plists, never typed in the script.
        #expect(build.contains("CFBundleIdentifier") && build.contains("MachServices") && build.contains("BundleProgram"))
        #expect(!build.contains("io.github.") && !build.contains("helper-pinned"))
        let sudo = try text("scripts/install-helper-sudo.sh")
        #expect(sudo.contains("LABEL=\(SpellIDs.helperMachService)\n"))
        #expect(!sudo.contains("<key>KeepAlive</key>") && !sudo.contains("<key>RunAtLoad</key>"))
        #expect(sudo.contains("/Applications/\(SpellIDs.appName).app/Contents/MacOS/SpellHelper"))
        #expect(try text("scripts/uninstall-helper-sudo.sh").contains("LABEL=\(SpellIDs.helperMachService)\n"))
        // Uninstall unregisters the helper before it deletes the app.
        let un = try text("scripts/uninstall.sh")
        let a = try #require(un.range(of: "--unregister-helper")), b = try #require(un.range(of: "rm -rf \"$APP\""))
        #expect(a.lowerBound < b.lowerBound)
    }
}
