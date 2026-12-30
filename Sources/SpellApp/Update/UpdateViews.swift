import AppKit
import SpellDesign

// The views of the update experience: the sidebar banner (pill, one-time consent card, "Updated to" notice), the "What's new"
// sheet and the Homebrew sheet. They hold no rules: UpdateCoordinator decides when each one shows (UpdateLogic.swift has the rules).

enum UpdateBannerContent: Equatable {
    case pill(version: String, critical: Bool)
    /// Auto-install finished downloading: one click restarts into the new version.
    case restart(version: String, critical: Bool = false)
    case card
    case notice(String)
}

private final class FlippedPlate: NSView { override var isFlipped: Bool { true } }

/// The slot above the helper card in the sidebar. Height 0 while empty. Fully keyboard and VoiceOver reachable.
@MainActor
final class UpdateBannerView: NSView, @MainActor NSAccessibilityCustomRotorItemSearchDelegate {
    private(set) var content: UpdateBannerContent?
    var onOpen: () -> Void = {}
    var onDismiss: () -> Void = {}
    var onCardAnswer: (Bool) -> Void = { _ in }
    /// The sidebar re-lays out when the height changes.
    var onSizeChange: () -> Void = {}

    private let plate = FlippedPlate()
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")
    private let openButton = NSButton(title: "", target: nil, action: nil)
    private let dismissButton = NSButton(title: "", target: nil, action: nil)
    private let cardBody = NSTextField(wrappingLabelWithString: UpdateCopy.cardBody)
    private let turnOn = NSButton(title: UpdateCopy.cardOn, target: nil, action: nil)
    private let notNow = NSButton(title: UpdateCopy.cardNotNow, target: nil, action: nil)
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        plate.wantsLayer = true
        plate.layer?.cornerRadius = 10
        plate.layer?.cornerCurve = .continuous
        plate.layer?.borderWidth = 1
        addSubview(plate)
        icon.imageScaling = .scaleProportionallyDown
        icon.setAccessibilityElement(false)
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        subtitle.font = .systemFont(ofSize: 11)
        subtitle.textColor = .secondaryLabelColor
        for l in [title, subtitle] { l.lineBreakMode = .byTruncatingTail; l.setAccessibilityElement(false) }
        cardBody.font = .systemFont(ofSize: 11)
        cardBody.textColor = .secondaryLabelColor
        cardBody.isSelectable = false
        openButton.isTransparent = true
        openButton.target = self; openButton.action = #selector(open)
        dismissButton.isBordered = false
        dismissButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: UpdateCopy.pillDismissAccessibility)?.withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
        dismissButton.contentTintColor = .tertiaryLabelColor
        dismissButton.target = self; dismissButton.action = #selector(dismiss)
        dismissButton.setAccessibilityLabel(UpdateCopy.pillDismissAccessibility)
        dismissButton.toolTip = UpdateCopy.pillDismissAccessibility
        turnOn.bezelStyle = .rounded; turnOn.controlSize = .small
        UpdateSheetKit.makeDefault(turnOn)
        notNow.bezelStyle = .rounded; notNow.controlSize = .small
        turnOn.target = self; turnOn.action = #selector(cardYes)
        notNow.target = self; notNow.action = #selector(cardNo)
        turnOn.setAccessibilityLabel("Turn on automatic update checks")
        notNow.setAccessibilityLabel(UpdateCopy.cardNotNow)
        for v in [icon, title, subtitle, cardBody, openButton, dismissButton, turnOn, notNow] as [NSView] { plate.addSubview(v) }
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Sets what shows (nil hides). The change fades unless motion is Still.
    func set(_ new: UpdateBannerContent?, animated: Bool = true) {
        guard new != content else { return }
        let appearing = content == nil && new != nil
        content = new
        guard let new else {
            if animated, MotionSetting.effective != .still, !isHidden {
                NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; self.animator().alphaValue = 0 }, completionHandler: { [weak self] in
                    MainActor.assumeIsolated { if self?.content == nil { self?.isHidden = true; self?.alphaValue = 1; self?.onSizeChange() } }
                })
            } else { isHidden = true; alphaValue = 1; onSizeChange() }
            return
        }
        configure(new)
        isHidden = false
        needsLayout = true
        onSizeChange()
        if appearing, animated, MotionSetting.effective != .still {
            alphaValue = 0
            NSAnimationContext.runAnimationGroup { $0.duration = 0.25; self.animator().alphaValue = 1 }
        } else { alphaValue = 1 }
        if appearing { announce(for: new) }
    }

    private func configure(_ c: UpdateBannerContent) {
        let isCard: Bool, tint: NSColor
        switch c {
        case .pill(let v, let critical):
            isCard = false
            tint = critical ? .systemOrange : .controlAccentColor
            icon.image = NSImage(systemSymbolName: critical ? "exclamationmark.circle.fill" : "arrow.down.circle.fill", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 17, weight: .regular))
            title.stringValue = critical ? UpdateCopy.pillTitleCritical : UpdateCopy.pillTitle
            subtitle.stringValue = v
            openButton.setAccessibilityLabel(UpdateCopy.pillAccessibility(version: v, critical: critical))
            openButton.toolTip = UpdateCopy.pillAccessibility(version: v, critical: critical)
        case .restart(let v, let critical):
            isCard = false
            tint = critical ? .systemOrange : .systemGreen
            icon.image = NSImage(systemSymbolName: critical ? "exclamationmark.circle.fill" : "arrow.triangle.2.circlepath.circle.fill", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 17, weight: .regular))
            title.stringValue = critical ? UpdateCopy.restartTitleCritical : UpdateCopy.restartTitle
            subtitle.stringValue = critical ? "Important \u{00B7} \(v)" : v
            openButton.setAccessibilityLabel(UpdateCopy.restartAccessibility(version: v))
            openButton.toolTip = UpdateCopy.restartAccessibility(version: v)
        case .card:
            isCard = true
            tint = .controlAccentColor
            icon.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath.circle.fill", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 17, weight: .regular))
            title.stringValue = UpdateCopy.cardTitle
            title.lineBreakMode = .byTruncatingTail
            subtitle.stringValue = ""
        case .notice(let t):
            isCard = false
            tint = .systemGreen
            icon.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 15, weight: .regular))
            title.stringValue = t
            subtitle.stringValue = ""
            openButton.setAccessibilityLabel(t)
        }
        icon.contentTintColor = tint
        plate.effectiveAppearance.performAsCurrentDrawingAppearance {
            plate.layer?.backgroundColor = tint.withAlphaComponent(0.12).cgColor
            plate.layer?.borderColor = tint.withAlphaComponent(0.35).cgColor
        }
        cardBody.isHidden = !isCard; turnOn.isHidden = !isCard; notNow.isHidden = !isCard
        let isPill: Bool = { switch c { case .pill, .restart: return true; default: return false } }()
        dismissButton.isHidden = !(isPill || isCard)
        dismissButton.setAccessibilityLabel(isCard ? UpdateCopy.cardNotNow : UpdateCopy.pillDismissAccessibility)
        dismissButton.toolTip = isCard ? UpdateCopy.cardNotNow : UpdateCopy.pillDismissAccessibility
        openButton.isHidden = isCard
        openButton.isEnabled = isPill
        title.setAccessibilityElement(isCard); title.setAccessibilityLabel(isCard ? UpdateCopy.cardTitle + ". " + UpdateCopy.cardBody : nil)
    }

    override func viewDidChangeEffectiveAppearance() { if let c = content { configure(c) } }

    func fittingHeight(width: CGFloat) -> CGFloat {
        guard let c = content, !isHidden else { return 0 }
        switch c {
        case .pill, .restart: return 8 + 44 + 4
        case .notice: return 8 + 34 + 4
        case .card:
            let bw = max(60, width - 24 - 46)
            let bh = ceil(cardBody.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: bw, height: 1000)).height ?? 30)
            return 8 + 10 + 20 + 2 + bh + 8 + 22 + 10 + 4
        }
    }

    override func layout() {
        super.layout()
        guard let c = content else { return }
        let w = bounds.width
        let h = fittingHeight(width: w)
        plate.frame = NSRect(x: 12, y: 8, width: max(0, w - 24), height: max(0, h - 12))
        let pw = plate.bounds.width, ph = plate.bounds.height
        switch c {
        case .pill, .restart:
            icon.frame = NSRect(x: 10, y: (ph - 22) / 2, width: 22, height: 22)
            title.frame = NSRect(x: 38, y: ph / 2 - 16, width: max(0, pw - 38 - 28), height: 16)
            subtitle.frame = NSRect(x: 38, y: ph / 2 + 1, width: max(0, pw - 38 - 28), height: 15)
            dismissButton.frame = NSRect(x: pw - 26, y: (ph - 20) / 2, width: 20, height: 20)
            openButton.frame = plate.bounds
        case .notice:
            icon.frame = NSRect(x: 10, y: (ph - 20) / 2, width: 20, height: 20)
            title.frame = NSRect(x: 36, y: (ph - 16) / 2, width: max(0, pw - 44), height: 16)
        case .card:
            // Title, body and buttons share the title's leading edge (x = 36).
            let bw = max(60, pw - 46)
            icon.frame = NSRect(x: 10, y: 10, width: 20, height: 20)
            title.frame = NSRect(x: 36, y: 12, width: bw - 18, height: 16)
            dismissButton.frame = NSRect(x: pw - 26, y: 8, width: 20, height: 20)
            let bh = ceil(cardBody.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: bw, height: 1000)).height ?? 30)
            cardBody.frame = NSRect(x: 36, y: 12 + 16 + 2, width: bw, height: bh)
            let by = 12 + 16 + 2 + bh + 8
            turnOn.sizeToFit(); notNow.sizeToFit()
            turnOn.frame = NSRect(x: 36, y: by, width: max(64, turnOn.frame.width), height: 22)
            notNow.frame = NSRect(x: 36 + turnOn.frame.width + 8, y: by, width: max(64, notNow.frame.width), height: 22)
        }
    }

    @objc private func open() { onOpen() }
    @objc private func dismiss() { if case .card = content { onCardAnswer(false) } else { onDismiss() } }
    @objc private func cardYes() { onCardAnswer(true) }
    @objc private func cardNo() { onCardAnswer(false) }

    /// "Update available" is announced once when the pill appears (a polite, low-priority announcement).
    private func announce(for c: UpdateBannerContent) {
        let text: String
        switch c {
        case .pill(_, let critical): text = critical ? UpdateCopy.pillTitleCritical : UpdateCopy.pillTitle
        case .restart(_, let critical): text = critical ? UpdateCopy.restartTitleCritical : UpdateCopy.restartTitle
        case .card: text = UpdateCopy.cardTitle
        case .notice(let t): text = t
        }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.low.rawValue])
    }

    // VoiceOver rotor "Updates": jumps to the pill (or the card's first button) from anywhere in the sidebar.
    func makeRotor() -> NSAccessibilityCustomRotor { NSAccessibilityCustomRotor(label: UpdateCopy.pillRotor, itemSearchDelegate: self) }
    func rotor(_ rotor: NSAccessibilityCustomRotor, resultFor searchParameters: NSAccessibilityCustomRotor.SearchParameters) -> NSAccessibilityCustomRotor.ItemResult? {
        guard let c = content, !isHidden else { return nil }
        if case .card = c { return NSAccessibilityCustomRotor.ItemResult(targetElement: turnOn) }
        if case .notice = c { return nil }
        return NSAccessibilityCustomRotor.ItemResult(targetElement: openButton)
    }

    // For tests.
    var testing: (open: NSButton, dismiss: NSButton, turnOn: NSButton, notNow: NSButton, title: String, subtitle: String) {
        (openButton, dismissButton, turnOn, notNow, title.stringValue, subtitle.stringValue)
    }
}

