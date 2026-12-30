import Testing
import Foundation
@testable import Spell

/// scripts/appcast.py writes the Sparkle feed. These tests run it on a throwaway CHANGELOG and read the XML back.
private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let sparkleNS = "http://www.andymatuschak.org/xml-namespaces/sparkle"

private struct Item { var title = "", version = "", short = "", minOS = "", channel: String?, description = "", url = "", length = "", signature = "" }

private final class Parser: NSObject, XMLParserDelegate {
    var items: [Item] = [], cur: Item?, text = "", channelTitle = "", depth = 0
    func parser(_ p: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
        text = ""
        if e == "item" { cur = Item() }
        if e == "enclosure", cur != nil { cur!.url = a["url"] ?? ""; cur!.length = a["length"] ?? ""; cur!.signature = a["sparkle:edSignature"] ?? "" }
    }
    func parser(_ p: XMLParser, foundCharacters s: String) { text += s }
    func parser(_ p: XMLParser, foundCDATA b: Data) { text += String(decoding: b, as: UTF8.self) }
    func parser(_ p: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName q: String?) {
        guard cur != nil else { return }
        switch q ?? e {
        case "title": cur!.title = text
        case "sparkle:version": cur!.version = text
        case "sparkle:shortVersionString": cur!.short = text
        case "sparkle:minimumSystemVersion": cur!.minOS = text
        case "sparkle:channel": cur!.channel = text
        case "description": cur!.description = text
        case "item": items.append(cur!); cur = nil
        default: break
        }
    }
}

