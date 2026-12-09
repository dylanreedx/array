import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// The provider>model picker (design ported from t3code's ProviderModelPicker):
/// the composer's model trigger opens a two-pane surface — a narrow provider
/// icon rail on the left, the selected provider's models on the right —
/// instead of one flat list. The right pane IS a `ChoiceListView`, so rows,
/// keyboard handling, and selection stay pixel- and behavior-identical to
/// every other choice menu; this file adds only the grouping, the rail, and
/// a popover host mirroring `ChoicePopoverController`.

/// Pure grouping: fully-qualified `provider/model` ids → ordered provider
/// groups. Ids without a slash group under "other" (an off-catalog record
/// value stays visible rather than being hidden — same rule as the footer).
enum ProviderModelGrouping {
    struct Group: Equatable {
        let id: String
        let title: String
        let iconKey: String?
        let models: [ChoiceItem]

        init(id: String, title: String, iconKey: String? = nil, models: [ChoiceItem]) {
            self.id = id
            self.title = title
            self.iconKey = iconKey
            self.models = models
        }
    }

    private static let displayNames: [String: String] = [
        "anthropic": "Anthropic",
        "openai": "OpenAI",
        "openai-codex": "OpenAI Codex",
        "google": "Google",
        "xai": "xAI",
    ]

    static func displayName(forProvider provider: String) -> String {
        if let known = displayNames[provider] { return known }
        return provider.split(separator: "-").map(\.capitalized).joined(separator: " ")
    }

    static func provider(forID id: String) -> String {
        // The split rule lives once in Core (`AgentBackendConfig.provider`) so
        // the backend filter and this grouping pin the same logic in the matrix.
        AgentBackendConfig.provider(forID: id)
    }

    /// First-appearance provider order (pi's own catalogue order). Row titles
    /// prefer the human name from pi's synced catalog ("Claude Fable 5"),
    /// with the raw id-tail demoted to the caption line; without a name the
    /// tail IS the title — the rail already names the provider, and
    /// `provider/model` twice over is exactly the noise the grouped picker
    /// exists to remove. Slashless ids (off-catalog record values) keep their
    /// full title. QA sees no display names unless a check injects them.
    static func groups(
        from items: [ChoiceItem],
        displayNames: [String: String] = [:]
    ) -> [Group] {
        var order: [String] = []
        var byProvider: [String: [ChoiceItem]] = [:]
        for item in items {
            let provider = provider(forID: item.id)
            let tail = item.id.contains("/")
                ? item.id.split(separator: "/", maxSplits: 1).last.map(String.init) ?? item.title
                : item.title
            let nice = displayNames[item.id]
            let row = ChoiceItem(
                id: item.id, title: nice ?? tail, detail: nice != nil ? tail : item.detail,
                icon: item.icon,
                enabled: item.enabled, destructive: item.destructive)
            if byProvider[provider] == nil { order.append(provider) }
            byProvider[provider, default: []].append(row)
        }
        return order.map { provider in
            Group(id: provider, title: displayName(forProvider: provider), models: byProvider[provider] ?? [])
        }
    }
}

/// One square rail button: the provider's mark (the same CLI marks the harness
/// rows and sidebar draw; the display name's first letter when Array has none),
/// tooltip with the full name, hover/selected painted with the same surface
/// roles as choice rows.
@MainActor
private final class ProviderRailButton: NSControl, TokenThemed, AgentPageZoomScalable {
    let groupID: String
    private let glyphLabel = NSTextField(labelWithString: "")
    private let markView = NSImageView(frame: .zero)
    private var isHovered = false
    private var trackingArea: NSTrackingArea?
    var isSelectedProvider = false { didSet { applyTokens() } }
    var onPick: ((String) -> Void)?
    /// WS5: the rung this rail button draws at, pushed down by the picker.
    private(set) var pageZoom: AgentPageZoom = .default

    static let side: CGFloat = 36

    /// WS5: the same metric at a page zoom. The `static let` above is kept so
    /// callers outside a zoomed surface keep compiling; identity at 100%.
    static func side(zoom: AgentPageZoom) -> CGFloat { CGFloat(zoom.scaled(36)) }

    init(group: ProviderModelGrouping.Group, zoom: AgentPageZoom = .default) {
        self.groupID = group.id
        self.pageZoom = zoom
        super.init(frame: .zero)
        wantsLayer = true
        layer?.applyCorner(.card, zoom: pageZoom)
        glyphLabel.stringValue = String(group.title.prefix(1)).uppercased()
        glyphLabel.font = .token(.body, zoom: pageZoom)
        glyphLabel.alignment = .center
        addSubview(glyphLabel)
        if let mark = BrandMark96.mark(forModel: group.iconKey ?? (group.id + "/")) {
            let image = (mark.copy() as? NSImage) ?? mark
            image.isTemplate = true
            markView.image = image
            markView.imageScaling = .scaleProportionallyUpOrDown
            markView.setAccessibilityElement(false)
            glyphLabel.isHidden = true
            addSubview(markView)
        }
        toolTip = group.title
        setAccessibilityRole(.button)
        setAccessibilityLabel(group.title)
        applyTokens()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        let side = Self.side(zoom: pageZoom)
        return NSSize(width: side, height: side)
    }

    /// WS5: re-derive every zoom-owned metric from scratch. Idempotent.
    func applyPageZoom(_ zoom: AgentPageZoom) {
        pageZoom = zoom
        layer?.applyCorner(.card, zoom: pageZoom)
        glyphLabel.font = .token(.body, zoom: pageZoom)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let markSide = CGFloat(pageZoom.scaled(16))
        markView.frame = NSRect(x: floor((bounds.width - markSide) / 2), y: floor((bounds.height - markSide) / 2),
                                width: markSide, height: markSide)
        glyphLabel.sizeToFit()
        glyphLabel.frame = NSRect(
            x: floor((bounds.width - glyphLabel.frame.width) / 2),
            y: floor((bounds.height - glyphLabel.frame.height) / 2),
            width: glyphLabel.frame.width,
            height: glyphLabel.frame.height
        )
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
    override func mouseDown(with event: NSEvent) { onPick?(groupID) }
    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }
    var qaShowsMark: Bool { markView.image != nil && !markView.isHidden }
    override func accessibilityPerformPress() -> Bool {
        onPick?(groupID)
        return true
    }

