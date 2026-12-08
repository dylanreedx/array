import AppKit
import ContinuumRevivedAgentUI
import CoreImage

@MainActor
private final class ChoicePanel: NSPanel {
    #if ARRAY_FILM
    /// A film run's panel never becomes key: a key non-activating panel takes the
    /// user's keyboard from whatever app they are in. Its list is still the panel's
    /// first responder, and the film's real clicks still choose rows.
    override var canBecomeKey: Bool { !FilmScene.isRequested && !isLeaving }
    #else
    override var canBecomeKey: Bool { !isLeaving }
    #endif
    /// Playing its exit: no longer a menu, so it must not hold the keyboard.
    var isLeaving = false
    override var canBecomeMain: Bool { false }
}

/// The panel's content: a transparent margin that carries the surface's shadow,
/// with the surface itself inset by `margin`.
///
/// The shadow is drawn here rather than by the window server on purpose. A
/// borderless panel with `hasShadow` gets the server's shadow RIM with it — a
/// light outline around the window shape that no layer property can turn off.
/// Over the 0.5pt hairline the surface already paints, that rim read as a thick
/// light border (the zone-creation cancel menu, and the same note on the first
/// floating toolbar, which was also a shadowed panel).
@MainActor
final class ChoicePanelShadowView: NSView {
    static let margin: CGFloat = 16
    let surface: NSView
    private let shadowLayer = CALayer()

    init(surface: NSView) {
        self.surface = surface
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        shadowLayer.shadowColor = NSColor.black.cgColor
        shadowLayer.shadowOpacity = 0.22
        shadowLayer.shadowRadius = 10
        shadowLayer.shadowOffset = CGSize(width: 0, height: -3)
        layer?.addSublayer(shadowLayer)
        addSubview(surface)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        surface.frame = bounds.insetBy(dx: Self.margin, dy: Self.margin)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shadowLayer.frame = surface.frame
        // Follows the surface's own radius, so the shadow can never show a
        // corner the surface does not have.
        let radius = min(surface.layer?.cornerRadius ?? 0, surface.bounds.height / 2, surface.bounds.width / 2)
        shadowLayer.shadowPath = CGPath(
            roundedRect: shadowLayer.bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        CATransaction.commit()
    }

    /// The margin is not part of the menu: a press there must not land on it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return surface.frame.contains(local) ? super.hitTest(point) : nil
    }
}

struct CompletionPopoverLayout: Equatable {
    let breadcrumb: String
    let footer: String
    var maximumVisibleRows = 8
    var minimumWidth: CGFloat = 360
    var maximumWidth: CGFloat = 520
    var headerSymbol = "folder"
    var headerAccessibilityLabel: String? = nil
}

struct CommandPopoverLayout: Equatable {
    var maximumVisibleRows = 12
    var minimumWidth: CGFloat = 300
    var maximumWidth: CGFloat = 560
    /// A search field above the rows that filters them by title. The panel keeps
    /// its opening size while the list narrows.
    var searchable = false
}

enum ChoicePopoverLayout: Equatable {
    case intrinsic
    case completion(CompletionPopoverLayout)
    case commands(CommandPopoverLayout)
}

@MainActor
final class CompletionPopoverContentView: NSView, TokenThemed, AgentPageZoomScalable {
    static let headerHeight: CGFloat = 32
    static let footerHeight: CGFloat = 28

    /// WS5: the same two metrics at a page zoom. The `static let`s above are kept
    /// so callers outside a zoomed surface keep compiling; these are the same
    /// values scaled, and exact identities at 100%.
    static func headerHeight(zoom: AgentPageZoom) -> CGFloat { CGFloat(zoom.scaled(32)) }
    static func footerHeight(zoom: AgentPageZoom) -> CGFloat { CGFloat(zoom.scaled(28)) }

    let listView: ChoiceListView
    let scrollView = NSScrollView(frame: .zero)
    fileprivate let breadcrumbLabel = NSTextField(labelWithString: "")
    fileprivate let footerLabel = NSTextField(labelWithString: "")
    private let locationIcon = NSImageView(frame: .zero)
    private var breadcrumbText: String
    private let headerSeparator = NSView(frame: .zero)
    private let footerSeparator = NSView(frame: .zero)
    private var positionedInitialScroll = false
    /// WS5: the page zoom this panel draws at. A panel is not a subview of the
    /// tile, so the rung arrives through this initializer, not through the walk.
    private(set) var pageZoom: AgentPageZoom = .default

