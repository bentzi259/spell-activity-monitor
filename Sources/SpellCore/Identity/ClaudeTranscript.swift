import Foundation

/// Token counts of one Claude Code request or of a whole session. No dollar amounts anywhere.
public struct ClaudeTokens: Sendable, Equatable, Codable {
    public var input: UInt64 = 0
    public var output: UInt64 = 0
    public var cacheRead: UInt64 = 0
    public var cacheCreate: UInt64 = 0
    /// Part of `output` that was thinking (only when the transcript says so).
    public var thinking: UInt64 = 0
    public init() {}
    public init(input: UInt64, output: UInt64, cacheRead: UInt64, cacheCreate: UInt64, thinking: UInt64 = 0) {
        self.input = input; self.output = output; self.cacheRead = cacheRead; self.cacheCreate = cacheCreate; self.thinking = thinking
    }
    public var isEmpty: Bool { input == 0 && output == 0 && cacheRead == 0 && cacheCreate == 0 }
    /// Tokens the model read in one request: input + cache read + cache written.
    public var contextTokens: UInt64 { input &+ cacheRead &+ cacheCreate }
    public mutating func add(_ o: ClaudeTokens) {
        input &+= o.input; output &+= o.output; cacheRead &+= o.cacheRead; cacheCreate &+= o.cacheCreate; thinking &+= o.thinking
    }
    /// Field-wise maximum: a message that is written again while it streams only ever grows.
    public func merged(max o: ClaudeTokens) -> ClaudeTokens {
        ClaudeTokens(input: Swift.max(input, o.input), output: Swift.max(output, o.output), cacheRead: Swift.max(cacheRead, o.cacheRead),
                     cacheCreate: Swift.max(cacheCreate, o.cacheCreate), thinking: Swift.max(thinking, o.thinking))
    }
    /// Share of the tokens read that came from the cache, 0...1. nil when nothing was read.
    public var cacheHit: Double? {
        let total = input &+ cacheRead &+ cacheCreate
        return total == 0 ? nil : Double(cacheRead) / Double(total)
    }
}

/// What the end of a transcript says. Every field is optional: a format that changed shows up as a hidden field, never a wrong number.
public struct ClaudeTailState: Sendable, Equatable {
    public var model: String?
    public var effort: String?
    /// The last request of the main conversation (not a subagent's).
    public var lastUsage: ClaudeTokens?
    /// `cost-state` record: whole-session token counts by model, summed. Includes subagents and small side requests.
    public var costState: ClaudeTokens?
    public var title: String?
    public init() {}

    /// Fields found in `newer` (a later part of the same file) replace the ones found here.
    public mutating func merge(newer n: ClaudeTailState) {
        if let v = n.model { model = v }
        if let v = n.effort { effort = v }
        if let v = n.lastUsage { lastUsage = v }
        if let v = n.costState { costState = v }
        if let v = n.title { title = v }
    }
}

/// Byte-level reading of Claude Code transcripts (.jsonl). Message text is never decoded: lines are cut at newlines, tested for a few
/// byte patterns, and only the `"usage":{...}` and `"modelUsage":{...}` objects are walked, number by number. Strings that are not
/// keys are skipped without being copied.
public enum ClaudeTranscript {

    // MARK: byte helpers

    @inline(__always)
    static func find(_ b: UnsafeBufferPointer<UInt8>, _ needle: StaticString, from: Int, to: Int) -> Int? {
        guard from < to, let base = b.baseAddress else { return nil }
        let n = needle.utf8CodeUnitCount
        guard to - from >= n else { return nil }
        guard let r = memmem(base + from, to - from, needle.utf8Start, n) else { return nil }
        return base.distance(to: r.assumingMemoryBound(to: UInt8.self))
    }

    /// Last occurrence in [from, to).
    static func findLast(_ b: UnsafeBufferPointer<UInt8>, _ needle: StaticString, from: Int, to: Int) -> Int? {
        var last: Int?
        var at = from
        while let i = find(b, needle, from: at, to: to) { last = i; at = i + 1 }
        return last
    }