    func applyTokens() {
        layer?.applyCorner(.card, zoom: pageZoom)
        let theme = effectiveTokenTheme
        let background: TokenColor? = isSelectedProvider
            ? AgentSurfaceRole.rowSelected.color
            : (isHovered ? AgentSurfaceRole.rowHover.color : nil)
        // A resting rail button owns NO colour slot (nil, never .clear) — the
        // inbox card precedent: painting transparent would re-enter the value
        // gate as an unregistered literal.
        layer?.backgroundColor = background?.cgColor(for: theme)
        glyphLabel.textColor = (isSelectedProvider ? TextToken.textPrimary : .textSecondary).color.nsColor(for: theme)
        markView.contentTintColor = (isSelectedProvider || isHovered ? TextToken.textPrimary : .textSecondary).color.nsColor(for: theme)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTokens()
    }
}

/// The two-pane surface: provider rail + the selected provider's models as a
/// real `ChoiceListView`. The panel is sized once for the WIDEST/TALLEST
/// group so switching providers never resizes the popover under the pointer.
@MainActor
final class ProviderModelPickerView: NSView, TokenThemed, AgentPageZoomScalable {
    static let railWidth: CGFloat = 44

    /// WS5: the same metric at a page zoom. The `static let` above is kept so
    /// callers outside a zoomed surface keep compiling; identity at 100%.
    static func railWidth(zoom: AgentPageZoom) -> CGFloat { CGFloat(zoom.scaled(44)) }

    private let groups: [ProviderModelGrouping.Group]
    private let selectedModelID: String?
    private var railButtons: [ProviderRailButton] = []
    private let indicator = NSView()
    private let railDivider = NSView()
    private var listView: ChoiceListView?
    private var listPaneSize: NSSize
    private(set) var selectedGroupID: String
    /// WS5: the page zoom this surface draws at. It lives in a PANEL, not in the
    /// tile's subtree, so the rung arrives through the initializer.
    private(set) var pageZoom: AgentPageZoom = .default

    private var scaledRailWidth: CGFloat { Self.railWidth(zoom: pageZoom) }
    private var scaledRailButtonSide: CGFloat { ProviderRailButton.side(zoom: pageZoom) }
    /// The gap between two rail buttons.
    private var scaledRailGap: CGFloat { CGFloat(pageZoom.scaled(4)) }
    /// The rail's top inset.
    private var scaledRailTopInset: CGFloat { CGFloat(pageZoom.scaled(6)) }

    /// The pane is sized for the WIDEST/TALLEST group, measured at the rung the
    /// rows will actually render at — a pane measured at 100% clips at 150%.
    private static func paneSize(
        for groups: [ProviderModelGrouping.Group], zoom: AgentPageZoom
    ) -> NSSize {
        var paneSize = NSSize(width: CGFloat(zoom.scaled(160)), height: CGFloat(zoom.scaled(44)))
        for group in groups {
            let list = ChoiceListView(items: group.models, selectedID: nil)
            list.applyPageZoom(zoom)
            let size = list.intrinsicContentSize
            paneSize.width = max(paneSize.width, size.width)
            paneSize.height = max(paneSize.height, size.height)
        }
        return paneSize
    }

    var onSelection: ((ChoiceItem) -> Void)?
    var onGroupSelection: ((String, ChoiceItem) -> Void)?
    var onDismiss: (() -> Void)?

    convenience init(items: [ChoiceItem], selectedID: String?, zoom: AgentPageZoom = .default) {
        let groups = ProviderModelGrouping.groups(
            from: items,
            displayNames: AgentModelCatalog.shared.displayNamesSnapshot())
        let initialGroup = selectedID.map(ProviderModelGrouping.provider(forID:)) ?? groups.first?.id ?? "other"
        self.init(groups: groups, selectedGroupID: initialGroup, selectedModelID: selectedID, zoom: zoom)
    }

    init(
        groups: [ProviderModelGrouping.Group],
        selectedGroupID: String,
        selectedModelID: String?,
        zoom: AgentPageZoom = .default
    ) {
        self.groups = groups
        self.selectedModelID = selectedModelID
        self.selectedGroupID = groups.contains(where: { $0.id == selectedGroupID })
            ? selectedGroupID
            : (groups.first?.id ?? "other")
        self.pageZoom = zoom
        self.listPaneSize = ProviderModelPickerView.paneSize(for: groups, zoom: zoom)
        super.init(frame: .zero)

        wantsLayer = true
        layer?.applyCorner(.popover, zoom: pageZoom)
        layer?.masksToBounds = true
        layer?.borderWidth = CGFloat(LineWidth.hairline)

        indicator.wantsLayer = true
        // NOT scaled: `AgentPageZoom.scaled` quantizes to a half point and 1.25
        // does not survive that even at 100% (it lands on 1.5). The indicator is
        // a 2.5pt-wide pill, so this is its half-width by construction.
        indicator.layer?.cornerRadius = 1.25
        railDivider.wantsLayer = true
        addSubview(railDivider)
        addSubview(indicator)
        for group in groups {
            let button = ProviderRailButton(group: group, zoom: pageZoom)
            button.onPick = { [weak self] id in self?.selectGroup(id: id) }
            railButtons.append(button)
            addSubview(button)
        }
        installList(for: self.selectedGroupID)
        applyTokens()
        setAccessibilityLabel("Model picker")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        let railHeight = CGFloat(railButtons.count) * (scaledRailButtonSide + scaledRailGap)
            + CGFloat(pageZoom.scaled(8))
        return NSSize(
            width: scaledRailWidth + listPaneSize.width,
            height: max(listPaneSize.height, railHeight)
        )
    }