// MARK: - sheets

final class LinkButton: NSButton {
    func setLinkTitle(_ t: String) {
        title = t
        attributedTitle = NSAttributedString(string: t, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.linkColor])
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

/// A sheet panel whose Escape key closes it.
@MainActor
final class UpdateSheetPanel: NSPanel {
    var onCancel: (() -> Void)?
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

@MainActor
enum UpdateSheetKit {
    static let width: CGFloat = 440

    /// A button that reads as a link: no bezel, link colour, 13 pt, pointing hand.
    static func linkButton(_ title: String) -> LinkButton {
        let b = LinkButton(title: title, target: nil, action: nil)
        b.isBordered = false
        b.attributedTitle = NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.linkColor])
        b.contentTintColor = .linkColor
        b.setAccessibilityLabel(title)
        return b
    }

    /// The accent-coloured default button (Return), blue also while the window is not key.
    static func makeDefault(_ b: NSButton) {
        b.keyEquivalent = "\r"
        b.bezelColor = .controlAccentColor
    }

    static func label(_ text: String, font: NSFont, color: NSColor = .labelColor, align: NSTextAlignment = .natural) -> NSTextField {
        let t = NSTextField(wrappingLabelWithString: text)
        t.font = font; t.textColor = color; t.alignment = align
        t.preferredMaxLayoutWidth = width - 44
        t.isSelectable = false
        return t
    }