    /// The string value that starts at `i` (just after an opening quote), up to the closing quote. Escapes make the value nil
    /// (ids, model names and effort words never have any).
    static func shortString(_ b: UnsafeBufferPointer<UInt8>, at i: Int, to: Int, max: Int = 96) -> String? {
        var j = i
        while j < to, j - i <= max {
            let c = b[j]
            if c == 0x22 { return String(decoding: UnsafeBufferPointer(rebasing: b[i..<j]), as: UTF8.self) }
            if c == 0x5C { return nil }
            j += 1
        }
        return nil
    }

    /// Walks the JSON object whose `{` is at `start` and returns every number in it as `"a.b": value` (nested keys joined by dots,
    /// at most `maxDepth` levels). Strings are skipped, arrays are skipped whole. Returns the index after the closing brace.
    static func flatNumbers(_ b: UnsafeBufferPointer<UInt8>, objectAt start: Int, to end: Int, maxDepth: Int = 3) -> (values: [String: Double], next: Int)? {
        guard start < end, b[start] == 0x7B else { return nil }
        var out: [String: Double] = [:]
        var path: [String] = []
        var i = start + 1
        var depth = 1
        var key: String?
        func skipString(_ from: Int) -> Int? {             // from = index after the opening quote; returns index after the closing quote
            var j = from
            while j < end {
                let c = b[j]
                if c == 0x5C { j += 2; continue }
                if c == 0x22 { return j + 1 }
                j += 1
            }
            return nil
        }
        while i < end {
            let c = b[i]
            switch c {
            case 0x22:
                guard let e = skipString(i + 1) else { return nil }
                // a key is a string followed by a colon
                var k = e
                while k < end, b[k] == 0x20 { k += 1 }
                if k < end, b[k] == 0x3A, e - i <= 80 {
                    key = String(decoding: UnsafeBufferPointer(rebasing: b[(i + 1)..<(e - 1)]), as: UTF8.self)
                    i = k + 1
                } else { key = nil; i = e }
            case 0x7B:
                if depth - 1 < maxDepth, let k = key { path.append(k) } else if depth - 1 < maxDepth { path.append("?") }
                depth += 1; key = nil; i += 1
            case 0x7D:
                depth -= 1
                if depth == 0 { return (out, i + 1) }
                if !path.isEmpty, depth - 1 < maxDepth { path.removeLast() }
                key = nil; i += 1
            case 0x5B:                                       // an array: skip it whole
                var d = 1
                i += 1
                while i < end, d > 0 {
                    let x = b[i]
                    if x == 0x22 { guard let e = skipString(i + 1) else { return nil }; i = e; continue }
                    if x == 0x5B { d += 1 } else if x == 0x5D { d -= 1 }
                    i += 1
                }
                key = nil
            case 0x2D, 0x30...0x39:
                var j = i
                var v = 0.0
                var neg = false
                if b[j] == 0x2D { neg = true; j += 1 }
                while j < end, b[j] >= 0x30, b[j] <= 0x39 { v = v * 10 + Double(b[j] - 0x30); j += 1 }
                if j < end, b[j] == 0x2E { j += 1; while j < end, b[j] >= 0x30, b[j] <= 0x39 { j += 1 } }     // fraction: dropped
                if j < end, b[j] == 0x65 || b[j] == 0x45 { j += 1; while j < end, b[j] == 0x2B || b[j] == 0x2D || (b[j] >= 0x30 && b[j] <= 0x39) { j += 1 } }
                if let k = key { out[(path + [k]).joined(separator: ".")] = neg ? -v : v }
                key = nil; i = j
            default:
                if c == 0x2C { key = nil }
                i += 1
            }
        }
        return nil
    }

    // MARK: one line

    /// What a line is, decided by byte patterns only.
    enum LineKind { case assistant, costState, compactBoundary, other }