    /// WS5: re-derive every zoom-owned metric from scratch — including the pane
    /// size the rows are measured against — and pass the rung down to the rail
    /// buttons and the embedded list.
    func applyPageZoom(_ zoom: AgentPageZoom) {
        pageZoom = zoom
        layer?.applyCorner(.popover, zoom: pageZoom)
        // NOT scaled: `AgentPageZoom.scaled` quantizes to a half point and 1.25
        // does not survive that even at 100% (it lands on 1.5). The indicator is
        // a 2.5pt-wide pill, so this is its half-width by construction.
        indicator.layer?.cornerRadius = 1.25
        listPaneSize = Self.paneSize(for: groups, zoom: pageZoom)
        for button in railButtons { button.applyPageZoom(pageZoom) }
        listView?.applyPageZoom(pageZoom)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let railWidth = scaledRailWidth
        let side = scaledRailButtonSide
        var y = bounds.height - scaledRailTopInset - side
        for button in railButtons {
            button.frame = NSRect(
                x: floor((railWidth - side) / 2),
                y: y,
                width: side,
                height: side
            )
            y -= side + scaledRailGap
        }
        positionIndicator()
        railDivider.frame = NSRect(x: railWidth - 1, y: 0, width: 1, height: bounds.height)
        listView?.frame = NSRect(x: railWidth, y: 0, width: bounds.width - railWidth, height: bounds.height)
        neutralizeInnerCard()
    }

    private func positionIndicator() {
        guard let selected = railButtons.first(where: { $0.groupID == selectedGroupID }) else {
            indicator.isHidden = true
            return
        }
        indicator.isHidden = railButtons.count < 2
        let indicatorWidth = CGFloat(pageZoom.scaled(2.5))
        let indicatorHeight = CGFloat(pageZoom.scaled(20))
        indicator.frame = NSRect(
            x: scaledRailWidth - indicatorWidth,
            y: selected.frame.midY - indicatorHeight / 2,
            width: indicatorWidth,
            height: indicatorHeight
        )
    }

    private func selectGroup(id: String) {
        guard id != selectedGroupID else { return }
        selectedGroupID = id
        installList(for: id)
        needsLayout = true
        layoutSubtreeIfNeeded()
        for button in railButtons { button.isSelectedProvider = button.groupID == id }
        window?.makeFirstResponder(listView)
    }

    private func installList(for groupID: String) {
        listView?.removeFromSuperview()
        let group = groups.first(where: { $0.id == groupID }) ?? ProviderModelGrouping.Group(id: groupID, title: groupID, models: [])
        let list = ChoiceListView(
            items: group.models,
            selectedID: group.models.contains(where: { $0.id == selectedModelID }) ? selectedModelID : nil
        )
        list.applyPageZoom(pageZoom)
        list.onSelection = { [weak self] item in
            guard let self else { return }
            self.onGroupSelection?(groupID, item)
            self.onSelection?(item)
        }
        list.onDismiss = { [weak self] in self?.onDismiss?() }
        addSubview(list)
        listView = list
        for button in railButtons { button.isSelectedProvider = button.groupID == groupID }
        neutralizeInnerCard()
    }

    /// The embedded list paints its own card (corner + hairline) for the flat
    /// popover; inside this surface the OUTER container is the card, so the
    /// inner paint is flattened. Re-applied after layout/theme changes because
    /// the list's own applyTokens restores it.
    private func neutralizeInnerCard() {
        listView?.layer?.applyCorner(base: 0)
        listView?.layer?.borderWidth = 0
    }

    func applyTokens() {
        // The selected-provider bar is a capsule; square at Sharp.
        indicator.layer?.cornerRadius = CornerStyle.current == .sharp ? 0 : CGFloat(pageZoom.scaled(1.25))
        layer?.applyCorner(.popover, zoom: pageZoom)
        let theme = effectiveTokenTheme
        layer?.backgroundColor = AgentSurfaceRole.composer.color.cgColor(for: theme)
        layer?.borderColor = AgentLineRole.decorativeHairline.color.cgColor(for: theme)
        railDivider.layer?.backgroundColor = AgentLineRole.decorativeHairline.color.cgColor(for: theme)
        indicator.layer?.backgroundColor = AgentLineRole.focusRing.color.cgColor(for: theme)
        for button in railButtons { button.applyTokens() }
        neutralizeInnerCard()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTokens()
        DispatchQueue.main.async { [weak self] in self?.neutralizeInnerCard() }
    }

    var keyboardTarget: NSView? { listView }

    // Deterministic probes (`--provider-model-picker-check`).
    var qaProviderIDs: [String] { groups.map(\.id) }
    var qaProviderTitles: [String] { groups.map(\.title) }
    var qaSelectedProviderID: String { selectedGroupID }
    /// Providers whose rail button draws a mark rather than a letter.
    var qaProvidersWithMarks: [String] { railButtons.filter(\.qaShowsMark).map(\.groupID) }
    var qaVisibleModelIDs: [String] { listView?.qaItems.map(\.id) ?? [] }

