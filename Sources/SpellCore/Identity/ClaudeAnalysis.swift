import Foundation

// Wording used everywhere: "Claude Code" is Anthropic's coding agent, "VS Code" is Microsoft's editor,
// "Claude Code in VS Code" / "Claude Code in a terminal" say where it runs, "Claude (desktop app)" is the Claude app.

/// Where a Claude Code session runs, from the entrypoint its session file names.
public enum ClaudePlace: String, Sendable, Equatable, Codable {
    case vscode, terminal, desktop

    public init?(entrypoint: String?) {
        switch entrypoint {
        case "claude-vscode": self = .vscode
        case "cli": self = .terminal
        case let e? where e.contains("desktop"): self = .desktop
        default: return nil
        }
    }
    /// "Claude Code in VS Code"
    public var sentence: String {
        switch self {
        case .vscode: "Claude Code in VS Code"
        case .terminal: "Claude Code in a terminal"
        case .desktop: "Claude Code in Claude (desktop app)"
        }
    }
    /// "in VS Code"
    public var short: String {
        switch self { case .vscode: "in VS Code"; case .terminal: "in a terminal"; case .desktop: "in Claude (desktop app)" }
    }
}

/// One subagent of a session: a label the model wrote (shown like a session title), its type, and its tokens.
public struct ClaudeSubagent: Sendable, Equatable {
    public var id: String
    public var agentType: String?
    public var label: String?
    public var tokens: ClaudeTokens
    /// The file changed in the last minute.
    public var active: Bool
    public init(id: String, agentType: String? = nil, label: String? = nil, tokens: ClaudeTokens = ClaudeTokens(), active: Bool = false) {
        self.id = id; self.agentType = agentType; self.label = label; self.tokens = tokens; self.active = active
    }
}

/// What the files say about one live Claude Code session. Every field is optional; a missing one is hidden in the UI.
public struct ClaudeSessionInfo: Sendable, Equatable {
    public var sessionId: String
    public var pid: Int32
    public var startSec: Int
    public var cwd: String?
    public var place: ClaudePlace?
    /// busy, idle or waiting
    public var status: String?
    /// When the status last changed.
    public var since: Date?
    public var model: String?
    public var effort: String?
    /// Tokens of the last request (input + cache read + cache written).
    public var contextTokens: UInt64?
    /// Context window in tokens, only when the data names one (a "[1m]" model name, or a number in the transcript).
    public var window: UInt64?
    /// The cost-state record's whole-session counts (includes subagents), when the end of the transcript has one.
    public var costState: ClaudeTokens?
    public var transcriptPath: String?
    /// Last change of the transcript file.
    public var lastWrite: Date?

    public init(sessionId: String, pid: Int32, startSec: Int, cwd: String? = nil, place: ClaudePlace? = nil, status: String? = nil, since: Date? = nil,
                model: String? = nil, effort: String? = nil, contextTokens: UInt64? = nil, window: UInt64? = nil, costState: ClaudeTokens? = nil,
                transcriptPath: String? = nil, lastWrite: Date? = nil) {
        self.sessionId = sessionId; self.pid = pid; self.startSec = startSec; self.cwd = cwd; self.place = place; self.status = status; self.since = since
        self.model = model; self.effort = effort; self.contextTokens = contextTokens; self.window = window; self.costState = costState
        self.transcriptPath = transcriptPath; self.lastWrite = lastWrite
    }

    public var isBusy: Bool { status == "busy" }
    /// "waiting" is what Claude Code calls a session that asks you something.
    public var stateText: String {
        switch status { case "busy": "Working"; case "waiting": "Waiting for you"; case "idle": "Idle"; default: "Unknown" }
    }
    /// The window size a model name names ("claude-opus-4-7[1m]" is a 1M-token window). Nothing else is guessed.
    public static func window(fromModel m: String?) -> UInt64? {
        guard let m else { return nil }
        return m.hasSuffix("[1m]") ? 1_000_000 : nil
    }
}