    init(listView: ChoiceListView, layout: CompletionPopoverLayout, zoom: AgentPageZoom = .default) {
        self.listView = listView
        self.breadcrumbText = layout.breadcrumb
        self.pageZoom = zoom
        super.init(frame: .zero)
        listView.applyPageZoom(zoom)
        wantsLayer = true
        layer?.applyCorner(.popover, zoom: pageZoom)
        layer?.masksToBounds = true

        breadcrumbLabel.lineBreakMode = .byTruncatingMiddle
        breadcrumbLabel.setAccessibilityLabel(layout.headerAccessibilityLabel ?? "Current folder: \(layout.breadcrumb)")

        // Use the same frozen symbol representation as result rows so the root
        // glyph has identical optical bounds instead of AppKit's baseline-heavy
        // live SF Symbol metrics.
        locationIcon.image = CanvasSymbolImage.image(named: layout.headerSymbol)
        locationIcon.imageScaling = .scaleProportionallyDown
        locationIcon.setAccessibilityElement(false)

        footerLabel.stringValue = layout.footer
        footerLabel.font = .token(.caption, zoom: pageZoom)
        footerLabel.alignment = .center
        footerLabel.lineBreakMode = .byTruncatingTail

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = listView

        for view in [headerSeparator, footerSeparator] { view.wantsLayer = true }
        addSubview(scrollView)
        addSubview(locationIcon)
        addSubview(breadcrumbLabel)
        addSubview(footerLabel)
        addSubview(headerSeparator)
        addSubview(footerSeparator)
        setAccessibilityRole(.group)
        setAccessibilityLabel("File suggestions")
        applyTokens()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        let hairline = LineWidth.hairline
        let headerHeight = Self.headerHeight(zoom: pageZoom)
        let footerHeight = Self.footerHeight(zoom: pageZoom)
        let footerInset = CGFloat(pageZoom.scaled(10))
        footerLabel.frame = NSRect(x: footerInset, y: 0, width: max(0, bounds.width - footerInset * 2), height: footerHeight)
        footerSeparator.frame = NSRect(x: 0, y: footerHeight, width: bounds.width, height: hairline)
        scrollView.frame = NSRect(
            x: 0,
            y: footerHeight,
            width: bounds.width,
            height: max(0, bounds.height - headerHeight - footerHeight)
        )
        headerSeparator.frame = NSRect(x: 0, y: bounds.height - headerHeight, width: bounds.width, height: hairline)
        let headerOriginY = bounds.height - headerHeight
        let headerCenterY = headerOriginY + headerHeight / 2
        let glyphSide = CGFloat(pageZoom.scaled(14))
        locationIcon.frame = NSRect(
            x: CGFloat(pageZoom.scaled(12)),
            y: floor(headerCenterY - glyphSide / 2),
            width: glyphSide,
            height: glyphSide
        )
        let breadcrumbHeight = ceil(breadcrumbLabel.intrinsicContentSize.height)
        let breadcrumbX = CGFloat(pageZoom.scaled(36))
        breadcrumbLabel.frame = NSRect(
            x: breadcrumbX,
            y: floor(headerCenterY - breadcrumbHeight / 2),
            width: max(0, bounds.width - breadcrumbX - CGFloat(pageZoom.scaled(12))),
            height: breadcrumbHeight
        )

        let documentHeight = listView.intrinsicContentSize.height
        listView.frame = NSRect(
            x: 0, y: 0,
            width: max(0, scrollView.contentSize.width),
            height: documentHeight
        )
        listView.layoutSubtreeIfNeeded()
        if !positionedInitialScroll {
            positionedInitialScroll = true
            listView.scrollFocusedRowToVisible()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTokens()
    }

    func applyTokens() {
        layer?.applyCorner(.popover, zoom: pageZoom)
        let theme = effectiveTokenTheme
        layer?.backgroundColor = SurfaceToken.overlay.color.cgColor(for: theme)
        layer?.borderWidth = ChoiceListView.panelBorderWidth
        layer?.borderColor = AgentLineRole.decorativeHairline.color.cgColor(for: theme)
        locationIcon.contentTintColor = TextToken.textSecondary.color.nsColor(for: theme)
        applyBreadcrumb(theme: theme)
        footerLabel.textColor = TextToken.textSecondary.color.nsColor(for: theme)
        let separator = AgentLineRole.decorativeHairline.color.cgColor(for: theme)
        headerSeparator.layer?.backgroundColor = separator
        footerSeparator.layer?.backgroundColor = separator
        listView.applyTokens()
    }

    /// The folder changed under an open picker: new breadcrumb, glyph and
    /// footer in place, and the list scrolled back to its top.
    func update(layout: CompletionPopoverLayout) {
        breadcrumbText = layout.breadcrumb
        breadcrumbLabel.setAccessibilityLabel(layout.headerAccessibilityLabel ?? "Current folder: \(layout.breadcrumb)")
        locationIcon.image = CanvasSymbolImage.image(named: layout.headerSymbol)
        footerLabel.stringValue = layout.footer
        positionedInitialScroll = false
        applyTokens()
        needsLayout = true
    }

    /// WS5: re-derive every zoom-owned metric from scratch, including the
    /// breadcrumb's own attributed fonts, and pass the rung to the embedded list.
    func applyPageZoom(_ zoom: AgentPageZoom) {
        pageZoom = zoom
        layer?.applyCorner(.popover, zoom: pageZoom)
        footerLabel.font = .token(.caption, zoom: pageZoom)
        listView.applyPageZoom(pageZoom)
        applyBreadcrumb(theme: effectiveTokenTheme)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private func applyBreadcrumb(theme: TokenTheme) {
        let segments = breadcrumbText.components(separatedBy: "  ›  ")
        let result = NSMutableAttributedString()
        let secondary = TextToken.textSecondary.color.nsColor(for: theme)
        let primary = TextToken.textPrimary.color.nsColor(for: theme)
        let breadcrumbSize = CGFloat(pageZoom.scaled(Double(NSFont.smallSystemFontSize)))
        let regular = NSFont.systemFont(ofSize: breadcrumbSize, weight: .medium)
        let current = NSFont.systemFont(ofSize: breadcrumbSize, weight: .semibold)
        for (index, segment) in segments.enumerated() {
            if index > 0 {
                result.append(NSAttributedString(
                    string: "  ›  ",
                    attributes: [.font: regular, .foregroundColor: secondary]
                ))
            }
            result.append(NSAttributedString(
                string: segment,
                attributes: [
                    .font: index == segments.count - 1 ? current : regular,
                    .foregroundColor: index == segments.count - 1 ? primary : secondary,
                ]
            ))
        }
        breadcrumbLabel.attributedStringValue = result
    }
}

@MainActor
final class CommandPopoverContentView: NSView, TokenThemed, AgentPageZoomScalable, NSTextFieldDelegate {
    let listView: ChoiceListView
    let scrollView = NSScrollView(frame: .zero)
    /// WS5: the page zoom this panel draws at, delivered through the initializer
    /// because a panel is not a subview of the tile.
    private(set) var pageZoom: AgentPageZoom = .default

    private(set) var searchField: NSTextField?
    private let searchIcon = NSImageView(frame: .zero)
    private var noMatchesLabel: NSTextField?
    private var needsInitialScroll = true
    static func searchHeight(zoom: AgentPageZoom) -> CGFloat { CGFloat(zoom.scaled(36)) }

    init(listView: ChoiceListView, zoom: AgentPageZoom = .default, searchable: Bool = false) {
        self.listView = listView
        self.pageZoom = zoom
        super.init(frame: .zero)
        listView.applyPageZoom(zoom)
        wantsLayer = true
        layer?.applyCorner(.popover, zoom: pageZoom)
        layer?.masksToBounds = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = listView
        addSubview(scrollView)
        if searchable {
            let field = NSTextField(frame: .zero)
            field.cell = InsetTextFieldCell()
            field.isEditable = true
            field.isSelectable = true
            field.isBordered = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.wantsLayer = true
            field.font = .token(.body, zoom: zoom)
            field.placeholderString = "Search"
            field.delegate = self
            field.setAccessibilityLabel("Search choices")
            searchIcon.image = CanvasSymbolImage.image(named: "magnifyingglass")
            searchIcon.imageScaling = .scaleProportionallyDown
            searchIcon.setAccessibilityElement(false)
            addSubview(field)
            addSubview(searchIcon)
            searchField = field
            let message = NSTextField(labelWithString: "No matches")
            message.font = .token(.body, zoom: zoom)
            message.isHidden = true
            addSubview(message)
            noMatchesLabel = message
        }
        setAccessibilityRole(.group)
        setAccessibilityLabel("Commands")
        applyTokens()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        var viewport = bounds
        if let searchField {
            let header = Self.searchHeight(zoom: pageZoom)
            let inset = ChoiceListView.verticalPadding(zoom: pageZoom)
            let glyph = CGFloat(pageZoom.scaled(14))
            let fieldHeight = CGFloat(pageZoom.scaled(26))
            let pad = CGFloat(pageZoom.scaled(8))
            let headerCenterY = bounds.height - header / 2
            searchField.frame = NSRect(x: inset, y: headerCenterY - fieldHeight / 2,
                                       width: max(0, bounds.width - 2 * inset), height: fieldHeight)
            let cell = searchField.cell as? InsetTextFieldCell
            cell?.leadingInset = pad + glyph + CGFloat(pageZoom.scaled(6))
            cell?.trailingInset = pad
            let iconX = userInterfaceLayoutDirection == .rightToLeft
                ? searchField.frame.maxX - pad - glyph : inset + pad
            searchIcon.frame = NSRect(x: iconX, y: headerCenterY - glyph / 2, width: glyph, height: glyph)
            viewport.size.height = max(0, bounds.height - header)
            let messageHeight = listView.layoutRowHeight
            noMatchesLabel?.frame = NSRect(x: inset + pad, y: viewport.maxY - messageHeight,
                                           width: max(0, bounds.width - 2 * (inset + pad)), height: messageHeight)
        }
        if scrollView.frame != viewport { scrollView.frame = viewport }
        let contentHeight = listView.intrinsicContentSize.height
        let documentHeight = searchField == nil ? contentHeight : max(contentHeight, scrollView.contentSize.height)
        let document = NSRect(x: 0, y: 0, width: max(0, scrollView.contentSize.width), height: documentHeight)
        if listView.frame != document { listView.frame = document }
        if needsInitialScroll || searchField == nil {
            needsInitialScroll = false
            listView.scrollFocusedRowToVisible()
        }
        listView.layoutSubtreeIfNeeded()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTokens()
    }

    /// WS5: re-derive every zoom-owned metric from scratch and pass the rung to
    /// the embedded list.
    func applyPageZoom(_ zoom: AgentPageZoom) {
        pageZoom = zoom
        layer?.applyCorner(.popover, zoom: pageZoom)
        searchField?.font = .token(.body, zoom: zoom)
        noMatchesLabel?.font = .token(.body, zoom: zoom)
        listView.applyPageZoom(pageZoom)
        applyTokens()
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    func applyTokens() {
        layer?.applyCorner(.popover, zoom: pageZoom)
        let theme = effectiveTokenTheme
        layer?.backgroundColor = SurfaceToken.overlay.color.cgColor(for: theme)
        layer?.borderWidth = ChoiceListView.panelBorderWidth
        layer?.borderColor = AgentLineRole.decorativeHairline.color.cgColor(for: theme)
        searchField?.textColor = TextToken.textPrimary.color.nsColor(for: theme)
        searchField?.layer?.applyCorner(.card, zoom: pageZoom)
        searchField?.layer?.backgroundColor = AgentSurfaceRole.composer.color.cgColor(for: theme)
        searchIcon.contentTintColor = TextToken.textSecondary.color.nsColor(for: theme)
        noMatchesLabel?.textColor = TextToken.textSecondary.color.nsColor(for: theme)
        listView.applyTokens()
    }

    /// Type to filter; the arrows, Return and Escape still drive the list.
    func controlTextDidChange(_ obj: Notification) {
        guard listView.filter(searchField?.stringValue ?? "") else { return }
        noMatchesLabel?.isHidden = !listView.items.isEmpty
        needsInitialScroll = true
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveUp(_:)): listView.perform(.previous)
        case #selector(NSResponder.moveDown(_:)): listView.perform(.next)
        case #selector(NSResponder.insertNewline(_:)): listView.perform(.accept)
        case #selector(NSResponder.cancelOperation(_:)): listView.perform(.cancel)
        default: return false
        }
        return true
    }
}

/// A cascade's panels share dismissal while retaining independent list focus.
/// Ordinary choice panels never join a group and retain their existing lifecycle.
@MainActor
final class ChoicePopoverGroup {
    private final class Member {
        weak var controller: ChoicePopoverController?
        init(_ controller: ChoicePopoverController) { self.controller = controller }
    }
    private var members: [Member] = []
    var onDismiss: (() -> Void)?
    private var dismissing = false

