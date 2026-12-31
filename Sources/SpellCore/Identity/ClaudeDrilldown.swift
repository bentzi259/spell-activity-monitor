import Foundation

/// Which numbers the token lines come from.
public enum ClaudeTokenSource: Sendable, Equatable {
    /// The `cost-state` record at the end of the transcript: the whole session, subagents and small side requests included.
    case costState
    /// Spell's own count over the transcripts (main conversation + subagents).
    case counted
}

/// Everything the inspector shows for one Claude Code session. Built from one sample, the identity view and the scan; no file is read here.
public struct ClaudeSessionModel: Sendable, Equatable {
    public var info: ClaudeSessionInfo
    public var title: String
    public var split: ClaudeSplit
    public var leftovers: [ClaudeLeftover]
    /// The programs behind `leftovers`, for the Quit action.
    public var leftoverProcesses: [ProcessRecord]
    public var sleeping: Bool
    /// Memory of the session and everything below it.
    public var bytes: UInt64
    public var tokens: ClaudeTokens?
    public var tokensSource: ClaudeTokenSource?
    /// The first count over the transcripts has not finished; no token numbers are shown from it until it has.
    public var counting: Bool
    public var scanProgress: Double
    public var subagents: [ClaudeSubagent]
    public var compactions: Int?
    /// How long the current turn has run (busy sessions).
    public var turnSeconds: TimeInterval?
    /// How long the session has been idle or waiting.
    public var quietSeconds: TimeInterval?
    public static func == (a: ClaudeSessionModel, b: ClaudeSessionModel) -> Bool { a.info == b.info && a.title == b.title && a.split == b.split && a.leftovers == b.leftovers && a.tokens == b.tokens && a.counting == b.counting && a.subagents == b.subagents && a.compactions == b.compactions && a.sleeping == b.sleeping }
}

/// The reading of command lines for MCP detection: once per program, own programs only, only for runtimes. Only the MCP server's
/// name is kept; the other words of the command line are dropped at once.
public final class ClaudeArgsCache: @unchecked Sendable {
    public static let shared = ClaudeArgsCache()
    private let lock = NSLock()
    private var names: [String: String?] = [:]
    private let reader: @Sendable (Int32) -> [String]?
    public init(reader: @escaping @Sendable (Int32) -> [String]? = { ProcessArguments.read(pid: $0) }) { self.reader = reader }

    /// The MCP server this program is, or nil. Reads the command line at most once per program (`budget` limits reads per call).
    public func mcpName(_ p: ProcessRecord, ownUID: UInt32, budget: inout Int) -> String? {
        if let n = ClaudeAnalysis.mcpName(name: p.name, args: nil) { return n }
        guard p.uid == ownUID, ClaudeAnalysis.needsArgs(p) else { return nil }
        if let known = lock.withLock({ names[p.id] }) { return known }
        guard budget > 0 else { return nil }
        budget -= 1
        let n = ClaudeAnalysis.mcpName(name: p.name, args: reader(p.pid))
        lock.withLock { names[p.id] = .some(n); if names.count > 2000 { names.removeAll() } }
        return n
    }
}

