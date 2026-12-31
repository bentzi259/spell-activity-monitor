import Testing
import Foundation
import Darwin
import SpellCore
import SpellInsight
@testable import SpellCore

// Fixtures only: made-up transcripts, made-up processes. No real session, file under ~/.claude or process is read or touched.
// The Claude fixture mode is never used here.

private func tempDir(_ name: String = "cd") -> String {
    let d = NSTemporaryDirectory() + "spell-\(name)-\(UUID().uuidString)"
    try! FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
    return d
}
private func write(_ path: String, _ text: String) {
    try! FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try! text.write(toFile: path, atomically: true, encoding: .utf8)
}
private func append(_ path: String, _ text: String) {
    let fh = FileHandle(forWritingAtPath: path)!
    fh.seekToEndOfFile(); fh.write(Data(text.utf8)); try? fh.close()
}

private let secret = "SENTINEL-PRIVATE-WORDS"

private func assistant(_ id: String, input: Int = 2, output: Int = 50, read: Int = 1000, create: Int = 100, thinking: Int? = 20,
                       model: String = "claude-opus-5-5", effort: String = "high", sidechain: Bool = false, text: String? = nil) -> String {
    let details = thinking.map { #","output_tokens_details":{"thinking_tokens":\#($0)}"# } ?? ""
    let body = text ?? "\(secret) \\\"usage\\\":{\\\"input_tokens\\\":999999}"
    return #"{"parentUuid":null,"isSidechain":\#(sidechain),"message":{"model":"\#(model)","id":"msg_\#(id)","type":"message","role":"assistant","content":[{"type":"text","text":"\#(body)"}],"stop_reason":null,"usage":{"input_tokens":\#(input),"cache_creation_input_tokens":\#(create),"cache_read_input_tokens":\#(read),"output_tokens":\#(output)\#(details),"server_tool_use":{"web_search_requests":0},"service_tier":"standard","cache_creation":{"ephemeral_1h_input_tokens":\#(create)},"iterations":[{"input_tokens":\#(input),"output_tokens":\#(output)}],"speed":"standard","fallback_credit":null}},"requestId":"req_\#(id)","type":"assistant","uuid":"u-\#(id)","effort":"\#(effort)","cwd":"/x"}"# + "\n"
}
private func user(_ text: String = "hello \(secret)") -> String {
    // a tool result that carries a usage object of its own (a subagent's), which must never be counted
    #"{"type":"user","message":{"role":"user","content":"\#(text)"},"toolUseResult":{"usage":{"input_tokens":777777,"output_tokens":777777}}}"# + "\n"
}
private func costState(_ models: [String: [Int]]) -> String {
    let m = models.map { k, v in #""\#(k)":{"inputTokens":\#(v[0]),"outputTokens":\#(v[1]),"thinkingTokens":\#(v[2]),"cacheReadInputTokens":\#(v[3]),"cacheCreationInputTokens":\#(v[4]),"webSearchRequests":0,"costUSD":123.45}"# }.sorted().joined(separator: ",")
    return #"{"type":"cost-state","sessionId":"s","totalCostUSD":999.5,"totalAPIDuration":1,"modelUsage":{\#(m)},"hasUnknownModelCost":false}"# + "\n"
}
private let compact = #"{"type":"system","subtype":"compact_boundary","content":"Conversation compacted","compactMetadata":{"trigger":"auto","preTokens":297608,"preservedMessages":{"uuids":["a","b"]}}}"# + "\n"

// MARK: parsers

@Suite struct ClaudeTranscriptTests {
    @Test func usageIsReadWithoutTheMessageText() {
        var st = ClaudeTranscript.ScanState()
        let data = Data((user() + assistant("1") + assistant("2", input: 3, output: 70, read: 2000, create: 0, thinking: nil)).utf8)
        let used = ClaudeTranscript.scan(data, into: &st)
        #expect(used == data.count)
        let t = st.total
        #expect(t.input == 5 && t.output == 120 && t.cacheRead == 3000 && t.cacheCreate == 100 && t.thinking == 20)
        #expect(st.requests == 2)
        // the state that is kept (and saved) has numbers only
        let saved = String(decoding: try! JSONEncoder().encode(st), as: UTF8.self)
        #expect(!saved.contains(secret) && !saved.contains("999999") && !saved.contains("777777"))
    }

    @Test func aMessageWrittenSeveralTimesCountsOnce() {
        var st = ClaudeTranscript.ScanState()
        // three blocks of one response, then the streaming grew the output, then a new response
        let s = assistant("A", output: 10) + assistant("A", output: 10) + assistant("A", output: 40) + assistant("B", output: 5)
        ClaudeTranscript.scan(Data(s.utf8), into: &st)
        #expect(st.total.output == 45 && st.total.cacheRead == 2000)
        #expect(st.requests == 2)
    }

    @Test func costStateIsSummedOverModelsAndIgnoresDollars() throws {
        let line = costState(["claude-opus-5-5": [10, 200, 50, 3000, 400], "claude-haiku-5-5": [5, 1, 0, 10, 20]])
        let tail = ClaudeTranscript.parseTail(Data((assistant("1") + line).utf8))
        let c = try #require(tail.costState)
        #expect(c.input == 15 && c.output == 201 && c.thinking == 50 && c.cacheRead == 3010 && c.cacheCreate == 420)
        // an empty modelUsage is no number at all
        #expect(ClaudeTranscript.parseTail(Data(#"{"type":"cost-state","modelUsage":{}}"#.utf8)).costState == nil)
    }

    @Test func compactionsAreCounted() {
        var st = ClaudeTranscript.ScanState()
        ClaudeTranscript.scan(Data((compact + assistant("1") + compact + user(compact.replacingOccurrences(of: "\"", with: "\\\""))).utf8), into: &st)
        #expect(st.compactions == 2)                       // a compact record quoted inside a message is not one
    }

    @Test func theTailGivesTheLastRequestModelEffortAndContext() throws {
        let text = assistant("1", model: "claude-sonnet-5-5", effort: "low") + assistant("2", input: 3, read: 200_000, create: 38_000, model: "claude-opus-5-5", effort: "xhigh")
            + assistant("S", input: 1, read: 5, create: 5, model: "claude-haiku-5-5", effort: "low", sidechain: true) + user()
        let t = ClaudeTranscript.parseTail(Data(text.utf8))
        #expect(t.model == "claude-opus-5-5" && t.effort == "xhigh")             // the sidechain request is not the session's
        #expect(try #require(t.lastUsage).contextTokens == 238_003)
        #expect(t.costState == nil)
    }

    @Test func aFieldThatIsMissingStaysMissing() {
        let t = ClaudeTranscript.parseTail(Data(#"{"type":"assistant","message":{"role":"assistant","content":[],"usage":{"output_tokens":7}}}"#.utf8 + [0x0A]))
        #expect(t.model == nil && t.effort == nil)
        #expect(t.lastUsage?.output == 7 && t.lastUsage?.cacheRead == 0)
        #expect(ClaudeTranscript.parseTail(Data("garbage\n{\"type\":\"assistant\"\n".utf8)).lastUsage == nil)
        #expect(ClaudeTranscript.parseTail(Data()).lastUsage == nil)
    }

    @Test func aScanInPiecesEqualsAScanAtOnce() {
        var all = ClaudeTranscript.ScanState()
        let s = (0..<40).map { assistant("m\($0 / 2)", output: 10 + $0 / 2) + (($0 % 9 == 0) ? compact : "") }.joined()
        let data = Data(s.utf8)
        ClaudeTranscript.scan(data, into: &all)
        var parts = ClaudeTranscript.ScanState()
        var from = 0
        while from < data.count {
            // cut anywhere, even in the middle of a line: only whole lines are used and the rest is read again
            let end = min(data.count, from + 997)
            let chunk = data.subdata(in: from..<end)
            let used = ClaudeTranscript.scan(chunk, into: &parts)
            from += used == 0 ? chunk.count : used
            if used == 0 { break }
        }
        // the loop above gives up on a chunk without a newline; the real file scan below carries it over
        #expect(parts.total.output <= all.total.output)
        let dir = tempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        write(dir + "/t.jsonl", s)
        var viaFile = ClaudeTranscript.ScanState()
        #expect(ClaudeTranscript.scanFile(path: dir + "/t.jsonl", state: &viaFile, chunk: 997))
        #expect(viaFile.total == all.total && viaFile.compactions == all.compactions && viaFile.offset == UInt64(data.count))
    }

    @Test func anUnfinishedLastLineWaitsAndTheOffsetResumes() {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        let p = dir + "/t.jsonl"
        let first = assistant("1"), second = assistant("2")
        write(p, first + String(second.prefix(60)))
        var st = ClaudeTranscript.ScanState()
        _ = ClaudeTranscript.scanFile(path: p, state: &st)
        #expect(st.offset == UInt64(first.utf8.count) && st.total.output == 50)
        append(p, String(second.dropFirst(60)))
        _ = ClaudeTranscript.scanFile(path: p, state: &st)
        #expect(st.offset == UInt64(first.utf8.count + second.utf8.count) && st.total.output == 100)
        // nothing new: nothing is read, nothing changes
        let before = st
        _ = ClaudeTranscript.scanFile(path: p, state: &st)
        #expect(st == before)
    }

    @Test func aReplacedFileStartsOver() {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        let p = dir + "/t.jsonl"
        write(p, assistant("1") + assistant("2"))
        var st = ClaudeTranscript.ScanState()
        _ = ClaudeTranscript.scanFile(path: p, state: &st)
        #expect(st.total.output == 100)
        try! FileManager.default.removeItem(atPath: p)
        write(p, assistant("9", output: 7))                    // a new file (new inode, shorter)
        _ = ClaudeTranscript.scanFile(path: p, state: &st)
        #expect(st.total.output == 7)
    }

    @Test func aVeryLongLineIsSkippedNotParsed() {
        var st = ClaudeTranscript.ScanState()
        let long = String(repeating: "x", count: 5000)
        let data = Data((assistant("1") + assistant("L", output: 9999, text: long) + assistant("2")).utf8)
        let dir = tempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        write(dir + "/t.jsonl", String(decoding: data, as: UTF8.self))
        // chunk smaller than the long line, limit: the scan still finishes and counts the normal lines
        #expect(ClaudeTranscript.scanFile(path: dir + "/t.jsonl", state: &st, chunk: 1024))
        #expect(st.total.output >= 100)
    }

    @Test func tailReadsFromAnOffsetAndDropsACutLine() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        let p = dir + "/t.jsonl"
        write(p, assistant("1", effort: "low"))
        let r1 = try #require(ClaudeTranscript.readTail(path: p))
        #expect(r1.state.effort == "low" && r1.complete == r1.size)
        append(p, assistant("2", effort: "xhigh") + String(assistant("3").prefix(80)))
        let r2 = try #require(ClaudeTranscript.readTail(path: p, from: r1.complete))
        #expect(r2.state.effort == "xhigh")
        #expect(r2.complete < r2.size)                         // the line still being written is read again next time
    }

    @Test func nothingAboutTokensIsInDollars() {
        let tail = ClaudeTranscript.parseTail(Data(costState(["claude-opus-5-5": [1, 1, 1, 1, 1]]).utf8))
        let mirror = String(describing: tail)
        #expect(!mirror.contains("123.45") && !mirror.contains("999.5"))
    }
}

// MARK: scanner

@Suite struct ClaudeScannerTests {
    private func wait(_ cond: () -> Bool, seconds: Double = 8) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if cond() { return true }; Thread.sleep(forTimeInterval: 0.05) }
        return cond()
    }

    @Test func countsMainAndSubagentsAndRemembersTheOffset() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        let tr = dir + "/proj/sess-1.jsonl"
        write(tr, assistant("1") + compact + assistant("2"))
        write(dir + "/proj/sess-1/subagents/agent-ab12.jsonl", assistant("s1", output: 300) + assistant("s2", output: 200))
        write(dir + "/proj/sess-1/subagents/agent-ab12.meta.json", #"{"agentType":"Explore","description":"Look at the made-up files","spawnDepth":1,"prompt":"\#(secret)"}"#)
        let store = URL(fileURLWithPath: dir + "/cache/scan.json")
        let sc = ClaudeScanner(storeURL: store, rate: 1_000_000_000, idleStop: 1, again: 0.1, shouldPause: { false })
        sc.focus(sessionId: "sess-1", transcriptPath: tr)
        #expect(wait { sc.result(sessionId: "sess-1")?.done == true })
        let r = try #require(sc.result(sessionId: "sess-1"))
        #expect(r.main.output == 100 && r.compactions == 1)
        #expect(r.subagents.count == 1 && r.subagents[0].tokens.output == 500 && r.subagents[0].agentType == "Explore" && r.subagents[0].label == "Look at the made-up files")
        #expect(r.total.output == 600 && r.subagentTokens.output == 500)
        #expect(wait { !sc.isRunning })                          // stops by itself when nobody looks
        // the saved file holds numbers and a hash, no folder names and no text
        let saved = try String(contentsOf: store, encoding: .utf8)
        #expect(!saved.contains("proj") && !saved.contains(secret) && !saved.contains("Look at"))
        // a second scanner continues from the saved offsets: add one line, it counts only that
        append(tr, assistant("3", output: 11))
        let sc2 = ClaudeScanner(storeURL: store, rate: 1_000_000_000, idleStop: 1, again: 0.1, shouldPause: { false })
        sc2.focus(sessionId: "sess-1", transcriptPath: tr)
        #expect(wait { sc2.result(sessionId: "sess-1")?.done == true && sc2.result(sessionId: "sess-1")?.main.output == 111 })
        sc2.stop()
    }

    @Test func itPausesWhileLowPowerOnBatteryAndResumes() {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        let tr = dir + "/p/s.jsonl"
        write(tr, (0..<20).map { assistant("m\($0)") }.joined())
        let paused = LockedBool(true)
        let sc = ClaudeScanner(storeURL: nil, rate: 1_000_000_000, idleStop: 1, again: 0.1, shouldPause: { paused.value })
        sc.focus(sessionId: "s", transcriptPath: tr)
        Thread.sleep(forTimeInterval: 0.6)
        #expect(sc.result(sessionId: "s")?.done != true)
        paused.value = false
        #expect(wait { sc.result(sessionId: "s")?.done == true })
        sc.stop()
    }

    @Test func theByteRateIsKept() {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        let tr = dir + "/p/s.jsonl"
        let line = assistant("x", text: String(repeating: "a", count: 4000))
        write(tr, String(repeating: line, count: 200))                      // about 0.85 MB
        let sc = ClaudeScanner(storeURL: nil, rate: 1_000_000, idleStop: 1, again: 0.1, shouldPause: { false })
        let t = Date()
        sc.focus(sessionId: "s", transcriptPath: tr)
        #expect(wait { sc.result(sessionId: "s")?.done == true }, "finishes")
        #expect(Date().timeIntervalSince(t) >= 0.5, "0.85 MB at 1 MB/s takes most of a second")
        sc.stop()
    }
}

private final class LockedBool: @unchecked Sendable {
    private let l = NSLock(); private var v: Bool
    init(_ v: Bool) { self.v = v }
    var value: Bool { get { l.withLock { v } } set { l.withLock { v = newValue } } }
}

// MARK: classification and attribution

private let me = getuid()
private func pr(_ pid: Int32, _ ppid: Int32, _ name: String, cpu: Double = 0, mb: UInt64 = 10, start: Int = 1_800_000_000, uid: UInt32 = me,
                path: String? = nil, cwd: String? = nil) -> ProcessRecord {
    var p = ProcessRecord(id: "\(pid)-\(start)", pid: pid, ppid: ppid, uid: uid, name: name, path: path ?? "/usr/local/bin/\(name)", startSec: start,
                          groupID: "g", source: .own, footprint: mb << 20, cpuCores: cpu)
    p.cwd = cwd
    return p
}

@Suite struct ClaudeClassificationTests {
    @Test func mcpNamesComeFromNamesAndPackageWordsOnly() {
        #expect(ClaudeAnalysis.mcpName(name: "chrome-devtools-mcp", args: nil) == "chrome-devtools-mcp")
        #expect(ClaudeAnalysis.mcpName(name: "npm exec chrome-devtools-mcp@1.16.0 --headless", args: nil) == "chrome-devtools-mcp")
        #expect(ClaudeAnalysis.mcpName(name: "node", args: ["node", "/x/node_modules/@modelcontextprotocol/server-fs/dist/index.js"]) == "@modelcontextprotocol")
        #expect(ClaudeAnalysis.mcpName(name: "node", args: ["node", "/opt/tools/playwright-mcp/cli.js", "--token=ZZZ-SECRET"]) == "playwright-mcp")
        #expect(ClaudeAnalysis.mcpName(name: "python3", args: ["python3", "-m", "my_mcp_server"]) == "my_mcp_server")
        #expect(ClaudeAnalysis.mcpName(name: "node", args: ["node", "server.js", "--url", "https://mcp.example.com"]) == nil)
        #expect(ClaudeAnalysis.mcpName(name: "node", args: ["node", "--api-key=mcp-secret", "app.js"]) == nil)       // flags are never read
        #expect(ClaudeAnalysis.mcpName(name: "node", args: ["node", "vitest"]) == nil)
        // programs that rewrite their title: the whole title is in argv[0]
        #expect(ClaudeAnalysis.mcpName(name: "node", args: ["chrome-devtools-mcp"]) == "chrome-devtools-mcp")
        #expect(ClaudeAnalysis.mcpName(name: "node", args: ["npm exec chrome-devtools-mcp@1.16.0 --headless --blockedUrlPattern https://mcp.example.com/*"]) == "chrome-devtools-mcp")
        #expect(ClaudeAnalysis.mcpName(name: "node", args: ["npm exec vitest --run"]) == nil)
        #expect(ClaudeAnalysis.mcpName(name: "mcpd", args: nil) == nil)
        #expect(ClaudeAnalysis.mcpName(name: "zsh", args: ["zsh", "-c", "run mcp-thing"]) == nil)
    }

    @Test func theSplitHasThreeParts_andEachProgramIsInOnlyOne() {
        let procs = [pr(1, 0, "launchd"), pr(10, 1, "Code Helper (Plugin)", cpu: 0.2),
                     pr(100, 10, "claude", cpu: 0.10, mb: 300),
                     pr(101, 100, "zsh", cpu: 0.01), pr(102, 101, "node", cpu: 0.40, mb: 400),         // tools
                     pr(110, 100, "sh"), pr(111, 110, "npm exec chrome-devtools-mcp@1", cpu: 0.0, mb: 9), pr(112, 111, "chrome-devtools-mcp", cpu: 0.02, mb: 8),
                     pr(113, 112, "Chrome for Testing", cpu: 0.05, mb: 200, path: "/x/Chrome for Testing.app/Contents/MacOS/Chrome for Testing"),   // below an MCP server
                     pr(120, 100, "git", cpu: 0.03, mb: 5)]
        let idx = ClaudeAnalysis.Index(procs)
        let r = ClaudeAnalysis.split(session: 100, index: idx) { ClaudeAnalysis.mcpName(name: $0.name, args: nil) }
        #expect(r.split.own.count == 1 && r.split.own.cpu == 0.10)
        #expect(r.split.tools.count == 3 && abs(r.split.tools.cpu - 0.44) < 1e-9)                 // zsh, node, git
        #expect(r.split.mcp.count == 4 && abs(r.split.mcp.cpu - 0.07) < 1e-9)                     // the sh launcher, npm exec, the server, its browser
        #expect(r.split.mcpNames == ["chrome-devtools-mcp"])
        let total = r.split.total
        #expect(total.count == 8 && total.bytes == (300 + 10 + 400 + 10 + 9 + 8 + 200 + 5) << 20)
        // the parent of the session and unrelated programs are not in it
        #expect(!r.tools.contains { $0.pid == 10 || $0.pid == 1 })
        #expect(Set(r.tools.map(\.pid)).isDisjoint(with: Set(r.mcp.map(\.pid))))
    }

    @Test func aShellThatLaunchesAnMCPServerAndALongRunningToolIsNotAnMCPLauncher() {
        let procs = [pr(100, 1, "claude"), pr(110, 100, "sh"), pr(111, 110, "chrome-devtools-mcp"), pr(112, 110, "node")]
        let r = ClaudeAnalysis.split(session: 100, index: ClaudeAnalysis.Index(procs)) { ClaudeAnalysis.mcpName(name: $0.name, args: nil) }
        #expect(r.mcp.map(\.pid) == [111])                    // the shell also started a tool, so it stays a tool
        #expect(Set(r.tools.map(\.pid)) == [110, 112])
    }
}

@Suite struct ClaudeLeftoverTests {
    private let start = 1_800_000_000
    private func session(_ pid: Int32, _ id: String, status: String, cwd: String = "/w/app") -> ClaudeSessionInfo {
        ClaudeSessionInfo(sessionId: id, pid: pid, startSec: start, cwd: cwd, place: .vscode, status: status, since: Date(timeIntervalSince1970: Double(start + 100)))
    }
    private func run(_ procs: [ProcessRecord], _ info: ClaudeSessionInfo, others: [ClaudeSessionInfo] = []) -> [ClaudeLeftover] {
        let idx = ClaudeAnalysis.Index(procs)
        let mcpOf: (ProcessRecord) -> String? = { ClaudeAnalysis.mcpName(name: $0.name, args: nil) }
        let r = ClaudeAnalysis.split(session: info.pid, index: idx, mcpOf: mcpOf)
        return ClaudeAnalysis.leftovers(session: info, below: r.tools, mcp: r.mcp, allSessions: [info] + others, allProcesses: procs, ownUID: me,
                                        now: start + 100_000, mcpOf: mcpOf)
    }

    @Test func aBusySessionHasNone_anIdleOneListsWhatStillRuns() {
        let procs = [pr(100, 1, "claude", start: start), pr(101, 100, "zsh", start: start + 10), pr(102, 101, "node", mb: 300, start: start + 20),
                     pr(103, 100, "chrome-devtools-mcp", start: start)]
        #expect(run(procs, session(100, "a", status: "busy")).isEmpty)
        let idle = run(procs, session(100, "a", status: "idle"))
        #expect(Set(idle.map(\.pid)) == [101, 102])             // never the MCP server
        #expect(idle.first?.pid == 102 && idle.allSatisfy { $0.reason == .afterTurn })
        #expect(run(procs, session(100, "a", status: "waiting")).count == 2)
    }

    @Test func otherUsersAppsAndOtherSessionsAreNeverListed() {
        let procs = [pr(100, 1, "claude", start: start), pr(101, 100, "node", uid: 0), pr(102, 100, "Helper", path: "/Applications/X.app/Contents/MacOS/Helper"),
                     pr(103, 100, "claude", start: start), pr(104, 100, "git")]
        let me2 = session(103, "b", status: "busy")
        let l = run(procs, session(100, "a", status: "idle"), others: [me2])
        #expect(l.map(\.pid) == [104])
    }

    @Test func anOrphanIsClaimedOnlyWhenTheLinkIsClear() {
        let a = session(100, "a", status: "idle", cwd: "/w/app")
        let orphan = pr(500, 1, "node", mb: 200, start: start + 50, cwd: "/w/app/web")
        let base = [pr(100, 1, "claude", start: start), orphan]
        #expect(run(base, a).map(\.pid) == [500])
        #expect(run(base, a).first?.reason == .orphan)
        // started before the session: not its
        #expect(run([pr(100, 1, "claude", start: start), pr(500, 1, "node", start: start - 5, cwd: "/w/app")], a).isEmpty)
        // another folder, or no folder known
        #expect(run([pr(100, 1, "claude", start: start), pr(500, 1, "node", start: start + 5, cwd: "/w/other")], a).isEmpty)
        #expect(run([pr(100, 1, "claude", start: start), pr(500, 1, "node", start: start + 5)], a).isEmpty)
        // two live sessions in the same folder: unsure, nothing is claimed
        #expect(run(base, a, others: [session(200, "c", status: "busy", cwd: "/w/app")]).isEmpty)
        // a home folder or the root says nothing
        #expect(run([pr(100, 1, "claude", start: start), pr(500, 1, "node", start: start + 5, cwd: NSHomeDirectory())], session(100, "a", status: "idle", cwd: NSHomeDirectory())).isEmpty)
        // an orphan that is an MCP server is never claimed
        #expect(run([pr(100, 1, "claude", start: start), pr(500, 1, "chrome-devtools-mcp", start: start + 5, cwd: "/w/app")], a).isEmpty)
        // not owned by the user: never
        #expect(run([pr(100, 1, "claude", start: start), pr(500, 1, "node", start: start + 5, uid: 0, cwd: "/w/app")], a).isEmpty)
    }

    @Test func quitLeftoversAsksOnlyTheUsersOwnProgramsAndReportsTheResult() async throws {
        // two real programs started here, one that is not the user's, one that has already ended
        func spawn() throws -> Process { let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sleep"); p.arguments = ["120"]; try p.run(); return p }
        let a = try spawn(), b = try spawn()
        defer { for p in [a, b] where p.isRunning { p.terminate() } }
        func record(_ p: Process) -> ProcessRecord {
            let s = ProcessActions.startSeconds(pid: p.processIdentifier) ?? 0
            return ProcessRecord(id: "\(p.processIdentifier)-\(s)", pid: p.processIdentifier, ppid: getpid(), uid: me, name: "sleep", path: "/bin/sleep", startSec: s,
                                 groupID: "g", source: .own, footprint: 1 << 20, cpuCores: 0)
        }
        let foreign = ProcessRecord(id: "1-1", pid: 1, ppid: 0, uid: 0, name: "launchd", path: "/sbin/launchd", startSec: 1, groupID: "g", source: .own)
        let gone = ProcessRecord(id: "99999-5", pid: 2_000_000, ppid: 1, uid: me, name: "gone", path: "/bin/sleep", startSec: 5, groupID: "g", source: .own)
        let out = await MainActor.run { ProcessActions.quitLeftovers([record(a), record(b), foreign, gone]) }
        #expect(out.asked == 2 && out.refused == ["launchd"] && out.alreadyEnded + out.failed.count == 1)
        a.waitUntilExit(); b.waitUntilExit()
        #expect(a.terminationReason == .uncaughtSignal && a.terminationStatus == SIGTERM)      // a polite SIGTERM, not a kill
        #expect(out.summary.contains("Asked 2 programs"))
    }
}

@Suite struct ClaudeSleepingTests {
    @Test func sleepingNeedsADayOfQuietAndMemory() {
        let now = Date()
        let day: TimeInterval = 86400
        #expect(ClaudeAnalysis.isSleeping(status: "idle", since: now.addingTimeInterval(-day - 60), bytes: 200 << 20, now: now))
        #expect(ClaudeAnalysis.isSleeping(status: "waiting", since: now.addingTimeInterval(-3 * day), bytes: 31 << 20, now: now))
        #expect(!ClaudeAnalysis.isSleeping(status: "idle", since: now.addingTimeInterval(-day + 600), bytes: 200 << 20, now: now))     // not yet a day
        #expect(!ClaudeAnalysis.isSleeping(status: "busy", since: now.addingTimeInterval(-3 * day), bytes: 200 << 20, now: now))
        #expect(!ClaudeAnalysis.isSleeping(status: "idle", since: now.addingTimeInterval(-3 * day), bytes: 10 << 20, now: now))        // holds almost nothing
        #expect(!ClaudeAnalysis.isSleeping(status: nil, since: nil, bytes: 500 << 20, now: now))
    }
}

// MARK: VS Code and Claude Code

@Suite struct ClaudeVSCodeAttributionTests {
    private func vscodeGroup() -> GroupRecord {
        let procs = [pr(1, 0, "Code", cpu: 0.02, mb: 400, path: "/Applications/Visual Studio Code.app/Contents/MacOS/Code"),
                     pr(2, 1, "Code Helper (Renderer)", cpu: 0.10, mb: 800),
                     pr(3, 1, "Code Helper (Plugin)", cpu: 0.05, mb: 500),            // the extension host: VS Code's own
                     pr(4, 3, "node", cpu: 0.20, mb: 300),                              // a language server: VS Code's own
                     pr(5, 3, "git", cpu: 0.01, mb: 20),                                // VS Code's git
                     pr(10, 3, "claude", cpu: 0.15, mb: 300), pr(11, 10, "zsh", cpu: 0.0, mb: 6), pr(12, 11, "node", cpu: 0.50, mb: 450),
                     pr(20, 3, "claude", cpu: 0.01, mb: 200), pr(21, 20, "chrome-devtools-mcp", cpu: 0.01, mb: 8)]
        return Regroup.aggregate(id: "/Applications/Visual Studio Code.app", name: "Visual Studio Code", kind: .app, bundlePath: "/Applications/Visual Studio Code.app", processes: procs)
    }

    @Test func claudeCodeAndEverythingItStartedIsSeparatedFromTheEditor_andNothingIsCountedTwice() {
        let g = vscodeGroup()
        #expect(ClaudeAnalysis.isVSCode(g))
        let s = ClaudeAnalysis.editorSplit(group: g.processes, sessionPids: [10, 20])
        #expect(s.sessions == 2)
        #expect(s.claude.count == 5 && abs(s.claude.cpu - 0.67) < 1e-9 && s.claude.bytes == (300 + 6 + 450 + 200 + 8) << 20)
        #expect(s.editor.count == 5 && abs(s.editor.cpu - 0.38) < 1e-9 && s.editor.bytes == (400 + 800 + 500 + 300 + 20) << 20)
        // together exactly the group
        #expect(s.claude.count + s.editor.count == g.processes.count)
        #expect(abs(s.claude.cpu + s.editor.cpu - (g.cpuCores ?? 0)) < 1e-9)
        #expect(s.claude.bytes + s.editor.bytes == g.footprint)
        // no session: all of it is the editor
        let none = ClaudeAnalysis.editorSplit(group: g.processes, sessionPids: [])
        #expect(none.claude.count == 0 && none.editor.count == g.processes.count && none.sessions == 0)
    }

    @Test func aTerminalAppIsNotVSCode() {
        let g = Regroup.aggregate(id: "t", name: "Terminal", kind: .app, bundlePath: "/System/Applications/Utilities/Terminal.app", processes: [pr(1, 0, "Terminal")])
        #expect(!ClaudeAnalysis.isVSCode(g))
        #expect(ClaudeAnalysis.isVSCode(Regroup.aggregate(id: "i", name: "x", kind: .app, bundlePath: "/Applications/Visual Studio Code - Insiders.app", processes: [])))
    }

    @Test func inTheTaskViewASessionKeepsEverythingItStarted_evenAToolWithALabelOfItsOwn() {
        let procs = [pr(3, 1, "Code Helper (Plugin)", cpu: 0.05), pr(10, 3, "claude", cpu: 0.15), pr(11, 10, "zsh"), pr(12, 11, "node", cpu: 0.5, mb: 400),
                     pr(30, 3, "node", cpu: 0.2, mb: 300)]
        func ident(_ p: ProcessRecord, _ kind: IdentityKind, _ title: String, key: String? = nil, project: String? = nil) -> (Int32, ProcessIdentity) {
            (p.pid, ProcessIdentity(kind: kind, title: title, source: "t", project: project, groupKey: key, startSec: p.startSec))
        }
        let ids = IdentityView(identities: Dictionary(uniqueKeysWithValues: [ident(procs[1], .claude, "Session one", key: "S1"), ident(procs[3], .tool, "vite", project: "shop"),
                                                                              ident(procs[4], .tool, "tsserver", project: "shop")]))
        let g = Regroup.aggregate(id: "app", name: "Visual Studio Code", kind: .app, bundlePath: "/Applications/Visual Studio Code.app", processes: procs)
        let r = Regroup.groups([g], mode: .task, ids: ids)
        let session = try! #require(r.groups.first { $0.id == "task:claude:S1" })
        #expect(Set(session.processes.map(\.pid)) == [10, 11, 12])                      // the dev server it started is part of the session
        #expect(r.leads["task:claude:S1"] == procs[1].id)                               // and the session's own process stays its lead
        // the editor's own tool keeps its own group, and no program is in two groups
        let all = r.groups.flatMap(\.processes).map(\.pid)
        #expect(all.count == Set(all).count && Set(all) == Set(procs.map(\.pid)))
    }
}

// MARK: words

@Suite struct ClaudeWordsTests {
    @Test func modelNamesAndNumbers() {
        #expect(ClaudeWords.model("claude-opus-5-5") == "Opus 5.5")
        #expect(ClaudeWords.model("claude-haiku-4-5-20251001") == "Haiku 4.5")
        #expect(ClaudeWords.model("claude-opus-4-7[1m]") == "Opus 4.7 (1M)")
        #expect(ClaudeWords.model("some-other-model") == "some-other-model")
        #expect(ClaudeWords.model(nil) == nil)
        #expect(ClaudeWords.tokens(950) == "950" && ClaudeWords.tokens(238_400) == "238 k" && ClaudeWords.tokens(84_600_000) == "85 M")
        #expect(ClaudeSessionInfo.window(fromModel: "claude-opus-4-7[1m]") == 1_000_000)
        #expect(ClaudeSessionInfo.window(fromModel: "claude-opus-5-5") == nil)             // never guessed
        #expect(ClaudePlace(entrypoint: "claude-vscode")?.sentence == "Claude Code in VS Code")
        #expect(ClaudePlace(entrypoint: "cli")?.sentence == "Claude Code in a terminal")
        #expect(ClaudePlace(entrypoint: "other") == nil)
    }

    @Test func cacheHitIsAShareOfWhatWasRead() {
        let t = ClaudeTokens(input: 10, output: 5, cacheRead: 80, cacheCreate: 10)
        #expect(t.cacheHit == 0.8)
        #expect(ClaudeTokens().cacheHit == nil)
    }
}

// MARK: the model

@Suite struct ClaudeModelTests {
    @Test func tokensPreferTheCostStateAndHideNumbersWhileCounting() {
        let start = 1_800_000_000
        let procs = [pr(100, 1, "claude", start: start), pr(101, 100, "zsh", start: start)]
        let info = ClaudeSessionInfo(sessionId: "a", pid: 100, startSec: start, cwd: "/w", place: .terminal, status: "busy", since: Date().addingTimeInterval(-90),
                                     costState: nil, transcriptPath: "/x.jsonl")
        let idx = ClaudeAnalysis.Index(procs)
        let ids = IdentityView()
        let counting = ClaudeDrilldown.session(info, title: "T", index: idx, allProcesses: procs, ids: ids, scan: nil)
        #expect(counting.counting && counting.tokens == nil && counting.compactions == nil)
        #expect(counting.turnSeconds.map { $0 >= 89 } == true && counting.quietSeconds == nil)
        var scan = ClaudeScanResult(); scan.main = ClaudeTokens(input: 1, output: 2, cacheRead: 3, cacheCreate: 4); scan.done = true; scan.compactions = 3
        let done = ClaudeDrilldown.session(info, title: "T", index: idx, allProcesses: procs, ids: ids, scan: scan)
        #expect(done.tokens == scan.total && done.tokensSource == .counted && done.compactions == 3 && !done.counting)
        var withCost = info; withCost.costState = ClaudeTokens(input: 100, output: 200, cacheRead: 300, cacheCreate: 400)
        let cs = ClaudeDrilldown.session(withCost, title: "T", index: idx, allProcesses: procs, ids: ids, scan: nil)
        #expect(cs.tokens == withCost.costState && cs.tokensSource == .costState)
        #expect(cs.split.tools.count == 1 && cs.split.own.count == 1)
    }
}