    /// Wraps the stack in a panel sized to its content.
    static func panel(_ stack: NSStackView, label: String) -> UpdateSheetPanel {
        let p = UpdateSheetPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        stack.orientation = .vertical
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 22, bottom: 18, right: 22)
        let holder = NSView()
        holder.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: holder.leadingAnchor), stack.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
            stack.topAnchor.constraint(equalTo: holder.topAnchor), stack.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
            holder.widthAnchor.constraint(equalToConstant: width),
        ])
        p.contentView = holder
        p.setAccessibilityLabel(label)
        holder.layoutSubtreeIfNeeded()
        p.setContentSize(holder.fittingSize)
        return p
    }
}

/// "Spell is now 0.11.0": a few bullets, once, after an update.
@MainActor
final class WhatsNewSheet: NSObject {
    private static var current: WhatsNewSheet?
    let panel: UpdateSheetPanel
    private weak var parent: NSWindow?
    private let onSeeAll: () -> Void
    let hero = NSImageView()
    let gotIt = NSButton(title: UpdateCopy.gotIt, target: nil, action: nil)
    let seeAll = UpdateSheetKit.linkButton(UpdateCopy.seeAllChanges)
    private(set) var bulletTexts: [String] = []
    private(set) var bulletLabels: [NSTextField] = []
    private let fade: Bool

