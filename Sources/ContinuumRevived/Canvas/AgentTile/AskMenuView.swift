import AppKit
import ContinuumRevivedAgentContent
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// The asks menu opened from the status strip (`.plans/119`): what Dylan
/// asked for, grouped by state, each with its helpers and a time. Few words:
/// a title, what a helper is doing now, and when, in mono. One fixed width,
/// drawn at the strip's own scale.
///
/// Metrics come from the reference surfaces: the choice list's 12 pt inset,
/// 13 pt body rows and 32 pt header (`ChoiceListView`, `ChoicePopoverController`);
/// the sidebar helper row's 14 pt orb glass.
@MainActor
final class AskMenuView: NSView {
    private(set) var glance: PlanGlance
    let zoom: AgentPageZoom
    var now: () -> Date = Date.init
    var onReveal: ((AgentID) -> Void)?
    var onAnswer: ((String, String) -> Void)?
    /// An answer to the lead's own question, one filed on no ask.
    var onChoose: ((String) -> Void)?
    var onCorrect: ((String, String) -> Void)?
    var onArchiveEarlier: (() -> Void)?
    override var isFlipped: Bool { true }

    init(_ g: PlanGlance, zoom: AgentPageZoom) {
        glance = g
        self.zoom = zoom
        super.init(frame: .zero)
        wantsLayer = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect], owner: self))
        setAccessibilityElement(true)
        setAccessibilityRole(.list)
        setAccessibilityLabel("Asks")
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func apply(_ g: PlanGlance) {
        glance = g
        plan = nil
        builtFor = -1
        needsLayout = true
        needsDisplay = true
    }

    // MARK: Metrics

    private func s(_ v: Double) -> CGFloat { CGFloat(zoom.scaled(v)) }
    static let width: Double = 420
    private var pad: CGFloat { s(Space.l) }
    private var headerHeight: CGFloat { s(32) }
    private var headFont: NSFont { NSFont.systemFont(ofSize: s(13), weight: .semibold) }
    private var askFont: NSFont { NSFont.systemFont(ofSize: s(13), weight: .medium) }
    private var bodyFont: NSFont { NSFont.systemFont(ofSize: s(13), weight: .regular) }
    private var sectionFont: NSFont { NSFont.systemFont(ofSize: s(11), weight: .medium) }
    /// Times, durations, counts and a helper's live line.
    private var monoFont: NSFont { NSFont.monospacedSystemFont(ofSize: s(11), weight: .regular) }
    private var orbSide: CGFloat { PlanMetrics.orbSide(zoom) }
    private var textX: CGFloat { pad + orbSide + s(Space.m) }

    /// The width the menu always opens at, whatever it holds.
    func preferredSize(maxWidth: CGFloat) -> NSSize {
        let w = floor(min(s(Self.width), maxWidth))
        return NSSize(width: w, height: ceil(layoutPlan(width: w).height))
    }

    // MARK: Time: a clock for when something happened, a span for how long

    static func clock(_ d: Date, now: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = Calendar.current.isDate(d, inSameDayAs: now) ? "h:mm" : "MMM d"
        return f.string(from: d)
    }
    static func span(_ t: TimeInterval) -> String {
        let m = Int(t / 60)
        if m < 1 { return "<1m" }
        if m < 60 { return "\(m)m" }
        return String(format: "%dh%02d", m / 60, m % 60)
    }

    // MARK: The plan: every rect, computed once per width

    private enum Ink { case primary, secondary, accent(AccentToken) }
    private struct Text { var string: String; var rect: NSRect; var font: NSFont; var ink: Ink; var wraps = false; var right = false }
    private struct Orb { var kind: PlanOrbView.Kind; var phase: PlanGlance.Phase; var rect: NSRect }
    private struct Plan {
        var height: CGFloat = 0
        var texts: [Text] = []
        var orbs: [Orb] = []
        var dots: [(rect: NSRect, ink: Ink)] = []
        /// Hairlines between the header, the sections and the asks.
        var dividers: [NSRect] = []
        var rails: [(ask: String, options: [String], rect: NSRect)] = []
        /// An ask row: hovering it trades its time for Correct.
        var askRows: [(ask: String, title: String, row: NSRect, time: Int?)] = []
        var archive: NSRect?
        var targets: [(rect: NSRect, id: AgentID)] = []
    }
    private var plan: Plan?
    private var planWidth: CGFloat = 0

    /// A close never hides live work: a closed ask whose jobs still run stays open here.
    private var openAsks: [LeadAskLine] { glance.asks.filter { !$0.unfiled && ($0.closedWord == nil || $0.phase != .quiet) } }
    private var closedAsks: [LeadAskLine] { glance.asks.filter { !$0.unfiled && $0.closedWord != nil && $0.phase == .quiet } }
    private var unfiledJobs: [LeadAskLine.Job] { glance.asks.filter(\.unfiled).flatMap(\.jobs) }

    private func textHeight(_ s: String, font: NSFont, width: CGFloat) -> CGFloat {
        ceil(NSAttributedString(string: s, attributes: [.font: font]).boundingRect(
            with: NSSize(width: max(1, width), height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
    }
    private func lineHeight(_ f: NSFont) -> CGFloat { ceil(f.ascender - f.descender) }
    private func width(_ s: String, _ f: NSFont) -> CGFloat { PlanInk.width(s, f) }

    private var correctChipSize: NSSize {
        ComposerReplyOptionChipButton(option: AgentReplyOption(label: "Correct"), zoom: zoom, style: .compact).intrinsicContentSize
    }
    private var archiveChipSize: NSSize {
        ComposerReplyOptionChipButton(option: AgentReplyOption(label: "Archive"), zoom: zoom, style: .compact).intrinsicContentSize
    }

    /// A text on the left and a mono time on the right of one line.
    private func line(_ p: inout Plan, _ text: String, font: NSFont, ink: Ink, time: String?, timeInk: Ink = .secondary, x: CGFloat, y: CGFloat, h: CGFloat, right: CGFloat) -> Int? {
        var maxX = right
        var timeIndex: Int?
        if let time, !time.isEmpty {
            let tw = width(time, monoFont)
            timeIndex = p.texts.count
            p.texts.append(Text(string: time, rect: NSRect(x: right - tw, y: y, width: tw, height: h), font: monoFont, ink: timeInk, right: true))
            maxX = right - tw - s(Space.l)
        }
        p.texts.append(Text(string: text, rect: NSRect(x: x, y: y, width: maxX - x, height: h), font: font, ink: ink))
        return timeIndex
    }

    /// A hairline across the menu from `x` to its right inset.
    private func divider(_ p: inout Plan, x: CGFloat, y: inout CGFloat, w: CGFloat) {
        p.dividers.append(NSRect(x: x, y: y, width: w - pad - x, height: 1))
        y += s(Space.s)
    }

    /// The state dot in the orb slot; Earlier rows wear the done or resting ink.
    private func dot(_ p: inout Plan, _ ink: Ink, y: CGFloat, h: CGFloat) {
        let d = s(Space.m)
        p.dots.append((NSRect(x: pad + (orbSide - d) / 2, y: y + (h - d) / 2, width: d, height: d), ink))
    }

    private func section(_ p: inout Plan, _ title: String, count: Int?, y: inout CGFloat, w: CGFloat) {
        divider(&p, x: pad, y: &y, w: w)
        let h = s(28)
        p.texts.append(Text(string: title, rect: NSRect(x: pad, y: y + s(Space.s), width: w, height: h - s(Space.s)), font: sectionFont, ink: .secondary))
        if let count {
            let x = pad + width(title, sectionFont) + s(Space.s + Space.xs)
            p.texts.append(Text(string: "\(count)", rect: NSRect(x: x, y: y + s(Space.s), width: w, height: h - s(Space.s)), font: monoFont, ink: .secondary))
        }
        y += h
    }

    /// A helper's row. Running: its live line under the title, in mono, and how
    /// long it has run. Over: one line and when it ended.
    private func jobRow(_ p: inout Plan, _ j: LeadAskLine.Job, y: inout CGFloat, right: CGFloat, now: Date) {
        // A finished job is its title and time; one that ended without a report says so.
        let detail = j.phase == .done ? nil : j.now
        let h = detail == nil ? s(28) : s(40)
        let side = orbSide
        let x = textX
        p.orbs.append(Orb(kind: .agent(j.helper, working: true), phase: j.phase, rect: NSRect(x: x, y: y + (h - side) / 2, width: side, height: side)))
        let tx = x + side + s(Space.m)
        let over = j.phase == .done || j.phase == .ended
        let time: String? = switch j.phase {
        case .working, .idle: j.startedAt.map { Self.span(now.timeIntervalSince($0)) }
        case .needsYou: j.nowAt.map { Self.clock($0, now: now) }
        default: j.endedAt.map { Self.clock($0, now: now) }
        }
        let titleY = detail == nil ? y : y + (h - lineHeight(bodyFont) - s(Space.xs) - lineHeight(monoFont)) / 2
        let th = detail == nil ? h : lineHeight(bodyFont)
        _ = line(&p, j.title, font: bodyFont, ink: over ? .secondary : .primary, time: time, x: tx, y: titleY, h: th, right: right)
        if let detail {
            let ink: Ink = j.phase == .failed ? .accent(.accentFailed) : j.phase == .needsYou ? .accent(.accentApproval) : .secondary
            p.texts.append(Text(string: detail, rect: NSRect(x: tx, y: titleY + th + s(Space.xs), width: right - tx, height: lineHeight(monoFont)), font: monoFont, ink: ink))
        }
        p.targets.append((NSRect(x: x - s(Space.s), y: y, width: right - x + 2 * s(Space.s), height: h), j.helper))
        y += h
    }

    private func layoutPlan(width w: CGFloat) -> Plan {
        if let plan, planWidth == w { return plan }
        var p = Plan()
        let now = now()
        let right = w - pad
        p.texts.append(Text(string: "Asks", rect: NSRect(x: pad, y: 0, width: w - 2 * pad, height: headerHeight), font: headFont, ink: .primary))
        var y = headerHeight
        let needs = openAsks.filter { $0.phase == .needsYou }
        let rest = openAsks.filter { $0.phase != .needsYou }
        let leadQuestion = glance.decision
        if leadQuestion != nil { section(&p, "Needs you", count: needs.count + 1, y: &y, w: w) }
        if let q = leadQuestion {
            // The lead's own question, filed on no ask: a dot and the question.
            let qh = max(s(32), textHeight(q, font: askFont, width: right - textX) + 2 * s(Space.s))
            dot(&p, .accent(.accentApproval), y: y, h: s(32))
            p.texts.append(Text(string: q, rect: NSRect(x: textX, y: y + (s(32) - lineHeight(askFont)) / 2, width: right - textX, height: qh - 2 * s(Space.s)),
                                font: askFont, ink: .primary, wraps: true))
            y += qh
            if !glance.options.isEmpty {
                let rh = ComposerReplyOptionRailView.compactRailHeight(zoom: zoom)
                p.rails.append(("", glance.options, NSRect(x: textX - s(Space.xs), y: y, width: right - textX, height: rh)))
                y += rh + s(Space.s)
            }
        }
        for (title, asks) in [("Needs you", needs), ("Working", rest)] where !asks.isEmpty {
            if title == "Needs you", leadQuestion != nil { divider(&p, x: textX, y: &y, w: w) }
            else { section(&p, title, count: asks.count, y: &y, w: w) }
            for (i, a) in asks.enumerated() {
                if i > 0 { divider(&p, x: textX, y: &y, w: w) }
                // The ask: its state dot, its title, and when he asked.
                let h = s(32)
                dot(&p, a.phase == .needsYou ? .accent(.accentApproval) : a.phase == .working ? .accent(.accentWorking) : .secondary, y: y, h: h)
                let ti = line(&p, a.title, font: askFont, ink: .primary, time: a.openedAt.map { Self.clock($0, now: now) }, x: textX, y: y, h: h, right: right)
                if a.intent != nil { p.askRows.append((a.id, a.title, NSRect(x: pad - s(Space.s), y: y, width: w - 2 * pad + 2 * s(Space.s), height: h), ti)) }
                y += h
                if let q = a.decision {
                    let qh = textHeight(q.question, font: bodyFont, width: right - textX)
                    p.texts.append(Text(string: q.question, rect: NSRect(x: textX, y: y, width: right - textX, height: qh), font: bodyFont, ink: .primary, wraps: true))
                    y += qh + s(Space.s)
                    let rh = ComposerReplyOptionRailView.compactRailHeight(zoom: zoom)
                    p.rails.append((a.id, q.options, NSRect(x: textX - s(Space.xs), y: y, width: right - textX, height: rh)))
                    y += rh + s(Space.s)
                }
                for j in a.jobs { jobRow(&p, j, y: &y, right: right, now: now) }
                y += s(Space.s)
            }
        }
        let loose = unfiledJobs
        if !loose.isEmpty {
            section(&p, "Not on an ask", count: loose.count, y: &y, w: w)
            for j in loose { jobRow(&p, j, y: &y, right: right, now: now) }
        }
        if !closedAsks.isEmpty {
            section(&p, "Earlier", count: nil, y: &y, w: w)
            for a in closedAsks {
                let h = s(28)
                let done = a.closedWord == "Done"
                dot(&p, done ? .accent(.accentDone) : .secondary, y: y, h: h)
                let time = (done ? "" : (a.closedWord ?? "") + " ") + (a.closedAt.map { Self.clock($0, now: now) } ?? "")
                _ = line(&p, a.title, font: bodyFont, ink: .secondary, time: time, x: textX, y: y, h: h, right: right)
                y += h
            }
        }
        if openAsks.isEmpty && closedAsks.isEmpty && loose.isEmpty && leadQuestion == nil {
            p.texts.append(Text(string: "Nothing asked yet", rect: NSRect(x: pad, y: y, width: w - 2 * pad, height: s(28)), font: bodyFont, ink: .secondary))
            y += s(28)
        }
        if glance.earlierWork > 0 {
            divider(&p, x: pad, y: &y, w: w)
            let n = glance.earlierWork
            let h = s(32)
            let chip = archiveChipSize
            p.archive = NSRect(x: right - chip.width, y: y + (h - chip.height) / 2, width: chip.width, height: chip.height)
            p.texts.append(Text(string: "\(n) older helper\(n == 1 ? "" : "s")", rect: NSRect(x: pad, y: y, width: right - chip.width - s(Space.m) - pad, height: h),
                                font: bodyFont, ink: .secondary))
            y += h
        }
        p.height = y + s(Space.m)
        plan = p
        planWidth = w
        return p
    }

// MARK: Views

    private var orbViews: [PlanOrbView] = []
    private var railViews: [ComposerReplyOptionRailView] = []
    private var chipViews: [ComposerReplyOptionChipButton] = []
    private var builtFor: CGFloat = -1

    override func layout() {
        super.layout()
        let p = layoutPlan(width: bounds.width)
        guard builtFor != bounds.width || orbViews.count != p.orbs.count else { return }
        builtFor = bounds.width
        (orbViews as [NSView] + railViews + chipViews).forEach { $0.removeFromSuperview() }
        orbViews = p.orbs.map { o in
            let v = PlanOrbView(kind: o.kind, side: o.rect.width, phase: o.phase)
            v.frame = o.rect
            addSubview(v)
            if window != nil { v.show(now: Date()) }
            return v
        }
        railViews = p.rails.map { r in
            let v = ComposerReplyOptionRailView(frame: r.rect)
            v.compact = true
            v.applyPageZoom(zoom)
            v.setOptions(r.options.map { AgentReplyOption(label: $0) })
            let ask = r.ask
            v.onSelect = { [weak self] answer in if ask.isEmpty { self?.onChoose?(answer) } else { self?.onAnswer?(ask, answer) } }
            addSubview(v)
            return v
        }
        let size = correctChipSize
        chipViews = p.askRows.map { r in
            let chip = ComposerReplyOptionChipButton(option: AgentReplyOption(label: "Correct"), zoom: zoom, style: .compact)
            chip.identifier = NSUserInterfaceItemIdentifier(r.ask)
            chip.toolTip = "Tell the lead what it got wrong"
            chip.setAccessibilityLabel("Correct \u{201C}\(r.title)\u{201D}")
            chip.target = self
            chip.action = #selector(correctPressed(_:))
            chip.frame = NSRect(x: r.row.maxX - s(Space.s) - size.width, y: r.row.midY - size.height / 2, width: size.width, height: size.height)
            chip.applyTokens(theme: effectiveTokenTheme)
            chip.isHidden = true
            addSubview(chip)
            return chip
        }
        if let r = p.archive {
            let chip = ComposerReplyOptionChipButton(option: AgentReplyOption(label: "Archive"), zoom: zoom, style: .compact)
            chip.identifier = NSUserInterfaceItemIdentifier("agent.leadAsks.archiveEarlier")
            chip.toolTip = "Move these helpers to History. Their transcripts stay."
            chip.target = self
            chip.action = #selector(archivePressed(_:))
            chip.frame = r
            chip.applyTokens(theme: effectiveTokenTheme)
            addSubview(chip)
            chipViews.append(chip)
        }
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); orbViews.forEach { $0.show(now: Date()) } }
    /// Character art changed: the orbs repaint.
    func refreshOrbs() { orbViews.forEach { $0.show(now: Date()) } }

    // MARK: For checks: what is drawn, and the controls

    /// Every line of words drawn, top to bottom, times left out.
    var qaRows: [String] { (plan?.texts ?? []).filter { !$0.right }.map(\.string) }
    /// The mono times, top to bottom.
    var qaTimes: [String] { (plan?.texts ?? []).filter(\.right).map(\.string) }
    /// The answer chips by ask id; the lead's own question is under "".
    var answerRails: [String: ComposerReplyOptionRailView] {
        layoutSubtreeIfNeeded()
        return Dictionary(zip((plan?.rails ?? []).map(\.ask), railViews)) { a, _ in a }
    }
    var correctChips: [String: ComposerReplyOptionChipButton] {
        layoutSubtreeIfNeeded()
        return Dictionary(chipViews.compactMap { c in c.identifier.map { ($0.rawValue, c) } }.filter { $0.0 != "agent.leadAsks.archiveEarlier" }) { a, _ in a }
    }
    var archiveChip: ComposerReplyOptionChipButton? {
        layoutSubtreeIfNeeded()
        return chipViews.first { $0.identifier?.rawValue == "agent.leadAsks.archiveEarlier" }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        chipViews.forEach { $0.applyTokens(theme: effectiveTokenTheme) }
        needsDisplay = true
    }
    @objc private func correctPressed(_ chip: ComposerReplyOptionChipButton) {
        guard let id = chip.identifier?.rawValue, let r = plan?.askRows.first(where: { $0.ask == id }) else { return }
        onCorrect?(r.ask, r.title)
    }
    @objc private func archivePressed(_ chip: ComposerReplyOptionChipButton) { onArchiveEarlier?() }

    // MARK: Pointer

    private var hovered: NSRect? { didSet { if hovered != oldValue { needsDisplay = true } } }
    /// The ask row under the pointer shows Correct in place of its time.
    private(set) var hoveredAsk: String? {
        didSet {
            guard hoveredAsk != oldValue else { return }
            for chip in chipViews where chip.identifier?.rawValue != "agent.leadAsks.archiveEarlier" { chip.isHidden = chip.identifier?.rawValue != hoveredAsk }
            needsDisplay = true
        }
    }
    private func target(at point: NSPoint) -> (rect: NSRect, id: AgentID)? { plan?.targets.first { $0.rect.contains(point) } }
    private func track(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        hovered = target(at: point)?.rect
        hoveredAsk = plan?.askRows.first { $0.row.contains(point) }?.ask
    }
    override func mouseEntered(with event: NSEvent) { track(event) }
    override func mouseMoved(with event: NSEvent) { track(event) }
    override func mouseExited(with event: NSEvent) { hovered = nil; hoveredAsk = nil }
    override func mouseDown(with event: NSEvent) { if let t = target(at: convert(event.locationInWindow, from: nil)) { onReveal?(t.id) } }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { plan?.targets.forEach { addCursorRect($0.rect, cursor: .pointingHand) } }

    // MARK: Drawing

    private func color(_ ink: Ink, _ theme: TokenTheme) -> NSColor {
        switch ink {
        case .primary: TextToken.textPrimary.color.nsColor(for: theme)
        case .secondary: TextToken.textSecondary.color.nsColor(for: theme)
        case .accent(let a): a.color.nsColor(for: theme)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let theme = effectiveTokenTheme
        let p = layoutPlan(width: bounds.width)
        let corner = CGFloat(zoom.scaled(CornerStyle.current.radius(CornerRole.card.base)))
        LineToken.border.color.nsColor(for: theme).setFill()
        p.dividers.forEach { $0.fill() }
        for d in p.dots {
            color(d.ink, theme).setFill()
            NSBezierPath(ovalIn: d.rect).fill()
        }
        if let r = hovered {
            AgentSurfaceRole.rowHover.color.nsColor(for: theme).setFill()
            NSBezierPath(roundedRect: r, xRadius: corner, yRadius: corner).fill()
        }
        let hiddenTime = hoveredAsk.flatMap { id in p.askRows.first { $0.ask == id }?.time }
        for (i, t) in p.texts.enumerated() where i != hiddenTime {
            if t.wraps {
                NSAttributedString(string: t.string, attributes: [.font: t.font, .foregroundColor: color(t.ink, theme)])
                    .draw(with: t.rect, options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine])
            } else if t.right {
                PlanInk.text(t.string, x: t.rect.minX, midY: t.rect.midY, maxX: t.rect.maxX, font: t.font, color: color(t.ink, theme), alignRight: true)
            } else {
                PlanInk.text(t.string, x: t.rect.minX, midY: t.rect.midY, maxX: t.rect.maxX, font: t.font, color: color(t.ink, theme))
            }
        }
    }
}

/// The menu's surface: the choice popover's corner, fill and hairline, laid
/// out at 100% and shown at the strip's on-screen scale, as the orb card is.
@MainActor
final class AskMenuSurfaceView: NSView {
    let asks: AskMenuView
    let scale: CGFloat
    /// Holds the menu, so one taller than the room it opens into scrolls.
    let scroll = NSScrollView()
    var onCancel: (() -> Void)?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    init(_ menu: AskMenuView, scale: CGFloat) {
        self.asks = menu
        self.scale = scale
        super.init(frame: .zero)
        wantsLayer = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = asks
        addSubview(scroll)
        applyTokens()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard scale > 0 else { return }
        setBoundsSize(NSSize(width: newSize.width / scale, height: newSize.height / scale))
    }
    override func layout() {
        super.layout()
        scroll.frame = bounds
        asks.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height, asks.preferredSize(maxWidth: bounds.width).height))
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); applyTokens() }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
    override func keyDown(with event: NSEvent) { if event.keyCode == 53 { onCancel?() } else { super.keyDown(with: event) } }
    func applyTokens() {
        let theme = effectiveTokenTheme
        layer?.applyCorner(.popover)
        layer?.cornerRadius *= scale
        layer?.masksToBounds = true
        layer?.backgroundColor = SurfaceToken.overlay.color.cgColor(for: theme)
        layer?.borderWidth = ChoiceListView.panelBorderWidth
        layer?.borderColor = AgentLineRole.decorativeHairline.color.cgColor(for: theme)
        asks.needsDisplay = true
    }
}
