import AppKit
import ContinuumRevivedAgentUI

/// Custom composer action control. `NSControl` retains target/action, keyboard
/// focus and accessibility semantics without exposing an Aqua button bezel.
@MainActor
final class ComposerActionButton: NSControl, TokenThemed, AgentPageZoomScalable {
    private let iconView = NSImageView(frame: .zero)
    private let titleLabel = NSTextField(labelWithString: "")
    private var isPressed = false
    private var isHovered = false
    private var trackingArea: NSTrackingArea?
    var qaIsHovered: Bool { isHovered }
    var qaIsPressed: Bool { isPressed }
    /// Fade when disabled, as a disabled `ChoiceButton` does. Off for the
    /// local composer, whose disabled Send (no draft yet) is a resting state;
    /// on where the action cannot be used at all (a shared agent seen view-only).
    var dimsWhenDisabled = false { didSet { if dimsWhenDisabled != oldValue { applyTokens() } } }
    /// Says why the action is unavailable, in place of its label's tooltip.
    var unavailableReason: String? { didSet { if unavailableReason != oldValue { applyPresentationToolTip() } } }
    /// WS5: the tile's page zoom. Every metric below derives from it, so 100%
    /// reproduces the shipped numbers exactly.
    private(set) var pageZoom: AgentPageZoom = .default

    /// The tile re-resolves this on every streamed event; an unchanged value
    /// must not re-run the label, image, accessibility and token writes.
    var presentation: AgentComposerPresentation {
        didSet { if presentation != oldValue { applyPresentation() } }
    }

    /// Icon only, a square of `controlHeight`. Stop collapses to this beside
    /// the busy send choice (2026-10-13) so the footer stays roomy; its title
    /// moves to the tooltip and accessibility label, which keep the full words.
    var isCompact = false {
        didSet {
            guard isCompact != oldValue else { return }
            titleLabel.isHidden = isCompact || insideShape == .circle
            invalidateIntrinsicContentSize()
            needsLayout = true
            // Icon-only and labelled draw different glyph images.
            if insideShape != nil { applyTokens() }
        }
    }

    /// Inside the managed agent tile's composer box (`ComposerInsideCardView`).
    /// nil is every other caller.
    enum InsideShape: Equatable {
        /// Send and Stop: a round icon button. The word moves to the tooltip
        /// and the accessibility label.
        case circle
        /// The busy Steer/Queue default, which keeps its word: a bare arrow
        /// would not say which one Return does.
        case labelledCapsule
    }
    var insideShape: InsideShape? {
        didSet {
            guard insideShape != oldValue else { return }
            titleLabel.isHidden = insideShape == .circle || isCompact
            invalidateIntrinsicContentSize(); needsLayout = true; applyTokens()
        }
    }
    /// Room kept clear at the trailing end of a labelled capsule, for the
    /// split Steer control's menu chevron that sits inside it.
    var insideTrailingReserve: CGFloat = 0 {
        didSet { if insideTrailingReserve != oldValue { invalidateIntrinsicContentSize(); needsLayout = true } }
    }
    private var insideIconOnly: Bool { insideShape == .circle || isCompact }
    private var insideSide: CGFloat { ComposerInside.controlHeight(zoom: pageZoom) }
    private var insideGlyphSide: CGFloat { CGFloat(pageZoom.scaled(12)) }
    private var insideTitleGap: CGFloat { CGFloat(pageZoom.scaled(6)) }
    private var insideCapsulePadding: CGFloat { CGFloat(pageZoom.scaled(Space.l)) }

    static let controlHeight: CGFloat = 32
    static let horizontalPadding = CGFloat(Space.m)
    static let itemSpacing = CGFloat(Space.s)

    /// WS5: the control height at a tile's page zoom. The `static let` above is
    /// kept so callers outside the zoomed tile keep compiling; this is the same
    /// value scaled, and an exact identity at 100%.
    static func controlHeight(zoom: AgentPageZoom) -> CGFloat { CGFloat(zoom.scaled(32)) }

