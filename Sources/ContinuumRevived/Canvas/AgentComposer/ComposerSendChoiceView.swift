import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// 2026-10-13 owner review — how a typed draft goes in while the agent works.
///
/// Replaces the permanent "↩ steer  ⌥↩ queue  ⌘↩ force send" line under the
/// draft. It exists only while there is a draft and a turn is working: Send
/// becomes the primary action for plain ↩'s default (steer, or queue on a
/// runtime that cannot steer), and a chevron beside it opens a menu naming
/// every way to send with its chord. Every route resolves through the same
/// `AgentComposerView.composerRequestedSend(_:modifier:)` the keys use, so a
/// click and a chord can never disagree.
///
/// A plain container: the primary is a `ComposerActionButton` (its own token
/// owner) and the chevron a `ComposerMenuChevronButton`.
@MainActor
final class ComposerSendChoiceView: NSView, AgentPageZoomScalable {
    struct Choice: Equatable {
        let modifier: AgentComposerSubmitModifier
        /// The primary's title when this choice is the default.
        let title: String
        /// The menu row, e.g. "Queue — after this turn".
        let menuTitle: String
        /// The chord as shown, e.g. "⌥↩".
        let chord: String
    }

    /// The choices a working turn's capabilities allow, default first — the
    /// same resolution `AgentComposerIntentState.workingDraftIntent` makes for
    /// each Return. Empty when plain ↩ would do nothing.
    static func choices(for capabilities: AgentTurnCapabilities) -> [Choice] {
        let steer = Choice(modifier: .plain, title: "Steer",
                           menuTitle: "Steer \u{2014} after the next tool call", chord: "\u{21A9}")
        let queue = Choice(modifier: capabilities.canSteer ? .queue : .plain, title: "Queue",
                           menuTitle: "Queue \u{2014} after this turn",
                           chord: capabilities.canSteer ? "\u{2325}\u{21A9}" : "\u{21A9}")
        let force = Choice(modifier: .forceSend, title: "Send now",
                           menuTitle: "Interrupt and send now", chord: "\u{2318}\u{21A9}")
        var result: [Choice] = []
        if capabilities.canSteer { result.append(steer) }
        if capabilities.canQueue { result.append(queue) }
        guard !result.isEmpty else { return [] }
        if capabilities.canStop { result.append(force) }
        return result
    }

    private(set) var choices: [Choice] = []
    private(set) var pageZoom: AgentPageZoom = .default
    let primaryButton: ComposerActionButton
    let menuButton = ComposerMenuChevronButton(frame: .zero)
    /// The other ways in, in Array's own choice menu (never a stock NSMenu).
    private let menuPopover = ChoicePopoverController()
    /// Checks present the menu inside their own off-screen window.
    var presentsOffscreenForQA = false
    /// Called with the Return the user picked; the owner submits the draft.
    var onChoose: ((AgentComposerSubmitModifier) -> Void)?

