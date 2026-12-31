import AppKit
import SpellCore
import SpellDesign

/// One line with a name on the left and numbers on the right.
@MainActor
final class KVRow: NSStackView {
    let left = makeLabel("", font: PT.bodyFont)
    let right = makeLabel("", font: PT.monoSmall, color: .secondaryLabelColor, alignment: .right)
    init() {
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = 8
        translatesAutoresizingMaskIntoConstraints = false
        addArrangedSubview(left); addArrangedSubview(right)
        left.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        right.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        right.setContentHuggingPriority(.required, for: .horizontal)
        heightAnchor.constraint(greaterThanOrEqualToConstant: 18).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    func set(_ l: String, _ r: String, tip: String? = nil, dim: Bool = false) {
        setText(left, l); setText(right, r)
        left.textColor = dim ? .secondaryLabelColor : .labelColor
        if toolTip != tip { toolTip = tip }
    }
}

/// A titled group of rows that grows and shrinks in place (a fixed pool of rows; unused ones are hidden).
@MainActor
final class RowBlock {
    let box: VStack
    let title = hudTitle("")
    let rows: [KVRow]
    let note = makeLabel("", font: PT.captionFont, color: .secondaryLabelColor, lines: 0)
    init(_ capacity: Int) {
        rows = (0..<capacity).map { _ in KVRow() }
        box = vStack([title] + rows + [note], spacing: 4)
        box.setCustomSpacing(6, after: title)
        note.isHidden = true
    }
    func setTitle(_ s: String) { setHud(title, s) }
    func setNote(_ s: String?) {
        if let s { setText(note, s); note.isHidden = false } else { note.isHidden = true }
    }
    func fill(_ items: [(String, String, String?)]) {
        for (i, r) in rows.enumerated() {
            if i < items.count { r.set(items[i].0, items[i].1, tip: items[i].2); r.isHidden = false } else { r.isHidden = true }
        }
        box.isHidden = items.isEmpty
    }
}

/// What the card shows for an app group (VS Code, Terminal ...) that has Claude Code sessions inside.
public struct ClaudeEditorContent: Sendable {
    public var appName: String
    public var split: ClaudeAnalysis.EditorSplit?
    public var rows: [ClaudeSessionRow]
    public init(appName: String, split: ClaudeAnalysis.EditorSplit?, rows: [ClaudeSessionRow]) { self.appName = appName; self.split = split; self.rows = rows }
}

/// The "Claude Code" card of the inspector: state, where the CPU goes, tokens, context, subagents, leftovers, sleeping; and, for an app,
/// the split between the app itself and the Claude Code sessions inside it. Text is set only when it changed.
@MainActor
final class ClaudeCard {
    private(set) var root = NSView()
    private let heading = hudTitle("CLAUDE CODE")
    private let body = vStack([], spacing: 12)

    // session
    private let stateBox: VStack
    private let state = makeLabel("", font: NSFont.systemFont(ofSize: 13, weight: .semibold))
    private let stateDetail = makeLabel("", font: PT.captionFont, color: .secondaryLabelColor, lines: 2)
    private let contextLine = makeLabel("", font: PT.captionFont, color: .secondaryLabelColor, lines: 2)
    private let contextBar = FillBar()
    private let cpu = RowBlock(3)
    private let tokens = RowBlock(6)
    private let subagents = RowBlock(6)
    private let leftovers = RowBlock(6)
    private let quitLeftovers = NSButton(title: "Quit Leftovers\u{2026}", target: nil, action: nil)
    private let sleepBox: VStack
    private let sleepText = makeLabel("", font: PT.captionFont, color: .secondaryLabelColor, lines: 0)
    private let quitSession = NSButton(title: "Quit Session\u{2026}", target: nil, action: nil)
    // app
    private let split = RowBlock(2)
    private var sessionRows: [SessionListRow] = []
    private let listBox: VStack
    private let listTitle = hudTitle("")

    var onQuitLeftovers: (() -> Void)?
    var onQuitSession: (() -> Void)?
    var onQuitRow: ((String) -> Void)?

