import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// The composer's microphone, in Send's slot inside the composer box: while
/// the draft is empty the slot is the mic, once there is text it is Send
/// (N4, "one button with two jobs"). A round control of the row's height with
/// no outline at rest; hover fills it, and a live session wears the input
/// accent. While a session is live the tile's pill grows out of it and covers it.
///
/// It never takes first responder: a click must leave the editor focused, or
/// the focus loss would finish the very session the click is starting.
@MainActor
final class ComposerDictationButton: NSControl, TokenThemed, AgentPageZoomScalable {
    private let iconView = NSImageView(frame: .zero)
    private lazy var press = ControlPressHold { [weak self] in self?.applyTokens() }
    var qaIsPressed: Bool { press.isPressed }
    private var isHovered = false
    private var trackingArea: NSTrackingArea?
    private(set) var pageZoom: AgentPageZoom = .default
    private(set) var dictationState: DictationState = .idle

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // The image is drawn at the button's size (`updateIcon`): never rescale it.
        iconView.imageScaling = .scaleNone
        iconView.setAccessibilityElement(false)
        addSubview(iconView)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        apply(.idle)
        applyPageZoom(.default)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var acceptsFirstResponder: Bool { false }

    override var intrinsicContentSize: NSSize {
        let side = ComposerInside.controlHeight(zoom: pageZoom)
        return NSSize(width: side, height: side)
    }

    override func layout() {
        super.layout()
        layer?.applyCapsule()
        // The image is the button's own square with the mic's ink centred on
        // it (`CanvasSymbolImage.inkCentredImage`); laid on the button's
        // pixel grid, the ink sits on the button's centre.
        let canvas = iconView.image?.size ?? bounds.size
        let scale = ChoiceLabelMetrics.scale(of: self)
        iconView.frame = NSRect(
            x: ChoiceLabelMetrics.centredOrigin(container: bounds.width, length: canvas.width, scale: scale),
            y: ChoiceLabelMetrics.centredOrigin(container: bounds.height, length: canvas.height, scale: scale),
            width: canvas.width, height: canvas.height)
    }

    /// The glyph is an `NSImageView`, itself a control: left to the default
    /// hit test it takes the click and the button never fires.
    override func hitTest(_ point: NSPoint) -> NSView? {
        isHidden || !frame.contains(point) ? nil : self
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.activeInKeyWindow, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true; applyTokens() }
    override func mouseExited(with event: NSEvent) { isHovered = false; applyTokens() }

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
        isHovered = false
        applyTokens()
        press.end()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { isHovered = false; press.end() }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isEnabled, !isHiddenOrHasHiddenAncestor { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTokens()
    }

    func apply(_ state: DictationState) {
        dictationState = state
        let label: String
        switch state {
        case .idle:
            label = "Dictate (⇧⌘D)"
        case .preparing:
            label = "Getting dictation ready — click to cancel"
        case .listening:
            label = "Finish dictation (⇧⌘D or ↩) — Esc discards"
        case .finalizing:
            label = "Finishing dictation"
        case .error(let failure):
            label = failure.composerMessage
        }
        toolTip = label
        setAccessibilityLabel(label)
        updateIcon()
        applyTokens()
    }

    func applyTokens() {
        let theme = effectiveTokenTheme
        layer?.backgroundColor = isHovered ? AgentSurfaceRole.rowHover.color.cgColor(for: theme) : nil
        // Live is the one state that wears the input accent, on an outline and
        // the glyph, so a hot microphone reads at a glance across the canvas.
        let live = dictationState == .listening || dictationState == .preparing
        layer?.borderWidth = live ? CGFloat(LineWidth.hairline) : 0
        layer?.borderColor = (live ? AccentToken.accentInput.color : AgentLineRole.controlBoundary.color).cgColor(for: theme)
        iconView.contentTintColor = (live ? AccentToken.accentInput.color : TextToken.textSecondary.color).nsColor(for: theme)
        alphaValue = press.isPressed ? 0.78 : 1
    }

    func applyPageZoom(_ zoom: AgentPageZoom) {
        pageZoom = zoom
        updateIcon()
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private func updateIcon() {
        let symbol: String
        switch dictationState {
        case .idle, .preparing: symbol = "mic"
        case .listening, .finalizing: symbol = "mic.fill"
        case .error: symbol = "mic.slash"
        }
        // The mic used to be fitted into a 16 pt box; that fit is kept.
        iconView.image = CanvasSymbolImage.inkCentredImage(
            named: symbol, pointSize: CGFloat(pageZoom.scaled(12)), weight: .regular,
            fitting: CGFloat(pageZoom.scaled(16)), canvas: ComposerInside.controlHeight(zoom: pageZoom))
        needsLayout = true
    }

    var qaSymbolState: DictationState { dictationState }
    var qaIsHovered: Bool { isHovered }
}