    /// `shimmer`: the sparkles play once (effective motion Full). `fadeBullets`: the bullets appear 40 ms apart (not under Reduce Motion or Still).
    init(parent: NSWindow?, version: String, silent: Bool, bullets: [String], helperChanged: Bool, shimmer: Bool, fadeBullets: Bool = false, onSeeAll: @escaping () -> Void) {
        self.parent = parent
        self.onSeeAll = onSeeAll
        self.fade = fadeBullets
        let stack = NSStackView()
        stack.alignment = .leading
        stack.spacing = 10
        hero.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 34, weight: .regular))
        hero.contentTintColor = .controlAccentColor
        hero.setAccessibilityElement(false)
        hero.wantsLayer = true
        let heroRow = NSStackView(views: [hero]); heroRow.alignment = .centerX
        stack.addArrangedSubview(heroRow)
        heroRow.widthAnchor.constraint(equalToConstant: UpdateSheetKit.width - 44).isActive = true
        let t = UpdateSheetKit.label(UpdateCopy.whatsNewTitle(version: version, silent: silent), font: .systemFont(ofSize: 17, weight: .semibold), align: .center)
        t.widthAnchor.constraint(equalToConstant: UpdateSheetKit.width - 44).isActive = true
        stack.addArrangedSubview(t)
        stack.setCustomSpacing(14, after: t)
        bulletTexts = bullets.prefix(ReleaseNotes.maxHighlights).map { $0 }
        for b in bulletTexts {
            let l = UpdateSheetKit.label("\u{2022}  " + b, font: .systemFont(ofSize: 13))
            l.setAccessibilityLabel(b)
            l.wantsLayer = true
            if fadeBullets { l.alphaValue = 0 }
            bulletLabels.append(l)
            stack.addArrangedSubview(l)
        }
        if helperChanged {
            let l = UpdateSheetKit.label(UpdateCopy.helperChanged, font: .systemFont(ofSize: 12), color: .secondaryLabelColor)
            stack.setCustomSpacing(14, after: stack.arrangedSubviews.last!)
            stack.addArrangedSubview(l)
        }
        UpdateSheetKit.makeDefault(gotIt)
        gotIt.setAccessibilityLabel(UpdateCopy.gotIt)
        let spacer = NSView(); spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [seeAll, spacer, gotIt])
        row.spacing = 10
        stack.setCustomSpacing(18, after: stack.arrangedSubviews.last!)
        stack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalToConstant: UpdateSheetKit.width - 44).isActive = true
        panel = UpdateSheetKit.panel(stack, label: UpdateCopy.whatsNewTitle(version: version, silent: silent))
        super.init()
        seeAll.target = self; seeAll.action = #selector(seeAllPressed)
        gotIt.target = self; gotIt.action = #selector(close)
        panel.onCancel = { [weak self] in self?.close() }
        panel.defaultButtonCell = gotIt.cell as? NSButtonCell
        if shimmer { Self.shimmer(hero) }
    }

    /// One 1 s shimmer: the sparkles fade up and settle. Only called when the effective motion is Full.
    static func shimmer(_ v: NSView) {
        guard let layer = v.layer else { return }
        let o = CAKeyframeAnimation(keyPath: "opacity"); o.values = [0.25, 1, 0.7, 1]; o.keyTimes = [0, 0.4, 0.7, 1]
        let s = CAKeyframeAnimation(keyPath: "transform.scale"); s.values = [0.85, 1.12, 0.98, 1]; s.keyTimes = [0, 0.4, 0.7, 1]
        let g = CAAnimationGroup(); g.animations = [o, s]; g.duration = 1.0; g.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(g, forKey: "shimmer")
    }

    /// Bullet i appears at i x 40 ms (a 0.2 s fade). Nothing is animated when `fadeBullets` was false.
    func playBulletFade() {
        guard fade else { return }
        for (i, l) in bulletLabels.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + WhatsNewPolicy.bulletStagger * Double(i)) {
                MainActor.assumeIsolated { NSAnimationContext.runAnimationGroup { $0.duration = 0.2; l.animator().alphaValue = 1 } }
            }
        }
    }

    func present() {
        guard let parent else { return }
        Self.current = self
        parent.beginSheet(panel) { _ in Self.current = nil }
        playBulletFade()
    }
    @objc private func seeAllPressed() { onSeeAll() }
    @objc func close() { parent?.endSheet(panel); panel.orderOut(nil) }
}