private func run(_ args: [String]) throws -> (status: Int32, err: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    p.arguments = ["-I", root.appendingPathComponent("scripts/appcast.py").path] + args
    let e = Pipe(); p.standardError = e; p.standardOutput = FileHandle.nullDevice
    try p.run()
    let data = e.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

private func parse(_ url: URL) throws -> [Item] {
    let x = XMLParser(data: try Data(contentsOf: url)); x.shouldProcessNamespaces = false
    let d = Parser(); x.delegate = d
    #expect(x.parse(), "the appcast must be well-formed XML: \(x.parserError?.localizedDescription ?? "")")
    return d.items
}

private let changelog = """
# Changelog

## [Unreleased]

## [0.10.3] - 2026-12-30 (beta)

### Fixed
- Handles <b>raw tags</b> & ampersands, "quotes" and a `code <span>` bit; **bold** too.
- A [link](https://example.com/a?x=1&y=2) and a wrapped
  second line.

## [0.10.2] - 2026-12-29 (beta)

### Changed
- Motion **Full** stays Full.

## [0.9.0] - 2026-11-01

### Added
- A stable one.
"""

@Suite struct AppcastTests {
    private func setUp() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("spell-appcast-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try changelog.write(to: d.appendingPathComponent("CHANGELOG.md"), atomically: true, encoding: .utf8)
        return d
    }
    private func add(_ d: URL, _ ver: String, build: Int, sig: String, extra: [String] = []) throws -> (Int32, String) {
        let out = d.appendingPathComponent("appcast.xml")
        var a = ["--out", out.path, "--version", ver, "--build", "\(build)", "--signature", sig, "--length", "1234",
                 "--changelog", d.appendingPathComponent("CHANGELOG.md").path, "--pubdate", "Tue, 29 Dec 2026 12:00:00 GMT"]
        if FileManager.default.fileExists(atPath: out.path) {
            let prev = d.appendingPathComponent("prev.xml"); try? FileManager.default.removeItem(at: prev)
            try FileManager.default.copyItem(at: out, to: prev); a += ["--existing", prev.path]
        }
        return try run(a + extra)
    }

    @Test func validXMLWithTheRightFields() throws {
        let d = try setUp(); defer { try? FileManager.default.removeItem(at: d) }
        let r = try add(d, "0.10.2", build: 5, sig: "SIG+/==")
        #expect(r.0 == 0, "\(r.1)")
        let items = try parse(d.appendingPathComponent("appcast.xml"))
        #expect(items.count == 1)
        let i = try #require(items.first)
        #expect(i.short == "0.10.2" && i.version == "5" && i.minOS == "26.0" && i.title == "Spell 0.10.2")
        #expect(i.url == "https://github.com/bentzi259/spell-activity-monitor/releases/download/v0.10.2/Spell-0.10.2.zip")
        #expect(i.length == "1234" && i.signature == "SIG+/==")
        #expect(i.description.contains("<strong>Full</strong>"))
        let raw = try String(contentsOf: d.appendingPathComponent("appcast.xml"), encoding: .utf8)
        #expect(raw.contains("xmlns:sparkle=\"\(sparkleNS)\""))
    }

    @Test func keepsPreviousItemsNewestBuildFirstAndReplacesSameVersion() throws {
        let d = try setUp(); defer { try? FileManager.default.removeItem(at: d) }
        #expect(try add(d, "0.10.2", build: 5, sig: "S2").0 == 0)
        #expect(try add(d, "0.10.3", build: 6, sig: "S3").0 == 0)
        #expect(try add(d, "0.9.0", build: 3, sig: "S0", extra: ["--stable"]).0 == 0)
        var items = try parse(d.appendingPathComponent("appcast.xml"))
        #expect(items.map(\.short) == ["0.10.3", "0.10.2", "0.9.0"])
        #expect(try add(d, "0.10.2", build: 5, sig: "S2-again").0 == 0)    // a rebuild of the same version replaces its item
        items = try parse(d.appendingPathComponent("appcast.xml"))
        #expect(items.map(\.short) == ["0.10.3", "0.10.2", "0.9.0"])
        #expect(items.first { $0.short == "0.10.2" }?.signature == "S2-again")
        #expect(items.first { $0.short == "0.10.3" }?.signature == "S3")
    }

    @Test func escapesTheChangelogText() throws {
        let d = try setUp(); defer { try? FileManager.default.removeItem(at: d) }
        #expect(try add(d, "0.10.3", build: 6, sig: "S").0 == 0)
        let i = try #require(try parse(d.appendingPathComponent("appcast.xml")).first)
        // after XML decoding the description is HTML: raw tags from the text stay escaped inside it
        #expect(i.description.contains("&lt;b&gt;raw tags&lt;/b&gt; &amp; ampersands"))
        #expect(!i.description.contains("<b>"))
        #expect(i.description.contains("&quot;quotes&quot;"))
        #expect(i.description.contains("<code>code &lt;span&gt;</code>"))
        #expect(i.description.contains("<a href=\"https://example.com/a?x=1&amp;y=2\">link</a>"))
        #expect(i.description.contains("wrapped second line"))
        #expect(i.description.contains("<h3>Fixed</h3>") && i.description.contains("<ul>") && i.description.contains("</ul>"))
        let raw = try String(contentsOf: d.appendingPathComponent("appcast.xml"), encoding: .utf8)
        #expect(!raw.contains("<b>"), "raw markup must not reach the feed unescaped")
    }

    @Test func channelFollowsThePreReleaseMark() throws {
        let d = try setUp(); defer { try? FileManager.default.removeItem(at: d) }
        #expect(try add(d, "0.10.2", build: 5, sig: "A").0 == 0)             // heading says (beta): a maturity label, still the default channel
        #expect(try add(d, "0.9.0", build: 3, sig: "B").0 == 0)              // no mark: stable
        #expect(try add(d, "0.9.0", build: 3, sig: "B", extra: ["--prerelease"]).0 == 0)
        var items = try parse(d.appendingPathComponent("appcast.xml"))
        #expect(items.first { $0.short == "0.10.2" }?.channel == nil)
        #expect(items.first { $0.short == "0.9.0" }?.channel == "beta")
        #expect(try add(d, "0.9.0", build: 3, sig: "B", extra: ["--stable"]).0 == 0)
        items = try parse(d.appendingPathComponent("appcast.xml"))
        #expect(items.first { $0.short == "0.9.0" }?.channel == nil)
        #expect(items.first { $0.short == "0.10.2" }?.channel == nil)
    }

    @Test func missingChangelogSectionFails() throws {
        let d = try setUp(); defer { try? FileManager.default.removeItem(at: d) }
        let r = try add(d, "9.9.9", build: 99, sig: "S")
        #expect(r.0 != 0 && r.1.contains("9.9.9"))
        #expect(!FileManager.default.fileExists(atPath: d.appendingPathComponent("appcast.xml").path))
    }

    @Test func theRealChangelogHasTheCurrentVersion() throws {
        let d = try setUp(); defer { try? FileManager.default.removeItem(at: d) }
        let info = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: root.appendingPathComponent("Resources/Info.plist")), format: nil) as? [String: Any])
        let ver = try #require(info["CFBundleShortVersionString"] as? String), build = try #require(info["CFBundleVersion"] as? String)
        let out = d.appendingPathComponent("real.xml")
        let r = try run(["--out", out.path, "--version", ver, "--build", build, "--signature", "S", "--length", "1", "--changelog", root.appendingPathComponent("CHANGELOG.md").path])
        #expect(r.0 == 0, "\(r.1)")
        #expect(try parse(out).first?.short == ver)
    }
}
