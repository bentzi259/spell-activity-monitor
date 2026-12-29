// swift-tools-version:6.2
// Spell: an Activity Monitor that explains each process.
import PackageDescription

let package = Package(
    name: "Spell",
    platforms: [.macOS(.v26)],
    dependencies: [
        // In-app updates (binary framework, pinned exactly). Linked by the app target only; see scripts/build-app.sh for how it is embedded and signed.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.1"),
    ],
    targets: [
        // Types and the XPC protocol that the app and the root helper share.
        .target(name: "SpellShared", path: "Sources/SpellShared"),
        // Data engine: process list, per-process samples, system memory, grouping.
        .target(name: "SpellCore", dependencies: ["SpellShared"], path: "Sources/SpellCore"),
        // App side of the root helper: SMAppService registration, the XPC client, PrivilegedSource.
        .target(name: "SpellHelperKit", dependencies: ["SpellShared", "SpellCore"], path: "Sources/SpellHelperKit"),
        // Colours, fonts and number formats shared by every view.
        .target(name: "SpellDesign", dependencies: ["SpellShared"], path: "Sources/SpellDesign"),
        // Facts about a process, rule-based diagnosis, the quit/force-quit policy. No views (it uses AppKit only to quit running apps).
        .target(name: "SpellInsight", dependencies: ["SpellCore", "SpellShared"], path: "Sources/SpellInsight"),
        // Inspector, Overview and diagnosis card views (AppKit), hosted by the app shell.
        .target(name: "SpellPanels", dependencies: ["SpellCore", "SpellInsight", "SpellDesign"], path: "Sources/SpellPanels"),
        // Dev tool, not shipped: the process cloud alone in a window, with a live sampler (shots and CPU measurements).
        .executableTarget(name: "SpellCloudDemo", dependencies: ["SpellCore", "SpellPanels", "SpellDesign"], path: "Sources/SpellCloudDemo"),
        // The "Neural cosmos" Overview picture: Metal renderer (shaders compiled at run time, the CLT has no metal compiler), scene model, overlays.
        .target(name: "SpellCosmos", dependencies: ["SpellCore", "SpellInsight", "SpellDesign"], path: "Sources/SpellCosmos"),
        // The "Glass instruments" Overview picture: sapphire dials, woven fibres, a living neural web. Metal shaders compiled at run time. Reuses Spring and CosmosMotion from SpellCosmos.
        .target(name: "SpellInstruments", dependencies: ["SpellCosmos", "SpellCore", "SpellInsight", "SpellDesign"], path: "Sources/SpellInstruments"),
        .testTarget(name: "SpellInstrumentsTests", dependencies: ["SpellInstruments", "SpellCosmos", "SpellCore", "SpellDesign"], path: "Tests/SpellInstrumentsTests"),
        // The "Holographic vitals" Overview picture: same architecture as the cosmos (runtime MSL, CAMetalLayer host, SwiftUI glass).
        .target(name: "SpellVitals", dependencies: ["SpellCore", "SpellInsight", "SpellDesign", "SpellCosmos"], path: "Sources/SpellVitals"),
        // Dev tool, not shipped: the cost harness for the three Overview pictures. It runs the main run loop and the display cycle between frames, like the live app.
        .executableTarget(name: "SpellPictureBench", dependencies: ["SpellVitals", "SpellInstruments", "SpellCosmos", "SpellCore", "SpellDesign"], path: "Sources/SpellPictureBench"),
        // Dev tool, not shipped: offscreen shots of the three Overview pictures (README images, visual review): scenes, fans, GPU load, dial text.
        .executableTarget(name: "SpellShots", dependencies: ["SpellVitals", "SpellInstruments", "SpellCosmos", "SpellInsight", "SpellCore"], path: "Sources/SpellShots"),
        .testTarget(name: "SpellVitalsTests", dependencies: ["SpellVitals", "SpellCosmos", "SpellCore", "SpellDesign"], path: "Tests/SpellVitalsTests"),
        // The three Overview pictures through their shared host (release / reshow / watchdog / pacing), the GPU buffers and the text contrast.
        .testTarget(name: "SpellPictureTests", dependencies: ["SpellCosmos", "SpellInstruments", "SpellVitals", "SpellInsight", "SpellCore", "SpellDesign"], path: "Tests/SpellPictureTests"),
        .testTarget(name: "SpellCosmosTests", dependencies: ["SpellCosmos", "SpellCore", "SpellDesign"], path: "Tests/SpellCosmosTests"),
        .testTarget(name: "SpellInsightTests", dependencies: ["SpellInsight", "SpellCore", "SpellDesign", "SpellPanels"], path: "Tests/SpellInsightTests"),
        // Appearance: offscreen renders of the app's pages in both appearances (the app target is imported with @testable).
        .testTarget(name: "SpellAppTests", dependencies: ["Spell", "SpellReports", "SpellCore", "SpellInsight", "SpellDesign", "SpellPanels", "SpellShared", "SpellHelperKit"], path: "Tests/SpellAppTests"),
        .testTarget(name: "SpellSharedTests", dependencies: ["SpellShared"], path: "Tests/SpellSharedTests"),
        .testTarget(name: "SpellHelperKitTests", dependencies: ["SpellHelperKit", "SpellShared", "SpellCore"], path: "Tests/SpellHelperKitTests"),
        // The root helper daemon (read-only, answers only this app).
        // Anonymous problem reports: the report model (the relay's schema), crash-file reader, disk queue, sender policy. No UI.
        .target(name: "SpellReports", dependencies: ["SpellCore", "SpellShared"], path: "Sources/SpellReports"),
        .testTarget(name: "SpellReportsTests", dependencies: ["SpellReports", "SpellCore", "SpellShared"], path: "Tests/SpellReportsTests"),
        .executableTarget(name: "SpellHelper", dependencies: ["SpellShared"], path: "Sources/SpellHelper"),
        // The app.
        .executableTarget(name: "Spell", dependencies: ["SpellCore", "SpellHelperKit", "SpellShared", "SpellDesign", "SpellInsight", "SpellPanels", "SpellCosmos", "SpellInstruments", "SpellVitals", "SpellReports", .product(name: "Sparkle", package: "Sparkle")], path: "Sources/SpellApp"),
        // CLI that calls the helper and prints what it returns (the negative test of the client check: the helper must refuse it).
        .executableTarget(name: "SpellProbe", dependencies: ["SpellHelperKit", "SpellShared", "SpellInsight", "SpellCore"], path: "Sources/SpellProbe"),
        // Dev tool, not shipped: a CLI that measures sampler cost and compares numbers with top.
        .executableTarget(name: "SpellBench", dependencies: ["SpellCore", "SpellShared", "SpellInsight"], path: "Sources/SpellBench"),
    ]
)