/// The command in a bordered, full-width box with the Copy button at its right edge.
@MainActor
final class CommandBox: NSView {
    let command = NSTextField(labelWithString: UpdateCopy.brewCommand)
    let copy: NSButton
    static let copyWidth: CGFloat = 72   // fixed, so "Copied" does not resize it

    init(copy: NSButton) {
        self.copy = copy
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        command.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        command.isSelectable = true
        command.lineBreakMode = .byTruncatingMiddle
        command.setAccessibilityLabel("Command: " + UpdateCopy.brewCommand)
        command.setContentHuggingPriority(.defaultLow, for: .horizontal)
        command.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for v in [command, copy] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            command.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            command.centerYAnchor.constraint(equalTo: centerYAnchor),
            copy.leadingAnchor.constraint(greaterThanOrEqualTo: command.trailingAnchor, constant: 8),
            copy.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            copy.centerYAnchor.constraint(equalTo: centerYAnchor),
            copy.widthAnchor.constraint(equalToConstant: Self.copyWidth),
            heightAnchor.constraint(equalToConstant: 44),
        ])
        restyle()
    }
    required init?(coder: NSCoder) { fatalError() }
    private func restyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() { restyle() }
}

/// The Homebrew install's update sheet: the command, Copy, Copy and Open Terminal, Later and Skip This Version. Nothing is installed from here.
@MainActor
final class HomebrewSheet: NSObject {
    private static var current: HomebrewSheet?
    let panel: UpdateSheetPanel
    private weak var parent: NSWindow?
    private let onRemind: () -> Void
    private let onSkip: () -> Void
    private let pasteboard: NSPasteboard
    private let openTerminal: @MainActor () -> Void
    let copyButton = NSButton(title: UpdateCopy.copyCommand, target: nil, action: nil)
    let copyOpen = NSButton(title: UpdateCopy.copyAndOpen, target: nil, action: nil)
    let remind = NSButton(title: UpdateCopy.brewLater, target: nil, action: nil)
    let skip = NSButton(title: UpdateCopy.skipVersion, target: nil, action: nil)
    let box: CommandBox
    private var resetCopy: DispatchWorkItem?

