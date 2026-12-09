import AppKit
import ContinuumRevivedAgentUI

/// Borderless trigger for `ChoicePopoverController`. The button paints every
/// visible state; AppKit is retained only for control, focus, and accessibility.
/// Subclassable at exactly one seam — the presented surface
/// (`presentPopover` / `presentedPopoverIsVisible` / `dismissPresentedPopover`)
/// — so `ProviderModelButton` can swap the flat list for the provider>model
/// picker while trigger paint, items, selection, and QA seams stay shared.
@MainActor
class ChoiceButton: NSControl, TokenThemed, AgentPageZoomScalable {
    private let titleLabel = NSTextField(labelWithString: "")
    private let chevronView = NSImageView(frame: .zero)
    private let leadingIcon = NSImageView(frame: .zero)
    var selectedIcon: ChoiceIcon? {
        didSet { leadingIcon.image = selectedIcon?.image(); leadingIcon.isHidden = selectedIcon == nil; invalidateIntrinsicContentSize(); needsLayout = true }
    }
    // Plan: .plans/86-workspace-filter/README.md
    /// Overlapping colour dots in the leading slot — the workspaces a sidebar set
    /// shows. Empty hides them; they take the icon's place when both are set.
    var leadingSwatches: [NSColor] = [] {
        didSet {
            guard leadingSwatches != oldValue else { return }
            swatchStack.colours = leadingSwatches
            swatchStack.isHidden = leadingSwatches.isEmpty
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }
    private let swatchStack = ChoiceDotStackView()
    private var iconWidth: CGFloat {
        if !leadingSwatches.isEmpty {
            return ChoiceDotStackView.width(count: leadingSwatches.count, zoom: pageZoom) + CGFloat(pageZoom.scaled(6))
        }
        guard selectedIcon != nil else { return 0 }
        if insideComposer { return ComposerInside.markWidth(zoom: pageZoom, hasTitle: hasTitle) }
        return CGFloat(pageZoom.scaled(22))
    }
    private let popoverController = ChoicePopoverController()
    private var isHovered = false
    /// The press snaps in and eases out.
    private lazy var press: ControlPressHold = ControlPressHold { [weak self] in
        guard let self else { return }
        self.applyTokens(easing: !self.press.isPressed)
    }
    private var trackingArea: NSTrackingArea?
    /// WS5: the tile's page zoom. Every metric below derives from it, so 100%
    /// reproduces the shipped numbers exactly.
    private(set) var pageZoom: AgentPageZoom = .default

    var items: [ChoiceItem] = [] {
        didSet {
            if !items.contains(where: { $0.id == selectedID && $0.enabled }) {
                selectedID = items.first(where: \.enabled)?.id
            } else {
                updatePresentation()
            }
            // An open checklist shows the new boxes and counts in place.
            if popoverPresentation == .checklist, items != oldValue {
                popoverController.update(items: items)
            }
        }
    }
    var selectedID: String? {
        didSet { updatePresentation() }
    }
    /// Optional compact trigger copy. The menu rows and accessibility value keep
    /// the selected item's exact title; only the closed button is shortened.
    var selectedTitleOverride: String? {
        didSet { updatePresentation() }
    }
    var onSelection: ((ChoiceItem) -> Void)?
    /// Whether the button rests on the composer fill. Off paints nothing at rest.
    var restingFillsComposer = true
    /// Settings sets the row label's font here so the title matches its row;
    /// nil keeps the composer's token font.
    var titleFont: NSFont? {
        didSet {
            titleLabel.font = effectiveTitleFont
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }
    /// Distance from the button's top edge to the title's first baseline, so a
    /// row can line it up with its label's baseline.
    var titleBaselineFromTop: CGFloat {
        let top = bounds.height > 0 ? bounds.height : scaledControlHeight
        return floor((top - scaledTitleHeight) / 2) + titleLabel.firstBaselineOffsetFromTop
    }
    private var effectiveTitleFont: NSFont { titleFont ?? .token(.label, zoom: pageZoom) }
    /// A checklist row's accessory (`Only`, `…`) was pressed.
    var onAccessory: ((ChoiceItem, String) -> Void)?
    /// The focused row of the open list changed; nil when the pointer leaves it.
    var onFocusChange: ((String?) -> Void)?
    /// The open list closed without a choice: Escape, a click outside, focus lost.
    var onPopoverDismiss: (() -> Void)?
    /// Restore the trigger's neutral label after a transient action/confirmation.
    /// This keeps the visible control title owned by the custom button rather than
    /// leaking a stock menu's selected-item state into the sidebar.
    func setPresentationTitle(_ title: String) {
        selectedID = nil
        fadeTitle(to: title)
        titleLabel.stringValue = title
        setAccessibilityLabel(title)
        setAccessibilityValue(title)
        invalidateIntrinsicContentSize()
        needsLayout = true
        applyTokens()
    }
    /// Some clients include visible management commands that must not replace
    /// the selected value shown by the trigger.
    var keepsSelectionForItem: ((ChoiceItem) -> Bool)?
    /// Callers offering actions opt into compact command anatomy and optional
    /// leading icons; value pickers retain checkmark rows by default.
    var popoverPresentation: ChoiceListPresentation = .choices
    /// A picker inside the managed agent tile's composer box
    /// (`ComposerInsideCardView`): mark, name and one small down chevron in the
    /// secondary text colour, no fill at rest; hover fills and brings it forward.
    var insideComposer = false {
        didSet {
            guard insideComposer != oldValue else { return }
            chevronView.image = CanvasSymbolImage.image(named: insideComposer ? "chevron.down" : "chevron.up.chevron.down")
            invalidateIntrinsicContentSize(); needsLayout = true; applyTokens()
        }
    }

    static let controlHeight: CGFloat = 32
    static let horizontalPadding = CGFloat(Space.l)

    /// WS5: the same two metrics at a tile's page zoom. The `static let`s above
    /// are kept so callers outside a zoomed tile keep compiling; these are the
    /// same values scaled, and exact identities at 100%.
    static func controlHeight(zoom: AgentPageZoom) -> CGFloat { CGFloat(zoom.scaled(32)) }
    static func horizontalPadding(zoom: AgentPageZoom) -> CGFloat { CGFloat(zoom.scaled(Space.l)) }
    /// Owner correction (P4.10): idle is a quiet fill with no outline; keyboard
    /// focus and the open state use a 0.5 pt accent line plus a soft accent glow
    /// rather than a thick permanent border.
    static let focusBorderWidth: CGFloat = 0.5
    static let focusGlowRadius: CGFloat = 3
    static let focusGlowOpacity: Float = 0.55

    init(title: String = "Choose") {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.applyCorner(.card, zoom: pageZoom)
        titleLabel.stringValue = title
        titleLabel.font = effectiveTitleFont
        titleLabel.lineBreakMode = .byTruncatingTail
        chevronView.image = CanvasSymbolImage.image(named: "chevron.up.chevron.down")
        chevronView.imageScaling = .scaleProportionallyDown
        leadingIcon.imageScaling = .scaleProportionallyDown
        leadingIcon.isHidden = true
        addSubview(leadingIcon)
        swatchStack.isHidden = true
        addSubview(swatchStack)
        titleLabel.wantsLayer = true
        addSubview(titleLabel)
        addSubview(chevronView)
        // A cell-less NSControl is not an accessibility element by default.
        setAccessibilityElement(true)
        setAccessibilityRole(.popUpButton)
        setAccessibilityLabel(title)
        setAccessibilityHelp("Opens a list of choices")
        // Every dropdown arrives with the shared panel motion: a fade, a soft
        // blur and a short slide out of the trigger. Reduce Motion skips it.
        popoverController.animatesPresentation = true
        applyTokens()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var acceptsFirstResponder: Bool { isEnabled && items.contains(where: \.enabled) }
    override var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            if !isEnabled { press.end() }
            window?.invalidateCursorRects(for: self)
        }
    }

    private static let chevronSize: CGFloat = 12
    private static func chevronSize(zoom: AgentPageZoom) -> CGFloat { CGFloat(zoom.scaled(12)) }

    private var scaledControlHeight: CGFloat {
        insideComposer ? ComposerInside.controlHeight(zoom: pageZoom) : Self.controlHeight(zoom: pageZoom)
    }
    private var scaledHorizontalPadding: CGFloat {
        insideComposer ? ComposerInside.triggerPadding(zoom: pageZoom) : Self.horizontalPadding(zoom: pageZoom)
    }
    private var scaledChevronSize: CGFloat {
        insideComposer ? ComposerInside.chevronSide(zoom: pageZoom) : Self.chevronSize(zoom: pageZoom)
    }
    private var hasTitle: Bool { !titleLabel.stringValue.isEmpty }
    /// The gap between the title and the chevron.
    private var scaledTitleGap: CGFloat {
        guard insideComposer else { return CGFloat(pageZoom.scaled(Space.m)) }
        return hasTitle ? ComposerInside.chevronGap(zoom: pageZoom) : 0
    }
    private var scaledTitleHeight: CGFloat {
        ChoiceLabelMetrics.lineHeight(for: effectiveTitleFont)
    }

    /// The raw string width plus the label cell's own horizontal padding, which
    /// `NSString.size` does not include — without it the cell truncates the title
    /// at EVERY width (`ComposerActionButton.measuredTitleWidth` precedent;
    /// P5.5 live finding, `plan-P5.5-review-corrections.md` defect 4). One
    /// expression for both `intrinsicContentSize` and `layout()`, so the two
    /// cannot disagree by a chevron metric again.
    ///
    /// The inset used to be a hard-coded `+ 4` at the rung, which `scaled`
    /// quantizes to a half point and can therefore round BELOW what the cell
    /// needs. `ChoiceLabelMetrics` measures it from a real label instead.
    private var measuredTitleWidth: CGFloat {
        ChoiceLabelMetrics.labelWidth(
            for: titleLabel.stringValue, font: effectiveTitleFont)
    }

    /// What a button showing `title` needs, measured the way the button measures
    /// itself — for callers (the footer's fit decision) that must reason about a
    /// title BEFORE installing it.
    static func fittingWidth(forTitle title: String, zoom: AgentPageZoom = .default, font: NSFont? = nil) -> CGFloat {
        let titleWidth = ChoiceLabelMetrics.labelWidth(for: title, font: font ?? .token(.label, zoom: zoom))
        return horizontalPadding(zoom: zoom) * 2 + titleWidth + CGFloat(zoom.scaled(Space.m))
            + chevronSize(zoom: zoom)
    }

    /// `fittingWidth(forTitle:zoom:)` for an `insideComposer` picker, without its mark.
    static func insideFittingWidth(forTitle title: String, zoom: AgentPageZoom) -> CGFloat {
        let titleWidth = title.isEmpty ? 0 : ChoiceLabelMetrics.labelWidth(for: title, font: .token(.label, zoom: zoom))
        return ComposerInside.triggerPadding(zoom: zoom) * 2 + titleWidth
            + (title.isEmpty ? 0 : ComposerInside.chevronGap(zoom: zoom)) + ComposerInside.chevronSide(zoom: zoom)
    }

    override var intrinsicContentSize: NSSize {
        NSSize(
            width: iconWidth + scaledHorizontalPadding * 2 + (insideComposer && !hasTitle ? 0 : measuredTitleWidth) + scaledTitleGap + scaledChevronSize,
            height: scaledControlHeight
        )
    }

    override func layout() {
        super.layout()
        let chevronSize = scaledChevronSize
        let scale = ChoiceLabelMetrics.scale(of: self)
        chevronView.frame = NSRect(
            x: bounds.width - scaledHorizontalPadding - chevronSize,
            y: ChoiceLabelMetrics.centredOrigin(container: bounds.height, length: chevronSize, scale: scale),
            width: chevronSize,
            height: chevronSize
        )
        let leadingSide = CGFloat(pageZoom.scaled(14))
        leadingIcon.frame = NSRect(x: scaledHorizontalPadding, y: ChoiceLabelMetrics.centredOrigin(container: bounds.height, length: leadingSide, scale: scale), width: leadingSide, height: leadingSide)
        let dotsHeight = ChoiceDotStackView.height(zoom: pageZoom)
        swatchStack.frame = NSRect(
            x: scaledHorizontalPadding, y: floor((bounds.height - dotsHeight) / 2),
            width: ChoiceDotStackView.width(count: leadingSwatches.count, zoom: pageZoom), height: dotsHeight)
        swatchStack.zoom = pageZoom
        leadingIcon.isHidden = selectedIcon == nil || !leadingSwatches.isEmpty
        let titleHeight = scaledTitleHeight
        // A canvas zoom snaps frames to device pixels, so a stack can hand this
        // button a fraction of a point under its intrinsic width with the row full
        // of surplus, and the label then ellipsized a title it had room for ("Cod…"
        // at zoom 3.13; ChoiceGeometryChecks 7). Up to one point of that comes out
        // of the gap before the chevron; a real shortfall still shortens the label.
        let available = max(0, chevronView.frame.minX - scaledTitleGap - scaledHorizontalPadding - iconWidth)
        let needed = measuredTitleWidth
        titleLabel.frame = NSRect(
            x: scaledHorizontalPadding + iconWidth,
            y: ChoiceLabelMetrics.labelOriginY(containerHeight: bounds.height, font: effectiveTitleFont, scale: scale),
            width: needed > available && needed - available <= 1 ? needed : available,
            height: titleHeight
        )
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.activeInKeyWindow, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true; applyTokens(easing: true) }
    override func mouseExited(with event: NSEvent) { isHovered = false; applyTokens(easing: true) }

    /// A live trigger says it is clickable under the pointer.
    override func resetCursorRects() {
        qaRegisteredCursors = []
        super.resetCursorRects()
        if isEnabled, !isHiddenOrHasHiddenAncestor, items.contains(where: \.enabled) { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func addCursorRect(_ rect: NSRect, cursor object: NSCursor) {
        qaRegisteredCursors.append(object)
        super.addCursorRect(rect, cursor: object)
    }

    private(set) var qaRegisteredCursors: [NSCursor] = []
    var qaIsHovered: Bool { isHovered }
    var qaIsPressed: Bool { press.isPressed }

    /// The press paints one step deeper than hover and holds until the button
    /// is released. It used to be set and cleared inside this one call, so it
    /// never reached the screen.
    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        press.begin()
        togglePopover()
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
        press.end()
        applyTokens()
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 49, 125: togglePopover()
        case 53 where presentedPopoverIsVisible: dismissPresentedPopover()
        default: super.keyDown(with: event)
        }
    }

    /// The presentation seam a subclass overrides together with
    /// `presentPopover()` so toggle/escape/token accents track ITS surface.
    var presentedPopoverIsVisible: Bool { popoverController.isPresented }
    func dismissPresentedPopover() {
        let wasPresented = popoverController.isPresented
        popoverController.dismiss()
        // Closed from the trigger (a second click, Escape on the button): the
        // owner hears it like any other close without a choice.
        if wasPresented { onPopoverDismiss?() }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled, items.contains(where: \.enabled) else { return false }
        togglePopover()
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { dismissPresentedPopover(); isHovered = false; press.end() }
        applyTokens()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTokens()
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

    /// WS5: re-derive every zoom-owned metric from scratch. Idempotent, and safe
    /// on a button already showing a selection — same contract as `applyTokens`.
    /// The presented surface is a PANEL, not a subview, so the walk cannot reach
    /// it; the trigger forwards the rung to its own controller instead.
    func applyPageZoom(_ zoom: AgentPageZoom) {
        pageZoom = zoom
        layer?.applyCorner(.card, zoom: pageZoom)
        titleLabel.font = effectiveTitleFont
        popoverController.pageZoom = pageZoom
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    /// Probe seam (hazard 8): an inside picker paints nothing at rest, only
    /// under the pointer, so the census is shown that state.
    func qaShowHoverForChecks() {
        isHovered = true
        applyTokens()
    }

    /// Fill changes under the pointer ease rather than snap.
    static let fillEaseDuration: CFTimeInterval = 0.12

    func applyTokens() { applyTokens(easing: false) }

    private func applyTokens(easing: Bool) {
        layer?.applyCorner(.card, zoom: pageZoom)
        let theme = effectiveTokenTheme
        let previousFill = layer?.presentation()?.backgroundColor ?? layer?.backgroundColor
        leadingIcon.contentTintColor = BrandMark96.foreground(in: self)
        let focused = window?.firstResponder === self
        let accented = focused || presentedPopoverIsVisible
        let engaged = isHovered || presentedPopoverIsVisible
        let background: TokenColor = press.isPressed ? AgentSurfaceRole.rowSelected.color
            : engaged ? AgentSurfaceRole.rowHover.color : AgentSurfaceRole.composer.color
        // A button on a card (Settings) paints nothing at rest; the composer keeps its fill.
        let restingFill = restingFillsComposer && !insideComposer
        let fill = (press.isPressed || engaged || restingFill) ? background.cgColor(for: theme) : nil
        if easing, window != nil, let layer, fill != previousFill {
            let ease = CABasicAnimation(keyPath: "backgroundColor")
            // nil is clear: fade the hover tint out rather than cut it.
            ease.fromValue = previousFill ?? fill?.copy(alpha: 0)
            ease.toValue = fill ?? previousFill?.copy(alpha: 0)
            ease.duration = Self.fillEaseDuration
            ease.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(ease, forKey: "choiceButton.fill")
        }
        layer?.backgroundColor = fill
        swatchStack.ringColour = background.nsColor(for: theme)
        layer?.borderWidth = accented ? Self.focusBorderWidth : 0
        layer?.borderColor = AgentLineRole.focusRing.color.cgColor(for: theme)
        layer?.masksToBounds = false
        layer?.shadowColor = AgentLineRole.focusRing.color.cgColor(for: theme)
        layer?.shadowOpacity = accented ? Self.focusGlowOpacity : 0
        layer?.shadowRadius = Self.focusGlowRadius
        layer?.shadowOffset = .zero
        if insideComposer {
            // Next-turn settings recede behind the draft: one secondary tone for
            // every picker in every state; the pointer brings one forward.
            titleLabel.textColor = (engaged ? TextToken.textPrimary : .textSecondary).color.nsColor(for: theme)
            leadingIcon.contentTintColor = (engaged ? TextToken.textPrimary : .textSecondary).color.nsColor(for: theme)
        } else {
            titleLabel.textColor = (isEnabled ? TextToken.textPrimary : .textSecondary).color.nsColor(for: theme)
        }
        chevronView.contentTintColor = TextToken.textSecondary.color.nsColor(for: theme)
        alphaValue = isEnabled ? 1 : 0.58
    }

    private func togglePopover() {
        guard isEnabled, items.contains(where: \.enabled) else { return }
        if presentedPopoverIsVisible {
            dismissPresentedPopover()
            applyTokens()
            return
        }
        presentPopover()
        applyTokens()
    }

    /// Deterministic probe entry point for the live popover path. It presents the
    /// same controller/list used by a click, then accepts through ChoiceListView;
    /// it is intentionally not a selectedID setter.
    @discardableResult
    func chooseForQA(id: String) -> Bool {
        guard let item = items.first(where: { $0.id == id && $0.enabled }) else { return false }
        guard window != nil else {
            handleSelection(item)
            _ = sendAction(action, to: target)
            return true
        }
        presentPopover()
        popoverController.listView?.choose(id: item.id)
        return true
    }

    /// One presentation seam for mouse, keyboard, VoiceOver, and deterministic
    /// selection. The menu is as wide as its own rows: a client-pinned width
    /// narrower than them ellipsized every row of the sidebar scope menu.
    func presentPopover() {
        popoverController.pageZoom = pageZoom
        popoverController.present(
            items: items, selectedID: selectedID,
            presentation: popoverPresentation,
            anchor: bounds, relativeTo: self,
            placementFrame: presentsOffscreenForQA ? window?.frame : nil,
            takesFocus: !presentsWithoutFocusForQA && !presentsOffscreenForQA,
            onSelection: { [weak self] item in
                guard let self else { return }
                self.handleSelection(item)
                _ = self.sendAction(self.action, to: self.target)
            },
            onDismiss: { [weak self] in
                self?.press.end()
                self?.applyTokens()
                self?.onPopoverDismiss?()
            },
            onAccessory: { [weak self] item, accessory in self?.onAccessory?(item, accessory) },
            onFocusChange: { [weak self] id in self?.onFocusChange?(id) }
        )
    }

    /// Press a presented row's accessory the way a click does.
    @discardableResult
    func pressPresentedAccessoryForQA(itemID: String, accessoryID: String) -> Bool {
        guard let list = popoverController.listView else { return false }
        list.pressAccessory(itemID: itemID, accessoryID: accessoryID)
        return true
    }
    var qaPresentedList: ChoiceListView? { popoverController.listView }
    var qaPresentedPanel: NSWindow? { popoverController.panel }
    /// A check that renders the open list on the user's screen must not take
    /// their keyboard: a key panel receives what they type in another app.
    var presentsWithoutFocusForQA = false
    /// A check driving the real trigger: the popover opens inside the (offscreen)
    /// check window instead of on a screen, and without the keyboard.
    var presentsOffscreenForQA = false
    var qaPresentedSurfaceFrame: NSRect? { popoverController.surfaceFrame }

    func handleSelection(_ item: ChoiceItem) {
        press.end()
        if keepsSelectionForItem?(item) != true {
            selectedID = item.id
        }
        onSelection?(item)
        applyTokens()
    }

    // Deterministic probes. `stringValue` never changes when the cell elides at
    // draw time, so a truncation gate must MEASURE the label's drawable width
    // against what the string plus the cell's own padding need — comparing
    // strings is vacuous by construction.
    var qaRenderedTitle: String { titleLabel.stringValue }
    var qaTitleFont: NSFont? { titleLabel.font }
    var qaSelectedTitle: String? { items.first(where: { $0.id == selectedID })?.title }
    var qaPresentedItems: [ChoiceItem] { popoverController.listView?.qaItems ?? [] }
    var qaPopoverWidth: CGFloat? { popoverController.surfaceFrame?.width }
    var qaTruncatedPresentedRowTitles: [String]? { popoverController.listView?.qaTruncatedRowTitles }
    var qaIsPopoverPresented: Bool { popoverController.isPresented }
    func dismissPopoverForQA() { dismissPresentedPopover(); applyTokens() }
    @discardableResult
    func choosePresentedItemForQA(id: String) -> Bool {
        guard popoverController.isPresented,
              popoverController.listView?.qaItems.contains(where: { $0.id == id && $0.enabled }) == true else {
            return false
        }
        popoverController.listView?.choose(id: id)
        return true
    }
    var qaTitleFrameWidth: CGFloat { titleLabel.frame.width }
    var qaMeasuredTitleWidth: CGFloat { measuredTitleWidth }
    /// What the installed label's OWN cell says it needs to draw its string in
    /// full. Deliberately not `measuredTitleWidth`: that is the expression the
    /// button sized the label with, so comparing the two agreed by construction
    /// and stayed green while every trigger elided ("Hi…" for "High").
    var qaTitleDrawingWidth: CGFloat { ChoiceLabelMetrics.drawingWidth(of: titleLabel) }
    var qaTitleDrawsWithoutTruncation: Bool {
        titleLabel.frame.width + 0.5 >= qaTitleDrawingWidth
    }

    /// A label that CHANGES under an on-screen trigger crossfades rather than
    /// snapping: the sidebar's checklist rewrites it on every toggle.
    private func fadeTitle(to title: String) {
        guard titleLabel.stringValue != title, window != nil,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer = titleLabel.layer else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.14
        layer.add(fade, forKey: "titleFade")
    }

    private func updatePresentation() {
        if let item = items.first(where: { $0.id == selectedID }) {
            fadeTitle(to: selectedTitleOverride ?? item.title)
            titleLabel.stringValue = selectedTitleOverride ?? item.title
            setAccessibilityValue(item.title)
        } else if let selectedTitleOverride {
            // A value with no row of its own (a model that offers no effort list)
            // must still be named, or the previous choice stays on the trigger.
            titleLabel.stringValue = selectedTitleOverride
            setAccessibilityValue(selectedTitleOverride)
        }
        setAccessibilityEnabled(isEnabled && items.contains(where: \.enabled))
        window?.invalidateCursorRects(for: self)
        invalidateIntrinsicContentSize()
        needsLayout = true
        applyTokens()
    }
}

/// Overlapping filled circles, each knocked out of the one before by a ring in
/// the trigger's own fill — the workspaces a sidebar set shows.
@MainActor
final class ChoiceDotStackView: NSView {
    var colours: [NSColor] = [] { didSet { needsDisplay = true } }
    var ringColour: NSColor? { didSet { needsDisplay = true } }
    var zoom: AgentPageZoom = .default { didSet { needsDisplay = true } }

    static func side(zoom: AgentPageZoom) -> CGFloat { CGFloat(zoom.scaled(8)) }
    static func step(zoom: AgentPageZoom) -> CGFloat { CGFloat(zoom.scaled(5)) }
    static func height(zoom: AgentPageZoom) -> CGFloat { side(zoom: zoom) + 3 }
    static func width(count: Int, zoom: AgentPageZoom) -> CGFloat {
        count == 0 ? 0 : side(zoom: zoom) + CGFloat(count - 1) * step(zoom: zoom) + 3
    }

    override func draw(_ dirtyRect: NSRect) {
        let side = Self.side(zoom: zoom), step = Self.step(zoom: zoom)
        for (index, colour) in colours.enumerated() {
            let dot = NSRect(x: 1.5 + CGFloat(index) * step, y: (bounds.height - side) / 2, width: side, height: side)
            if index > 0, let ringColour {
                ringColour.setFill()
                NSBezierPath(ovalIn: dot.insetBy(dx: -1.5, dy: -1.5)).fill()
            }
            colour.setFill()
            NSBezierPath(ovalIn: dot).fill()
        }
    }
}