    init() {
        stateBox = vStack([state, stateDetail, contextLine, contextBar], spacing: 3)
        stateBox.setCustomSpacing(6, after: contextLine)
        sleepBox = vStack([sleepText, quitSession], spacing: 8)
        for b in [quitLeftovers, quitSession] { b.bezelStyle = .rounded; b.controlSize = .regular; b.translatesAutoresizingMaskIntoConstraints = false }
        sessionRows = (0..<8).map { _ in SessionListRow() }
        listBox = vStack([listTitle] + sessionRows, spacing: 6)
        listBox.setCustomSpacing(8, after: listTitle)
        let leftBox = leftovers.box
        leftBox.addArrangedSubview(quitLeftovers)
        body.set([stateBox, split.box, listBox, cpu.box, tokens.box, subagents.box, leftBox, sleepBox])
        contextBar.isHidden = true
        root = glassCard([heading, body], spacing: 10)
        root.isHidden = true
        quitLeftovers.target = self; quitLeftovers.action = #selector(leftoversTapped)
        quitSession.target = self; quitSession.action = #selector(sessionTapped)
        for r in sessionRows { r.onQuit = { [weak self] id in self?.onQuitRow?(id) } }
    }

    @objc private func leftoversTapped() { onQuitLeftovers?() }
    @objc private func sessionTapped() { onQuitSession?() }

    private static func pct(_ cores: Double) -> String { cores < 0.005 ? "0%" : (cores < 0.1 ? String(format: "%.1f%%", cores * 100) : String(format: "%.0f%%", cores * 100)) }
    private static func part(_ p: ClaudePart) -> String { "\(pct(p.cpu)) \u{00B7} \(IdentityFormat.bytes(p.bytes))" }
    private static func programs(_ n: Int) -> String { "\(n) \(n == 1 ? "program" : "programs")" }

    func hide() { if !root.isHidden { root.isHidden = true } }

    // MARK: a session