    init(parent: NSWindow?, offer: UpdateOffer, pasteboard: NSPasteboard = .general, openTerminal: @escaping @MainActor () -> Void = HomebrewSheet.openTerminalApp,
         onRemind: @escaping () -> Void, onSkip: @escaping () -> Void) {
        self.parent = parent; self.onRemind = onRemind; self.onSkip = onSkip; self.pasteboard = pasteboard; self.openTerminal = openTerminal
        let stack = NSStackView()
        stack.alignment = .leading
        stack.spacing = 10
        stack.addArrangedSubview(UpdateSheetKit.label(UpdateCopy.brewTitle(version: offer.version), font: .systemFont(ofSize: 15, weight: .semibold)))
        stack.addArrangedSubview(UpdateSheetKit.label(UpdateCopy.brewBody, font: .systemFont(ofSize: 13)))
        copyButton.bezelStyle = .rounded
        UpdateSheetKit.makeDefault(copyButton)
        copyButton.setAccessibilityLabel("Copy command")
        box = CommandBox(copy: copyButton)
        stack.addArrangedSubview(box)
        box.widthAnchor.constraint(equalToConstant: UpdateSheetKit.width - 44).isActive = true
        remind.setAccessibilityLabel(UpdateCopy.remindLater)
        skip.setAccessibilityLabel(UpdateCopy.skipVersion)
        copyOpen.setAccessibilityLabel(UpdateCopy.copyAndOpen)
        let spacer = NSView(); spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        // A critical update cannot be skipped (Sparkle's rule too).
        let row = NSStackView(views: (offer.critical ? [] : [skip]) + [spacer, remind, copyOpen])
        row.spacing = 10
        stack.setCustomSpacing(16, after: box)
        stack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalToConstant: UpdateSheetKit.width - 44).isActive = true
        panel = UpdateSheetKit.panel(stack, label: UpdateCopy.brewTitle(version: offer.version))
        super.init()
        copyButton.target = self; copyButton.action = #selector(copyCommand)
        copyOpen.target = self; copyOpen.action = #selector(copyAndOpen)
        remind.target = self; remind.action = #selector(remindPressed)
        skip.target = self; skip.action = #selector(skipPressed)
        panel.onCancel = { [weak self] in self?.remindPressed() }
        panel.defaultButtonCell = copyButton.cell as? NSButtonCell
    }

    static func openTerminalApp() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    func present() {
        guard let parent else { return }
        Self.current = self
        parent.beginSheet(panel) { _ in Self.current = nil }
    }

    /// Puts the command on the pasteboard; the button says "Copied" for 2 s and VoiceOver announces it.
    @objc func copyCommand() {
        pasteboard.clearContents()
        pasteboard.setString(UpdateCopy.brewCommand, forType: .string)
        copyButton.title = UpdateCopy.copied
        NSAccessibility.post(element: panel, notification: .announcementRequested,
                             userInfo: [.announcement: UpdateCopy.copied, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        resetCopy?.cancel()
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.copyButton.title = UpdateCopy.copyCommand } }
        resetCopy = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: w)
    }
    @objc func copyAndOpen() { copyCommand(); openTerminal() }
    @objc private func remindPressed() { close(); onRemind() }
    @objc private func skipPressed() { close(); onSkip() }
    private func close() { resetCopy?.cancel(); parent?.endSheet(panel); panel.orderOut(nil) }
}