/// CPU, memory and count of a set of programs.
public struct ClaudePart: Sendable, Equatable {
    public var cpu: Double = 0
    public var bytes: UInt64 = 0
    public var count = 0
    public init() {}
    public init(cpu: Double, bytes: UInt64, count: Int) { self.cpu = cpu; self.bytes = bytes; self.count = count }
    mutating func add(_ p: ProcessRecord) { cpu += p.cpuCores ?? 0; bytes &+= p.footprint ?? 0; count += 1 }
    public static func + (a: ClaudePart, b: ClaudePart) -> ClaudePart { ClaudePart(cpu: a.cpu + b.cpu, bytes: a.bytes &+ b.bytes, count: a.count + b.count) }
}

/// Where the CPU of one session goes: Claude Code itself, the programs it started, and its MCP servers.
public struct ClaudeSplit: Sendable, Equatable {
    public var own = ClaudePart()
    public var tools = ClaudePart()
    public var mcp = ClaudePart()
    public var mcpNames: [String] = []
    public init() {}
    public var total: ClaudePart { own + tools + mcp }
}

/// A program a session started that still runs while the session is not working, or an orphan that session started.
public struct ClaudeLeftover: Sendable, Equatable, Identifiable {
    public enum Reason: String, Sendable { case afterTurn, orphan }
    public var id: String
    public var pid: Int32
    public var name: String
    public var ageSec: Int
    public var cpu: Double
    public var bytes: UInt64
    public var reason: Reason
}

/// One session in a list (an app's inspector): its numbers and whether it is sleeping.
public struct ClaudeSessionRow: Sendable, Equatable, Identifiable {
    public var id: String { info.sessionId }
    public var title: String
    public var info: ClaudeSessionInfo
    public var part: ClaudePart
    public var sleeping: Bool
}

public enum ClaudeAnalysis {
    // MARK: the process tree

    /// ppid -> children, built once per sample.
    public struct Index: Sendable {
        public let byPid: [Int32: ProcessRecord]
        public let children: [Int32: [ProcessRecord]]
        public init(_ processes: [ProcessRecord]) {
            var by: [Int32: ProcessRecord] = [:]
            var kids: [Int32: [ProcessRecord]] = [:]
            by.reserveCapacity(processes.count)
            for p in processes { by[p.pid] = p; if p.ppid != p.pid { kids[p.ppid, default: []].append(p) } }
            byPid = by; children = kids
        }
        /// Everything below `pid` (not `pid` itself), each program once. Depth is limited, a loop cannot repeat a pid.
        public func descendants(of pid: Int32, limit: Int = 4000) -> [ProcessRecord] {
            var out: [ProcessRecord] = []
            var seen: Set<Int32> = [pid]
            var queue = children[pid] ?? []
            var i = 0
            while i < queue.count, out.count < limit {
                let p = queue[i]; i += 1
                guard seen.insert(p.pid).inserted else { continue }
                out.append(p)
                if let k = children[p.pid] { queue.append(contentsOf: k) }
            }
            return out
        }
    }

    // MARK: MCP servers

    private static let wrappers: Set<String> = ["sh", "zsh", "bash", "dash", "npm", "npx", "node", "env", "uv", "uvx", "pnpm", "yarn", "bun", "bunx", "deno", "python", "python3", "pipx", "volta-shim", "volta", "fnm", "mise", "asdf", "nodenv"]