    private var scaledControlHeight: CGFloat { Self.controlHeight(zoom: pageZoom) }
    private var scaledHorizontalPadding: CGFloat { CGFloat(pageZoom.scaled(Space.m)) }
    private var scaledItemSpacing: CGFloat { CGFloat(pageZoom.scaled(Space.s)) }
    private var scaledIconSide: CGFloat { CGFloat(pageZoom.scaled(14)) }
    private var scaledTitleHeight: CGFloat {
        ChoiceLabelMetrics.lineHeight(for: .token(.label, zoom: pageZoom))
    }

    init(presentation: AgentComposerPresentation, target: AnyObject? = nil, action: Selector? = nil) {
        self.presentation = presentation
        super.init(frame: .zero)
        self.target = target
        self.action = action
        wantsLayer = true
        layer?.applyCorner(.card, zoom: pageZoom)
        iconView.imageScaling = .scaleProportionallyDown
        titleLabel.font = .token(.label, zoom: pageZoom)
        titleLabel.alignment = .center
        addSubview(iconView)
        addSubview(titleLabel)
        // A cell-less NSControl is not an accessibility element by default:
        // without this VoiceOver never reaches the button at all.
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        applyPresentation()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var acceptsFirstResponder: Bool { isEnabled }
    override var isEnabled: Bool {
        didSet { if isEnabled != oldValue { window?.invalidateCursorRects(for: self) } }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        return sendAction(action, to: target)
    }

    /// The raw string width plus the label cell's own horizontal padding, which
    /// `NSString.size` does not include — without it the cell truncates the title.
    private var measuredTitleWidth: CGFloat {
        // The label's own cell, not NSString sizing: at 11pt the cell lays the
        // title out ~4pt wider, and a short frame wrapped the last glyph away.
        ceil(titleLabel.cell?.cellSize.width ?? 0)
    }

    override var intrinsicContentSize: NSSize {
        if insideShape != nil {
            layer?.applyCapsule()
            if insideIconOnly { return NSSize(width: insideSide, height: insideSide) }
            return NSSize(
                width: insideCapsulePadding * 2 + insideGlyphSide + insideTitleGap + measuredTitleWidth + insideTrailingReserve,
                height: insideSide)
        }
        if isCompact { return NSSize(width: scaledControlHeight, height: scaledControlHeight) }
        return NSSize(
            width: scaledHorizontalPadding * 2 + scaledIconSide + scaledItemSpacing + measuredTitleWidth,
            height: scaledControlHeight
        )
    }

    override func layout() {
        super.layout()
        let iconSize = insideShape != nil ? insideGlyphSide : scaledIconSide
        let scale = ChoiceLabelMetrics.scale(of: self)
        let iconY = ChoiceLabelMetrics.centredOrigin(container: bounds.height, length: iconSize, scale: scale)
        let titleY = ChoiceLabelMetrics.labelOriginY(
            containerHeight: bounds.height, font: .token(.label, zoom: pageZoom), scale: scale)
        if insideShape != nil {
            layer?.applyCapsule()
            if insideIconOnly {
                // The icon-only glyph is the button's own square with the ink
                // centred on it (`applyInsideTokens`); on the button's pixel
                // grid, the arrow or square sits on the circle's centre.
                let canvas = iconView.image?.size ?? NSSize(width: insideSide, height: insideSide)
                iconView.frame = NSRect(
                    x: ChoiceLabelMetrics.centredOrigin(container: bounds.width, length: canvas.width, scale: scale),
                    y: ChoiceLabelMetrics.centredOrigin(container: bounds.height, length: canvas.height, scale: scale),
                    width: canvas.width, height: canvas.height)
                return
            }
            let titleWidth = measuredTitleWidth
            let gap = insideTitleGap
            let start = floor((bounds.width - insideTrailingReserve - iconSize - gap - titleWidth) / 2)
            iconView.frame = NSRect(x: start, y: iconY, width: iconSize, height: iconSize)
            let titleHeight = scaledTitleHeight
            titleLabel.frame = NSRect(x: iconView.frame.maxX + gap, y: titleY, width: titleWidth, height: titleHeight)
            return
        }
        if isCompact {
            iconView.frame = NSRect(
                x: floor((bounds.width - iconSize) / 2), y: iconY,
                width: iconSize, height: iconSize)
            return
        }
        let titleWidth = measuredTitleWidth
        let contentWidth = iconSize + scaledItemSpacing + titleWidth
        let start = floor((bounds.width - contentWidth) / 2)
        iconView.frame = NSRect(x: start, y: iconY, width: iconSize, height: iconSize)
        let titleHeight = scaledTitleHeight
        titleLabel.frame = NSRect(x: iconView.frame.maxX + scaledItemSpacing, y: titleY, width: titleWidth, height: titleHeight)
    }

    override func becomeFirstResponder() -> Bool {
        guard isEnabled else { return false }
        let accepted = super.becomeFirstResponder()
        applyTokens()
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        applyTokens()
        return accepted
    }

    override func resetCursorRects() {
        qaRegisteredCursors = []
        super.resetCursorRects()
        if isEnabled, !isHiddenOrHasHiddenAncestor { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func addCursorRect(_ rect: NSRect, cursor object: NSCursor) {
        qaRegisteredCursors.append(object)
        super.addCursorRect(rect, cursor: object)
    }

    private(set) var qaRegisteredCursors: [NSCursor] = []

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.activeInKeyWindow, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true; applyTokens() }
    override func mouseExited(with event: NSEvent) { isHovered = false; applyTokens() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { isHovered = false; isPressed = false }
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        window?.invalidateCursorRects(for: self)
    }

    /// Send and Stop swap under the pointer; a control that comes back must
    /// not come back hovered.
    override func viewDidHide() {
        super.viewDidHide()
        window?.invalidateCursorRects(for: self)
        isHovered = false
        applyTokens()
    }

    /// Hover and press shades come from the fill's own token, blended toward the
    /// label ink — darker on light, lighter on dark — so no colour is invented.
    static let hoverBlend: CGFloat = 0.10
    static let pressBlend: CGFloat = 0.20

    private func interactionShade(of fill: TokenColor, theme: TokenTheme) -> CGColor {
        let base = fill.nsColor(for: theme)
        let fraction = isPressed ? Self.pressBlend : (isHovered ? Self.hoverBlend : 0)
        guard fraction > 0, let ink = TextToken.textPrimary.color.nsColor(for: theme).usingColorSpace(.sRGB),
              let shaded = base.usingColorSpace(.sRGB)?.blended(withFraction: fraction, of: ink) else {
            return fill.cgColor(for: theme)
        }
        return shaded.cgColor
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isPressed = true
        applyTokens()
        defer {
            isPressed = false
            applyTokens()
        }
        guard let window else { return }
        while let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            let inside = bounds.contains(convert(next.locationInWindow, from: nil))
            if next.type == .leftMouseUp {
                if inside { _ = sendAction(action, to: target) }
                return
            }
            if inside != isPressed {
                isPressed = inside
                applyTokens()
            }
        }
    }

    override func keyDown(with event: NSEvent) {
        guard isEnabled else { return }
        if event.keyCode == 36 || event.keyCode == 49 {
            _ = sendAction(action, to: target)
        } else {
            super.keyDown(with: event)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTokens()
    }

    func applyTokens() {
        if insideShape != nil {
            applyInsideTokens()
            return
        }
        layer?.applyCorner(.card, zoom: pageZoom)
        let theme = effectiveTokenTheme
        let active = isEnabled && presentation.primaryAction != .unavailable
        let accent: AccentToken = presentation.primaryAction == .stop ? .accentFailed : .accentInput
        // Loading is deliberately distinct from ordinary disabled: the resolver
        // supplies an hourglass and progressive title, while this quiet accent fill
        // preserves which operation is completing without implying it can be fired.
        let showsOperation = active || (presentation.isLoading && presentation.primaryAction != .unavailable)
        layer?.backgroundColor = (showsOperation ? accent.color : AgentSurfaceRole.composer.color).cgColor(for: theme)
        // One hairline in both states; keyboard focus is the focus-ring colour.
        layer?.borderWidth = CGFloat(LineWidth.hairline)
        layer?.borderColor = (window?.firstResponder === self ? AgentLineRole.focusRing : .controlBoundary).color.cgColor(for: theme)
        let foreground = showsOperation ? TextToken.textOnAccent.color : TextToken.textSecondary.color
        titleLabel.textColor = foreground.nsColor(for: theme)
        iconView.contentTintColor = foreground.nsColor(for: theme)
        alphaValue = isPressed ? 0.78 : (dimsWhenDisabled && !isEnabled ? Self.disabledAlpha : 1)
    }
    /// Inside the composer box, Send is the one accent on the row; Stop is a
    /// calm neutral circle with a square (stopping is not an error, so never
    /// the failed red); a disabled Send is the same quiet neutral.
    private func applyInsideTokens() {
        let theme = effectiveTokenTheme
        layer?.applyCapsule()
        let active = isEnabled && presentation.primaryAction != .unavailable
        let isStop = presentation.primaryAction == .stop
        let accentFill = active && !isStop
        let fill: TokenColor = accentFill ? AccentToken.accentInput.color : AgentSurfaceRole.rowSelected.color
        layer?.backgroundColor = active ? interactionShade(of: fill, theme: theme) : fill.cgColor(for: theme)
        let focused = window?.firstResponder === self
        layer?.borderWidth = focused ? CGFloat(LineWidth.hairline) : 0
        layer?.borderColor = AgentLineRole.focusRing.color.cgColor(for: theme)
        let foreground: TokenColor = accentFill ? TextToken.textOnAccent.color
            : (active ? TextToken.textPrimary.color : TextToken.textSecondary.color)
        titleLabel.textColor = foreground.nsColor(for: theme)
        iconView.contentTintColor = foreground.nsColor(for: theme)
        let symbol = isStop ? "stop.fill" : presentation.symbolName
        let pointSize = CGFloat(pageZoom.scaled(isStop ? 9 : 11))
        // Icon-only, the glyph keeps the 12 pt fit it always had, ink-centred
        // on the circle; the labelled capsule keeps the plain symbol beside its word.
        let image = insideIconOnly
            ? CanvasSymbolImage.inkCentredImage(
                named: symbol, pointSize: pointSize, weight: .semibold, fitting: insideGlyphSide, canvas: insideSide)
            : CanvasSymbolImage.image(named: symbol, pointSize: pointSize, weight: .semibold)
        if iconView.image !== image { iconView.image = image; needsLayout = true }
        iconView.imageScaling = insideIconOnly ? .scaleNone : .scaleProportionallyDown
        alphaValue = dimsWhenDisabled && !isEnabled ? Self.disabledAlpha : 1
    }

    /// A disabled `ChoiceButton`'s fade.
    static let disabledAlpha: CGFloat = 0.58

    private func applyPresentationToolTip() {
        toolTip = unavailableReason ?? presentation.accessibilityLabel
    }

    /// WS5: re-derive every zoom-owned metric from scratch. Idempotent, and safe
    /// on a button already showing a presentation — same contract as `applyTokens`.
    func applyPageZoom(_ zoom: AgentPageZoom) {
        pageZoom = zoom
        if insideShape == nil { layer?.applyCorner(.card, zoom: pageZoom) }
        titleLabel.font = .token(.label, zoom: pageZoom)
        invalidateIntrinsicContentSize()
        needsLayout = true
        // The inside glyph image is drawn at the zoomed size.
        if insideShape != nil { applyTokens() }
    }

    private func applyPresentation() {
        titleLabel.stringValue = presentation.title
        iconView.image = CanvasSymbolImage.image(named: presentation.symbolName)
        isEnabled = presentation.isEnabled
        setAccessibilityLabel(presentation.accessibilityLabel)
        setAccessibilityEnabled(presentation.isEnabled)
        setAccessibilityValue(presentation.isLoading ? "In progress" : nil)
        applyPresentationToolTip()
        invalidateIntrinsicContentSize()
        needsLayout = true
        applyTokens()
    }
}