    /// Every row the pane holds must actually FIT it.
    ///
    /// `ChoiceListView` is a plain view sized by `intrinsicContentSize` — it does
    /// NOT scroll — and the pane is laid out to a fixed height. A list taller than
    /// its pane therefore draws rows nobody can reach or click: the picker looks
    /// frozen. That shipped in 0.4.7 (one list of every provider's models under a
    /// 420pt cap) and was reverted; this is the assertion that would have caught
    /// it. Any future "show more in one pane" change must add real scrolling
    /// first, and this check is what will say so.
    var qaListContentFitsPane: Bool {
        guard let listView else { return true }
        // Compared against the pane size the picker COMPUTED, not the live bounds:
        // bounds are still zero right after `presentPopover()`, so a bounds check
        // fails on layout timing instead of on the defect.
        return listView.intrinsicContentSize.height <= listPaneSize.height + 0.5
    }
    var qaVisibleModelTitles: [String] { listView?.qaItems.map(\.title) ?? [] }
    var qaVisibleModelDetails: [String?] { listView?.qaItems.map(\.detail) ?? [] }
    func selectProviderForQA(_ id: String) { selectGroup(id: id) }
    func chooseModelForQA(_ id: String) { listView?.choose(id: id) }
}

/// Panel host for the picker surface. Deliberately mirrors
/// `ChoicePopoverController`'s anchoring and dismissal machinery (that
/// controller is pinned by existing checks and stays untouched); if a third
/// popover surface ever appears, unify the three then.
@MainActor
final class ProviderModelPopoverController {
    private(set) var panel: NSPanel?
    private(set) var pickerView: ProviderModelPickerView?

    private weak var anchorView: NSView?
    private weak var parentWindow: NSWindow?
    nonisolated(unsafe) private var localMonitor: Any?
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    /// WS5: the page zoom the picker surface draws at.
    ///
    /// The panel is NOT a subview of the tile, so the walk can never reach it.
    /// `ProviderModelButton` — which the walk DOES reach — forwards its rung.
    var pageZoom: AgentPageZoom = .default

    var isPresented: Bool { panel?.isVisible == true }
    /// Which way the open panel arrived, so it leaves back toward its anchor.
    private var descends = false

    deinit {
        MainActor.assumeIsolated { dismiss() }
    }

    func present(
        items: [ChoiceItem],
        selectedID: String?,
        anchor: NSRect,
        relativeTo view: NSView,
        onSelection: @escaping (ChoiceItem) -> Void
    ) {
        guard !items.isEmpty else { return }
        let picker = ProviderModelPickerView(items: items, selectedID: selectedID, zoom: pageZoom)
        present(picker: picker, anchor: anchor, relativeTo: view) { _, item in
            onSelection(item)
        }
    }

    func present(
        groups: [ProviderModelGrouping.Group],
        selectedGroupID: String,
        selectedModelID: String?,
        anchor: NSRect,
        relativeTo view: NSView,
        onSelection: @escaping (String, ChoiceItem) -> Void
    ) {
        guard !groups.isEmpty else { return }
        let picker = ProviderModelPickerView(
            groups: groups,
            selectedGroupID: selectedGroupID,
            selectedModelID: selectedModelID,
            zoom: pageZoom)
        present(picker: picker, anchor: anchor, relativeTo: view, onSelection: onSelection)
    }

    private func present(
        picker: ProviderModelPickerView,
        anchor: NSRect,
        relativeTo view: NSView,
        onSelection: @escaping (String, ChoiceItem) -> Void
    ) {
        dismiss()
        pickerView = picker
        guard let window = view.window else { return }

        let contentSize = picker.intrinsicContentSize
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // Same chrome as every choice menu: the shadow is drawn in a margin, not
        // by the window server, whose shadow rim read as a thick light border.
        panel.hasShadow = false
        panel.level = .popUpMenu
        panel.collectionBehavior = [.transient, .moveToActiveSpace]
        panel.contentView = ChoicePanelShadowView(surface: picker)
        let margin = ChoicePanelShadowView.margin
        panel.setFrame(ChoicePopoverController.panelFrame(
            contentSize: contentSize,
            anchor: anchor,
            relativeTo: view,
            visibleFrame: window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? window.frame,
            zoom: pageZoom
        ).insetBy(dx: -margin, dy: -margin), display: false)
        panel.contentView?.layoutSubtreeIfNeeded()

        self.panel = panel
        anchorView = view
        parentWindow = window

        picker.onGroupSelection = { [weak self] groupID, item in
            self?.dismiss()
            onSelection(groupID, item)
        }
        picker.onDismiss = { [weak self] in self?.dismiss() }

        window.addChildWindow(panel, ordered: .above)
        installDismissalObservers(for: window, anchor: view)
        panel.orderFront(nil)
        if let chrome = panel.contentView {
            let screenAnchor = window.convertToScreen(view.convert(anchor, to: nil))
            descends = panel.frame.midY < screenAnchor.midY
            ChoicePanelMotion.enter(chrome, descends: descends)
        }
        panel.makeKey()
        if let target = picker.keyboardTarget { panel.makeFirstResponder(target) }
        NSAccessibility.post(
            element: picker,
            notification: .announcementRequested,
            userInfo: [.announcement: "Model picker"])
    }

    func dismiss() {
        removeDismissalObservers()
        if let panel {
            let parent = parentWindow
            if panel.isVisible, ChoicePanelMotion.shouldAnimate, let chrome = panel.contentView {
                // Let go now; the panel plays the shared exit, taking no clicks.
                panel.ignoresMouseEvents = true
                ChoicePanelMotion.leave(chrome, descends: descends)
                DispatchQueue.main.asyncAfter(deadline: .now() + ChoicePanelMotion.leaveDuration) { [weak parent] in
                    parent?.removeChildWindow(panel)
                    panel.orderOut(nil)
                }
            } else {
                parent?.removeChildWindow(panel)
                panel.orderOut(nil)
            }
        }
        panel = nil
        pickerView = nil
        anchorView = nil
        parentWindow = nil
    }

    private func installDismissalObservers(for window: NSWindow, anchor: NSView) {
        let center = NotificationCenter.default
        if let panel {
            observers.append(center.addObserver(
                forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.dismiss() } })
        }
        observers.append(center.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.dismiss() } })
        observers.append(center.addObserver(
            forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.dismiss() } })
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
            [weak self] event in
            guard let self else { return event }
            if event.window !== self.panel { self.dismiss() }
            return event
        }
    }

    private func removeDismissalObservers() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor); self.localMonitor = nil }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
    }
}