public enum ClaudeDrilldown {
    /// Builds the model of the session whose `claude` process is `pid`.
    public static func session(_ info: ClaudeSessionInfo, title: String, index: ClaudeAnalysis.Index, allProcesses: [ProcessRecord], ids: IdentityView,
                               scan: ClaudeScanResult?, now: Date = Date(), ownUID: UInt32 = getuid(), args: ClaudeArgsCache = .shared) -> ClaudeSessionModel {
        var budget = 24
        let mcpOf: (ProcessRecord) -> String? = { args.mcpName($0, ownUID: ownUID, budget: &budget) }
        let r = ClaudeAnalysis.split(session: info.pid, index: index, mcpOf: mcpOf)
        let sessions = Array(ids.claude.values)
        let below = r.tools
        let mcpAll = r.mcp
        let lefts = ClaudeAnalysis.leftovers(session: info, below: below, mcp: mcpAll, allSessions: sessions, allProcesses: allProcesses, ownUID: ownUID,
                                             now: Int(now.timeIntervalSince1970), mcpOf: mcpOf)
        let byPid = Dictionary(allProcesses.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let total = r.split.total
        var m = ClaudeSessionModel(info: info, title: title, split: r.split, leftovers: lefts, leftoverProcesses: lefts.compactMap { byPid[$0.pid] },
                                   sleeping: ClaudeAnalysis.isSleeping(status: info.status, since: info.since, bytes: total.bytes, now: now),
                                   bytes: total.bytes, tokens: nil, tokensSource: nil, counting: false, scanProgress: 0, subagents: scan?.subagents ?? [],
                                   compactions: nil, turnSeconds: nil, quietSeconds: nil)
        if info.isBusy, let s = info.since { m.turnSeconds = max(0, now.timeIntervalSince(s)) }
        if !info.isBusy, let s = info.since { m.quietSeconds = max(0, now.timeIntervalSince(s)) }
        if let c = info.costState { m.tokens = c; m.tokensSource = .costState }
        if let scan {
            m.scanProgress = scan.progress
            if scan.done {
                m.compactions = scan.compactions
                if m.tokens == nil { m.tokens = scan.total; m.tokensSource = .counted }
            } else if info.transcriptPath != nil { m.counting = true }
        } else if info.transcriptPath != nil { m.counting = true }
        // counting only matters while something is still missing
        if m.tokens != nil && m.compactions != nil { m.counting = false }
        return m
    }

    /// The sessions of an app group (a VS Code window set, a terminal app), with their own memory (self + everything below).
    public static func rows(in processes: [ProcessRecord], index: ClaudeAnalysis.Index, ids: IdentityView, now: Date = Date()) -> [ClaudeSessionRow] {
        var out: [ClaudeSessionRow] = []
        for p in processes {
            guard let info = ids.claudeSession(pid: p.pid, startSec: p.startSec), let ident = ids.identity(pid: p.pid, startSec: p.startSec) else { continue }
            var part = ClaudePart()
            part.add(p)
            for d in index.descendants(of: p.pid) { part.add(d) }
            out.append(ClaudeSessionRow(title: ident.title, info: info, part: part,
                                        sleeping: ClaudeAnalysis.isSleeping(status: info.status, since: info.since, bytes: part.bytes, now: now)))
        }
        return out.sorted { ($0.part.bytes, $0.title) > ($1.part.bytes, $1.title) }
    }

    /// Every live session that is sleeping, biggest first (the Memory page card).
    public static func sleeping(_ snapshotProcesses: [ProcessRecord], ids: IdentityView, now: Date = Date()) -> [ClaudeSessionRow] {
        guard !ids.claude.isEmpty else { return [] }
        let index = ClaudeAnalysis.Index(snapshotProcesses)
        return rows(in: snapshotProcesses, index: index, ids: ids, now: now).filter(\.sleeping)
    }
}

// MARK: words

/// The short texts of the drilldown, in one place (tests check them).
public enum ClaudeWords {
    public static func tokens(_ n: UInt64) -> String {
        if n >= 10_000_000 { return String(format: "%.0f M", Double(n) / 1_000_000) }
        if n >= 1_000_000 { return String(format: "%.1f M", Double(n) / 1_000_000) }
        if n >= 10_000 { return String(format: "%.0f k", Double(n) / 1000) }
        if n >= 1000 { return String(format: "%.1f k", Double(n) / 1000) }
        return "\(n)"
    }
    public static func percent(_ f: Double) -> String { String(format: "%.0f%%", f * 100) }
    public static func age(_ s: TimeInterval) -> String {
        let m = Int(s / 60)
        if m < 1 { return "under a minute" }
        if m < 60 { return "\(m) min" }
        if m < 48 * 60 { return "\(m / 60) h" }
        return "\(m / 1440) days"
    }
    public static func effort(_ e: String?) -> String? { e.flatMap { $0.isEmpty ? nil : $0 } }
    /// "claude-opus-5-5" -> "Opus 5.5"; an unknown shape is shown as it is.
    public static func model(_ id: String?) -> String? {
        guard var m = id, !m.isEmpty else { return nil }
        let long = m.hasSuffix("[1m]")
        if long { m = String(m.dropLast(4)) }
        guard m.hasPrefix("claude-") else { return id }
        var parts = m.dropFirst(7).split(separator: "-").map(String.init)
        if let last = parts.last, last.count == 8, Int(last) != nil { parts.removeLast() }       // a date stamp
        guard let family = parts.first, ["opus", "sonnet", "haiku", "fable"].contains(family) else { return id }
        let version = parts.dropFirst().joined(separator: ".")
        return family.capitalized + (version.isEmpty ? "" : " " + version) + (long ? " (1M)" : "")
    }
}