    override init(frame frameRect: NSRect) {
        primaryButton = ComposerActionButton(presentation: Self.presentation(for: nil))
        super.init(frame: frameRect)
        // One split control: the default is the accent capsule, and the menu
        // chevron sits inside its trailing end rather than beside it as a
        // third shape (2026-12-01 round, flagged for the build).
        primaryButton.insideShape = .labelledCapsule
        primaryButton.target = self
        primaryButton.action = #selector(primaryPressed(_:))
        primaryButton.setContentHuggingPriority(.required, for: .horizontal)
        primaryButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        menuButton.target = self
        menuButton.action = #selector(menuPressed(_:))
        addSubview(primaryButton)
        addSubview(menuButton)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setChoices(_ newChoices: [Choice]) {
        guard newChoices != choices else { return }
        choices = newChoices
        primaryButton.presentation = Self.presentation(for: newChoices.first)
        if let first = newChoices.first {
            primaryButton.toolTip = "\(first.menuTitle) (\(first.chord))"
        }
        menuButton.isHidden = newChoices.count < 2
        primaryButton.insideTrailingReserve = menuButton.isHidden ? 0 : ComposerMenuChevronButton.width(zoom: pageZoom)
        if menuPopover.isPresented {
            if newChoices.count < 2 { menuPopover.dismiss() } else { menuPopover.update(items: menuItems) }
        }
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private static func presentation(for choice: Choice?) -> AgentComposerPresentation {
        AgentComposerPresentation(
            primaryAction: .send,
            title: choice?.title ?? "Send",
            symbolName: "arrow.up",
            accessibilityLabel: choice.map { "\($0.menuTitle), \($0.chord == "\u{21A9}" ? "Return" : $0.chord)" } ?? "Send prompt",
            isEnabled: choice != nil,
            isLoading: false,
            secondaryActions: [])
    }

    /// Each way in as a menu row, its chord as the trailing caption.
    private var menuItems: [ChoiceItem] {
        choices.enumerated().map { index, choice in
            var item = ChoiceItem(id: String(index), title: choice.menuTitle)
            item.trailing = choice.chord
            return item
        }
    }

    override var intrinsicContentSize: NSSize {
        primaryButton.intrinsicContentSize
    }

    /// No measurement here (performance.md): the capsule takes the width Auto
    /// Layout gave, and the chevron covers its trailing reserve.
    override func layout() {
        super.layout()
        primaryButton.frame = bounds
        let menuWidth = menuButton.isHidden ? 0 : ComposerMenuChevronButton.width(zoom: pageZoom)
        menuButton.frame = NSRect(x: bounds.width - menuWidth, y: 0, width: menuWidth, height: bounds.height)
    }

    func applyPageZoom(_ zoom: AgentPageZoom) {
        pageZoom = zoom
        primaryButton.insideTrailingReserve = menuButton.isHidden ? 0 : ComposerMenuChevronButton.width(zoom: zoom)
        menuPopover.pageZoom = zoom
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    @objc private func primaryPressed(_ sender: Any?) {
        guard let first = choices.first else { return }
        onChoose?(first.modifier)
    }

    @objc private func menuPressed(_ sender: Any?) {
        guard choices.count > 1 else { return }
        if menuPopover.isPresented {
            menuPopover.dismiss()
            return
        }
        presentMenu()
    }

    private func presentMenu() {
        menuPopover.pageZoom = pageZoom
        // Closing hands the keyboard back to whoever had it when the menu
        // opened: the editor after a pointer click (the next keystrokes belong
        // in the draft, as they did with the old stock menu), the chevron when
        // a keyboard user tabbed to it.
        let opener = window?.firstResponder as? NSView
        let focusReturn = opener.flatMap { $0.window === window ? $0 : nil } ?? menuButton
        menuPopover.present(
            items: menuItems, selectedID: nil, presentation: .menu,
            layout: .commands(CommandPopoverLayout(maximumVisibleRows: 6, minimumWidth: 220, maximumWidth: 360)),
            anchor: bounds, relativeTo: self,
            placementFrame: presentsOffscreenForQA ? window?.frame : nil,
            takesFocus: !presentsOffscreenForQA,
            accessibilityLabel: "Ways to send",
            onSelection: { [weak self] item in
                guard let self, let index = Int(item.id), self.choices.indices.contains(index) else { return }
                self.onChoose?(self.choices[index].modifier)
            },
            focusReturnView: focusReturn)
    }

    // MARK: - QA seams

    /// The primary's title and each menu row as "title  chord".
    var qaPrimaryTitle: String { primaryButton.presentation.title }
    var qaMenuRows: [String] { choices.map { "\($0.menuTitle)  \($0.chord)" } }
    var qaMenuIsPresented: Bool { menuPopover.isPresented }
    var qaPresentedMenuRows: [String] {
        menuPopover.listView?.qaItems.map { "\($0.title)  \($0.trailing ?? "")" } ?? []
    }

    /// Picks `modifier` through the real control: the primary button's own
    /// action when it is the default, else the chevron's own action opening
    /// the shared choice menu and that menu's row.
    func qaChoose(_ modifier: AgentComposerSubmitModifier) -> Bool {
        if choices.first?.modifier == modifier {
            return primaryButton.sendAction(primaryButton.action, to: primaryButton.target)
        }
        guard let index = choices.firstIndex(where: { $0.modifier == modifier }) else { return false }
        presentsOffscreenForQA = true
        defer { presentsOffscreenForQA = false }
        guard menuButton.sendAction(menuButton.action, to: menuButton.target),
              menuPopover.isPresented, let list = menuPopover.listView else { return false }
        list.choose(id: String(index))
        return true
    }
}

/// The chevron half of the split Steer control: it sits inside the trailing
/// end of the accent capsule, in the on-accent ink, and opens the other ways
/// to send. No fill of its own; keyboard focus draws the focus ring.
@MainActor
final class ComposerMenuChevronButton: NSControl, TokenThemed, AgentPageZoomScalable {
    private let iconView = NSImageView(frame: .zero)
    private lazy var press = ControlPressHold { [weak self] in self?.applyTokens() }
    var qaIsPressed: Bool { press.isPressed }
    private(set) var pageZoom: AgentPageZoom = .default

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        iconView.imageScaling = .scaleNone
        iconView.setAccessibilityElement(false)
        addSubview(iconView)
        setAccessibilityElement(true)
        setAccessibilityRole(.menuButton)
        setAccessibilityLabel("More ways to send")
        toolTip = "More ways to send"
        applyPageZoom(.default)
        applyTokens()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var acceptsFirstResponder: Bool { true }

    static func width(zoom: AgentPageZoom) -> CGFloat { CGFloat(zoom.scaled(26)) }

    override var intrinsicContentSize: NSSize {
        NSSize(width: Self.width(zoom: pageZoom), height: ComposerInside.controlHeight(zoom: pageZoom))
    }

    override func layout() {
        super.layout()
        layer?.applyCapsule()
        // Nudged toward the capsule's end so it reads as the control's tail.
        let side = CGFloat(pageZoom.scaled(10))
        iconView.frame = NSRect(
            x: floor((bounds.width - side) / 2) - CGFloat(pageZoom.scaled(2)), y: floor((bounds.height - side) / 2),
            width: side, height: side)
    }

    /// The press holds until release. It used to be set and cleared inside
    /// this one call, so it never reached the screen.
    override func mouseDown(with event: NSEvent) {
        press.begin()
        _ = sendAction(action, to: target)
    }

    override func mouseDragged(with event: NSEvent) { press.drag(event, in: self) }
    override func mouseUp(with event: NSEvent) { press.end() }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        window?.invalidateCursorRects(for: self)
    }

    override func viewDidHide() {
        super.viewDidHide()
        window?.invalidateCursorRects(for: self)
        press.end()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { press.end() }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isEnabled, !isHiddenOrHasHiddenAncestor { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 49 || event.keyCode == 125 {
            _ = sendAction(action, to: target)
        } else {
            super.keyDown(with: event)
        }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        applyTokens()
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        applyTokens()
        return accepted
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTokens()
    }

    func applyTokens() {
        layer?.applyCapsule()
        let theme = effectiveTokenTheme
        let focused = window?.firstResponder === self
        layer?.backgroundColor = nil
        layer?.borderWidth = focused ? CGFloat(LineWidth.hairline) : 0
        layer?.borderColor = AgentLineRole.focusRing.color.cgColor(for: theme)
        iconView.contentTintColor = TextToken.textOnAccent.color.nsColor(for: theme)
        alphaValue = press.isPressed ? 0.78 : 1
    }

    func applyPageZoom(_ zoom: AgentPageZoom) {
        pageZoom = zoom
        iconView.image = CanvasSymbolImage.image(named: "chevron.down", pointSize: CGFloat(zoom.scaled(10)), weight: .semibold)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }
}
