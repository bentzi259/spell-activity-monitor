import Foundation
import SpellShared

/// Made-up Claude Code sessions for screenshots and layout checks. Diagnostics builds only (SPELL_CLAUDE_FIXTURE=1 with SPELL_DIAGNOSTICS=1,
/// or a debug build). Everything here is invented: names, folders, titles and numbers. No real session, file or process is read or touched.
public enum ClaudeFixture {
    public static var enabled: Bool { Diagnostics.enabled && ProcessInfo.processInfo.environment["SPELL_CLAUDE_FIXTURE"] == "1" }

    private static let t0 = Int(Date().timeIntervalSince1970)
    private static let home = "/Users/demo"
    private static let claudePath = home + "/.vscode/extensions/anthropic.claude-code-2.1.400-darwin-arm64/resources/native-binary/claude"
    private static let vscodeApp = "/Applications/Visual Studio Code.app"
    private static let vscodeHelper = vscodeApp + "/Contents/Frameworks/Code Helper (Plugin).app/Contents/MacOS/Code Helper (Plugin)"

    private struct P {
        var pid: Int32, ppid: Int32, name: String, path: String, age: Int, cpu: Double, mb: UInt64, cwd: String? = nil
    }
    private static let mb: UInt64 = 1 << 20

    private static let vscode: [P] = [
        P(pid: 90001, ppid: 1, name: "Code", path: vscodeApp + "/Contents/MacOS/Code", age: 86400 * 4, cpu: 0.021, mb: 410),
        P(pid: 90002, ppid: 90001, name: "Code Helper (Renderer)", path: vscodeApp + "/Contents/Frameworks/Code Helper (Renderer).app/Contents/MacOS/Code Helper (Renderer)", age: 86400 * 4, cpu: 0.064, mb: 880),
        P(pid: 90003, ppid: 90001, name: "Code Helper (GPU)", path: vscodeApp + "/Contents/Frameworks/Code Helper (GPU).app/Contents/MacOS/Code Helper (GPU)", age: 86400 * 4, cpu: 0.031, mb: 240),
        P(pid: 90004, ppid: 90001, name: "Code Helper (Plugin)", path: vscodeHelper, age: 86400 * 4, cpu: 0.018, mb: 520),
        P(pid: 90005, ppid: 90004, name: "node", path: "/opt/homebrew/bin/node", age: 86400 * 4, cpu: 0.042, mb: 360, cwd: home + "/work/shop-web"),
        P(pid: 90006, ppid: 90004, name: "git", path: "/usr/bin/git", age: 40, cpu: 0.003, mb: 12, cwd: home + "/work/shop-web"),
        // session 1: working
        P(pid: 90021, ppid: 90004, name: "claude", path: claudePath, age: 3600 * 20, cpu: 0.14, mb: 310, cwd: home + "/work/shop-web"),
        P(pid: 90022, ppid: 90021, name: "zsh", path: "/bin/zsh", age: 900, cpu: 0.001, mb: 6, cwd: home + "/work/shop-web"),
        P(pid: 90023, ppid: 90022, name: "node", path: "/opt/homebrew/bin/node", age: 240, cpu: 0.38, mb: 420, cwd: home + "/work/shop-web"),
        P(pid: 90024, ppid: 90021, name: "npm exec chrome-devtools-mcp@1.16.0", path: "/opt/homebrew/bin/npm", age: 3600 * 20, cpu: 0.0, mb: 9, cwd: home + "/work/shop-web"),
        P(pid: 90025, ppid: 90024, name: "chrome-devtools-mcp", path: "/opt/homebrew/bin/node", age: 3600 * 20, cpu: 0.002, mb: 8, cwd: home + "/work/shop-web"),
        // session 2: waiting for the user, with programs still running
        P(pid: 90031, ppid: 90004, name: "claude", path: claudePath, age: 86400 * 2, cpu: 0.004, mb: 190, cwd: home + "/work/orders-api"),
        P(pid: 90032, ppid: 90031, name: "sh", path: "/bin/sh", age: 3600 * 3, cpu: 0.0, mb: 5, cwd: home + "/work/orders-api"),
        P(pid: 90033, ppid: 90032, name: "node", path: "/opt/homebrew/bin/node", age: 3600 * 3, cpu: 0.011, mb: 280, cwd: home + "/work/orders-api"),
        P(pid: 90034, ppid: 1, name: "node", path: "/opt/homebrew/bin/node", age: 86400 + 7200, cpu: 0.0, mb: 190, cwd: home + "/work/orders-api/web"),
        P(pid: 90035, ppid: 90031, name: "chrome-devtools-mcp", path: "/opt/homebrew/bin/node", age: 86400 * 2, cpu: 0.001, mb: 8, cwd: home + "/work/orders-api"),
        // session 3: idle for three days
        P(pid: 90041, ppid: 90004, name: "claude", path: claudePath, age: 86400 * 5, cpu: 0.0, mb: 240, cwd: home + "/work/checkout-tests"),
        P(pid: 90042, ppid: 90041, name: "chrome-devtools-mcp", path: "/opt/homebrew/bin/node", age: 86400 * 5, cpu: 0.0, mb: 8, cwd: home + "/work/checkout-tests"),
        P(pid: 90043, ppid: 90041, name: "zsh", path: "/bin/zsh", age: 86400 * 3, cpu: 0.0, mb: 6, cwd: home + "/work/checkout-tests"),
    ]
    private static let terminal: [P] = [
        P(pid: 90051, ppid: 1, name: "Terminal", path: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal", age: 86400 * 9, cpu: 0.004, mb: 150),
        P(pid: 90052, ppid: 90051, name: "zsh", path: "/bin/zsh", age: 3600 * 6, cpu: 0.0, mb: 5, cwd: home + "/work/docs"),
        P(pid: 90053, ppid: 90052, name: "claude", path: home + "/.local/bin/claude", age: 3600 * 6, cpu: 0.002, mb: 170, cwd: home + "/work/docs"),
        P(pid: 90054, ppid: 90053, name: "sh", path: "/bin/sh", age: 3600 * 5, cpu: 0.0, mb: 4, cwd: home + "/work/docs"),
    ]

    private static func record(_ p: P, group: String, ownUID: UInt32) -> ProcessRecord {
        var r = ProcessRecord(id: "\(p.pid)-\(t0 - p.age)", pid: p.pid, ppid: p.ppid, uid: ownUID, name: p.name, path: p.path, startSec: t0 - p.age,
                              groupID: group, source: .own, footprint: p.mb * mb, cpuCores: p.cpu, energyW: p.cpu * 0.8)
        r.cwd = p.cwd
        r.threads = 8
        return r
    }

    public static func processes() -> [(group: GroupRecord, bundle: Bool)] {
        let uid = getuid()
        func group(_ id: String, _ name: String, _ bundle: String, _ ps: [P]) -> GroupRecord {
            Regroup.aggregate(id: id, name: name, kind: .app, bundlePath: bundle, processes: ps.map { record($0, group: id, ownUID: uid) })
        }
        return [(group("fixture:vscode", "Visual Studio Code", vscodeApp, vscode), true),
                (group("fixture:terminal", "Terminal", "/System/Applications/Utilities/Terminal.app", terminal), true)]
    }

    /// The snapshot with the made-up apps in front.
    public static func augment(_ s: Snapshot) -> Snapshot {
        guard enabled else { return s }
        var out = s
        let fake = processes().map(\.group)
        out.groups = fake + s.groups.filter { g in !fake.contains { $0.id == g.id } }
        out.processCount = s.processCount + fake.reduce(0) { $0 + $1.processes.count }
        installScans()
        return out
    }

    private static func since(_ ago: TimeInterval) -> Date { Date().addingTimeInterval(-ago) }

    private static let sessions: [(pid: Int32, id: String, title: String, place: ClaudePlace, status: String, ago: TimeInterval, model: String, effort: String,
                                  context: UInt64, cost: ClaudeTokens?)] = [
        (90021, "fixture-0001", "Add CSV export to the reports page", .vscode, "busy", 380, "claude-opus-5-5", "xhigh", 238_400,
         ClaudeTokens(input: 18_200, output: 412_000, cacheRead: 84_600_000, cacheCreate: 3_900_000, thinking: 150_000)),
        (90031, "fixture-0002", "Plan the database migration", .vscode, "waiting", 1500, "claude-opus-5-5", "high", 96_300, nil),
        (90041, "fixture-0003", "Investigate the flaky checkout test", .vscode, "idle", 86400 * 3 + 5400, "claude-sonnet-5-5", "medium", 61_000,
         ClaudeTokens(input: 4_100, output: 96_000, cacheRead: 12_300_000, cacheCreate: 1_100_000, thinking: 30_000)),
        (90053, "fixture-0004", "Tidy the release notes", .terminal, "idle", 3600 * 5, "claude-opus-5-5", "medium", 42_500,
         ClaudeTokens(input: 900, output: 21_000, cacheRead: 2_600_000, cacheCreate: 300_000)),
    ]

    private static func installScans() {
        var a = ClaudeScanResult()
        a.done = true; a.progress = 1; a.compactions = 2
        a.subagents = [
            ClaudeSubagent(id: "a1", agentType: "Explore", label: "Find the report table components", tokens: ClaudeTokens(input: 400, output: 31_000, cacheRead: 6_200_000, cacheCreate: 380_000), active: true),
            ClaudeSubagent(id: "a2", agentType: "general-purpose", label: "Check CSV escaping rules", tokens: ClaudeTokens(input: 210, output: 12_500, cacheRead: 2_100_000, cacheCreate: 150_000)),
            ClaudeSubagent(id: "a3", agentType: "Plan", label: "Plan the export endpoint", tokens: ClaudeTokens(input: 120, output: 9_800, cacheRead: 1_400_000, cacheCreate: 90_000)),
        ]
        var b = ClaudeScanResult()
        b.progress = 0.42
        var c = ClaudeScanResult()
        c.done = true; c.progress = 1; c.compactions = 0
        var d = ClaudeScanResult()
        d.done = true; d.progress = 1; d.compactions = 1
        ClaudeScanner.shared.inject(["fixture-0001": a, "fixture-0002": b, "fixture-0003": c, "fixture-0004": d])
    }

    public static var provider: any IdentityProvider { FixtureProvider() }

    private final class FixtureProvider: IdentityProvider, @unchecked Sendable {
        let id = "fixture"
        let setting = IdentitySource.claude
        let cadence: TimeInterval = 5
        let onlyWhileHeavyPageVisible = false
        func refresh(_ ctx: IdentityContext) async -> IdentityResult {
            var ids: [Int32: ProcessIdentity] = [:]
            var infos: [String: ClaudeSessionInfo] = [:]
            let byPid = Dictionary(ctx.snapshot.processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
            for s in sessions {
                guard let p = byPid[s.pid] else { continue }
                var sub = ["Claude Code", s.place.short, s.status]
                if let cwd = p.cwd { sub.append((cwd as NSString).lastPathComponent) }
                ids[s.pid] = ProcessIdentity(kind: .claude, title: s.title, subtitle: sub.joined(separator: " \u{00B7} "), source: "from Claude Code session file",
                                             status: s.status, idleSince: s.status == "busy" ? nil : since(s.ago), project: p.cwd.map { ($0 as NSString).lastPathComponent },
                                             groupKey: s.id, startSec: p.startSec)
                infos[s.id] = ClaudeSessionInfo(sessionId: s.id, pid: s.pid, startSec: p.startSec, cwd: p.cwd, place: s.place, status: s.status, since: since(s.ago),
                                                model: s.model, effort: s.effort, contextTokens: s.context, window: nil, costState: s.cost, transcriptPath: s.id == "fixture-0002" ? "/fixture/none.jsonl" : nil, lastWrite: since(60))
            }
            if let p = byPid[90004] {
                ids[90004] = ProcessIdentity(kind: .vscode, title: "VS Code \u{00B7} extension host", subtitle: "runs the extensions", source: "from code --status", startSec: p.startSec)
            }
            return IdentityResult(identities: ids, claude: infos)
        }
    }
}