    static func kind(_ b: UnsafeBufferPointer<UInt8>, from: Int, to: Int, compactions: Bool = true) -> LineKind {
        // Structural quotes are never escaped; a "type":"assistant" inside a string would read \"type\":\"assistant\".
        if find(b, "\"type\":\"assistant\"", from: from, to: to) != nil, find(b, "\"role\":\"assistant\"", from: from, to: to) != nil,
           find(b, "\"toolUseResult\"", from: from, to: to) == nil { return .assistant }
        if find(b, "\"type\":\"cost-state\"", from: from, to: to) != nil { return .costState }
        if compactions, find(b, "\"subtype\":\"compact_boundary\"", from: from, to: to) != nil, find(b, "\"type\":\"system\"", from: from, to: to) != nil { return .compactBoundary }
        return .other
    }

    public struct Assistant: Sendable, Equatable {
        public var messageID: String?
        public var model: String?
        public var effort: String?
        public var usage: ClaudeTokens?
        public var sidechain: Bool
    }

    /// The numbers and names of one assistant line. The message content (before the usage object) is never walked.
    static func assistant(_ b: UnsafeBufferPointer<UInt8>, from: Int, to: Int) -> Assistant? {
        guard let u = findLast(b, "\"usage\":{", from: from, to: to) else { return nil }
        var a = Assistant(messageID: nil, model: nil, effort: nil, usage: nil, sidechain: find(b, "\"isSidechain\":true", from: from, to: to) != nil)
        if let m = find(b, "\"model\":\"", from: from, to: u) { a.model = shortString(b, at: m + 9, to: to) }
        if let i = find(b, "\"id\":\"msg_", from: from, to: u) { a.messageID = shortString(b, at: i + 6, to: to) }
        else if let r = find(b, "\"requestId\":\"", from: from, to: to) { a.messageID = shortString(b, at: r + 13, to: to) }
        if let e = findLast(b, "\"effort\":\"", from: u, to: to) { a.effort = shortString(b, at: e + 10, to: to, max: 16) }
        if let (v, _) = flatNumbers(b, objectAt: u + 8, to: to) {
            func n(_ k: String) -> UInt64 { v[k].map { $0 > 0 ? UInt64($0) : 0 } ?? 0 }
            var t = ClaudeTokens(input: n("input_tokens"), output: n("output_tokens"), cacheRead: n("cache_read_input_tokens"),
                                 cacheCreate: n("cache_creation_input_tokens"), thinking: n("output_tokens_details.thinking_tokens"))
            if t.thinking > t.output { t.thinking = 0 }
            a.usage = v.isEmpty ? nil : t
        }
        return a
    }

    /// Whole-session counts of a cost-state line, summed over the models in it.
    static func costState(_ b: UnsafeBufferPointer<UInt8>, from: Int, to: Int) -> ClaudeTokens? {
        guard let m = find(b, "\"modelUsage\":{", from: from, to: to), let (v, _) = flatNumbers(b, objectAt: m + 13, to: to) else { return nil }
        var t = ClaudeTokens()
        var any = false
        for (k, x) in v where x >= 0 {
            let leaf = k.split(separator: ".").last.map(String.init) ?? k
            guard k.contains(".") else { continue }
            switch leaf {
            case "inputTokens": t.input &+= UInt64(x); any = true
            case "outputTokens": t.output &+= UInt64(x); any = true
            case "thinkingTokens": t.thinking &+= UInt64(x); any = true
            case "cacheReadInputTokens": t.cacheRead &+= UInt64(x); any = true
            case "cacheCreationInputTokens": t.cacheCreate &+= UInt64(x); any = true
            default: break
            }
        }
        return any ? t : nil
    }

    // MARK: the tail (state, context, title)

    /// Reads a chunk from its end, line by line, until every field is known or the chunk ends. `data` should start at a line start
    /// when it is not the start of the file (a cut first line is skipped, because it does not begin with a brace).
    public static func parseTail(_ data: Data) -> ClaudeTailState {
        data.withUnsafeBytes { raw in
            parseTail(raw.bindMemory(to: UInt8.self))
        }
    }