    fileprivate func add(_ controller: ChoicePopoverController) {
        members.removeAll { $0.controller == nil || $0.controller === controller }
        members.append(Member(controller))
    }
    fileprivate func remove(_ controller: ChoicePopoverController) {
        members.removeAll { $0.controller == nil || $0.controller === controller }
    }
    func contains(window: NSWindow?) -> Bool {
        guard let window else { return false }
        return members.contains { $0.controller?.panel === window }
    }

    fileprivate func consumesAnchorClick(_ event: NSEvent, originatingWindow: NSWindow?) -> Bool {
        members.contains { $0.controller?.isClosingAnchorClick(event, originatingWindow: originatingWindow) == true }
    }

    func dismiss() {
        guard !dismissing else { return }
        dismissing = true
        // Children close first so the root restores the original focus last.
        let presented = members.reversed().compactMap { $0.controller }
        presented.forEach { $0.dismiss() }
        onDismiss?()
        dismissing = false
    }
}

/// Owns the anchored panel and all dismissal observers. Closures capture the
/// controller weakly so presenting a choice never extends a tile's lifetime.
@MainActor
final class ChoicePopoverController {
    private(set) var panel: NSPanel?
    private(set) var listView: ChoiceListView?
    /// The visible menu surface inside `panel` (the panel itself is larger by
    /// `ChoicePanelShadowView.margin` on every side, which holds the shadow).
    private(set) weak var surfaceView: NSView?

    /// Canvas chrome a menu must never cover: the floating toolbar registers its
    /// bar here when it is installed. Weak, so a removed toolbar stops counting.
    private static let obstacleViews = NSHashTable<NSView>.weakObjects()

    static func registerObstacle(_ view: NSView) { obstacleViews.add(view) }

    /// The screen frames of the registered obstacles that are on screen in
    /// `window`. A bar in another window, or a hidden one, is not in the way.
    static func obstacleScreenFrames(in window: NSWindow) -> [NSRect] {
        obstacleViews.allObjects.compactMap { view in
            guard view.window === window, !view.isHiddenOrHasHiddenAncestor else { return nil }
            return window.convertToScreen(view.convert(view.bounds, to: nil))
        }
    }

    /// The menu surface in screen coordinates, without the shadow margin.
    var surfaceFrame: NSRect? {
        panel.map { $0.frame.insetBy(dx: ChoicePanelShadowView.margin, dy: ChoicePanelShadowView.margin) }
    }
    private(set) var lastAccessibilityAnnouncementForQA: String?
    private weak var completionContentView: CompletionPopoverContentView?

    private weak var anchorView: NSView?
    private weak var focusReturnView: NSView?
    private weak var parentWindow: NSWindow?
    private var anchorWasPostingFrameChanges: Bool?
    // AppKit monitor/observer tokens are main-thread resources but are not marked
    // Sendable. `nonisolated(unsafe)` lets nonisolated deinit remove them; every
    // read/write elsewhere remains confined to this @MainActor type.
    nonisolated(unsafe) private var localMonitor: Any?
    nonisolated(unsafe) private var globalMonitor: Any?
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    private var anchorWindowObservation: NSKeyValueObservation?
    private var cancellationHandler: (() -> Void)?
    /// Presentation ended, whether by selection, cancellation, or owner teardown.
    private var closeHandler: (() -> Void)?
    /// Where an intrinsic panel of a given content size goes, kept from `present`
    /// so a checklist that grows or shrinks while open stays on its anchor.
    private var reframeIntrinsicPanel: ((NSSize) -> NSRect)?

    /// WS5: the page zoom the presented surface draws at.
    ///
    /// A panel is NOT a subview of the tile, so `AgentPageZoomScaling.apply`
    /// can never reach it. The anchoring view — which the walk DOES reach —
    /// forwards its rung here before presenting.
    var pageZoom: AgentPageZoom = .default

    var isPresented: Bool { panel?.isVisible == true }
    /// Optional owner veto, asked before a selection dismisses the panel.
    var acceptsSelection: ((ChoiceItem) -> Bool)?
    /// How the panel appears, resizes and leaves. `.composer` is the shared
    /// composer layer (`ComposerPopoverMotion`); every other menu keeps `.none`.
    var motion: ChoicePopoverMotion = .none
    /// The current owner's selection handler. `refresh` swaps it so a list
    /// updated in place answers for the new query, not the one it opened on.
    private var selectionHandler: ((ChoiceItem) -> Void)?
    /// Refits an open `.commands` panel to its list: the panel frame for the
    /// list's current content, from the region and anchor `present` resolved.
    private var refitCommandsPanel: ((ChoiceListView, NSRect) -> NSRect)?
    /// The `.completion` layout on screen, which an in-place refresh replaces.
    private var currentCompletionLayout: CompletionPopoverLayout?
    /// Toggle triggers consume their closing click before it can reopen the menu.
    var dismissesOnAnchorClick = false
    /// Arrive and leave with `ChoicePanelMotion` (fade, slight blur, short rise)
    /// instead of appearing and vanishing. Off by default: a popover opts in.
    var animatesPresentation = false
    /// Which way the open panel arrived, so it leaves back toward its anchor.
    private var presentedBelowAnchor = false
    /// A panel still playing its exit. It is no longer this controller's: it
    /// takes no clicks and is ordered out when the exit ends.
    private(set) var qaLeavingPanel: NSPanel?
    private var leavingRemoval: DispatchWorkItem?
    /// Optional ownership group for a cascading menu. Assign before presenting.
    var cascadeGroup: ChoicePopoverGroup?
    /// Why the panel last closed ITSELF, cleared on each present: a check can
    /// then tell the window or app losing focus (outside its control) from a
    /// close the owner caused.
    private(set) var qaLastSelfDismissal: String?

    deinit {
        // This controller is created, retained, and released only by MainActor
        // views. Swift deinitializers are nonisolated, so state the invariant while
        // synchronously restoring the anchor and detaching any visible child panel.
        MainActor.assumeIsolated { dismiss() }
    }