    func show(session m: ClaudeSessionModel) {
        root.isHidden = false
        setHud(heading, "CLAUDE CODE")
        stateBox.isHidden = false; split.box.isHidden = true; listBox.isHidden = true
        // state
        var head = m.info.stateText
        if let t = m.turnSeconds { head += " \u{00B7} turn \(ClaudeWords.age(t))" }
        else if let q = m.quietSeconds, m.info.status != nil { head += " \u{00B7} \(ClaudeWords.age(q))" }
        setText(state, head)
        state.textColor = m.info.isBusy ? PT.info : (m.info.status == "waiting" ? PT.caution : .labelColor)
        var detail: [String] = []
        if let md = ClaudeWords.model(m.info.model) { detail.append(md) }
        if let e = ClaudeWords.effort(m.info.effort) { detail.append("\(e) effort") }
        detail.append(m.info.place?.sentence ?? "Claude Code")
        setText(stateDetail, detail.joined(separator: " \u{00B7} "))
        // context
        if let c = m.info.contextTokens {
            var t = "Context: \(ClaudeWords.tokens(c)) tokens in the last request"
            if let w = m.info.window, w > 0 {
                t += " of \(ClaudeWords.tokens(w))"
                contextBar.fraction = min(1, Double(c) / Double(w)); contextBar.isHidden = false
            } else { contextBar.isHidden = true }
            if let n = m.compactions { t += "\n\(n) \(n == 1 ? "compaction" : "compactions") so far" }
            else if m.counting { t += "\nCounting compactions\u{2026}" }
            setText(contextLine, t); contextLine.isHidden = false
        } else {
            contextBar.isHidden = true
            if let n = m.compactions { setText(contextLine, "\(n) \(n == 1 ? "compaction" : "compactions")"); contextLine.isHidden = false } else { contextLine.isHidden = true }
        }
        // cpu
        cpu.setTitle("WHERE THE CPU GOES")
        var rows: [(String, String, String?)] = [("Claude Code itself", ClaudeCard.part(m.split.own), "The claude process. 100% = one core.")]
        if m.split.tools.count > 0 { rows.append(("Programs it started \u{00B7} \(m.split.tools.count)", ClaudeCard.part(m.split.tools), "Shells, git, test runners and other programs below the session, without MCP servers.")) }
        if m.split.mcp.count > 0 {
            rows.append(("MCP servers \u{00B7} \(m.split.mcp.count)", ClaudeCard.part(m.split.mcp), m.split.mcpNames.isEmpty ? nil : m.split.mcpNames.joined(separator: ", ")))
        }
        cpu.fill(rows)
        cpu.setNote(nil)
        // tokens
        tokens.setTitle("TOKENS")
        if let t = m.tokens {
            var r: [(String, String, String?)] = [
                ("Cache read", ClaudeWords.tokens(t.cacheRead), "Tokens read back from the prompt cache."),
                ("Cache written", ClaudeWords.tokens(t.cacheCreate), "Tokens added to the prompt cache."),
                ("Input", ClaudeWords.tokens(t.input), "Tokens sent that were not cached."),
                ("Output", ClaudeWords.tokens(t.output), "Tokens Claude wrote, thinking included."),
            ]
            if t.thinking > 0 { r.append(("Thinking", ClaudeWords.tokens(t.thinking), "Part of the output that was thinking.")) }
            if let h = t.cacheHit { r.append(("Cache hit", ClaudeWords.percent(h), "Share of the tokens read that came from the cache.")) }
            tokens.fill(r)
            tokens.setNote(m.tokensSource == .costState ? "Whole session, subagents included (from Claude Code\u{2019}s own summary)."
                                                         : "Counted from the session\u{2019}s files, subagents included.")
        } else if m.counting {
            tokens.fill([])
            tokens.box.isHidden = false
            tokens.setNote("Counting\u{2026} \(Int(m.scanProgress * 100))% of the session\u{2019}s files read, in the background.")
        } else {
            tokens.fill([]); tokens.setNote(nil)
        }
        // subagents
        subagents.setTitle("SUBAGENTS \u{00B7} \(m.subagents.count)")
        let shown = m.subagents.sorted { $0.tokens.output > $1.tokens.output }.prefix(5)
        var srows: [(String, String, String?)] = shown.map {
            let name = $0.label ?? $0.agentType ?? "Subagent"
            return (($0.active ? "\u{25CF} " : "") + name, ClaudeWords.tokens($0.tokens.output) + " out", ($0.agentType.map { "Type: \($0). " } ?? "") + "\(ClaudeWords.tokens($0.tokens.cacheRead)) read from cache.")
        }
        if m.subagents.count > 5 { srows.append(("and \(m.subagents.count - 5) more", "", nil)) }
        subagents.fill(srows)
        subagents.setNote(nil)
        // leftovers
        leftovers.setTitle("STILL RUNNING \u{00B7} \(m.leftovers.count)")
        let lshown = m.leftovers.prefix(5)
        var lrows: [(String, String, String?)] = lshown.map {
            ("\($0.name) \u{00B7} \(ClaudeWords.age(TimeInterval($0.ageSec)))", IdentityFormat.bytes($0.bytes) + ($0.cpu >= 0.005 ? " \u{00B7} " + ClaudeCard.pct($0.cpu) : ""),
             $0.reason == .orphan ? "Left over from this session: its parent is gone." : "Started by this session and still running while it is not working.")
        }
        if m.leftovers.count > 5 { lrows.append(("and \(m.leftovers.count - 5) more", "", nil)) }
        leftovers.fill(lrows)
        leftovers.setNote(m.leftovers.isEmpty ? nil : "Not working now. Some may be on purpose, such as a dev server.")
        quitLeftovers.isHidden = m.leftovers.isEmpty
        // sleeping
        sleepBox.isHidden = !m.sleeping
        if m.sleeping, let q = m.quietSeconds {
            setText(sleepText, "Asleep for \(ClaudeWords.age(q)), holding \(IdentityFormat.bytes(m.bytes)) with everything it started. Quitting saves the conversation.")
        }
    }

    // MARK: an app with sessions inside