/// The composer's model trigger: identical `ChoiceButton` paint/items/QA,
/// different surface — the provider>model picker instead of the flat list.
@MainActor
final class ProviderModelButton: ChoiceButton {
    private let providerPopover = ProviderModelPopoverController()
    /// When set, the left rail shows these explicit provider/harness groups
    /// (with their own logos and tooltips) rather than grouping `items` by id prefix.
    var explicitGroupsProvider: (() -> (groups: [ProviderModelGrouping.Group], selectedGroupID: String))?
    var onGroupModelSelection: ((String, ChoiceItem) -> Void)?

    override var presentedPopoverIsVisible: Bool { providerPopover.isPresented }
    override func dismissPresentedPopover() { providerPopover.dismiss() }

    /// WS5: the trigger's own metrics come from `ChoiceButton`; the surface it
    /// presents is a panel the walk cannot reach, so the rung is forwarded here.
    override func applyPageZoom(_ zoom: AgentPageZoom) {
        super.applyPageZoom(zoom)
        providerPopover.pageZoom = zoom
    }

    override func presentPopover() {
        // A provider authed while the app runs reaches the NEXT open without
        // a relaunch (throttled; inert in QA, which never enables refresh).
        AgentModelCatalog.shared.requestRefresh()
        providerPopover.pageZoom = pageZoom
        if let provider = explicitGroupsProvider {
            let resolved = provider()
            providerPopover.present(
                groups: resolved.groups,
                selectedGroupID: resolved.selectedGroupID,
                selectedModelID: selectedID,
                anchor: bounds,
                relativeTo: self
            ) { [weak self] groupID, item in
                guard let self else { return }
                if let onGroupModelSelection = self.onGroupModelSelection {
                    onGroupModelSelection(groupID, item)
                } else {
                    self.handleSelection(item)
                    _ = self.sendAction(self.action, to: self.target)
                }
            }
            return
        }
        providerPopover.present(
            items: items, selectedID: selectedID, anchor: bounds, relativeTo: self
        ) { [weak self] item in
            guard let self else { return }
            self.handleSelection(item)
            _ = self.sendAction(self.action, to: self.target)
        }
    }

    /// The flat-list QA path drives `popoverController.listView`, which this
    /// button never populates — select through the same handleSelection path
    /// the picker's rows use instead.
    @discardableResult
    override func chooseForQA(id: String) -> Bool {
        guard let item = items.first(where: { $0.id == id && $0.enabled }) else { return false }
        handleSelection(item)
        _ = sendAction(action, to: target)
        return true
    }

    var qaPickerView: ProviderModelPickerView? { providerPopover.pickerView }
}

// MARK: - Self-check (`--provider-model-picker-check`)

extension ProviderModelButton {
    enum SelfCheckError: Error, CustomStringConvertible {
        case message(String)
        var description: String {
            if case let .message(text) = self { return text }
            return "provider model picker self-check failed"
        }
    }

    /// Deterministic witness for the grouped picker: pure grouping, rail
    /// contents and initial selection, provider switching, selection funneling
    /// through the footer's settings write, dismissal, a non-blank render, and
    /// no leaked panel. Catalogue options are fixture-injected and restored.
    static func runSelfCheck() throws {
        func expect(_ condition: Bool, _ message: @autoclosure () -> String) throws {
            if !condition { throw SelfCheckError.message(message()) }
        }
        // FIRST, before anything writes: the owner's agent keys must come out of
        // this leg exactly as they went in, never rewritten even for a moment.
        let standardGuard = QAStandardDefaultsGuard(keys: QAStandardDefaultsGuard.agentSelectionKeys)

        // Hermetic against ambient harness state. The Agent Harness lives in the
        // standard defaults domain, which is shared across matrix legs and
        // persists on the machine (cfprefsd ignores per-leg isolation), so a
        // leftover .codex/.claudeCode from another leg or an earlier run would
        // filter the catalogue and make the assertions below flaky. Pin the
        // fresh-install harness IN-PROCESS (argument domain, never on disk):
        // removing the key here deleted the owner's real harness choice inside
        // the prod bundle. The harness-filter sub-test below pins its own.
        let unpinAmbientSelection = AgentCatalogQAFixture.pinAmbientSelection(
            harness: .claudeCode,
            model: AgentModelCatalog.shared.snapshot(for: .claudeCode).seedModel ?? "")
        defer { unpinAmbientSelection() }

        // 1. Pure grouping: order-preserving, fully-qualified split, slashless
        //    ids grouped under "other", display names title-cased.
        let grouped = ProviderModelGrouping.groups(from: [
            ChoiceItem(id: "openai-codex/gpt-a", title: "gpt-a"),
            ChoiceItem(id: "anthropic/claude-x", title: "claude-x"),
            ChoiceItem(id: "openai-codex/gpt-b", title: "gpt-b"),
            ChoiceItem(id: "legacy-value", title: "legacy-value"),
        ])
        try expect(grouped.map(\.id) == ["openai-codex", "anthropic", "other"],
                   "groups keep first-appearance provider order, got \(grouped.map(\.id))")
        try expect(grouped[0].models.map(\.id) == ["openai-codex/gpt-a", "openai-codex/gpt-b"],
                   "models stay in catalogue order within a provider")
        try expect(grouped[0].title == "OpenAI Codex" && grouped[1].title == "Anthropic",
                   "known providers get display names, got \(grouped.map(\.title))")

        // 1b. Display names ride the same grouping: name becomes the title,
        //     the id tail demotes to the caption; unnamed ids keep the tail.
        let named = ProviderModelGrouping.groups(
            from: [
                ChoiceItem(id: "anthropic/claude-x", title: "claude-x"),
                ChoiceItem(id: "anthropic/claude-y", title: "claude-y"),
            ],
            displayNames: ["anthropic/claude-x": "Claude X"])
        try expect(named[0].models.map(\.title) == ["Claude X", "claude-y"],
                   "display names become row titles, unnamed ids keep the tail, got \(named[0].models.map(\.title))")
        try expect(named[0].models.map(\.detail) == ["claude-x", nil],
                   "named rows demote the id tail to the caption, got \(named[0].models.map(\.detail))")

        // 2. Live surface over a fixture catalogue (with one display name, so
        //    the surface path is proven too).
        AgentModelCatalog.shared.resetForQA(
            options: ["openai-codex/gpt-a", "openai-codex/gpt-b", "anthropic/claude-x"],
            displayNames: ["anthropic/claude-x": "Claude X"])
        defer { AgentModelCatalog.shared.resetForQA() }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 160),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        defer { window.orderOut(nil) }
        let footer = AgentComposerFooterView(frame: NSRect(x: 0, y: 60, width: 520, height: AgentComposerFooterView.height))
        var writes: [(model: String?, thinking: String?)] = []
        footer.onSettingsWrite = { model, thinking in
            writes.append((model, thinking))
            return true
        }
        window.contentView?.addSubview(footer)
        footer.apply(AgentLaunchSelection(harness: .pi, model: "openai-codex/gpt-b", thinking: "medium"))
        footer.layoutSubtreeIfNeeded()
        window.orderFront(nil)

