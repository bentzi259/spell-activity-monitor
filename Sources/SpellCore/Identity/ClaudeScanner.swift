import Foundation
import IOKit.ps

/// What the background scan has counted for one session so far.
public struct ClaudeScanResult: Sendable, Equatable {
    /// The main transcript.
    public var main = ClaudeTokens()
    /// Compactions (compact_boundary records) in the main transcript; meaningful only when `done`.
    public var compactions = 0
    public var subagents: [ClaudeSubagent] = []
    /// The whole main transcript and every subagent transcript have been read up to their ends.
    public var done = false
    /// 0...1 over the bytes of all the files.
    public var progress: Double = 0
    public init() {}

    public var subagentTokens: ClaudeTokens { subagents.reduce(into: ClaudeTokens()) { $0.add($1.tokens) } }
    /// Main conversation plus subagents.
    public var total: ClaudeTokens { var t = main; t.add(subagentTokens); return t }
}

/// Counts tokens and compactions of the Claude Code sessions the user looks at. Nothing is read until a session is asked for
/// (`focus`); then its transcript and its subagents' transcripts are read once from the start, in the background, and afterwards only
/// the bytes that were added (at most every 10 s). A byte offset per file is kept between runs. A cancelled or interrupted scan resumes.
///
/// Limits: utility quality of service, at most `bytesPerSecond` (20 MB/s), paused while Low Power Mode is on and the Mac runs on its battery,
/// and stopped 60 s after the last `focus`.
public final class ClaudeScanner: @unchecked Sendable {
    public static let shared = ClaudeScanner()
    public static let bytesPerSecond = 20_000_000

    private struct Stored: Codable { var state: ClaudeTranscript.ScanState; var used: Date }
    private struct Wanted { var path: String; var at: Date }

    private let lock = NSLock()
    private let storeURL: URL?
    private let rate: Int
    private let idleStop: TimeInterval
    private let again: TimeInterval
    private var stored: [String: Stored] = [:]
    private var loaded = false
    private var wanted: [String: Wanted] = [:]
    private var results: [String: ClaudeScanResult] = [:]
    private var running = false
    private var saveAt = Date.distantPast
    private var stopFlag = false
    private let pauseCheck: @Sendable () -> Bool

    public init(storeURL: URL? = ClaudeScanner.defaultStoreURL(), rate: Int = ClaudeScanner.bytesPerSecond, idleStop: TimeInterval = 60,
                again: TimeInterval = 10, shouldPause: @escaping @Sendable () -> Bool = { ClaudeScanner.lowPowerOnBattery() }) {
        self.storeURL = storeURL; self.rate = rate; self.idleStop = idleStop; self.again = again; self.pauseCheck = shouldPause
    }

    public static func defaultStoreURL() -> URL? {
        guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        return base.appendingPathComponent("Spell", isDirectory: true).appendingPathComponent("claude-scan-v1.json")
    }

    /// Low Power Mode is on and the Mac runs on its battery.
    public static func lowPowerOnBattery() -> Bool {
        guard ProcessInfo.processInfo.isLowPowerModeEnabled else { return false }
        guard let snap = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(), let type = IOPSGetProvidingPowerSourceType(snap)?.takeUnretainedValue() as String? else { return false }
        return type == kIOPSBatteryPowerValue
    }

    /// The saved state is keyed by a hash of the file path, so the cache file holds no folder names.
    static func key(_ path: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in path.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    // MARK: asking

    /// Call while a session is on screen (every tick is fine: it only notes the time). Starts the background scan when needed.
    public func focus(sessionId: String, transcriptPath: String) {
        lock.lock()
        wanted[sessionId] = Wanted(path: transcriptPath, at: Date())
        let start = !running
        if start { running = true; stopFlag = false }
        lock.unlock()
        if start {
            let t = Thread { [self] in work() }
            t.qualityOfService = .utility
            t.name = "claude-scan"
            t.start()
        }
    }

    public func result(sessionId: String) -> ClaudeScanResult? { lock.withLock { results[sessionId] } }

    /// Fixture results (diagnostics builds): made-up counts shown instead of a scan.
    func inject(_ r: [String: ClaudeScanResult]) { lock.withLock { for (k, v) in r { results[k] = v } } }

    /// Stops the background thread (the scan keeps what it has and resumes at the next `focus`).
    public func stop() { lock.withLock { stopFlag = true } }

    /// True while the background thread runs (tests).
    public var isRunning: Bool { lock.withLock { running } }

    // MARK: the worker

    private func shouldStop() -> Bool { lock.withLock { stopFlag } }

    private func work() {
        loadIfNeeded()
        defer { save(force: true); lock.withLock { running = false } }
        while !shouldStop() {
            let now = Date()
            let jobs: [(String, String)] = lock.withLock {
                wanted = wanted.filter { now.timeIntervalSince($0.value.at) < idleStop }
                return wanted.map { ($0.key, $0.value.path) }
            }
            if jobs.isEmpty { return }
            for (sid, path) in jobs { if shouldStop() { return }; scanSession(sid, path) }
            // sleep until the next pass, in short steps so that stop() is quick
            var slept = 0.0
            while slept < again, !shouldStop() { Thread.sleep(forTimeInterval: 0.25); slept += 0.25 }
        }
    }

    /// Subagent transcripts of a session: "<project>/<sessionId>/subagents/agent-<id>.jsonl" next to "<project>/<sessionId>.jsonl".
    static func subagentFiles(ofTranscript path: String) -> [(id: String, path: String)] {
        guard path.hasSuffix(".jsonl") else { return [] }
        let dir = String(path.dropLast(6)) + "/subagents"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
        return names.filter { $0.hasPrefix("agent-") && $0.hasSuffix(".jsonl") }.sorted().prefix(60).map { (String($0.dropFirst(6).dropLast(6)), dir + "/" + $0) }
    }

    /// agentType and label from "agent-<id>.meta.json" (a small file the session wrote; the label is model-written like a title).
    static func subagentMeta(transcriptPath path: String, id: String) -> (type: String?, label: String?) {
        let p = String(path.dropLast(6)) + "/subagents/agent-" + id + ".meta.json"
        guard let d = FileManager.default.contents(atPath: p), d.count < 65536,
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return (nil, nil) }
        let type = (o["agentType"] as? String).flatMap { $0.count <= 40 && !$0.contains(where: \.isNewline) ? $0 : nil }
        return (type, (o["description"] as? String).flatMap(IdentityFormat.cleanTitle))
    }