    func present(
        items: [ChoiceItem],
        selectedID: String?,
        presentation: ChoiceListPresentation = .choices,
        layout: ChoicePopoverLayout = .intrinsic,
        anchor: NSRect,
        relativeTo view: NSView,
        placementFrame: NSRect? = nil,
        takesFocus: Bool = true,
        submenu: Bool = false,
        accessibilityLabel customAccessibilityLabel: String? = nil,
        onSelection: @escaping (ChoiceItem) -> Void,
        focusReturnView: NSView? = nil,
        onDismiss: (() -> Void)? = nil,
        onClose: (() -> Void)? = nil,
        onAccessory: ((ChoiceItem, String) -> Void)? = nil,
        onFocusChange: ((String?) -> Void)? = nil,
        art: ChoiceListArt? = nil
    ) {
        dismiss()
        finishLeaving()
        qaLastSelfDismissal = nil
        lastAccessibilityAnnouncementForQA = nil
        guard !items.isEmpty else { return }
        // Build the production choice list before asking AppKit for a window. QA
        // probes can exercise the exact rendered contents while the host window is
        // not yet attached; a missing panel must not make that seam vacuous.
        let list = ChoiceListView(
            items: items,
            selectedID: selectedID,
            presentation: presentation,
            chrome: layout == .intrinsic ? .standalone : .embedded,
            virtualizesRows: layout != .intrinsic,
            art: art
        )
        list.applyPageZoom(pageZoom)
        listView = list
        list.reloadArt()
        guard let window = view.window else { return }

        // A parked check fixture lays out against itself. A fallback to a real
        // display would separate the panel from its anchor.
        let parkedForCheck = CheckFocusGuard.isInstalled
            && !NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) })
        let fallbackFrame = window.screen?.visibleFrame ?? placementFrame ?? NSScreen.main?.visibleFrame ?? window.frame
        #if ARRAY_FILM
        // A film window can have a small corner on a display. Keep its panel
        // in the film frame even though AppKit assigns the window a screen.
        let screenFrame = FilmScene.isRequested || parkedForCheck ? window.frame : fallbackFrame
        #else
        let screenFrame = parkedForCheck ? window.frame : fallbackFrame
        #endif
        let requestedFrame = placementFrame.map { $0.intersection(screenFrame) }
        let visibleFrame: NSRect
        if let requestedFrame, !requestedFrame.isNull, !requestedFrame.isEmpty {
            visibleFrame = requestedFrame
        } else {
            visibleFrame = screenFrame
        }
        let windowAnchor = view.convert(anchor, to: nil)
        let screenAnchor = window.convertToScreen(windowAnchor)
        // Only a menu confined to a canvas viewport (`placementFrame`) steers
        // around canvas chrome. A screen-wide menu — a composer picker, a
        // sidebar row menu — keeps its own placement: the toolbar is not in its
        // way, and cutting the screen around it would move menus nowhere near it.
        let obstacles = placementFrame == nil ? [] : Self.obstacleScreenFrames(in: window)
        let contentView: NSView
        let contentSize: NSSize
        let placementFrame: NSRect
        switch layout {
        case .intrinsic:
            contentView = list
            contentSize = list.intrinsicContentSize
            placementFrame = visibleFrame
        case .completion(let configuration):
            let safeFrame = Self.region(visibleFrame.insetBy(dx: 8, dy: 8), clearOf: obstacles, zoom: pageZoom)
            let container = CompletionPopoverContentView(
                listView: list, layout: configuration, zoom: pageZoom)
            completionContentView = container
            contentView = container
            contentSize = Self.completionContentSize(
                list: list,
                configuration: configuration,
                screenAnchor: screenAnchor,
                visibleFrame: safeFrame,
                zoom: pageZoom
            )
            container.frame = NSRect(origin: .zero, size: contentSize)
            container.layoutSubtreeIfNeeded()
            placementFrame = safeFrame
            currentCompletionLayout = configuration
            let refitZoom = pageZoom
            let prefersAbove = motion == .composer
            let refitRegion = Self.region(safeFrame, clearOf: obstacles, zoom: refitZoom)
            refitCommandsPanel = { [weak self, weak view] list, anchor in
                guard let view, let window = view.window else { return .zero }
                let screenAnchor = window.convertToScreen(view.convert(anchor, to: nil))
                let size = Self.completionContentSize(
                    list: list, configuration: self?.currentCompletionLayout ?? configuration,
                    screenAnchor: screenAnchor, visibleFrame: safeFrame, zoom: refitZoom)
                return Self.panelFrame(
                    contentSize: size, anchor: anchor, relativeTo: view,
                    visibleFrame: refitRegion, zoom: refitZoom, prefersAbove: prefersAbove)
            }
        case .commands(let configuration):
            let safeFrame = Self.region(visibleFrame.insetBy(dx: 8, dy: 8), clearOf: obstacles, zoom: pageZoom)
            let container = CommandPopoverContentView(listView: list, zoom: pageZoom, searchable: configuration.searchable)
            if motion == .composer {
                let refitZoom = pageZoom
                let refitRegion = Self.region(safeFrame, clearOf: obstacles, zoom: refitZoom)
                // The side the menu opened on, decided once below (`opensAbove`): a
                // list that shrinks while typing must not flip under the composer.
                var opensAbove: Bool?
                refitCommandsPanel = { [weak view] list, anchor in
                    guard let view, let window = view.window else { return .zero }
                    let size = Self.commandContentSize(
                        list: list, configuration: configuration, visibleFrame: safeFrame, zoom: refitZoom,
                        screenAnchor: window.convertToScreen(view.convert(anchor, to: nil)),
                        side: opensAbove)
                    var frame = Self.panelFrame(
                        contentSize: size, anchor: anchor, relativeTo: view,
                        visibleFrame: refitRegion, zoom: refitZoom, prefersAbove: true)
                    let screenAnchor = window.convertToScreen(view.convert(anchor, to: nil))
                    let above = frame.minY >= screenAnchor.midY
                    if let opensAbove, opensAbove != above {
                        let gap = CGFloat(refitZoom.scaled(Space.s))
                        frame.origin.y = opensAbove ? screenAnchor.maxY + gap : screenAnchor.minY - size.height - gap
                        frame.origin.y = min(max(frame.origin.y, refitRegion.minY),
                                             max(refitRegion.minY, refitRegion.maxY - size.height))
                    } else if opensAbove == nil {
                        opensAbove = above
                    }
                    return frame
                }
                _ = refitCommandsPanel?(list, anchor)
            }
            contentView = container
            contentSize = Self.commandContentSize(
                list: list,
                configuration: configuration,
                visibleFrame: safeFrame,
                zoom: pageZoom,
                screenAnchor: motion == .composer ? screenAnchor : nil
            )
            container.frame = NSRect(origin: .zero, size: contentSize)
            container.layoutSubtreeIfNeeded()
            placementFrame = safeFrame
        }
        let panel = ChoicePanel(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.appearance = window.effectiveAppearance
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // See `ChoicePanelShadowView`: the server's shadow brings a rim with it.
        panel.hasShadow = false
        panel.level = .popUpMenu
        panel.collectionBehavior = [.transient, .moveToActiveSpace]
        let chrome = ChoicePanelShadowView(surface: contentView)
        panel.contentView = chrome
        let margin = ChoicePanelShadowView.margin
        let region = Self.region(placementFrame, clearOf: obstacles, zoom: pageZoom)
        let zoom = pageZoom
        let composerCommands: Bool
        switch layout {
        case .commands, .completion: composerCommands = motion == .composer
        case .intrinsic: composerCommands = false
        }
        panel.setFrame(Self.panelFrame(
            contentSize: contentSize,
            anchor: anchor,
            relativeTo: view,
            visibleFrame: region,
            zoom: zoom, submenu: submenu, prefersAbove: composerCommands
        ).insetBy(dx: -margin, dy: -margin), display: false)
        // An anchor given as the view's whole bounds follows the view: a trigger
        // whose label grows on a toggle re-anchors rather than pointing at the
        // rect it used to be.
        let tracksBounds = anchor == view.bounds
        reframeIntrinsicPanel = layout == .intrinsic ? { [weak view] size in
            guard let view else { return .zero }
            return Self.panelFrame(contentSize: size, anchor: tracksBounds ? view.bounds : anchor,
                                   relativeTo: view, visibleFrame: region, zoom: zoom, submenu: submenu)
        } : nil
        chrome.layoutSubtreeIfNeeded()

        self.panel = panel
        cascadeGroup?.add(self)
        surfaceView = contentView
        listView = list
        anchorView = view
        self.focusReturnView = focusReturnView
        cancellationHandler = onDismiss
        closeHandler = onClose
        parentWindow = window
        let defaultAccessibilityLabel: String
        switch layout {
        case .intrinsic: defaultAccessibilityLabel = "Agent actions"
        case .completion: defaultAccessibilityLabel = "File suggestions"
        case .commands: defaultAccessibilityLabel = "Commands"
        }
        let accessibilityLabel = customAccessibilityLabel ?? defaultAccessibilityLabel
        if customAccessibilityLabel != nil { contentView.setAccessibilityLabel(accessibilityLabel) }
        list.setAccessibilityLabel(accessibilityLabel)
        panel.setAccessibilityLabel(accessibilityLabel)
        anchorWasPostingFrameChanges = view.postsFrameChangedNotifications

        selectionHandler = onSelection
        list.onSelection = { [weak self] item in
            // A row the owner no longer accepts (a stale click while new rows
            // load) is refused before anything closes: the menu stays open.
            if let accepts = self?.acceptsSelection, !accepts(item) { return }
            // A checkbox reports and stays: the owner answers with `update(items:)`.
            let handler = self?.selectionHandler
            if !item.keepsOpen { self?.dismiss() }
            handler?(item)
        }
        list.onAccessory = onAccessory
        list.onFocusChange = onFocusChange
        list.onDismiss = { [weak self] in self?.dismissAsCancellation() }

        window.addChildWindow(panel, ordered: .above)
        installDismissalObservers(for: window, anchor: view, takesFocus: takesFocus)
        // A check that uses on-display geometry leaves its panel transparent
        // under CheckFocusGuard. Only animate check panels parked off-display.
        if motion == .composer,
           !CheckFocusGuard.isInstalled || !NSScreen.screens.contains(where: { $0.frame.intersects(panel.frame) }) {
            ComposerPopoverMotion.animateOpen(
                panel: panel, surface: chrome, placedBelow: panel.frame.midY < screenAnchor.midY)
        }
        panel.orderFront(nil)
        if animatesPresentation {
            // A list below its trigger drops down from it; one above rises.
            presentedBelowAnchor = panel.frame.midY < screenAnchor.midY
            ChoicePanelMotion.enter(chrome, descends: presentedBelowAnchor)
        }
        if takesFocus {
            panel.makeKey()
            panel.makeFirstResponder((contentView as? CommandPopoverContentView)?.searchField ?? list)
        }
        let announcement = customAccessibilityLabel.map { "\($0) menu" } ?? {
            switch layout {
            case .intrinsic: return "Agent actions menu"
            case .completion: return "File suggestions"
            case .commands: return "Commands"
            }
        }()
        // Keep the observable value on the same path as the real VoiceOver post;
        // checks do not claim an announcement merely because a label exists.
        lastAccessibilityAnnouncementForQA = announcement
        NSAccessibility.post(
            element: list,
            notification: .announcementRequested,
            userInfo: [.announcement: announcement])
    }

    /// A popover that is not a list: the share popover. Same panel, shadow,
    /// placement and dismissal as a menu. A ChoiceButton inside it opens its
    /// own panel as a child of this one, and that child's focus and clicks
    /// count as this popover's own rather than as leaving it.
    func presentContent(
        _ content: NSView,
        size: NSSize,
        anchor: NSRect,
        relativeTo view: NSView,
        placementFrame: NSRect? = nil,
        takesFocus: Bool = true,
        initialFirstResponder: NSView? = nil,
        accessibilityLabel: String,
        focusReturnView: NSView? = nil,
        onClose: (() -> Void)? = nil
    ) {
        dismiss()
        finishLeaving()
        qaLastSelfDismissal = nil
        lastAccessibilityAnnouncementForQA = nil
        guard let window = view.window else { return }
        let screenFrame = window.screen?.visibleFrame ?? placementFrame ?? NSScreen.main?.visibleFrame ?? window.frame
        let requested = placementFrame.map { $0.intersection(screenFrame) }
        let visibleFrame = requested.flatMap { $0.isNull || $0.isEmpty ? nil : $0 } ?? screenFrame
        let obstacles = placementFrame == nil ? [] : Self.obstacleScreenFrames(in: window)
        let region = Self.region(visibleFrame.insetBy(dx: 8, dy: 8), clearOf: obstacles, zoom: pageZoom)
        content.frame = NSRect(origin: .zero, size: size)
        let panel = ChoicePanel(contentRect: NSRect(origin: .zero, size: size),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.appearance = window.effectiveAppearance
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .popUpMenu
        panel.collectionBehavior = [.transient, .moveToActiveSpace]
        let chrome = ChoicePanelShadowView(surface: content)
        panel.contentView = chrome
        let margin = ChoicePanelShadowView.margin
        let zoom = pageZoom
        panel.setFrame(Self.panelFrame(contentSize: size, anchor: anchor, relativeTo: view, visibleFrame: region, zoom: zoom)
            .insetBy(dx: -margin, dy: -margin), display: false)
        reframeIntrinsicPanel = { [weak view] size in
            guard let view else { return .zero }
            return Self.panelFrame(contentSize: size, anchor: anchor, relativeTo: view, visibleFrame: region, zoom: zoom)
        }
        chrome.layoutSubtreeIfNeeded()
        self.panel = panel
        hostsContent = true
        surfaceView = content
        anchorView = view
        self.focusReturnView = focusReturnView
        cancellationHandler = nil
        closeHandler = onClose
        parentWindow = window
        anchorWasPostingFrameChanges = view.postsFrameChangedNotifications
        content.setAccessibilityLabel(accessibilityLabel)
        panel.setAccessibilityLabel(accessibilityLabel)
        window.addChildWindow(panel, ordered: .above)
        installDismissalObservers(for: window, anchor: view, takesFocus: takesFocus)
        panel.orderFront(nil)
        if animatesPresentation {
            let screenAnchor = window.convertToScreen(view.convert(anchor, to: nil))
            presentedBelowAnchor = panel.frame.midY < screenAnchor.midY
            ChoicePanelMotion.enter(chrome, descends: presentedBelowAnchor)
        }
        if takesFocus {
            panel.makeKey()
            panel.makeFirstResponder(initialFirstResponder ?? content)
        }
        lastAccessibilityAnnouncementForQA = accessibilityLabel
        NSAccessibility.post(element: content, notification: .announcementRequested,
                             userInfo: [.announcement: accessibilityLabel])
    }

    /// The hosted content changed height: keep the panel on its anchor.
    func resizeContent(to size: NSSize) {
        guard isPresented, hostsContent, let panel, let reframeIntrinsicPanel else { return }
        let margin = ChoicePanelShadowView.margin
        let frame = reframeIntrinsicPanel(size).insetBy(dx: -margin, dy: -margin)
        guard frame != panel.frame else { return }
        surfaceView?.setFrameSize(size)
        panel.setFrame(frame, display: true)
        panel.contentView?.layoutSubtreeIfNeeded()
    }

    /// True while a hosted content popover is showing: its child panels belong
    /// to it.
    private var hostsContent = false

    private func ownsChildWindow(_ candidate: NSWindow?) -> Bool {
        guard hostsContent, let panel else { return false }
        var window = candidate
        while let current = window {
            if current === panel { return true }
            window = current.parent
        }
        return false
    }

    /// Return keyboard navigation to this level after closing a child.
    func focus() {
        guard let panel, let listView else { return }
        panel.makeKey()
        panel.makeFirstResponder(listView)
    }

    /// Passive completion panels keep the editor first responder and forward its
    /// unmodified navigation commands through the same enabled-row selection path.
    @discardableResult
    func perform(_ command: ChoiceListCommand) -> Bool {
        guard isPresented, let listView else { return false }
        listView.perform(command)
        return true
    }

    /// New items for the list that is showing — a checklist after a toggle. The
    /// panel resizes about its anchor; a closed controller ignores this.
    func update(items: [ChoiceItem]) {
        guard isPresented, let listView else { return }
        listView.replace(items: items)
        reframeToContent()
    }

    /// New rows for an open `.commands` panel — the slash menu filtering as
    /// the user types. The list, its focus (back on the first enabled row: a
    /// new query has a new best match) and the selection handler change NOW;
    /// only the panel's height eases toward the new content. Returns false
    /// when nothing suitable is open, and the owner presents instead.
    @discardableResult
    func refresh(
        items: [ChoiceItem],
        completionLayout: CompletionPopoverLayout? = nil,
        anchor: NSRect,
        refocusFirst: Bool = true,
        accepts: ((ChoiceItem) -> Bool)? = nil,
        onSelection: @escaping (ChoiceItem) -> Void
    ) -> Bool {
        guard isPresented, !items.isEmpty, let panel, let listView,
              let refitCommandsPanel,
              // A commands panel takes no completion layout, a file picker needs one.
              (completionLayout == nil) == (completionContentView == nil) else { return false }
        if let completionLayout {
            currentCompletionLayout = completionLayout
            completionContentView?.update(layout: completionLayout)
        }
        listView.replace(items: items, refocusFirst: refocusFirst)
        selectionHandler = onSelection
        acceptsSelection = accepts
        listView.invalidateIntrinsicContentSize()
        let margin = ChoicePanelShadowView.margin
        let frame = refitCommandsPanel(listView, anchor).insetBy(dx: -margin, dy: -margin)
        if frame != panel.frame {
            if motion == .composer {
                ComposerPopoverMotion.setFrame(frame, of: panel)
            } else {
                panel.setFrame(frame, display: true)
            }
        }
        panel.contentView?.needsLayout = true
        listView.scrollFocusedRowToVisible()
        return true
    }

    private var reframeScheduled = false

    private func scheduleReframe() {
        guard !reframeScheduled else { return }
        reframeScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.reframeScheduled = false
            self?.reframeToContent()
        }
    }

    private func reframeToContent() {
        guard isPresented, let listView, let panel, let reframeIntrinsicPanel else { return }
        let margin = ChoicePanelShadowView.margin
        var frame = reframeIntrinsicPanel(listView.intrinsicContentSize).insetBy(dx: -margin, dy: -margin)
        // An open checklist keeps the edge it opened at: its trigger's label grows
        // and shrinks a few points with every toggle, and a menu that shuffled
        // sideways under the pointer would be chasing it.
        if listView.presentation == .checklist,
           let screen = panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame,
           panel.frame.minX + frame.width - margin <= screen.maxX {
            frame.origin.x = panel.frame.minX
        }
        guard frame != panel.frame else { return }
        panel.setFrame(frame, display: true)
        panel.contentView?.layoutSubtreeIfNeeded()
    }

    func dismiss() {
        cascadeGroup?.remove(self)
        let onClose = closeHandler
        closeHandler = nil
        reframeIntrinsicPanel = nil
        refitCommandsPanel = nil
        currentCompletionLayout = nil
        selectionHandler = nil
        acceptsSelection = nil
        removeDismissalObservers()
        if let panel {
            if motion == .composer {
                ComposerPopoverMotion.animateClose(panel: panel, parent: parentWindow)
            } else if animatesPresentation, let chrome = panel.contentView, ChoicePanelMotion.shouldAnimate {
                // The controller lets go now; the panel plays its exit and is
                // ordered out after it, taking no clicks meanwhile.
                finishLeaving()
                panel.ignoresMouseEvents = true
                let parent = parentWindow
                // The controller has let go, so keys must reach the window the
                // menu came from now, not 120 ms later when the panel orders out:
                // a Tab or Return typed during the exit went to the dying panel.
                (panel as? ChoicePanel)?.isLeaving = true
                if panel.isKeyWindow, let parent, parent.canBecomeKey { parent.makeKey() }
                qaLeavingPanel = panel
                let removal = DispatchWorkItem { [weak self, weak parent] in
                    parent?.removeChildWindow(panel)
                    panel.orderOut(nil)
                    if self?.qaLeavingPanel === panel { self?.qaLeavingPanel = nil; self?.leavingRemoval = nil }
                }
                leavingRemoval = removal
                ChoicePanelMotion.leave(chrome, descends: presentedBelowAnchor)
                DispatchQueue.main.asyncAfter(deadline: .now() + ChoicePanelMotion.leaveDuration, execute: removal)
            } else {
                parentWindow?.removeChildWindow(panel)
                panel.orderOut(nil)
            }
        }
        let returnView = focusReturnView
        let window = parentWindow
        panel = nil
        hostsContent = false
        listView = nil
        surfaceView = nil
        completionContentView = nil
        anchorView = nil
        focusReturnView = nil
        parentWindow = nil
        cancellationHandler = nil
        if let returnView, let window, returnView.window === window {
            window.makeFirstResponder(returnView)
        }
        onClose?()
    }

    /// Ends a previous panel's exit at once: a reopen never stacks on a fade.
    private func finishLeaving() {
        guard let work = leavingRemoval else { return }
        leavingRemoval = nil
        work.cancel()
        work.perform()
        qaLeavingPanel = nil
    }

    private func dismissItself(_ reason: String) {
        if isPresented { qaLastSelfDismissal = reason }
        if let cascadeGroup { cascadeGroup.dismiss() } else { dismissAsCancellation() }
    }

    private func dismissAsCancellation() {
        let handler = cancellationHandler
        dismiss()
        handler?()
    }

    /// `frame` less every obstacle in it: for each obstacle (grown by the menu
    /// gap) that cuts the frame, keep the largest of the four bands either side
    /// of it. The floating toolbar rests on one canvas edge, so this keeps the
    /// whole menu on the open side of the bar rather than nudging it off one
    /// corner. A frame no obstacle touches is returned unchanged.
    static func region(_ frame: NSRect, clearOf obstacles: [NSRect], zoom: AgentPageZoom = .default) -> NSRect {
        var region = frame
        let gap = CGFloat(zoom.scaled(Space.s))
        for obstacle in obstacles {
            let cut = obstacle.insetBy(dx: -gap, dy: -gap).intersection(region)
            guard !cut.isNull, !cut.isEmpty else { continue }
            let bands = [
                NSRect(x: region.minX, y: region.minY, width: region.width, height: cut.minY - region.minY),
                NSRect(x: region.minX, y: cut.maxY, width: region.width, height: region.maxY - cut.maxY),
                NSRect(x: region.minX, y: region.minY, width: cut.minX - region.minX, height: region.height),
                NSRect(x: cut.maxX, y: region.minY, width: region.maxX - cut.maxX, height: region.height),
            ].filter { $0.width > 0 && $0.height > 0 }
            guard let largest = bands.max(by: { $0.width * $0.height < $1.width * $1.height }) else { continue }
            region = largest
        }
        return region
    }

    /// Places below when it fits, otherwise above, then clamps both axes to the
    /// screen's visible frame. Inputs and output are screen coordinates.
    static func panelFrame(
        contentSize: NSSize,
        anchor: NSRect,
        relativeTo view: NSView,
        visibleFrame: NSRect,
        zoom: AgentPageZoom = .default,
        submenu: Bool = false,
        prefersAbove: Bool = false
    ) -> NSRect {
        guard let window = view.window else { return NSRect(origin: .zero, size: contentSize) }
        let windowAnchor = view.convert(anchor, to: nil)
        let screenAnchor = window.convertToScreen(windowAnchor)
        let gap = CGFloat(zoom.scaled(Space.s))
        if submenu {
            let right = screenAnchor.maxX + 2
            let left = screenAnchor.minX - contentSize.width - 2
            let x = right + contentSize.width <= visibleFrame.maxX ? right : left
            let y = screenAnchor.maxY + ChoiceListView.verticalPadding(zoom: zoom) - contentSize.height
            return NSRect(x: min(max(x, visibleFrame.minX), max(visibleFrame.minX, visibleFrame.maxX - contentSize.width)),
                          y: min(max(y, visibleFrame.minY), max(visibleFrame.minY, visibleFrame.maxY - contentSize.height)),
                          width: contentSize.width, height: contentSize.height)
        }
        let roomBelow = screenAnchor.minY - visibleFrame.minY
        let roomAbove = visibleFrame.maxY - screenAnchor.maxY
        // A composer surface rises out of the composer: above unless it cannot fit.
        let placeBelow = prefersAbove
            ? !(roomAbove >= contentSize.height + gap || roomAbove >= roomBelow)
            : roomBelow >= contentSize.height + gap || roomBelow >= roomAbove
        var origin = NSPoint(
            x: screenAnchor.minX,
            y: placeBelow ? screenAnchor.minY - contentSize.height - gap : screenAnchor.maxY + gap
        )
        origin.x = min(max(origin.x, visibleFrame.minX), max(visibleFrame.minX, visibleFrame.maxX - contentSize.width))
        origin.y = min(max(origin.y, visibleFrame.minY), max(visibleFrame.minY, visibleFrame.maxY - contentSize.height))
        return NSRect(origin: origin, size: contentSize)
    }

    private static func completionContentSize(
        list: ChoiceListView,
        configuration: CompletionPopoverLayout,
        screenAnchor: NSRect,
        visibleFrame: NSRect,
        zoom: AgentPageZoom = .default
    ) -> NSSize {
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.token(.caption, zoom: zoom)]
        let padding = CGFloat(zoom.scaled(24))
        let breadcrumbWidth = ceil((configuration.breadcrumb as NSString).size(withAttributes: attributes).width) + padding
        let footerWidth = ceil((configuration.footer as NSString).size(withAttributes: attributes).width) + padding
        let availableWidth = max(1, visibleFrame.width)
        // The caller's width band is a CONTENT bound, so it scales with the rung;
        // the screen's available width does not.
        let upperWidth = min(CGFloat(zoom.scaled(Double(configuration.maximumWidth))), availableWidth)
        let lowerWidth = min(CGFloat(zoom.scaled(Double(configuration.minimumWidth))), upperWidth)
        let width = min(upperWidth, max(lowerWidth, list.intrinsicContentSize.width, breadcrumbWidth, footerWidth))

        let visibleRows = min(max(1, configuration.maximumVisibleRows), max(1, list.items.count))
        let rowHeight = list.layoutRowHeight
        let desiredListHeight = CGFloat(visibleRows) * rowHeight
            + CGFloat(zoom.scaled(8))
        let desiredHeight = CompletionPopoverContentView.headerHeight(zoom: zoom)
            + desiredListHeight
            + CompletionPopoverContentView.footerHeight(zoom: zoom)
        let gap = CGFloat(zoom.scaled(Space.s))
        let roomBelow = screenAnchor.minY - visibleFrame.minY
        let roomAbove = visibleFrame.maxY - screenAnchor.maxY
        let availableHeight = max(1, max(roomBelow, roomAbove) - gap)
        let height = min(desiredHeight, availableHeight)
        let chromeHeight = CompletionPopoverContentView.headerHeight(zoom: zoom)
            + CompletionPopoverContentView.footerHeight(zoom: zoom)
        let viewportHeight = max(0, height - chromeHeight)
        if list.intrinsicContentSize.height > viewportHeight {
            // A scrolling list ends on a whole row. Document padding must not
            // expose a few pixels of the next title against the fixed footer.
            let rowsHeight = floor(viewportHeight / rowHeight) * rowHeight
            return NSSize(width: width, height: min(height, chromeHeight + max(rowHeight, rowsHeight)))
        }
        return NSSize(width: width, height: height)
    }

    private static func commandContentSize(
        list: ChoiceListView,
        configuration: CommandPopoverLayout,
        visibleFrame: NSRect,
        zoom: AgentPageZoom = .default,
        screenAnchor: NSRect? = nil,
        side opensAbove: Bool? = nil
    ) -> NSSize {
        // The caller's width band is a CONTENT bound, so it scales with the rung;
        // the screen's available width does not.
        let width = min(
            visibleFrame.width,
            max(
                CGFloat(zoom.scaled(Double(configuration.minimumWidth))),
                min(CGFloat(zoom.scaled(Double(configuration.maximumWidth))), list.intrinsicContentSize.width)
            )
        )
        let rowHeight = list.layoutRowHeight
        let maxHeight = CGFloat(configuration.maximumVisibleRows) * rowHeight
            + ChoiceListView.verticalPadding(zoom: zoom) * 2
        let search = configuration.searchable ? CommandPopoverContentView.searchHeight(zoom: zoom) : 0
        var height = min(maxHeight, visibleFrame.height - search, max(1, list.intrinsicContentSize.height))
        // Fit the room on the side the panel opens (the side `panelFrame` will
        // pick, or the side it already opened on), so clamping never pushes it
        // back over its anchor. A cut list ends on a whole row and scrolls.
        if let screenAnchor {
            let gap = CGFloat(zoom.scaled(Space.s))
            let roomAbove = max(0, visibleFrame.maxY - screenAnchor.maxY - gap)
            let roomBelow = max(0, screenAnchor.minY - visibleFrame.minY - gap)
            let above = opensAbove ?? (roomAbove >= height + search || roomAbove >= roomBelow)
            let room = max(0, (above ? roomAbove : roomBelow) - search)
            if height > room {
                let padding = ChoiceListView.verticalPadding(zoom: zoom) * 2
                let rows = max(1, floor((room - padding) / rowHeight))
                height = min(height, rows * rowHeight + padding)
            }
        }
        height += search
        return NSSize(width: max(1, width), height: max(1, height))
    }

    private func installDismissalObservers(
        for window: NSWindow,
        anchor: NSView,
        takesFocus: Bool
    ) {
        let center = NotificationCenter.default
        if let resignationOwner = takesFocus ? panel : window {
            // Choice menus become key and therefore observe their panel. Passive
            // completion panels leave the editor's parent key and observe it.
            observers.append(center.addObserver(
                forName: NSWindow.didResignKeyNotification, object: resignationOwner, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated {
                guard let self else { return }
                if self.cascadeGroup != nil {
                    // AppKit posts resignation before publishing the new key panel.
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.isPresented else { return }
                        if self.cascadeGroup?.contains(window: NSApp.keyWindow) != true {
                            self.dismissItself("resignKey")
                        }
                    }
                } else if self.hostsContent {
                    // The resignation comes before the child panel is key.
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.isPresented, !self.ownsChildWindow(NSApp.keyWindow) else { return }
                        self.dismissItself("resignKey")
                    }
                } else { self.dismissItself("resignKey") }
            } })
        }
        observers.append(center.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.qaLastSelfDismissal = "windowClose"; self?.dismiss() } })
        observers.append(center.addObserver(
            forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.dismissItself("resignActive") } })
        // Posting goes on BEFORE the observer: a silenced anchor (tile chrome
        // mutes its subtree) whose frame changed while the popover was closed
        // gets that change posted the moment posting resumes, and an observer
        // already listening would read it as the anchor moving and close the
        // popover it is opening.
        anchor.postsFrameChangedNotifications = true
        anchor.keepsPostingFrameChanges = true
        observers.append(center.addObserver(
            forName: NSView.frameDidChangeNotification, object: anchor, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // A checklist rewrites its own trigger's label on every toggle, so
                // the trigger resizing is the list working, not the menu losing
                // its anchor. It follows; every other menu still closes.
                guard let self else { return }
                if self.listView?.presentation == .checklist {
                    // On the next turn: AppKit posts this mid-layout, with frames
                    // the trigger passes through on its way to the final one.
                    self.scheduleReframe()
                } else {
                    self.dismissItself("anchorMoved")
                }
            }
        })
        anchorWindowObservation = anchor.observe(\.window, options: [.old, .new]) { [weak self] _, change in
            // `window` is optional, so KVO wraps both values in a second Optional.
            let oldWindow = change.oldValue ?? nil
            let newWindow = change.newValue ?? nil
            guard oldWindow != nil, newWindow == nil else { return }
            // NSView window changes are AppKit-main-thread events.
            MainActor.assumeIsolated { self?.dismiss() }
        }

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
            [weak self] event in
            guard let self else { return event }
            return self.filterPointerEvent(event, originatingWindow: event.window)
        }
        #if ARRAY_FILM
        // Not in a film run: the user's own clicks in other apps would cancel the take's picker.
        if FilmScene.isRequested { return }
        #endif
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
            [weak self] _ in Task { @MainActor [weak self] in self?.dismissItself("otherAppClick") }
        }
    }

    /// The local monitor and deterministic event witness share this dispatch path.
    func filterPointerEvent(_ event: NSEvent, originatingWindow: NSWindow?) -> NSEvent? {
        guard isPresented, originatingWindow !== panel, !ownsChildWindow(originatingWindow) else { return event }
        if cascadeGroup?.contains(window: originatingWindow) == true { return event }
        let closesTrigger = cascadeGroup?.consumesAnchorClick(event, originatingWindow: originatingWindow)
            ?? isClosingAnchorClick(event, originatingWindow: originatingWindow)
        dismissItself("outsideClick")
        return closesTrigger ? nil : event
    }

    fileprivate func isClosingAnchorClick(_ event: NSEvent, originatingWindow: NSWindow?) -> Bool {
        dismissesOnAnchorClick && anchorView.map { anchor in
            originatingWindow === anchor.window
                && anchor.bounds.contains(anchor.convert(event.locationInWindow, from: nil))
        } == true
    }

    private func removeDismissalObservers() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor); self.localMonitor = nil }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor); self.globalMonitor = nil }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        anchorWindowObservation?.invalidate()
        anchorWindowObservation = nil
        if let anchorWasPostingFrameChanges {
            anchorView?.postsFrameChangedNotifications = anchorWasPostingFrameChanges
            anchorView?.keepsPostingFrameChanges = false
        }
        anchorWasPostingFrameChanges = nil
    }

    var qaCompletionBreadcrumb: String? { completionContentView?.breadcrumbLabel.stringValue }
    var qaCompletionFooter: String? { completionContentView?.footerLabel.stringValue }
    var qaCompletionViewportHeight: CGFloat? { completionContentView?.scrollView.contentSize.height }
    var qaCompletionDocumentHeight: CGFloat? { completionContentView?.listView.frame.height }
}