        guard let button = footer.modelButton as? ProviderModelButton else {
            throw SelfCheckError.message("footer's model trigger must be the ProviderModelButton")
        }
        let previousReduced = ChoicePanelMotion.prefersReducedMotion
        ChoicePanelMotion.prefersReducedMotion = { false }
        defer { ChoicePanelMotion.prefersReducedMotion = previousReduced }
        button.presentPopover()
        guard let picker = button.qaPickerView else {
            throw SelfCheckError.message("presenting must install the picker surface")
        }
        // The picker plays the shared entrance and rests with no blur filter.
        let chromeLayer = picker.window?.contentView?.layer
        try expect(chromeLayer?.animation(forKey: ChoicePanelMotion.enterKey) != nil, "the picker appeared without the shared entrance")
        RunLoop.current.run(until: Date().addingTimeInterval(ChoicePanelMotion.enterDuration + 0.2))
        try expect(chromeLayer?.animation(forKey: ChoicePanelMotion.enterKey) == nil && chromeLayer?.filters?.isEmpty ?? true,
                   "the settled picker still carries its entrance blur")
        try expect(button.presentedPopoverIsVisible, "picker panel should be visible after present")
        try expect(picker.qaProviderIDs == AgentHarness.allCases.map(\.rawValue),
                   "rail lists every harness by logo and tooltip, got \(picker.qaProviderIDs)")
        try expect(picker.qaSelectedProviderID == AgentHarness.pi.rawValue,
                   "picker opens on the selected harness, got \(picker.qaSelectedProviderID)")
        // No unreachable rows: the list does not scroll, so anything taller than
        // the pane is clipped and the picker reads as frozen (the 0.4.7 regression).
        try expect(picker.qaListContentFitsPane,
                   "every model row must fit the pane — ChoiceListView does not scroll, so a taller list is unreachable")
        try expect(picker.qaVisibleModelIDs == ["openai-codex/gpt-a", "openai-codex/gpt-b", "anthropic/claude-x"],
                   "right pane lists the active harness's models, got \(picker.qaVisibleModelIDs)")

        // 3. Switching providers on the left rail swaps the right pane without resizing the panel.
        let widthBefore = button.qaPickerView.flatMap { $0.window?.frame.width }
        picker.selectProviderForQA(AgentHarness.gemini.rawValue)
        try expect(picker.qaVisibleModelIDs == AgentCatalogQAFixture.gemini.models,
                   "switching the rail to Gemini shows Gemini's clean base models, got \(picker.qaVisibleModelIDs)")
        try expect(picker.qaVisibleModelTitles.first == "Gemini 4 Neon",
                   "Gemini rail pane renders clean base display names, got \(picker.qaVisibleModelTitles)")
        try expect(button.qaPickerView.flatMap { $0.window?.frame.width } == widthBefore,
                   "provider switch must not resize the panel")
        picker.selectProviderForQA(AgentHarness.pi.rawValue)

        // 4. Render gate + artifact before the choose dismisses the panel.
        guard let rep = picker.bitmapImageRepForCachingDisplay(in: picker.bounds) else {
            throw SelfCheckError.message("picker surface did not render")
        }
        picker.cacheDisplay(in: picker.bounds, to: rep)
        let metrics = VisualSnapshot.metrics(of: rep)
        try expect(!metrics.isBlank, "picker rendered blank (\(metrics.distinctSampledColors) colors)")
        let timestamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let artifactDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("qa-runs/\(timestamp)/provider-model-picker", isDirectory: true)
        try? FileManager.default.createDirectory(at: artifactDir, withIntermediateDirectories: true)
        try? rep.representation(using: .png, properties: [:])?.write(to: artifactDir.appendingPathComponent("picker.png"))

        // 5. Choosing funnels through the footer's partial write and dismisses.
        let panelWindowNumber = button.qaPickerView?.window?.windowNumber
        picker.chooseModelForQA("anthropic/claude-x")
        try expect(writes.map(\.model) == ["anthropic/claude-x"] && writes.map(\.thinking) == [nil],
                   "choosing writes a model-only partial settings write, got \(writes)")
        try expect(footer.qaSettings.model == "anthropic/claude-x",
                   "footer settings must reflect the chosen model, got \(footer.qaSettings.model)")
        try expect(!button.presentedPopoverIsVisible, "choose must dismiss the picker")
        // The panel plays the shared exit (taking no clicks), then is ordered out.
        RunLoop.current.run(until: Date().addingTimeInterval(ChoicePanelMotion.leaveDuration + 0.12))
        if let panelWindowNumber,
           NSApp.windows.contains(where: { $0.windowNumber == panelWindowNumber && $0.isVisible }) {
            throw SelfCheckError.message("picker panel window leaked after choose")
        }