    /// "chrome-devtools-mcp@1.16.0" -> "chrome-devtools-mcp"; nil when the word is not an MCP server's name.
    static func mcpWord(_ raw: String) -> String? {
        var w = raw
        if w.contains("://") || w.hasPrefix("-") { return nil }
        w = (w as NSString).lastPathComponent
        if let at = w.dropFirst().firstIndex(of: "@") { w = String(w[..<at]) }       // keeps a leading @scope, drops @version
        let l = w.lowercased()
        if l.contains("modelcontextprotocol") { return w }
        guard l.range(of: #"(^|[-_.])mcp($|[-_.])"#, options: .regularExpression) != nil else { return nil }
        return w
    }

    /// The MCP server a program is, from its name and, for runtimes (node, npm exec, python, uvx ...), the words of its command line:
    /// each word is cut to its last path part and its package name, and only a word that names an MCP server is kept. Nothing else of the
    /// command line is read, kept or shown.
    public static func mcpName(name: String, args: [String]?) -> String? {
        // The program's own (possibly rewritten) name: "chrome-devtools-mcp", "npm exec chrome-devtools-mcp@1.16.0 --flag ...".
        let words = name.split(separator: " ", maxSplits: 4).prefix(4).map(String.init)
        for w in words.prefix(3) { if let m = mcpWord(w) { return m } }
        guard let args, !args.isEmpty else { return nil }
        // Node programs that set their process title put it (the whole "npm exec name@1.2 --flags") into argv[0]: read it like the name.
        for w in args[0].split(separator: " ", maxSplits: 4).prefix(3) { if let m = mcpWord(String(w)) { return m } }
        let runtime = ((args[0] as NSString).lastPathComponent).lowercased()
        guard wrappers.contains(runtime) || runtime.hasPrefix("python") else { return nil }
        for a in args.dropFirst().prefix(8) where !a.hasPrefix("-") && !a.contains("://") {
            if let m = mcpWord(a) { return m }
            // a script path: only its folders' names are looked at (".../chrome-devtools-mcp/build/index.js")
            if a.contains("/") { for comp in a.split(separator: "/").suffix(6) { if let m = mcpWord(String(comp)) { return m } } }
        }
        return nil
    }

    /// Programs worth reading the command line of: runtimes and package runners. Reading is cached by the caller.
    public static func needsArgs(_ p: ProcessRecord) -> Bool {
        let n = p.name.lowercased()
        if n.hasPrefix("npm exec") || n.hasPrefix("npx") { return false }       // the name already says it
        return wrappers.contains(n) || n.hasPrefix("python") || n.hasPrefix("node")
    }

    // MARK: split

    /// Splits the programs below a session's `claude` process. `mcpOf` names the MCP server a program is (nil: not one).
    /// A program is an MCP server when it is one, when something above it (below the session) is one, or when it only launches MCP servers
    /// (the shell and `npm exec` that start one).
    public static func split(session pid: Int32, index: Index, mcpOf: (ProcessRecord) -> String?) -> (split: ClaudeSplit, tools: [ProcessRecord], mcp: [ProcessRecord]) {
        var result = ClaudeSplit()
        if let me = index.byPid[pid] { result.own.add(me) }
        // classify depth first from the session down
        var mcpSet = Set<Int32>()
        var names = Set<String>()
        func visit(_ p: ProcessRecord, underMCP: Bool, depth: Int) {
            guard depth < 40 else { return }
            let own = mcpOf(p)
            let inMCP = underMCP || own != nil
            if let own { names.insert(own) }
            if inMCP { mcpSet.insert(p.pid) }
            for c in index.children[p.pid] ?? [] where c.pid != p.pid { visit(c, underMCP: inMCP, depth: depth + 1) }
        }
        for c in index.children[pid] ?? [] where c.pid != pid { visit(c, underMCP: false, depth: 0) }
        // launchers: a wrapper whose whole subtree is MCP
        func allMCP(_ p: ProcessRecord, depth: Int) -> Bool {
            if mcpSet.contains(p.pid) { return true }
            guard depth < 40, wrappers.contains(p.name.lowercased()) || p.name.lowercased().hasPrefix("npm exec") else { return false }
            let kids = index.children[p.pid] ?? []
            return !kids.isEmpty && kids.allSatisfy { allMCP($0, depth: depth + 1) }
        }
        for c in index.descendants(of: pid) where !mcpSet.contains(c.pid) && allMCP(c, depth: 0) { mcpSet.insert(c.pid) }
        var tools: [ProcessRecord] = [], mcp: [ProcessRecord] = []
        for d in index.descendants(of: pid) {
            if mcpSet.contains(d.pid) { result.mcp.add(d); mcp.append(d) } else { result.tools.add(d); tools.append(d) }
        }
        result.mcpNames = names.sorted()
        return (result, tools, mcp)
    }

    // MARK: leftovers

    /// Programs a session left behind. Rules, all of which must hold:
    ///  - the program belongs to the user running Spell and is not an MCP server (or the launcher of one), not another Claude Code session, not an app;
    ///  - after a turn: the session is idle or waiting, and the program is below the session's `claude` process;
    ///  - orphan: its parent is launchd (pid 1), it started after the session started, and its working folder is the session's folder or inside it,
    ///    and no other live session has the same folder (when two do, nothing is claimed).
    /// A busy session has no leftovers: its programs are doing its work.
    public static func leftovers(session: ClaudeSessionInfo, below: [ProcessRecord], mcp: [ProcessRecord], allSessions: [ClaudeSessionInfo],
                                 allProcesses: [ProcessRecord], ownUID: UInt32, now: Int, mcpOf: (ProcessRecord) -> String?) -> [ClaudeLeftover] {
        let skipPids = Set(mcp.map(\.pid)).union(allSessions.map(\.pid))
        func eligible(_ p: ProcessRecord) -> Bool {
            guard p.uid == ownUID, !skipPids.contains(p.pid), p.pid > 1 else { return false }
            if p.path.contains(".app/") || p.path.contains(".app.bundle/") { return false }          // apps are the user's, not tools
            return true
        }
        func row(_ p: ProcessRecord, _ r: ClaudeLeftover.Reason) -> ClaudeLeftover {
            ClaudeLeftover(id: p.id, pid: p.pid, name: p.name, ageSec: max(0, now - p.startSec), cpu: p.cpuCores ?? 0, bytes: p.footprint ?? 0, reason: r)
        }
        var out: [ClaudeLeftover] = []
        if session.status == "idle" || session.status == "waiting" {
            for p in below where eligible(p) && mcpOf(p) == nil { out.append(row(p, .afterTurn)) }
        }
        // Orphans need a working folder that says something.
        if let cwd = session.cwd, cwd != "/", cwd != NSHomeDirectory(), !cwd.isEmpty {
            let same = allSessions.filter { $0.sessionId != session.sessionId && $0.cwd.map { $0 == cwd || $0.hasPrefix(cwd + "/") || cwd.hasPrefix($0 + "/") } == true }
            if same.isEmpty {
                let seen = Set(out.map(\.pid))
                for p in allProcesses where p.ppid == 1 && eligible(p) && !seen.contains(p.pid) && p.startSec >= session.startSec && mcpOf(p) == nil {
                    guard let c = p.cwd, c == cwd || c.hasPrefix(cwd + "/") else { continue }
                    out.append(row(p, .orphan))
                }
            }
        }
        return out.sorted { ($0.bytes, $1.pid) > ($1.bytes, $0.pid) }
    }

    // MARK: sleeping

    /// Idle or waiting for a day or more, and holding memory.
    public static let sleepingAfter: TimeInterval = 24 * 3600
    public static let sleepingMinBytes: UInt64 = 30 << 20

    public static func isSleeping(status: String?, since: Date?, bytes: UInt64, now: Date) -> Bool {
        guard let status, status != "busy", let since else { return false }
        return now.timeIntervalSince(since) >= sleepingAfter && bytes >= sleepingMinBytes
    }

    // MARK: VS Code and Claude Code

    public struct EditorSplit: Sendable, Equatable {
        /// VS Code itself: renderers, GPU helper, the extension host's own work, language servers, VS Code's git.
        public var editor = ClaudePart()
        /// Claude Code sessions inside it, with everything they started.
        public var claude = ClaudePart()
        public var sessions = 0
    }

    public static func isVSCode(_ g: GroupRecord) -> Bool {
        guard let b = g.bundlePath else { return false }
        let n = ((b as NSString).lastPathComponent as NSString).deletingPathExtension
        return n == "Visual Studio Code" || n == "Visual Studio Code - Insiders"
    }

    /// Splits the processes of an app group in two without counting any process twice: a Claude Code session's `claude` process and
    /// every program below it go to Claude Code; the rest stays with the app. (Programs a session started that run outside the app,
    /// such as a headless browser, are not in this group and are not counted here.)
    public static func editorSplit(group processes: [ProcessRecord], sessionPids: Set<Int32>) -> EditorSplit {
        var s = EditorSplit()
        guard !sessionPids.isEmpty else { for p in processes { s.editor.add(p) }; return s }
        let byPid = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        // a process is Claude Code's when it or a parent inside the group is a session process
        var memo: [Int32: Bool] = [:]
        func isClaude(_ p: ProcessRecord, depth: Int) -> Bool {
            if let m = memo[p.pid] { return m }
            var r = sessionPids.contains(p.pid)
            if !r, depth < 40, p.ppid != p.pid, let parent = byPid[p.ppid] { r = isClaude(parent, depth: depth + 1) }
            memo[p.pid] = r
            return r
        }
        for p in processes { if isClaude(p, depth: 0) { s.claude.add(p) } else { s.editor.add(p) } }
        s.sessions = processes.filter { sessionPids.contains($0.pid) }.count
        return s
    }
}