    static func parseTail(_ b: UnsafeBufferPointer<UInt8>) -> ClaudeTailState {
        var s = ClaudeTailState()
        var haveAssistant = false, haveCost = false, haveTitle = false
        // line boundaries, found forward with memchr (fast), then read newest first
        var bounds: [(Int, Int)] = []
        var pos = 0
        let n = b.count
        if let base = b.baseAddress {
            while pos < n {
                var e = n
                if let r = memchr(base + pos, 0x0A, n - pos) { e = base.distance(to: r.assumingMemoryBound(to: UInt8.self)) }
                bounds.append((pos, e))
                pos = e + 1
            }
        }
        for (start, end) in bounds.reversed() {
            if haveAssistant && haveCost && haveTitle { break }
            var lineEnd = end
            if lineEnd > start, b[lineEnd - 1] == 0x0D { lineEnd -= 1 }
            guard lineEnd > start, b[start] == 0x7B else { continue }
            if !haveTitle, lineEnd - start <= 8192, find(b, "\"aiTitle\"", from: start, to: lineEnd) != nil {
                let line = Data(UnsafeBufferPointer(rebasing: b[start..<lineEnd]))
                if let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let t = o["aiTitle"] as? String,
                   (o["type"] as? String).map({ $0 == "ai-title" }) ?? true, let c = IdentityFormat.cleanTitle(t) { s.title = c; haveTitle = true }
            }
            switch kind(b, from: start, to: lineEnd, compactions: false) {
            case .assistant where !haveAssistant:
                if let a = assistant(b, from: start, to: lineEnd), !a.sidechain, a.usage != nil {
                    s.model = a.model; s.effort = a.effort; s.lastUsage = a.usage
                    haveAssistant = true
                }
            case .costState where !haveCost:
                if let c = costState(b, from: start, to: lineEnd) { s.costState = c; haveCost = true }
            default: break
            }
        }
        return s
    }