        // 6. Backend filtering (Plan 02 §4.4): the SAME catalogue the composer
        //    reads (`AgentModelConfig.modelOptions`) narrows to the selected
        //    backend's providers. The fixture catalogue from step 2 (two codex +
        //    one anthropic id) is still active via its defer. Pure form first,
        //    then the resolved form through `.standard` (save/restore).
        // Strict ownership replaced FILTERING with per-harness catalogues: Codex no
        // longer narrows pi's live list, it serves its own. Seed Codex's own
        // snapshot and assert the composer reads exactly that — the property the
        // filter assertion was protecting (one catalogue, not two that can drift)
        // still holds, it is just keyed by harness now.
        AgentModelCatalog.shared.resetForQA(snapshot: .init(
            harness: .codex,
            readiness: .ready,
            models: ["openai-codex/gpt-a", "openai-codex/gpt-b"]))
        try expect(AgentModelConfig.modelOptions(for: .codex) == ["openai-codex/gpt-a", "openai-codex/gpt-b"],
                   "Codex must serve its own catalogue, got \(AgentModelConfig.modelOptions(for: .codex))")
        try expect(AgentModelConfig.modelOptions(for: .codex).allSatisfy {
                       AgentHarnessConfig.isProviderCompatible(model: $0, harness: .codex)
                   },
                   "Codex offered a model it does not own: \(AgentModelConfig.modelOptions(for: .codex))")
        AgentModelCatalog.shared.resetForQA(snapshot: .init(
            harness: .claudeCode,
            readiness: .ready,
            models: ["anthropic/claude-x"]))
        try expect(AgentModelConfig.modelOptions(for: .claudeCode) == ["anthropic/claude-x"],
                   "Claude Code must serve its own catalogue, got \(AgentModelConfig.modelOptions(for: .claudeCode))")
        try expect(AgentModelConfig.modelOptions(for: .claudeCode).allSatisfy {
                       AgentHarnessConfig.isProviderCompatible(model: $0, harness: .claudeCode)
                   },
                   "Claude Code offered a model it does not own: \(AgentModelConfig.modelOptions(for: .claudeCode))")
        // Pi is the multi-provider harness and still shows every provider it is
        // ALLOWED to offer. Anthropic is not one of them any more: those models
        // run on the user's own claude CLI (`PiCatalogPolicy`). The fixture above
        // seeds the snapshot directly, which is not the production seam, so the
        // exclusion itself is witnessed where production writes it —
        // `apply(listModelsOutput:)`, in CoreChecks' runAgentModelPolicyChecks.
        // What this leg owns is the picker consequence: an anthropic id must not
        // survive the Pi ownership filter the composer rail applies.
        try expect(AgentModelConfig.modelOptions(for: .pi) == ["openai-codex/gpt-a", "openai-codex/gpt-b", "anthropic/claude-x"],
                   "pi backend must serve its own snapshot verbatim, got \(AgentModelConfig.modelOptions(for: .pi))")
        try expect(AgentModelConfig.modelOptions(for: .pi).filter {
                       AgentHarnessConfig.isProviderCompatible(model: $0, harness: .pi)
                   } == ["openai-codex/gpt-a", "openai-codex/gpt-b"],
                   "Pi must not own an anthropic id, got \(AgentModelConfig.modelOptions(for: .pi).filter { AgentHarnessConfig.isProviderCompatible(model: $0, harness: .pi) })")

        // 6b. A REAL claude catalogue, in a real picker: the CLI's own
        //     `initialize` answer, captured. `ChoiceListView` does not scroll — a
        //     pane that does not grow with its tallest group draws rows nobody
        //     can reach (the 0.4.7 regression). Drive a real list, not a two-row
        //     fixture.
        let claudeCapture = AgentCatalogQAFixture.claude
        AgentModelCatalog.shared.resetForQA(snapshot: .init(
            harness: .claudeCode,
            readiness: .ready,
            models: claudeCapture.models,
            displayNames: claudeCapture.displayNames,
            defaultModel: claudeCapture.defaultModel))
        let claudeFooter = AgentComposerFooterView(frame: NSRect(x: 0, y: 0, width: 520, height: AgentComposerFooterView.height))
        window.contentView?.addSubview(claudeFooter)
        defer { claudeFooter.removeFromSuperview() }
        claudeFooter.apply(AgentLaunchSelection(
            harness: .claudeCode, model: AgentModelConfig.defaultModel, thinking: "medium"))
        claudeFooter.layoutSubtreeIfNeeded()
        guard let claudeButton = claudeFooter.modelButton as? ProviderModelButton else {
            throw SelfCheckError.message("claude footer's model trigger must be the ProviderModelButton")
        }
        claudeButton.presentPopover()
        guard let claudePicker = claudeButton.qaPickerView else {
            throw SelfCheckError.message("presenting the claude catalogue must install the picker surface")
        }
        defer { claudeButton.dismissPresentedPopover() }
        try expect(claudePicker.qaVisibleModelIDs == claudeCapture.models,
                   "the claude pane must list every offered id, in catalogue order, got \(claudePicker.qaVisibleModelIDs)")
        try expect(claudePicker.qaListContentFitsPane,
                   "the claude pane clips \(claudeCapture.models.count) rows — ChoiceListView does not scroll, so the rows past the fold are unreachable")
        try expect(claudePicker.qaVisibleModelTitles.allSatisfy { !$0.lowercased().contains("latest") },
                   "a rendered claude row says 'latest', got \(claudePicker.qaVisibleModelTitles)")
        try expect(claudePicker.qaVisibleModelTitles.first == "Opus 5.5",
                   "the claude pane must render the CLI's display names, got \(claudePicker.qaVisibleModelTitles)")