/// How a choice panel arrives and leaves: it fades up from a slight blur while
/// rising a few points into place, and leaves the same way, quicker. Timings
/// are the hover card's (`HoverCardMotion`), so popovers and cards share one
/// feel. Presentation only: every animation ends on the model's own values, so
/// a synchronous read after `enter` sees the settled panel.
@MainActor
enum ChoicePanelMotion {
    static let enterDuration: TimeInterval = HoverCardMotion.presentDuration
    static let leaveDuration: TimeInterval = HoverCardMotion.dismissDuration
    /// The rise, and the blur it starts from.
    static let rise = CGFloat(Space.s)
    /// Kept small and cleared early: a 4pt blur held for the whole entrance
    /// read as a muddy smear for most of it in the frame strip.
    static let blurRadius = CGFloat(Space.s) / 2
    static let enterKey = "choice-panel-enter"
    static let leaveKey = "choice-panel-leave"

    /// Injected so a witness can drive the reduced path without touching the
    /// user's accessibility settings.
    static var prefersReducedMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    static var shouldAnimate: Bool { !prefersReducedMotion() }

    /// `descends` is a panel placed BELOW its anchor: it drops down out of the
    /// trigger. Otherwise it rises into place above it.
    static func enter(_ view: NSView, descends: Bool = false) {
        guard shouldAnimate, let layer = prepare(view) else { return }
        layer.removeAnimation(forKey: leaveKey)
        CATransaction.begin()
        // A resting panel carries no filter: the blur is only for the arrival.
        CATransaction.setCompletionBlock { [weak layer] in
            MainActor.assumeIsolated {
                guard let layer, layer.animation(forKey: enterKey) == nil, layer.animation(forKey: leaveKey) == nil else { return }
                layer.filters = nil
            }
        }
        layer.add(group(opacity: (0, 1), rise: (descends ? rise : -rise, 0), blur: (blurRadius, 0), duration: enterDuration,
                         timing: .easeOut, holds: false), forKey: enterKey)
        CATransaction.commit()
    }