    func show(editor c: ClaudeEditorContent) {
        root.isHidden = false
        setHud(heading, "CLAUDE CODE IN \(c.appName.uppercased())")
        stateBox.isHidden = true; cpu.box.isHidden = true; tokens.box.isHidden = true; subagents.box.isHidden = true
        leftovers.box.isHidden = true; sleepBox.isHidden = true
        if let s = c.split {
            split.setTitle("WHO USES IT")
            let n = s.sessions
            split.fill([("VS Code itself", ClaudeCard.part(s.editor), "Windows, the extension host, language servers and VS Code\u{2019}s own git. Not Claude Code."),
                        ("Claude Code sessions inside it \u{00B7} \(n)", ClaudeCard.part(s.claude), "Each session\u{2019}s claude process and everything it started, counted once.")])
            split.setNote("\(n) \(n == 1 ? "session" : "sessions") \u{00B7} \(ClaudeCard.programs(s.claude.count)).")
        } else {
            split.box.isHidden = true
        }
        setHud(listTitle, "SESSIONS \u{00B7} \(c.rows.count)")
        listBox.isHidden = c.rows.isEmpty
        for (i, r) in sessionRows.enumerated() {
            if i < c.rows.count { r.set(c.rows[i]); r.isHidden = false } else { r.isHidden = true }
        }
        if c.rows.count > sessionRows.count { /* the biggest eight are shown */ }
    }
}

/// A session in the list of an app: title, state, memory, and for a sleeping one the Quit link.
@MainActor
final class SessionListRow: NSStackView {
    private let title = makeLabel("", font: PT.bodyFont)
    private let numbers = makeLabel("", font: PT.monoSmall, color: .secondaryLabelColor, alignment: .right)
    private let line2 = makeLabel("", font: PT.captionFont, color: .secondaryLabelColor)
    private let quit = LinkLabel("Quit session\u{2026}", font: PT.captionFont)
    private var sessionID = ""
    var onQuit: ((String) -> Void)?

    init() {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 1
        translatesAutoresizingMaskIntoConstraints = false
        let top = hStack([title, numbers], spacing: 8)
        numbers.setContentHuggingPriority(.required, for: .horizontal)
        numbers.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        let bottom = hStack([line2, quit], spacing: 8)
        line2.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        quit.setContentHuggingPriority(.required, for: .horizontal)
        quit.setContentCompressionResistancePriority(.required, for: .horizontal)
        addArrangedSubview(top); addArrangedSubview(bottom)
        top.leadingAnchor.constraint(equalTo: leadingAnchor).isActive = true
        top.trailingAnchor.constraint(equalTo: trailingAnchor).isActive = true
        bottom.leadingAnchor.constraint(equalTo: leadingAnchor).isActive = true
        bottom.trailingAnchor.constraint(equalTo: trailingAnchor).isActive = true
        quit.onClick = { [weak self] in if let id = self?.sessionID { self?.onQuit?(id) } }
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func set(_ r: ClaudeSessionRow) {
        sessionID = r.info.sessionId
        setText(title, r.title)
        setText(numbers, "\(IdentityFormat.bytes(r.part.bytes)) \u{00B7} \(r.part.cpu < 0.005 ? "0%" : String(format: r.part.cpu < 0.1 ? "%.1f%%" : "%.0f%%", r.part.cpu * 100))")
        var l = r.info.stateText
        if !r.info.isBusy, let s = r.info.since { l += " \u{00B7} \(ClaudeWords.age(Date().timeIntervalSince(s)))" }
        if let w = r.info.place?.short { l += " \u{00B7} \(w)" }
        setText(line2, l)
        quit.isHidden = !r.sleeping
        line2.textColor = r.sleeping ? PT.caution : .secondaryLabelColor
    }
}

/// A thin bar for a fraction (the context window, only when its size is known).
@MainActor
final class FillBar: NSView {
    var fraction: Double = 0 { didSet { if fraction != oldValue { needsDisplay = true } } }
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 5) }
    override func draw(_ dirtyRect: NSRect) {
        let r = bounds
        PT.track.setFill()
        NSBezierPath(roundedRect: r, xRadius: 2.5, yRadius: 2.5).fill()
        (fraction > 0.85 ? PT.caution : PT.info).setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: max(5, r.width * CGFloat(fraction)), height: r.height), xRadius: 2.5, yRadius: 2.5).fill()
    }
}