    /// Reads at most `maxBytes` from the end of a file (or from `from`, when given and inside the file). nil when unreadable.
    public static func readTail(path: String, maxBytes: Int = 2 << 20, from: UInt64? = nil) -> (state: ClaudeTailState, size: UInt64, mtime: Date, complete: UInt64)? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        var st = stat()
        guard fstat(fh.fileDescriptor, &st) == 0 else { return nil }
        let size = UInt64(st.st_size)
        let mtime = Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec))
        var start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        if let from, from <= size, from > start { start = from }
        // Not at a line start (the byte before is not a newline): the first, cut line is dropped.
        var dropFirst = false
        if start > 0 {
            do { try fh.seek(toOffset: start - 1) } catch { return nil }
            guard let prev = try? fh.read(upToCount: 1), prev.count == 1 else { return nil }
            dropFirst = prev[0] != 0x0A
        } else { do { try fh.seek(toOffset: 0) } catch { return nil } }
        guard let data = try? fh.read(upToCount: Int(size - start)) else { return nil }
        var body = data
        if dropFirst {
            if let nl = data.firstIndex(of: 0x0A) { body = data.subdata(in: (nl + 1)..<data.endIndex) } else { body = Data() }
        }
        // up to the last newline: a line still being written is read again next time
        let lastNL = data.lastIndex(of: 0x0A).map { UInt64($0 + 1) } ?? 0
        return (parseTail(body), size, mtime, start + lastNL)
    }

    // MARK: the incremental scan (totals over the whole file)

    /// Everything the scan has learned so far about one transcript. Small, and saved between runs.
    public struct ScanState: Sendable, Equatable, Codable {
        public var offset: UInt64 = 0
        public var inode: UInt64 = 0
        public var totals = ClaudeTokens()
        public var compactions = 0
        public var requests = 0
        /// The message that may still be written again (streaming), not yet in `totals`.
        public var pendingID: String?
        public var pendingUsage: ClaudeTokens?
        /// A line longer than the read chunk is skipped to its end without being looked at.
        public var skippingLongLine = false
        public init() {}
        /// totals including the pending message
        public var total: ClaudeTokens { var t = totals; if let p = pendingUsage { t.add(p) }; return t }
    }

    /// Feeds complete lines of `data` (which starts at a line start) into `state`. Returns how many bytes were used: up to and
    /// including the last newline. Lines that are not assistant, cost-state or compact lines are never looked into further.
    @discardableResult
    public static func scan(_ data: Data, into state: inout ScanState, final: Bool = false) -> Int {
        data.withUnsafeBytes { raw -> Int in
            let b = raw.bindMemory(to: UInt8.self)
            var pos = 0
            var used = 0
            let n = b.count
            while pos < n {
                var e = pos
                if let base = b.baseAddress, let r = memchr(base + pos, 0x0A, n - pos) { e = base.distance(to: r.assumingMemoryBound(to: UInt8.self)) }
                else if final { e = n } else { break }
                defer { pos = e + 1; used = min(pos, n) }
                if state.skippingLongLine { state.skippingLongLine = false; continue }
                var le = e
                if le > pos, b[le - 1] == 0x0D { le -= 1 }
                guard le > pos, b[pos] == 0x7B else { continue }
                switch kind(b, from: pos, to: le) {
                case .assistant:
                    guard let a = assistant(b, from: pos, to: le), let u = a.usage else { continue }
                    state.requests += (a.messageID == state.pendingID && a.messageID != nil) ? 0 : 1
                    if let id = a.messageID, id == state.pendingID, let p = state.pendingUsage {
                        state.pendingUsage = p.merged(max: u)
                    } else {
                        if let p = state.pendingUsage { state.totals.add(p) }
                        state.pendingID = a.messageID; state.pendingUsage = u
                    }
                case .compactBoundary: state.compactions += 1
                default: break
                }
            }
            return used
        }
    }

    // MARK: the scan of one file on disk

    /// Reads new bytes of `path` into `state`, at most `maxBytes` this call, in chunks of `chunk`. `pace` runs after every chunk
    /// (the caller sleeps there to stay under a byte rate and may return false to stop). Returns true when the end of the file was reached.
    public static func scanFile(path: String, state: inout ScanState, maxBytes: Int = Int.max, chunk: Int = 1 << 20, pace: (Int) -> Bool = { _ in true }) -> Bool {
        guard let fh = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? fh.close() }
        var st = stat()
        guard fstat(fh.fileDescriptor, &st) == 0 else { return false }
        let size = UInt64(st.st_size), inode = UInt64(st.st_ino)
        if state.inode != inode || size < state.offset { state = ScanState(); state.inode = inode }     // another file, or a shorter one: start over
        var budget = maxBytes
        let maxLine = 32 << 20
        var carry = Data()
        var readAt = state.offset
        while readAt < size, budget > 0 {
            do { try fh.seek(toOffset: readAt) } catch { return false }
            guard let d = try? fh.read(upToCount: min(chunk, Int(size - readAt))), !d.isEmpty else { break }
            budget -= d.count
            var buf = carry.isEmpty ? d : carry + d
            let eof = readAt + UInt64(d.count) >= size
            let used = scan(buf, into: &state)
            if used == 0 {
                // no newline in the whole buffer: a very long line
                if buf.count >= maxLine { state.skippingLongLine = true; state.offset += UInt64(buf.count); carry = Data(); readAt += UInt64(d.count); buf = Data(); if !pace(d.count) { return false }; continue }
                carry = buf; readAt += UInt64(d.count)
                if eof { break }                                   // an unfinished last line: wait for the rest
                if !pace(d.count) { return false }
                continue
            }
            state.offset += UInt64(used)
            carry = buf.subdata(in: used..<buf.count)
            readAt = state.offset + UInt64(carry.count)
            if !pace(d.count) { return false }
        }
        return state.offset + UInt64(carry.count) >= size
    }
}