        let unpinCodex = AgentCatalogQAFixture.pinAmbientSelection(
            harness: .codex,
            model: AgentModelCatalog.shared.snapshot(for: .codex).seedModel ?? "")
        try expect(AgentModelConfig.modelOptions == ["openai-codex/gpt-a", "openai-codex/gpt-b"],
                   "resolved Codex backend must narrow the live modelOptions, got \(AgentModelConfig.modelOptions)")
        unpinCodex()

        // 7. Footer FILL in the Send row (the recurring effort-picker truncation):
        //    the footer has no intrinsic width, so sharing a row with the Send
        //    button it must absorb the remainder — otherwise it collapses to its
        //    minimum and model/effort truncate while free space sits before Send.
        let fillFooter = AgentComposerFooterView(frame: .zero)
        fillFooter.apply(AgentModelConfig.Resolution(model: "openai-codex/gpt-b", thinking: "medium"))
        let sendStandIn = NSButton(title: "Send", target: nil, action: nil)
        sendStandIn.setContentHuggingPriority(.required, for: .horizontal)
        sendStandIn.setContentCompressionResistancePriority(.required, for: .horizontal)
        let fillRow = NSStackView(views: [fillFooter, sendStandIn])
        fillRow.orientation = .horizontal
        fillRow.spacing = CGFloat(Space.m)
        fillRow.translatesAutoresizingMaskIntoConstraints = false
        // Replicate the tile's real container: a VERTICAL stack with `.leading`
        // alignment (which does NOT stretch its children horizontally) plus the
        // explicit footerRow width pin. This is the context that made the footer
        // collapse; a plain host does not reproduce it.
        let fillColumn = NSStackView(views: [fillRow])
        fillColumn.orientation = .vertical
        fillColumn.alignment = .leading
        fillColumn.translatesAutoresizingMaskIntoConstraints = false
        let fillHost = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 40))
        fillHost.addSubview(fillColumn)
        NSLayoutConstraint.activate([
            fillColumn.leadingAnchor.constraint(equalTo: fillHost.leadingAnchor),
            fillColumn.trailingAnchor.constraint(equalTo: fillHost.trailingAnchor),
            fillColumn.centerYAnchor.constraint(equalTo: fillHost.centerYAnchor),
            fillRow.widthAnchor.constraint(equalTo: fillColumn.widthAnchor),
            fillFooter.heightAnchor.constraint(equalToConstant: AgentComposerFooterView.height),
        ])
        fillHost.layoutSubtreeIfNeeded()
        try expect(fillFooter.bounds.width > 200,
                   "footer collapsed in the Send row (width \(fillFooter.bounds.width)) instead of filling — model/effort truncate")
        try expect(fillFooter.qaFitsCurrentTitles,
                   "footer did not fit its model/effort titles in the Send row (width \(fillFooter.bounds.width)) — the effort picker truncates")
        let touched = standardGuard.finish()
        try expect(touched.isEmpty, "the leg wrote the owner's agent keys in the standard defaults domain: \(touched)")

        if let stillsPath = ProcessInfo.processInfo.environment["CONTINUUM_GEMINI_PICKER_STILLS_DIR"],
           !stillsPath.isEmpty {
            try captureGeminiMergedPickerStills(to: URL(fileURLWithPath: stillsPath, isDirectory: true))
        }
    }

    private static func captureGeminiMergedPickerStills(to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        AgentModelCatalog.shared.resetForQA(snapshot: AgentCatalogQAFixture.claude)
        AgentModelCatalog.shared.resetForQA(snapshot: AgentCatalogQAFixture.codex)
        AgentModelCatalog.shared.resetForQA(snapshot: AgentCatalogQAFixture.gemini)
        defer { AgentModelCatalog.shared.resetForQA() }

        let modes: [(name: String, appearance: NSAppearance.Name, theme: TokenTheme)] = [
            ("light", .aqua, .light),
            ("dark", .darkAqua, .dark),
        ]
        for mode in modes {
            let appearance = NSAppearance(named: mode.appearance)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 520, height: 120),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.appearance = appearance
            window.isOpaque = true
            let host = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 120))
            host.wantsLayer = true
            host.layer?.backgroundColor = AgentSurfaceRole.composer.color.cgColor(for: mode.theme)
            let footer = AgentComposerFooterView(frame: NSRect(x: 16, y: 44, width: 488, height: AgentComposerFooterView.height))
            host.addSubview(footer)
            window.contentView = host
            footer.apply(AgentLaunchSelection(harness: .gemini, model: "google/gemini-4-neon", thinking: "medium"))
            footer.applyTokens()
            host.layoutSubtreeIfNeeded()
            footer.layoutSubtreeIfNeeded()
            window.orderFrontOffscreenForChecks()

            let closedRect = NSRect(x: 8, y: 36, width: 320, height: AgentComposerFooterView.height + 16)
            if let rep = host.bitmapImageRepForCachingDisplay(in: closedRect) {
                host.cacheDisplay(in: closedRect, to: rep)
                try rep.representation(using: .png, properties: [:])?
                    .write(to: directory.appendingPathComponent("composer-closed-\(mode.name).png"))
            }

            if let button = footer.modelButton as? ProviderModelButton {
                button.presentPopover()
                if let picker = button.qaPickerView, let panel = picker.window {
                    panel.appearance = appearance
                    picker.appearance = appearance
                    picker.applyTokens()
                    picker.layoutSubtreeIfNeeded()
                    if let rep = picker.bitmapImageRepForCachingDisplay(in: picker.bounds) {
                        picker.cacheDisplay(in: picker.bounds, to: rep)
                        try rep.representation(using: .png, properties: [:])?
                            .write(to: directory.appendingPathComponent("picker-open-\(mode.name).png"))
                    }
                }
                button.dismissPresentedPopover()
            }
            window.orderOut(nil)
        }
    }
}