    private func scanSession(_ sid: String, _ path: String) {
        var files: [(String, String)] = [("", path)]
        files += ClaudeScanner.subagentFiles(ofTranscript: path).map { ($0.id, $0.path) }
        var totalBytes: UInt64 = 0, doneBytes: UInt64 = 0
        for (_, p) in files { totalBytes += (try? FileManager.default.attributesOfItem(atPath: p)[.size] as? NSNumber)?.uint64Value ?? 0 }
        var res = lock.withLock { results[sid] } ?? ClaudeScanResult()
        var allDone = true
        var subs: [ClaudeSubagent] = []
        for (id, p) in files {
            if shouldStop() { return }
            var st = lock.withLock { stored[ClaudeScanner.key(p)]?.state } ?? ClaudeTranscript.ScanState()
            var lastPace = Date()
            let rate = self.rate
            let reachedEnd = ClaudeTranscript.scanFile(path: p, state: &st, pace: { n in
                // Publish how far we are, then slow down to the byte rate.
                let spent = Date().timeIntervalSince(lastPace)
                let want = Double(n) / Double(rate)
                if want > spent { Thread.sleep(forTimeInterval: want - spent) }
                while self.pauseCheck(), !self.shouldStop() { Thread.sleep(forTimeInterval: 2) }
                lastPace = Date()
                return !self.shouldStop()
            })
            lock.withLock { stored[ClaudeScanner.key(p)] = Stored(state: st, used: Date()) }
            doneBytes += st.offset
            if !reachedEnd { allDone = false }
            if id.isEmpty {
                res.main = st.total; res.compactions = st.compactions
            } else {
                let meta = ClaudeScanner.subagentMeta(transcriptPath: path, id: id)
                let mtime = (try? FileManager.default.attributesOfItem(atPath: p)[.modificationDate] as? Date) ?? .distantPast
                subs.append(ClaudeSubagent(id: id, agentType: meta.type, label: meta.label, tokens: st.total, active: Date().timeIntervalSince(mtime ?? .distantPast) < 60))
            }
            res.subagents = subs
            res.done = false
            res.progress = totalBytes == 0 ? 1 : min(1, Double(doneBytes) / Double(totalBytes))
            lock.withLock { results[sid] = res }
            save(force: false)
        }
        res.done = allDone
        res.progress = allDone ? 1 : res.progress
        lock.withLock { results[sid] = res }
    }

    // MARK: saving

    private func loadIfNeeded() {
        let need = lock.withLock { () -> Bool in defer { loaded = true }; return !loaded }
        guard need, let u = storeURL, let d = try? Data(contentsOf: u), let m = try? JSONDecoder().decode([String: Stored].self, from: d) else { return }
        lock.withLock { for (k, v) in m where stored[k] == nil { stored[k] = v } }
    }

    private func save(force: Bool) {
        guard let u = storeURL else { return }
        let snapshot: [String: Stored]? = lock.withLock {
            guard force || Date().timeIntervalSince(saveAt) > 5 else { return nil }
            saveAt = Date()
            // forget what was not used for 30 days, keep at most 300 files
            stored = stored.filter { Date().timeIntervalSince($0.value.used) < 30 * 86400 }
            if stored.count > 300 { stored = Dictionary(uniqueKeysWithValues: stored.sorted { $0.value.used > $1.value.used }.prefix(300).map { ($0.key, $0.value) }) }
            return stored
        }
        guard let snapshot, let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: u, options: .atomic)
    }
}