    static func leave(_ view: NSView, descends: Bool = false) {
        guard let layer = prepare(view) else { return }
        layer.removeAnimation(forKey: enterKey)
        layer.add(group(opacity: (1, 0), rise: (0, descends ? rise / 2 : -rise / 2), blur: (0, blurRadius), duration: leaveDuration,
                         timing: .easeIn, holds: true), forKey: leaveKey)
    }

    private static func prepare(_ view: NSView) -> CALayer? {
        view.wantsLayer = true
        view.layerUsesCoreImageFilters = true
        guard let layer = view.layer else { return nil }
        if layer.filters?.isEmpty ?? true, let blur = CIFilter(name: "CIGaussianBlur") {
            blur.name = "blur"
            blur.setValue(0, forKey: kCIInputRadiusKey)
            layer.filters = [blur]
        }
        return layer
    }

    private static func group(opacity: (Float, Float), rise: (CGFloat, CGFloat), blur: (CGFloat, CGFloat),
                              duration: TimeInterval, timing: CAMediaTimingFunctionName, holds: Bool) -> CAAnimationGroup {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = opacity.0
        fade.toValue = opacity.1
        // The panel is not flipped: a negative y starts it below its place.
        let move = CABasicAnimation(keyPath: "transform.translation.y")
        move.fromValue = rise.0
        move.toValue = rise.1
        let soften = CABasicAnimation(keyPath: "filters.blur.inputRadius")
        soften.fromValue = blur.0
        soften.toValue = blur.1
        // The text is sharp well before the fade and slide finish.
        soften.duration = duration * 0.6
        soften.fillMode = .forwards
        let group = CAAnimationGroup()
        group.animations = [fade, move, soften]
        group.duration = duration
        group.timingFunction = CAMediaTimingFunction(name: timing)
        if holds {
            // An exit holds its last frame until the panel is ordered out.
            group.fillMode = .forwards
            group.isRemovedOnCompletion = false
        }
        return group
    }
}
