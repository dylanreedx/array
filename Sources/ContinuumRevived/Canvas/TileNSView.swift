import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore
import Foundation

/// Tile view base. Subclasses host tile-kind-specific content. The tile's
/// title bar is the drag affordance for moving the tile; the body is for
/// content (terminal interaction, browser, etc.). The 8px ring around the
/// edges is a resize affordance.
@MainActor
class TileNSView: NSView, TokenThemed {
    /// Called immediately before this view leaves the canvas scene for good —
    /// a workspace switch, a zone teardown, or the retirement of the boot-only
    /// flat scene. M1.4 (`.plans/46`).
    ///
    /// The default is empty; `ManagedAgentTileNSView` overrides it to `detach()`.
    /// Before this existed, `setZones` unregistered focus, released surface
    /// residency and removed the view — and never told the view. An agent tile's
    /// event-subscription `Task`, its three supervisor observer tokens and its
    /// `locationStaleTimer` therefore orphaned on EVERY switch, and `deinit`'s
    /// belt-and-braces could not run while the supervisor still held those
    /// closures. Only two production callers of `detach()` existed: the self-detach
    /// inside `attach` and the deliberate tile close.
    func prepareForRemovalFromScene() {}

    /// Whether this view has been told it left the scene since the canvas last
    /// installed it. `.plans/67` ARC-4a: overrides are not idempotent — a file
    /// view closes its language document — so the canvas tells a view once.
    private(set) var hasRetiredFromScene = false

    /// The canvas's one route to `prepareForRemovalFromScene`: at most once per
    /// installation. `CanvasNSView.retireTileView` calls it; `adoptTileView`
    /// re-arms it when a view is installed again.
    final func retireFromScene() {
        guard !hasRetiredFromScene else { return }
        hasRetiredFromScene = true
        prepareForRemovalFromScene()
    }

    final func rejoinScene() { hasRetiredFromScene = false }

    /// Called when the view's workspace is parked warm (`.plans/70` S5): it
    /// leaves the view tree but stays alive for the workspace's return. A view
    /// that would otherwise do work per external event while nobody can see it
    /// stops that here and resumes when it is wired again; the default keeps
    /// running, which is what a terminal or a web view should do.
    func prepareForParking() {}

    /// A far-parked tile is one nobody can see. Subclasses that stream use this
    /// to tell their source they no longer need live-rate events.
    func farParkStateDidChange() {}

    // MARK: - Visibility index maintenance
    //
    // A tile's frame is a WORLD frame, and the world plane keeps a spatial index
    // over those frames so a camera step's visibility query is O(visible) rather
    // than O(installed) (see `CanvasWorldPlaneView.tileViews(intersecting:)`).
    // These two are AppKit's geometry primitives for a view, and `frame`'s own
    // setter routes through them, so they are the complete set of places a tile
    // can move or resize inside the plane. That routing is not taken on trust:
    // `--canvas-visibility-index-check` drags a parked tile across the viewport
    // boundary in both directions with a plain `frame =` write and cross-checks
    // the index against a brute-force subview walk each time.

    private func invalidateWorldPlaneVisibilityIndex() {
        (superview as? CanvasWorldPlaneView)?.tileWorldChanged(self)
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        invalidateWorldPlaneVisibilityIndex()
        placeAgentBubble()
    }

    override func setFrameSize(_ newSize: NSSize) {
        // A baked picture would be stale at the new size, so a surfaced body comes
        // back. A FAR-PARKED body has no picture, only an empty stand-in nobody can
        // see: it stays parked, and returns at the new size, laid out once, when
        // the camera nears it (`CanvasNSView.returnFarParkedTiles`). Promoting it
        // here made an 89-tile tidy re-tile every offscreen body's scroll views
        // inside the commit that starts the movement.
        if surfaceResidency == .surfaced, !isFarParked,
           abs(frame.width - newSize.width) > 0.0001 || abs(frame.height - newSize.height) > 0.0001 {
            promoteBodyToNative()
        }
        super.setFrameSize(newSize)
        invalidateAppliedZoomChromeState()
        invalidateWorldPlaneVisibilityIndex()
        placeAgentBubble()
    }
    struct ChromeSnapshot: Equatable {
        var title: String
        var providerModel: String?
        var showsProviderMark: Bool
        var agentStatus: AgentStatus?
        var agentStatusLabel: String?
        var agentStatusErrorMessage: String?
    }

    static let titleBarHeight: CGFloat = 24
    static let resizeMargin: CGFloat = 8
    static let cornerHoverSize: CGFloat = 16
    static let cornerBracketLength: CGFloat = 12
    /// Screen-space floor for the move-grab strip. The drawn title bar is
    /// `titleBarHeight` world units, so at low zoom its on-screen height
    /// collapses (`24*zoom`px) and the move target becomes near-ungrabbable.
    /// The move HIT region AND the drawn bar are floored to at least this many
    /// screen px regardless of zoom — see `grabHeightInLocalCoordinates`, which
    /// drives both the hit strip and the bar's laid-out height in `layout()`.
    static let minScreenGrabPx: CGFloat = 28
    /// Close-button edge length (world units) at zoom 1, and its screen-space
    /// floor at low zoom. Same world-px-as-screen-px floor pattern as the grab
    /// strip so the × stays a clickable target instead of collapsing to a few
    /// pixels when zoomed out. The button is sized in `layout()`.
    static let closeButtonSize: CGFloat = 14
    static let minScreenCloseButtonPx: CGFloat = 22
    /// Close glyph point size at zoom 1; floored on screen so the × stays
    /// legible when zoomed out (the symbol scales with the tile-view transform,
    /// so its world point size must grow as zoom shrinks to hold screen size).
    static let closeGlyphPointSize: CGFloat = 9
    static let minScreenCloseGlyphPx: CGFloat = 11

    weak var canvas: CanvasNSView?
    var tile: Tile {
        didSet { titleBar?.tile = tile }
    }

    var agentStatus: AgentStatus? {
        didSet { applyShownAgentStatus() }
    }

    /// What the band says instead of `agentStatus` while something outside the
    /// agent's own turns decides it: a watched session's status in another app,
    /// or a paused agent waiting on one (`.plans/79` phase 2).
    var agentStatusOverride: AgentStatus? {
        didSet {
            if agentStatusOverride != oldValue {
                titleBar?.semanticStatusLabel = nil
                applyShownAgentStatus()
            }
        }
    }

    /// The managed turn presenter owns specific phases (Starting / Failed /
    /// Compacting). Other tiles keep the shared coarse status vocabulary.
    func setAgentStatusLabel(_ label: String?) {
        titleBar?.semanticStatusLabel = label
    }

    func setTitleBarCompletedBadgeVisible(_ visible: Bool) {
        titleBar?.showsCompletedBadge = visible
        updatePinnedCompletionBadgeCoverage()
    }

    private var titleBarShowsFinishedTurn = false

    func setTitleBarShowsFinishedTurn(_ finished: Bool) {
        guard titleBarShowsFinishedTurn != finished else { return }
        titleBarShowsFinishedTurn = finished
        titleBar?.agentStatus = titleBarStatus
    }

    var titleBarStatus: AgentStatus? {
        agentStatusOverride ?? (titleBarShowsFinishedTurn ? .done : agentStatus)
    }

    private func applyShownAgentStatus() {
        titleBar?.agentStatus = titleBarStatus
        canvas?.updateAttentionBorder(for: tile.id, status: agentStatusOverride ?? agentStatus)
    }

    /// A quiet "where" after the title — `cmux · read-only` — for a tile whose
    /// session another app holds (`.plans/79` phase 2). nil draws none.
    func setTitleBarWhereMarker(_ text: String?) {
        titleBar?.whereMarker = text
    }

    var qaTitleBarWhereMarker: String? { titleBar?.whereMarker }

    /// Non-empty description of why the tile is in a failed/stale state (e.g. a
    /// lazy-resume recovery error). Surfaced as the tile's tooltip and carried
    /// in `ChromeSnapshot` so a caller can assert it is non-empty.
    var agentStatusErrorMessage: String? {
        didSet { titleBar?.agentStatusErrorMessage = agentStatusErrorMessage }
    }

    var chromeSnapshot: ChromeSnapshot? { titleBar?.snapshot }

    private var accessoryVersion: UInt64 = 0

    func invalidateTitleBarAccessory() {
        accessoryVersion &+= 1
        promoteForIncomingFocus()
    }

    func enableTitleBarActions() { titleBar?.enableActions() }
    var titleBarActionsMenuIsPresented: Bool { titleBar?.actionsMenuIsPresented == true }
    func titleBarActionsPresentationChanged(_ presented: Bool) {}
    var qaActionsMenuController: ChoiceMenuController? { titleBar?.actionsMenuControllerForQA }
    var titleBarActionsButtonForQA: NSView? { titleBar?.actionsButtonForQA }
    var titleBarUsesCustomOverflowForQA: Bool { titleBar?.usesCustomActionsForQA ?? false }

    // MARK: Agent character (plan 110)

    /// Show `agentID`'s character in the header for `snapshot`, or none (nil).
    /// Called by the agent tile when its status or turn changes; cheap to repeat.
    func setAgentCharacter(agentID: UUID?, snapshot: AgentCharacterSnapshot?, characterName: String? = nil,
                           shared: (set: SharedAgentCharacterSet, assignment: AgentCharacterAssignment)? = nil,
                           now: Date = Date()) {
        titleBar?.setCharacter(agentID: agentID, snapshot: snapshot, characterName: characterName, shared: shared, now: now)
    }
    var qaCharacterLayer: CharacterSpriteLayer? { titleBar?.characterLayer }

    /// QA: the backing scale a tile icon's art is fitted for, as a 1x display
    /// would report it; nil reads the window's.
    static var qaCharacterBackingOverride: CGFloat?

    /// The agent's identity colour on its bubble; nil for none.
    func setAgentBubbleTint(_ tint: NSColor?) { titleBar?.bubbleTint = tint }
    var qaAgentBubble: TileAgentBubbleLayer? { titleBar?.bubble }
    /// The view that carries the bubble: in the world plane, above every tile,
    /// so nothing on this tile or a neighbour draws over the icon. It owns the
    /// cursor over the plate.
    private(set) var agentBubbleView: TileAgentBubbleView?

    /// The bubble in this tile's coordinates, while it shows: on the title's
    /// line inside the bar (Inline), or hanging off the top-left corner.
    var agentBubbleFrame: NSRect? {
        guard let titleBar, let rect = titleBar.qaBubbleRect else { return nil }
        return placedAgentBubbleRect(rect, bar: titleBar)
    }

    /// One placement for painting, the plane's icon index, and hit testing. Move
    /// the real header's existing view/layer: its style, tint and animation keep
    /// the same owner. Hanging plates keep their leading overhang, but sit fully
    /// below the viewport edge while pinned instead of being clipped above it.
    private func placedAgentBubbleRect(_ rect: NSRect, bar: TitleBarView) -> NSRect {
        var frame = bar.convert(rect, to: self)
        if let top = stickyHeadTop {
            frame.origin.y = top + (TileAgentBubbleLayer.Plate.hangs(bar.bubble.bubbleStyle)
                ? max(0, (bar.bounds.height - rect.height) / 2) : rect.minY)
        }
        return frame
    }

    /// Whether `local` (tile coordinates) is on the bubble: its plate's visible
    /// outline, never the empty corners of its box. A press there moves the
    /// tile, ahead of any resize band.
    func agentBubbleContains(_ local: NSPoint) -> Bool {
        guard let frame = agentBubbleFrame, let bubble = titleBar?.bubble else { return false }
        // A hovered Orb swells about its centre: what it paints, it takes.
        let grow = frame.width * (bubble.hoverSwell - 1) / 2
        return TileAgentBubbleLayer.Plate.path(bubble.bubbleStyle, in: frame.insetBy(dx: -grow, dy: -grow),
                                               tileRadius: bubble.tileRadius).contains(local)
    }

    /// Put the bubble's view where the bar says the bubble goes: in this tile's
    /// superview, on top. Bubbles stack above every tile (the canvas keeps them
    /// there when it next sorts the plane), and the view is the tile's sibling,
    /// so it hides with it.
    func placeAgentBubble() {
        guard let bubbleView = agentBubbleView else { return }
        guard let titleBar, let rect = titleBar.bubbleRectInBar, let host = superview else {
            if bubbleView.superview != nil { bubbleView.removeFromSuperview() }
            return
        }
        if bubbleView.superview !== host { host.addSubview(bubbleView, positioned: .above, relativeTo: nil) }
        if bubbleView.bubble.superlayer !== bubbleView.layer { bubbleView.adoptBubble() }
        let target = convert(placedAgentBubbleRect(rect, bar: titleBar), to: host)
        if bubbleView.frame.size != target.size { bubbleView.setFrameSize(target.size) }
        if bubbleView.frame.origin != target.origin { bubbleView.setFrameOrigin(target.origin) }
        if bubbleView.isHidden != isHidden { bubbleView.isHidden = isHidden }
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        placeAgentBubble()
    }

    override func viewDidHide() {
        super.viewDidHide()
        placeAgentBubble()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        placeAgentBubble()
    }
    var qaCharacterRect: NSRect? { titleBar?.qaCharacterRect }
    var qaArtFill: CGFloat? { titleBar?.qaArtFill }
    var qaArtScale: (perArt: CGFloat, backing: CGFloat)? { titleBar?.qaArtScale }
    /// QA: the art's body centre in tile coordinates, and where it belongs.
    var qaCharacterBody: (body: NSPoint, target: NSPoint)? {
        guard let titleBar, let body = titleBar.qaCharacterBody else { return nil }
        return (titleBar.convert(body.body, to: self), titleBar.convert(body.target, to: self))
    }
    /// QA: the title's capitals' middle, in tile coordinates.
    var qaTitleCapMiddle: CGFloat? {
        guard let titleBar, let y = titleBar.qaTitleCapMiddle else { return nil }
        return titleBar.convert(NSPoint(x: 0, y: y), to: self).y
    }
    var qaProviderMarkRect: NSRect? { titleBar?.qaProviderMarkRect }
    func qaTitleRectInBar() -> NSRect? { titleBar?.qaTitleRect() }
    func qaStatusPillRectInBar() -> NSRect? { titleBar?.drawnStatusPillRect }
    var titleBarActionsFrameForQA: NSRect? { titleBarActionsFrame }

    private var titleBarActionsFrame: NSRect? {
        guard let titleBar, let frame = titleBar.actionsFrame else { return nil }
        return titleBar.convert(frame, to: self)
    }

    var titleBarActionsAnchor: NSRect? {
        guard let titleBar, let anchor = titleBarActionsFrame else { return nil }
        guard stickyHeadShowing, let stickyHead else { return anchor }
        return anchor.offsetBy(dx: 0, dy: stickyHead.frame.minY - titleBar.frame.minY)
    }

    /// ARRAY_TRANSCRIPT_RENDERER=canvas: while true the title bar's controls are
    /// detached and the bar draws them itself (`NativeViewVectorRenderer`). A
    /// press on the bar while drawn goes to `onPress`, which wakes the real
    /// controls and redelivers it; returning false lets the bar treat it as today.
    func setTitleBarControlsDrawn(_ drawn: Bool, onPress: ((NSEvent) -> Bool)? = nil) {
        titleBar?.onDrawnControlsPress = onPress
        titleBar?.drawsControlsInline = drawn
    }
    var titleBarControlsAreDrawn: Bool { titleBar?.drawsControlsInline ?? false }
    var qaTitleBarView: NSView? { titleBar }
    /// The bar's controls while it draws them itself: detached, each still laid
    /// out at its frame in the bar.
    var qaDrawnTitleBarControls: [NSView] { titleBar?.qaDetachedInlineControls ?? [] }


    func setTitleBarAccessory(_ accessory: NSView?) {
        invalidateTitleBarAccessory()
        titleBar?.setAccessory(accessory)
    }

    /// The compact Terminal toggle an agent tile shows in its band
    /// (`.plans/79-session-handoff`). nil removes it.
    struct FaceSwitchState: Equatable {
        var selected: AgentTileFace
        /// The flip to Terminal is waiting for the turn to end.
        var pendingTerminal = false
        /// Why the other face cannot be shown now. The toggle dims, and a
        /// press still reaches the tile so it can say why.
        var unavailableReason: String?
    }

    func setTitleBarFaceSwitch(_ state: FaceSwitchState?) {
        titleBar?.setFaceSwitch(state)
    }

    /// A session the tile's terminal is running, offered as a move
    /// (`.plans/79`, edge case 4): a quiet "✦ Claude Code" and an "Open as
    /// agent tile" button in the band (`mocks/3-moving-sessions.png`, bottom
    /// right). nil removes both.
    struct SessionActionState: Equatable {
        /// What runs in the terminal: "Claude Code".
        var label: String
        /// The button: "Open as agent tile".
        var action: String
    }

    func setTitleBarSessionAction(_ state: SessionActionState?) {
        titleBar?.setSessionAction(state)
    }

    /// The band's quiet Share button (`.plans/105-collaboration`, round 2).
    func setTitleBarShareAction(_ shown: Bool) {
        titleBar?.setShareAction(shown)
    }
    var onShareRequested: ((TileNSView) -> Void)?
    /// The app's Share for the kinds that share live on their own: a note, a
    /// file, a diff, a browser or a terminal
    /// (`.plans/105-collaboration/SHARE-KINDS.md`). Set once by the app; each
    /// such tile shows the band's Share when it joins a window.
    static var liveShareHandler: ((TileNSView) -> Void)?
    static func sharesLive(_ kind: TileKind) -> Bool {
        switch kind {
        case .note, .file, .diffReview, .browser, .terminal: return true
        default: return false
        }
    }
    var qaTitleBarShareControl: NSView? { titleBar?.qaShareControl }
    /// Where the band's Share button sits, in this tile's coordinates. A
    /// popover hangs from this rect on the tile itself, never from the button:
    /// a resting tile detaches its band controls, and a popover anchored to a
    /// detached view closes.
    var titleBarShareAnchor: NSRect? {
        guard let titleBar, let control = titleBar.qaShareControl else { return nil }
        return convert(control.frame, from: titleBar)
    }

    /// The band's session action was pressed. Terminal tiles route it.
    func sessionActionRequested() {}

    /// QA: how the band's budget placed the session action: labelled, button,
    /// icon, hidden.
    var qaSessionActionMode: String { titleBar?.sessionActionMode.rawValue ?? "hidden" }
    /// QA: the session action's button text, nil when the band offers none.
    var qaSessionActionTitle: String? { titleBar?.qaSessionActionTitle }

    /// Actions VoiceOver offers on the band's always-present controls (× and
    /// ⋯), so they stay reachable when the band has no room for a control of
    /// their own. The tile view itself is not an accessibility element.
    func setTitleBarAccessibilityActions(_ actions: [NSAccessibilityCustomAction]?) {
        titleBar?.setBandAccessibilityActions(actions)
    }

    /// The face toggle was pressed. Agent tiles route this to their flip.
    func faceSwitchRequested(_ face: AgentTileFace) {}

    /// The band's × (and the menu's close item). The base closes; an agent in
    /// its Terminal face confirms first when claude is busy.
    func handleCloseRequest() { onClose?() }

    /// Legacy command-model capture for checks. Presentation witnesses leave
    /// this unset and drive the actual shared Choice panels.
    static var qaMenuPresenter: ((NSMenu) -> Void)?

    /// QA: every band control on screen now, in this view's coordinates.
    var qaBandControlFrames: [(name: String, frame: NSRect)] {
        guard let titleBar else { return [] }
        return titleBar.qaVisibleControls.map { ($0.name, titleBar.convert($0.frame, to: self)) }
    }

    /// QA: how the band's width budget placed the toggle: icon or hidden.
    var qaFaceSwitchMode: String { titleBar?.faceSwitchMode.rawValue ?? "hidden" }
    /// QA: whether the budget left the status pill in the band.
    var qaBandShowsStatusPill: Bool { qaStatusPillRectInBar() != nil }

    var surfacesTitleAccessory: Bool { false }

    /// Surfacing the native title-bar accessory during active zoom gestures removes
    /// AppKit constraints and segmented/popup control redraws from visible native
    /// tiles while keeping the bar visually intact.
    @discardableResult
    func surfaceTitleAccessoryForMotion() -> Bool {
        guard surfacesTitleAccessory, !isFarParked, surfaceResidency == .native,
              let titleBar, !titleBar.isAccessorySurfaced else { return false }
        return titleBar.surfaceAccessory()
    }

    func restoreTitleAccessoryAfterMotion() {
        guard surfaceResidency == .native else { return }
        titleBar?.restoreAccessory()
    }


    var qaAccessoryIsSurfaced: Bool { titleBar?.accessoryIsSurfaced ?? false }
    var qaTitleAccessory: NSView? { titleBar?.nativeAccessory }
    var qaDisplayedTitleAccessory: NSView? { titleBar?.displayedAccessory }
    var surfaceAccessoryBytes: Int { titleBar?.surfaceAccessoryBytes ?? 0 }


    /// Managed agents have an entity-owned conversation name that may change
    /// after this tile was created. Present it without copying it into `Tile.title`,
    /// which remains persistence/fallback state for every tile family.
    func setTitleBarIdentity(title: String?, providerModel: String? = nil) {
        titleBar?.setIdentity(title: title, providerModel: providerModel)
    }

    /// A managed agent's identity colour, washed over the whole title bar and
    /// beneath its text, so the bar reads as the agent's without dimming it.
    func setTitleBarTint(_ tint: NSColor?) {
        titleBar?.identityTint = tint
    }

    var qaTitleBarTint: NSColor? { titleBar?.identityTint }

    /// Action vocabulary is tile-kind specific. A managed agent closes by
    /// detaching its view; unlike a terminal tile, that operation never stops or
    /// archives the underlying entity.
    func setTileActionLabels(close: String, stop: String) {
        titleBar?.setActionLabels(close: close, stop: stop)
    }

    func makeAdditionalTitleBarMenuItems() -> [NSMenuItem] { [] }
    /// The ⋯ menu's Stop, shown disabled with this reason; nil restores it.
    func setStopActionUnavailable(_ reason: String?) { titleBar?.stopActionUnavailableReason = reason }
    /// QA: the ⋯ menu exactly as the title bar builds it.
    func qaTileContextMenu() -> NSMenu? { titleBar?.makeTileContextMenu() }

    // MARK: Title rename

    /// Rename this tile's subject from its title. Only a managed agent has one
    /// (its record's name); every other tile answers false and keeps today's
    /// double-click.
    @discardableResult
    func beginTitleRename() -> Bool { false }

    /// Open the title bar's inline editor. Used by `beginTitleRename` overrides.
    @discardableResult
    func beginTitleEdit(text: String, onCommit: @escaping (String) -> Void) -> Bool {
        titleBar?.beginTitleEdit(text: text, onCommit: onCommit) ?? false
    }

    func endTitleEdit(commit: Bool) { titleBar?.endTitleEdit(commit: commit) }
    var isEditingTitle: Bool { titleBar?.isEditingTitle ?? false }
    var qaTitleEditor: NSTextField? { titleBar?.titleEditorForQA }

    /// Commit whichever title rename is open, as losing focus would. The key
    /// monitor calls this before an app chord consumes the key.
    static func commitActiveTitleEdit() { TitleBarView.activeTitleEditBar?.endTitleEdit(commit: true) }
    static var isAnyTitleEditOpen: Bool { TitleBarView.activeTitleEditBar != nil }

    var titleRectInTileSpaceForQA: NSRect {
        titleBar.map { $0.convert($0.qaTitleRect(), to: self) } ?? .zero
    }

    /// Whether a point in this tile's space is on the drawn title text's rect.
    func titleContains(localPoint: NSPoint) -> Bool {
        guard let titleBar else { return false }
        return titleBar.convert(titleBar.qaTitleRect(), to: self).contains(localPoint)
    }

    /// "Reveal in Finder" for a tile with a backing file: enabled with an action
    /// only while that file exists, disabled (no action) otherwise.
    func makeRevealInFinderMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Reveal in Finder", action: nil, keyEquivalent: "")
        if canvas?.tileRevealURLProvider?(tile.id) != nil {
            item.action = #selector(revealBackingFileInFinder(_:))
            item.target = self
        }
        item.isEnabled = item.action != nil
        return item
    }

    @objc private func revealBackingFileInFinder(_ sender: Any?) {
        guard let canvas, let url = canvas.tileRevealURLProvider?(tile.id) else { return }
        canvas.revealInFinder(url)
    }

    func titleBarContextMenuForQA() -> NSMenu {
        titleBar?.makeTileContextMenu() ?? NSMenu(title: "Tile")
    }

    /// A right-click anywhere on the band opens the tile menu. `hitTest`
    /// claims the band's grab strip for this view, not the title bar, so the
    /// bar's own `menu(for:)` only ever answered clicks on its controls — and
    /// where ⋯ has left a narrow band, this is how its menu stays reachable.
    override func menu(for event: NSEvent) -> NSMenu? {
        let local = convert(event.locationInWindow, from: nil)
        guard let titleBar, local.y < grabHeightInLocalCoordinates || agentBubbleContains(local) else { return super.menu(for: event) }
        return titleBar.makeTileContextMenu()
    }

    override func rightMouseDown(with event: NSEvent) {
        if let present = Self.qaMenuPresenter, let menu = menu(for: event), menu.title == "Tile" {
            present(menu)
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        if tile.kind == .managedAgent, agentBubbleContains(local), let titleBar {
            titleBar.showStyledContextActions(at: local, anchor: self)
            return
        }
        if tile.kind == .managedAgent, local.y >= 0, local.y < grabHeightInLocalCoordinates, let titleBar {
            titleBar.showStyledContextActions(at: titleBar.convert(event.locationInWindow, from: nil))
            return
        }
        super.rightMouseDown(with: event)
    }

    /// Invoked when the user clicks the title bar's × button. The app sets
    /// this to its tile-delete orchestrator at install time.
    var onClose: (() -> Void)?
    var onStopRun: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
        super.mouseEntered(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
        super.mouseExited(with: event)
    }

    private var titleBar: TitleBarView?
    private var cornerOverlay: CornerOverlayView?
    private var affordanceOverlay: AffordanceOverlayView?
    private(set) var contentView: NSView?

    // MARK: - Surface residency (.plans/36)

    enum SurfaceResidency {
        /// The real body is the content view. Everything about the tile behaves as
        /// it always has: cursor rects, selection, IME, tooltips, the accessibility
        /// tree, and anything that walks the view hierarchy.
        case native
        /// The content view is a `TileSurfaceHostView` and the real body is parked
        /// outside the world plane, still laid out and still receiving its stream —
        /// just somewhere a camera step cannot reach it.
        case surfaced
    }

    private(set) var surfaceResidency: SurfaceResidency = .native
    private(set) var parkedBody: NSView?
    /// Parked only because the tile is far off screen: a blank stand-in, no
    /// surface. Everything that promotes a surfaced tile on contact (hitTest,
    /// focus, accessibility, a resize) treats this one the same way.
    private(set) var isFarParked = false
    /// Views whose backing stores were dropped when the body was far-parked.
    private var parkReleasedBacking: [ParkedBackingStore.Weak] = []
    private var surfaceHost: TileSurfaceHostView?

    /// The host is RETAINED across gestures, not rebuilt on every demotion.
    ///
    /// This is worth 4x of the gesture-start transition. A fresh host means a fresh
    /// `CALayer` with a fresh ~2 MB texture, and the first composite after that has
    /// to upload it: measured at 115 ms to enter motion with 12 tiles, against 25 ms
    /// for the same step natively, with an IDENTICAL 12 transcript layout passes in
    /// both — so the cost was never layout, it was building and uploading twelve
    /// textures that had already been built for the previous gesture.
    private var retainedSurfaceHost: TileSurfaceHostView?

    /// The body a surface may replace, or nil for a family that must never be
    /// surfaced. **nil by default on purpose**: opting in is per-family and each
    /// one owes its own pixel-equivalence witness, so a new tile kind cannot start
    /// rendering from a cache by inheriting it.
    var surfaceableBody: NSView? { nil }

    /// The body far parking may move to the park. No picture is taken, so a family
    /// whose body cannot be faithfully pictured may still park.
    var farParkableBody: NSView? { surfaceableBody }

    /// The family's content revision, for freshness. nil means "cannot say", which
    /// is treated as stale — the safe direction.
    var surfaceContentRevision: UInt64? { nil }

    /// Is this tile's body repainting itself on its own clock right now?
    ///
    /// A surface freezes whatever it captured, so a tile that animates while nobody
    /// touches it — an elapsed reading counting up, a spinner — must keep its real
    /// body no matter how quiet it looks by every other measure. This is the clause
    /// that makes "quiet" mean "not changing" rather than "no events arrived".
    var surfaceIsAnimating: Bool { false }

    /// Does this family's body ALWAYS paint something of its own?
    ///
    /// True means a flat, uniform bake is proof the body failed to draw — an
    /// unmaterialised transcript, a body that has not laid out, a dropped backing
    /// store — and the surface must be refused rather than shown. False is the
    /// safe default: an empty note or an unloaded file tile bakes uniform and
    /// that picture is perfectly faithful.
    var surfaceBakeExpectsContent: Bool { false }

    /// Window-occlusion feed, dispatched by the canvas when its window stops
    /// being visible on the active space (and again when it returns). Base is a
    /// no-op; families that own render loops (terminals) override it to pause
    /// them — a fully occluded window should cost nothing to composite.
    func windowOcclusionChanged(visible: Bool) {
        windowVisibleState = visible
        refreshRendererVisibility()
    }

    // MARK: - Renderer visibility (window AND viewport)

    private(set) var windowVisibleState = true
    private(set) var viewportVisibleState = true
    private var appliedRendererVisibility = true
    private var rendererVisibilityListeners: [(token: ObjectIdentifier, apply: (Bool) -> Void)] = []

    /// A GPU renderer runs only while the window can be seen AND the tile is
    /// near the viewport. Output keeps flowing into the terminal while hidden,
    /// so the first frame after a reveal is current.
    var rendererVisible: Bool { windowVisibleState && viewportVisibleState }

    /// Ghostty runtimes this tile hosts; the base class drives their occlusion.
    var ghosttyRuntimesForVisibility: [GhosttyTerminalRuntime] { [] }

    /// Does this tile host a Ghostty surface at all? Lets the canvas skip the rest.
    var hostsGhosttySurface: Bool { !ghosttyRuntimesForVisibility.isEmpty || !rendererVisibilityListeners.isEmpty }

    /// The canvas's viewport signal (margin included). Called on edges only.
    final func setViewportVisible(_ visible: Bool) {
        guard visible != viewportVisibleState else { return }
        viewportVisibleState = visible
        refreshRendererVisibility()
    }

    /// Re-assert the combined state, for hosts that appear after the tile.
    final func refreshRendererVisibility(force: Bool = false) {
        let visible = rendererVisible
        guard force || visible != appliedRendererVisibility else { return }
        appliedRendererVisibility = visible
        for runtime in ghosttyRuntimesForVisibility { runtime.setRendererOccluded(!visible) }
        for listener in rendererVisibilityListeners { listener.apply(visible) }
    }

    /// A surface installed late (a face switch) cannot trust `viewportVisibleState`:
    /// the canvas skips tiles that host no surface, so it may be from before the
    /// camera last moved. Ask the canvas to recompute it from the frame now.
    final func resyncViewportVisibilityWithCanvas() {
        var ancestor = superview
        while let view = ancestor, !(view is CanvasNSView) { ancestor = view.superview }
        (ancestor as? CanvasNSView)?.updateRendererViewportVisibility(full: true)
    }

    /// A view inside this tile that owns its own surface (the shared mirror).
    final func addRendererVisibilityListener(_ owner: AnyObject, apply: @escaping (Bool) -> Void) {
        let token = ObjectIdentifier(owner)
        rendererVisibilityListeners.removeAll { $0.token == token }
        rendererVisibilityListeners.append((token, apply))
        apply(rendererVisible)
    }

    final func removeRendererVisibilityListener(_ owner: AnyObject) {
        let token = ObjectIdentifier(owner)
        rendererVisibilityListeners.removeAll { $0.token == token }
    }

    /// Re-assert the window's CURRENT occlusion the moment this tile joins a
    /// window.
    ///
    /// The canvas dispatches occlusion changes over `worldPlane.subviews`, so a
    /// tile that is not in the plane when the window becomes visible never hears
    /// the resume — and nothing tells it later, because the canvas only fires on
    /// a CHANGE. A terminal removed by a workspace switch or a zone teardown
    /// while the window was occluded therefore came back with its renderer still
    /// paused: a frozen tile whose shell was perfectly alive, recoverable only by
    /// closing it. Occlusion is state, not an event, so it is asked for on
    /// arrival rather than remembered across an absence.
    ///
    /// A missing canvas defaults to VISIBLE. The failure direction matters: the
    /// wrong answer here costs a few frames of compositing, never a frozen tile.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            titleBar?.dismissActionsMenu()
            return
        }
        if onShareRequested == nil, Self.sharesLive(tile.kind), let handler = Self.liveShareHandler {
            onShareRequested = handler
            setTitleBarShareAction(true)
        }
        windowOcclusionChanged(visible: canvas?.windowOcclusionVisible ?? true)
    }

    /// Scroll positions the baked picture depends on, in a stable order.
    ///
    /// Families name their own scroll owners rather than the base class walking the
    /// subtree: `currentSurfaceRevision` is polled per tile per residency pass, and
    /// traversing a whole transcript's view tree 10 times a second per tile is the
    /// kind of cost this program exists to remove. Empty means "nothing here
    /// scrolls", which is correct for a tile whose body cannot scroll.
    var surfaceScrollOffsets: [CGPoint] { [] }

    /// The revision a surface must match to be shown for this tile right now.
    var currentSurfaceRevision: TileSurfaceRevision? {
        guard let body = surfaceableBody, let version = surfaceContentRevision else { return nil }
        return TileSurfaceRevision(
            contentVersion: version,
            bodySize: body.bounds.size,
            appearanceName: body.effectiveAppearance.name.rawValue,
            appThemeID: AppTheme.current.rawValue,
            accessoryVersion: accessoryVersion
        )
    }

    /// Swap the real body for `surface` and park the body in `park`.
    ///
    /// Returns false and changes nothing if this tile is not in a state where that
    /// is safe — already surfaced, no surfaceable body, or a body that is not
    /// actually the current content view. Callers treat false as "stay native".
    @discardableResult
    /// Swap the shown picture for a slimmed copy of itself WITHOUT leaving the
    /// surfaced state: no promote, no park round trip, no flip. The old host held
    /// the only other reference to the dense image, so replacing it is what
    /// actually frees the bytes the slim exists to reclaim.
    func adoptSlimmedSurface(_ surface: TileSurface, backingScale: CGFloat) {
        guard surfaceResidency == .surfaced else { return }
        let host = TileSurfaceHostView(
            surface: surface.image, bakedScale: surface.bakedScale, backingScale: backingScale
        )
        retainedSurfaceHost = host
        installContentView(host)
        surfaceHost = host
    }

    func demoteBodyToSurface(_ surface: TileSurface, park: NSView, backingScale: CGFloat) -> Bool {
        guard surfaceResidency == .native,
              let body = surfaceableBody,
              body === contentView else { return false }
        let bodySize = body.bounds.size
        // Three timestamps, accumulated statically. A demotion measured 4.5 ms per
        // tile BEFORE any layout pass ran, and two guesses at which call owned that
        // were already wrong — so the calls are timed rather than reasoned about.
        // Four `systemUptime` reads against a 4.5 ms operation is not a measurement
        // that changes what it measures.
        let t0 = ProcessInfo.processInfo.systemUptime
        let host: TileSurfaceHostView
        if let reusable = retainedSurfaceHost,
           reusable.surface === surface.image,
           reusable.bakedScale == surface.bakedScale {
            host = reusable
        } else {
            host = TileSurfaceHostView(
                surface: surface.image, bakedScale: surface.bakedScale, backingScale: backingScale
            )
            retainedSurfaceHost = host
        }
        let t1 = ProcessInfo.processInfo.systemUptime
        // `setContentView` unparents the outgoing body, so the park has to adopt it
        // immediately afterwards or it stops being laid out and stops streaming —
        // which is the entire property this design depends on.
        if surfacesTitleAccessory { titleBar?.surfaceAccessory() }
        installContentView(host)
        let t2 = ProcessInfo.processInfo.systemUptime
        body.frame = CGRect(origin: .zero, size: bodySize)
        park.addSubview(body)
        let t3 = ProcessInfo.processInfo.systemUptime
        Self.qaDemoteHostMs += (t1 - t0) * 1_000
        Self.qaDemoteContentSwapMs += (t2 - t1) * 1_000
        Self.qaDemoteParkMs += (t3 - t2) * 1_000
        parkedBody = body
        surfaceHost = host
        surfaceResidency = .surfaced
        return true
    }

    /// The chrome a far park takes off the tile, beside the body. Subclasses add
    /// what they mount directly on `self`. Out of the world plane, none of it is
    /// in AppKit's zoom backing cascade.
    var farParkedChrome: [NSView] {
        ([titleBar, cornerOverlay, underBar, ownershipOutline, affordanceOverlay, stickyHead] as [NSView?]).compactMap { $0 }
    }
    /// The tile's subviews, back to front, when its chrome was taken off.
    private var farParkedOrder: [NSView] = []
    /// A theme or corner-style change walked the window while the chrome was out of it.
    private var farParkedChromeIsStale = false

    private func detachFarParkedChrome() {
        farParkedOrder = subviews
        farParkedChromeIsStale = false
        for view in farParkedChrome { view.removeFromSuperview() }
    }

    /// Put the chrome back in the order it was taken off, before the body goes in:
    /// `installContentView` then places the body as it does on any tile. Chrome
    /// made while parked (a new outline) goes on top, as it does on any tile.
    private func restoreFarParkedChrome() {
        let chrome = farParkedChrome
        let order = farParkedOrder.filter { view in view.superview === self || chrome.contains { $0 === view } }
        farParkedOrder = []
        var below: NSView?
        for view in order {
            if view.superview !== self { addSubview(view, positioned: below == nil ? .below : .above, relativeTo: below) }
            below = view
        }
        for view in chrome where view.superview !== self { addSubview(view) }
    }

    /// The walks that apply a theme or a corner style cover the views in a window.
    /// Between two themes of one appearance AppKit sends the returned views nothing.
    private func refreshReturnedChromeStyle() {
        guard farParkedChromeIsStale else { return }
        farParkedChromeIsStale = false
        for view in farParkedChrome { CornerStyleController.refresh(view) }
    }

    /// Park the body while the tile is far off screen, with nothing in its place.
    ///
    /// Zooming resizes the world plane, and AppKit then walks every view inside it
    /// — on screen or not — re-snapping each scroll view's clip. A live tile no one
    /// can see paid that on every camera step. No bake: nobody is looking, and
    /// the body keeps laying out and streaming in the park.
    @discardableResult
    func parkBodyFarOffscreen(park: NSView) -> Bool {
        guard surfaceResidency == .native,
              let body = farParkableBody,
              body === contentView else { return false }
        let bodySize = body.bounds.size
        if surfacesTitleAccessory { titleBar?.surfaceAccessory() }
        detachFarParkedChrome()
        body.removeFromSuperview()
        contentView = nil
        body.frame = CGRect(origin: .zero, size: bodySize)
        park.addSubview(body)
        parkedBody = body
        surfaceResidency = .surfaced
        isFarParked = true
        farParkStateDidChange()
        if ParkedBackingStore.releaseEnabled {
            // One turn later: the reparent above leaves each layer with a
            // display pending that the next commit would answer by redrawing
            // what was just dropped (measured: 0 KB before the flush, the full
            // tile after it).
            DispatchQueue.main.async { [weak self, weak body] in
                guard let self, let body, self.isFarParked, self.parkedBody === body,
                      self.parkReleasedBacking.isEmpty else { return }
                self.parkReleasedBacking = ParkedBackingStore.release(in: body)
            }
        }
        // Plan 110: nobody can see a far-parked tile; its character holds still.
        titleBar?.setCharacterHeld(true)
        return true
    }

    /// A subclass can wake work held while its body was in the off-screen park.
    func bodyDidPromoteToNative() {}

    /// Put the real body back. Idempotent, and safe to call from anywhere —
    /// including `hitTest`, which is how a click during the settle window reaches
    /// the real body instead of being swallowed by a picture of it.
    func promoteBodyToNative() {
        guard surfaceResidency == .surfaced, let body = parkedBody else { return }
        let start = ProcessInfo.processInfo.systemUptime
        // Not parked from here on: the install below lays the real body out.
        let wasFarParked = isFarParked
        isFarParked = false
        farParkStateDidChange()
        body.removeFromSuperview()
        if wasFarParked { restoreFarParkedChrome() }
        installContentView(body)
        Self.qaPromoteMs += (ProcessInfo.processInfo.systemUptime - start) * 1_000
        parkedBody = nil
        titleBar?.setCharacterHeld(false)
        if !parkReleasedBacking.isEmpty {
            ParkedBackingStore.restore(parkReleasedBacking)
            parkReleasedBacking = []
        }
        // `surfaceHost` tracks what is INSTALLED; `retainedSurfaceHost` keeps the
        // view and its uploaded texture alive for the next gesture.
        surfaceHost = nil
        surfaceResidency = .native
        titleBar?.restoreAccessory()
        if wasFarParked {
            refreshReturnedChromeStyle()
            invalidateAppliedZoomChromeState()
            if let cornerOverlay, cornerOverlay.frame != bounds { cornerOverlay.frame = bounds }
            if let affordanceOverlay, affordanceOverlay.frame != bounds { affordanceOverlay.frame = bounds }
            layoutChrome()
            layoutContentView()
            layoutOwnershipMark()
        }
        bodyDidPromoteToNative()
    }

    /// Drop the retained host and its texture. For teardown and for a tile whose
    /// surface will never be shown again — holding one costs a body's worth of
    /// pixels.
    func discardRetainedSurfaceHost() {
        guard surfaceResidency == .native else { return }
        retainedSurfaceHost = nil
    }

    /// QA: where a demotion's time actually goes, summed across every tile.
    /// Static because the question is about the transition as a whole, not one tile.
    static var qaDemoteHostMs = 0.0
    static var qaDemoteContentSwapMs = 0.0
    static var qaDemoteParkMs = 0.0
    static var qaPromoteMs = 0.0

    static func qaResetDemoteTiming() {
        qaDemoteHostMs = 0
        qaDemoteContentSwapMs = 0
        qaDemoteParkMs = 0
        qaPromoteMs = 0
    }

    var qaSurfaceHostBackingCallbackCount: Int { surfaceHost?.qaBackingCallbackCount ?? 0 }

    /// Motion benchmark only (`CANVAS_MOTION_BARE_TILES=1`): leave a surfaced tile as
    /// its one surface view, to measure zoom when every tile is a single view.
    @discardableResult
    func qaStripToSurfaceForMotionCeiling() -> Bool {
        guard surfaceResidency == .surfaced, let contentView else { return false }
        for view in subviews where view !== contentView { view.removeFromSuperview() }
        return true
    }
    var qaSurfaceHostContentsScaleChangeCount: Int { surfaceHost?.qaContentsScaleChangeCount ?? 0 }
    var qaParkedBody: NSView? { parkedBody }

    /// The installed surface host's geometry and animation state, for the
    /// swap-rendering witnesses. `qaSurfaceHostExpectedLayerFrame` is where the
    /// hosted root layer has to be for the picture to land exactly where the body
    /// drew: AppKit's own convention for a view's root layer, i.e. the view's
    /// frame in its superlayer's space.
    var qaSurfaceHostLayerFrame: CGRect? { surfaceHost?.qaSurfaceLayerFrame }
    var qaSurfaceHostLayerAnimationKeys: [String] { surfaceHost?.qaSurfaceLayerAnimationKeys ?? [] }
    var qaSurfaceHostFrame: CGRect? { surfaceHost?.frame }
    var qaSurfaceHostBounds: CGRect? { surfaceHost?.bounds }

    /// Debug-draw mode, default off and set only by the Component Lab: overlays
    /// the interaction hitboxes (move-grab strip, resize edge bands, corner
    /// zones, close-button target) plus live screen-px metrics, so the otherwise
    /// invisible affordances can be seen and tuned. Never enabled in normal use;
    /// the overlay is hit-transparent so it never intercepts events.
    var showsInteractionAffordances = false {
        didSet {
            guard showsInteractionAffordances != oldValue else { return }
            if showsInteractionAffordances {
                installAffordanceOverlay()
            } else {
                affordanceOverlay?.removeFromSuperview()
                affordanceOverlay = nil
            }
        }
    }
    private var dragKind: DragKind = .none
    private var dragLastWindowPoint: CGPoint = .zero
    private var mouseDraggedSinceDown = false
    /// An agent header drag's reference watch; nil for every other drag.
    private var agentReferenceDrag: AgentReferenceDrag?
    /// Raw gesture geometry is world-space so rebasing a growing zone cannot
    /// feed a snap or a zone-origin correction back into the pointer delta.
    private var moveFreeWorldFrame: TileFrame?
    private var resizeFreeFrame: TileFrame?
    private var magneticTarget: MagneticPlacement.Target?
    private var dragSnapTarget: TileFrame?

    nonisolated override var isFlipped: Bool { true }
    init(tile: Tile) {
        self.tile = tile
        self.agentStatus = nil
        super.init(frame: .zero)
        WorkspaceSwitchCounters.tileViewsBuilt += 1
        wantsLayer = true
        if class_getMethodImplementation(type(of: self), #selector(NSView.draw(_:)))
            == class_getMethodImplementation(TileNSView.self, #selector(NSView.draw(_:))) {
            layerContentsRedrawPolicy = .never
        }
        applyTokens()
        layer?.borderWidth = CGFloat(LineWidth.hairline)
        // P1.11: `Radius.container`, per Metrics' own mapping table (6 → 10). The
        // tile CONTAINS cards, and P1.10 moved those to `Radius.card` (6) — this is
        // the other half of righting the inverted nesting.
        layer?.cornerRadius = Radius.container
        layer?.masksToBounds = true

        let bar = TitleBarView(tile: tile, agentStatus: agentStatus)
        // Manual framing (not constraints) like the content view: under the
        // canvas's frame/bounds zoom transform, Auto Layout lays constraint-based
        // subviews out in the frame (screen) coordinate space, so a constrained
        // bar would shrink with zoom. Framing it from `bounds` (world units) in
        // `layout()` keeps it spanning the full world width at the floored height.
        bar.translatesAutoresizingMaskIntoConstraints = true
        bar.autoresizingMask = []
        bar.onCloseRequested = { [weak self] in self?.handleCloseRequest() }
        bar.onFaceTogglePressed = { [weak self] face in self?.faceSwitchRequested(face) }
        bar.onSessionActionPressed = { [weak self] in self?.sessionActionRequested() }
        bar.onSharePressed = { [weak self] in
            guard let self else { return }
            self.onShareRequested?(self)
        }
        bar.onStopRunRequested = { [weak self] in self?.onStopRun?() }
        // Plan 110 › size: a character's size grows its bar; the body moves down.
        bar.onHeaderScaleChange = { [weak self] in self?.needsLayout = true }
        bar.additionalMenuItemsProvider = { [weak self] in
            guard let self else { return [] }
            // A tile lent to a shared area also offers the area's actions.
            return makeAdditionalTitleBarMenuItems() + (canvas?.sharedAreaMenuItemsProvider?(tile.id) ?? [])
        }
        bar.onActionsMenuPresentationChange = { [weak self] presented in
            self?.titleBarActionsPresentationChanged(presented)
        }
        addSubview(bar)
        self.titleBar = bar
        // The agent's bubble draws above every tile, so it lives in a view
        // beside the tile in the world plane (hidden until there is an icon).
        agentBubbleView = TileAgentBubbleView(bubble: bar.bubble, tile: self)
        bar.onBubbleChange = { [weak self] in self?.placeAgentBubble() }

        installCornerOverlay()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// P1.9: every layer colour this view owns, assigned from scratch. Subclasses
    /// override and call `super` — a subclass that paints the tile body from
    /// somewhere else (the terminal's theme background) must re-assert it here or
    /// the next appearance change puts this default back.
    ///
    /// P1.11: the values are `DesignTokens`. The outline is `borderStrong`, not
    /// `border`: this edge is the whole "canvas looks like mush" defect —
    /// white@0.25 on white@0.10 measured **1.68:1**, so a tile had no visible
    /// boundary at all. `borderStrong` on `canvas` measures 6.91:1 light / 6.09:1
    /// dark (P1.3's provenance table), and `--ui-contrast-check` asserts it.
    func applyTokens() {
        // Corner style (Settings › Appearance › Corner style): the tile radius.
        layer?.applyCorner(.tile)
        layer?.backgroundColor = SurfaceToken.tileBody.color.cgColor(in: self)
        layer?.borderColor = LineToken.borderStrong.color.cgColor(in: self)
        // The tile stays in the window while its chrome is out of it, so a theme
        // or corner-style walk still reaches this.
        if isFarParked { farParkedChromeIsStale = true }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTokens()
    }

    /// P1.11: the token application shared by every content tile whose body is a
    /// mono `NSTextView` on the tile surface — note, file, run artifacts, diff.
    /// Each of those five files had independently re-declared the same
    /// `white:0.10` fill and `white:0.90` text; this is the one place that pair
    /// now lives, so they cannot drift apart again.
    ///
    /// `NSTextView.backgroundColor`/`.textColor` are `NSColor` properties rather
    /// than layer colours, so they are invisible to `UIProbeAppearance`'s sentinel
    /// sweep — `runDocumentTileTokenCheck` reads them back per appearance instead.
    /// QA (P1.11): the status pill's laid-out rect and the leading edge of the drag
    /// handle, forwarded from the private title bar so `runTitleBarPillLayoutCheck`
    /// can assert the pill clears the dots. `nil` if the bar is gone.
    func qaStatusPillRect(for status: AgentStatus) -> NSRect? { titleBar?.qaStatusPillRect(for: status) }
    var qaDragHandleLeadingX: CGFloat? { titleBar?.qaDragHandleLeadingX }
    var qaTitleBarLayoutPasses: Int { titleBar?.qaLayoutPasses ?? 0 }
    /// The rect the tile title is really drawn into. `agentStatus` has to be set on
    /// the bar first — the title's available width depends on the pill.
    var qaTitleRect: NSRect? { titleBar?.qaTitleRect() }
    /// Exact rendered title bounds in tile coordinates, for title gestures.
    var titleHitRect: NSRect? {
        guard let titleBar else { return nil }
        return titleBar.convert(titleBar.renderedTitleRect, to: self)
    }
    func applyDocumentTokens(to textView: NSTextView) {
        textView.backgroundColor = SurfaceToken.tileBody.color.nsColor(in: self)
        textView.textColor = TextToken.textPrimary.color.nsColor(in: self)
        textView.insertionPointColor = TextToken.textPrimary.color.nsColor(in: self)
    }

    private func installCornerOverlay() {
        let overlay = CornerOverlayView(frame: bounds)
        overlay.translatesAutoresizingMaskIntoConstraints = true
        overlay.autoresizingMask = [.width, .height]
        addSubview(overlay)
        self.cornerOverlay = overlay
    }

    private func installAffordanceOverlay() {
        guard affordanceOverlay == nil else { return }
        let overlay = AffordanceOverlayView(frame: bounds)
        overlay.translatesAutoresizingMaskIntoConstraints = true
        overlay.autoresizingMask = [.width, .height]
        if !isFarParked {
            addSubview(overlay)  // topmost — installed after chrome/content/corner
        }
        affordanceOverlay = overlay
        updateAffordanceOverlay()
    }

    private func updateAffordanceOverlay() {
        affordanceOverlay?.metrics = affordanceMetrics()
    }

    /// The live interaction geometry, in world units + the derived on-screen px
    /// (world × zoom). The overlay draws from this and the self-check asserts the
    /// screen-px floors hold across zoom (the docs/25 dead-corner/grab regression).
    func affordanceMetrics() -> TileAffordanceMetrics {
        let zoom = max(0.0001, CGFloat(canvas?.viewport.zoom ?? 1))
        let m = resizeMarginInLocalCoordinates
        return TileAffordanceMetrics(
            zoom: zoom,
            resizeEdgeWorld: m,
            cornerWorld: max(Self.cornerHoverSize, 2 * m),
            grabWorld: grabHeightInLocalCoordinates,
            closeWorld: closeButtonWorldSize,
            closeFrame: qaCloseButtonFrame,
            zPosition: tile.zPosition
        )
    }

    var qaAffordanceOverlayInstalled: Bool { affordanceOverlay != nil }

    /// Subclasses install their content view via this entry point so the
    /// title bar stays on top and the body is automatically resized.
    func setContentView(_ view: NSView) {
        // A family installing a new body (a mode switch, a reload) while its old
        // one is parked: give the old one back first, or residency keeps pointing
        // at a view the tile no longer shows.
        if surfaceResidency == .surfaced { promoteBodyToNative() }
        installContentView(view)
    }

    /// The residency transitions' own swap, which must not promote.
    private func installContentView(_ view: NSView) {
        // The old body may already live inside the new one (Edit's editor, now a
        // pane of Split): only take it off if it is still this tile's own child.
        if let old = contentView, old.superview === self { old.removeFromSuperview() }
        contentView = view
        view.translatesAutoresizingMaskIntoConstraints = true
        view.autoresizingMask = []
        // Place the body below the corner overlay so the corner brackets
        // remain visible above any tile content. Manual layout keeps the body
        // in world coordinates when the tile view's frame is AppKit-scaled by
        // a frame/bounds transform during canvas zoom.
        if let cornerOverlay {
            addSubview(view, positioned: .below, relativeTo: cornerOverlay)
        } else {
            addSubview(view)
        }
        if let titleBar {
            addSubview(titleBar, positioned: .above, relativeTo: view)
        }
        // The pinned head stays over everything the tile draws, the bar included:
        // in the band where it takes over from the real header the two overlap.
        if let stickyHead {
            addSubview(stickyHead, positioned: .above, relativeTo: nil)
        }
        layoutContentView()
    }

    /// QA: how many times AppKit has actually laid this tile out.
    ///
    /// Distinct from `qaCanvasLayoutInvalidationCount`, which counts the canvas
    /// ASKING for a relayout. This counts the traversal ARRIVING, whoever sent it —
    /// and during a zoom most of it arrives from the window's own display-cycle
    /// layout pass, not from any call of ours. A 30-second sample of a real pinch
    /// (2026-08-14) put its largest single block in
    /// `NSWindow _layoutViewTree -> layoutSubtreeIfNeeded`, recursing through every
    /// mounted tile; nothing counted that, which is why `canvas.zoom` could report
    /// a fixed canvas as cheap while a real one was choppy.
    private(set) var qaLayoutPassCount = 0

    override func layout() {
        qaLayoutPassCount += 1
        super.layout()
        if let cornerOverlay, cornerOverlay.frame != bounds { cornerOverlay.frame = bounds }
        if let affordanceOverlay, affordanceOverlay.frame != bounds { affordanceOverlay.frame = bounds }
        layoutChrome()
        layoutContentView()
        layoutOwnershipMark()
        updateAffordanceOverlay()
        recordAppliedZoomChromeState()
    }

    /// Drive the title-bar height + close-button size from the current zoom so
    /// their on-screen size stays in a usable band. The tile view's `bounds` is
    /// world-sized and AppKit scales the whole subtree by `zoom`, so a world
    /// height `H` renders at `H*zoom` px; framing the bar from `bounds` at the
    /// floored world height holds the screen size at the `minScreen*` floors when
    /// zoomed out (and spans the full world width — see init for why not Auto
    /// Layout).
    private func layoutChrome() {
        let barHeight = chromeBarHeight
        let barFrame = NSRect(x: 0, y: 0, width: bounds.width, height: barHeight)
        let chrome = zoomChromeScale
        titleBar?.iconTaper = iconTaper
        if titleBar?.frame != barFrame || titleBar?.zoomChromeScale != chrome {
            titleBar?.zoomChromeScale = chrome
            titleBar?.frame = barFrame
            // Bar height or chrome scale changed (zoom crossed the floor) →
            // lay out and redraw the title + dots at the new chrome scale. A
            // Medium or Large bar can keep its height while the scale moves.
            titleBar?.needsLayout = true
            titleBar?.invalidateChrome()
            if stickyHeadTop != nil { layoutStickyHead() }
        }
        titleBar?.applyCloseButtonSizing(buttonSize: closeButtonWorldSize, glyphPointSize: closeGlyphWorldPointSize)
        titleBar?.silenceFrameChangeNotifications()
        titleBar?.applyOverflowGlyphWidth(overflowGlyphWorldWidth)
        layoutUnderBar()
        // Repair the bar-above-body z-order only when it is actually wrong.
        // `addSubview(_:positioned:)` is a remove+insert that reorders the
        // backing sublayers even when the order is already correct, and this
        // path runs per visible tile on every camera step — an unconditional
        // reinsertion here put a sublayer reorder on every PAN event, which no
        // layout or redraw counter could see.
        if let titleBar, titleBar.superview === self,
           let contentView, contentView.superview === self,
           let barIndex = subviews.firstIndex(of: titleBar),
           let contentIndex = subviews.firstIndex(of: contentView),
           barIndex < contentIndex {
            qaChromeZOrderRepairCount += 1
            addSubview(titleBar, positioned: .above, relativeTo: contentView)
        }
    }

    /// Counts the times `layoutChrome` had to re-order the title bar above the
    /// body. A camera step over a settled tile must never raise this — the
    /// unconditional reinsertion it replaces was invisible to every other
    /// counter.
    private(set) var qaChromeZOrderRepairCount = 0

    /// QA: times the real body (not a parked stand-in) was given a new size,
    /// which is what re-tiles its scroll views (`--tidy-offscreen-defer-check`).
    private(set) var qaBodyResizeCount = 0
    /// QA: the installed body's frame (a parked tile's is its empty stand-in).
    var qaContentViewFrame: CGRect? { isFarParked ? nil : contentView?.frame }

    private var hasDeferredUnderBarContentLayout = false

    private func layoutContentView() {
        hasDeferredUnderBarContentLayout = false
        // An under-bar reserves its readable chrome growth. Plain tiles retain
        // the stable body origin; no-op assignments still leave layout alone.
        let barHeight = contentTopInsetWorldHeight
        let nextFrame = NSRect(x: 0, y: barHeight, width: bounds.width, height: max(0, bounds.height - barHeight))
        if contentView?.frame != nextFrame {
            if !isFarParked, contentView?.frame.size != nextFrame.size { qaBodyResizeCount += 1 }
            contentView?.frame = nextFrame
        }
    }

    /// Update the cached `tile` model and re-display the title bar. The
    /// canvas drives view-frame updates separately from this.
    func sync(tile: Tile) {
        self.tile = tile
    }

    // MARK: - Sticky head

    /// A pinned copy of this tile's header, shown while the real one is above the
    /// top of the screen and the body is still on it (`CanvasNSView`'s sticky
    /// heads). Built on first use, so a tile that never crosses the top edge
    /// carries nothing.
    private var stickyHead: TileStickyHeadView?
    private var stickyHeadTop: CGFloat?

    /// `top` is the tile-local y of the top of the tile's visible part; nil hides
    /// the head. Writes nothing when nothing moved.
    func setStickyHeadTop(_ top: CGFloat?) {
        if isFarParked {
            stickyHeadTop = nil
            stickyHead?.isHidden = true
            return
        }
        // The plane's bounds origin round-trips through its zoom scale. Treat
        // subpixel float noise as the same offset, just like the camera writer:
        // an unchanged world Y must not reframe heads on every zoom tick.
        if let top, let previous = stickyHeadTop, abs(top - previous) < 0.001 { return }
        guard top != stickyHeadTop else { return }
        stickyHeadTop = top
        if top != nil, stickyHead == nil, let titleBar {
            let head = TileStickyHeadView(tile: self, bar: titleBar)
            head.isHidden = true
            addSubview(head, positioned: .above, relativeTo: nil)
            titleBar.stickyMirror = head
            stickyHead = head
        }
        invalidateAppliedZoomChromeState()
        layoutStickyHead()
    }

    private func layoutStickyHead() {
        if StickyHeadWorkCounters.isEnabled {
            StickyHeadWorkCounters.layoutRequests += 1
            if stickyHeadTop == nil { StickyHeadWorkCounters.unpinnedLayoutRequests += 1 }
        }
        guard let stickyHead else { return }
        defer { placeAgentBubble() }
        guard let top = stickyHeadTop, let titleBar else {
            // A head under a press only turns invisible. AppKit delivers a
            // press's drags and release to the view that took the press, and
            // never to a hidden one: hiding it the moment the real header came
            // back on screen stranded the move half-done, its gesture never
            // ended. The release hides it (`stickyHeadPressEnded`).
            if stickyHead.isPressing {
                if stickyHead.alphaValue != 0 { stickyHead.alphaValue = 0 }
            } else if !stickyHead.isHidden {
                stickyHead.isHidden = true
            }
            return
        }
        let frame = NSRect(x: titleBar.frame.minX, y: top, width: titleBar.frame.width, height: titleBar.frame.height)
        if stickyHead.frame.size != frame.size { stickyHead.needsDisplay = true }
        if stickyHead.frame != frame {
            if StickyHeadWorkCounters.isEnabled { StickyHeadWorkCounters.frameWrites += 1 }
            // Moving a retained head does not resize its backing or its tile.
            if stickyHead.frame.size != frame.size { stickyHead.setFrameSize(frame.size) }
            if stickyHead.frame.origin != frame.origin { stickyHead.setFrameOrigin(frame.origin) }
        }
        if stickyHead.isHidden {
            stickyHead.isHidden = false
            stickyHead.needsDisplay = true
        }
        if stickyHead.alphaValue != 1 { stickyHead.alphaValue = 1 }
        updatePinnedCompletionBadgeCoverage()
    }

    private func updatePinnedCompletionBadgeCoverage() {
        guard let stickyHead, stickyHeadTop != nil, titleBar?.showsCompletedBadge == true else { return }
        // The badge is centered in the context strip. Once the pinned bar
        // covers that line, its own status pill supplies the completion cue.
        stickyHead.coversCompletedBadge = underBar.map { stickyHead.frame.maxY >= $0.frame.midY } ?? true
    }

    /// The head is pinned and showing: not hidden, and not the invisible
    /// leftover of a press whose header came back on screen.
    private var stickyHeadShowing: Bool { stickyHeadTop != nil && stickyHead?.isHidden == false }

    /// QA: the pinned head as shown — nil while hidden.
    var qaStickyHead: (frame: NSRect, title: String)? {
        guard let stickyHead, stickyHeadShowing, let titleBar else { return nil }
        return (stickyHead.frame, titleBar.snapshot.title)
    }
    /// The floating icon takes the same press route as the pinned label. This
    /// bypasses a managed tile's resting-control redelivery outside its bounds.
    var pinnedHeaderPressTarget: NSView? { stickyHeadShowing ? stickyHead : nil }
    var qaStickyHeadView: NSView? { pinnedHeaderPressTarget }
    var qaStickyHeadForwardedPresses: Int { stickyHead?.qaForwardedPressCount ?? 0 }

    /// The header's own press handling, for the pinned head: what a press on the
    /// title bar does — focus on a click, move on a drag — without a subclass's
    /// redelivery of presses meant for its drawn controls.
    fileprivate func stickyHeadMouseDown(with event: NSEvent) { tilePress(with: event, onPinnedHead: true) }

    /// Pointer travel before a pinned head's press is a drag that eases the
    /// camera out; a click's jitter stays a click.
    static let pinnedHeadDragSlop: CGFloat = 3

    /// The tile is taller than the screen: ease out until it fits, its real
    /// header coming up under the pointer (`CanvasNSView`'s pinned head drag
    /// camera). The camera follows the tile where the pointer holds it, and once
    /// it is let go, where it settled.
    private func beginPinnedHeadDragCamera(on canvas: CanvasNSView) {
        let world = canvas.worldFrame(forTileFrame: tile.frame, tileId: tile.id)
        let scale = bounds.height > 0 ? world.height / Double(bounds.height) : 1
        canvas.beginPinnedHeadDragCamera(tileHeight: world.height, headerY: Double(chromeBarHeight) * scale / 2) { [weak self] in
            guard let self, let canvas = self.canvas, !self.hasRetiredFromScene else { return nil }
            let held: TileFrame
            if case .move = self.dragKind, let free = self.moveFreeWorldFrame { held = free }
            else { held = canvas.worldFrame(forTileFrame: self.tile.frame, tileId: self.tile.id) }
            return (CGPoint(x: held.x, y: held.y), self.dragLastWindowPoint)
        }
    }

    /// The pinned head's press ended: a head that unpinned under it hides now.
    fileprivate func stickyHeadPressEnded() { layoutStickyHead() }

    func acquireFocus(reason: FocusRequest) -> Bool {
        canvas?.bringToFront(tileId: tile.id)
        promoteForIncomingFocus()
        if let contentView {
            window?.makeFirstResponder(contentView)
        } else {
            window?.makeFirstResponder(self)
        }
        return true
    }

    /// **Call this before focus lands anywhere inside this tile.**
    ///
    /// While a tile is surfaced its `contentView` is a picture and its real body is
    /// PARKED — still in the window, so AppKit will happily make a view inside it the
    /// first responder, after which the user types into something clipped out of
    /// every draw and sees nothing happen.
    ///
    /// It is `final` and separate from `acquireFocus` on purpose: every tile family
    /// overrides `acquireFocus` and most of them return before calling `super`
    /// (`ManagedAgentTileNSView` targets its composer's text view directly), so the
    /// promotion cannot live in the base implementation alone. Any family that opts
    /// into surfacing by overriding `surfaceableBody` must call this first.
    /// Bumped whenever an accessibility client asks this tile for its contents.
    /// Polled by the residency pass the same way `surfaceContentRevision` is, so the
    /// policy keeps ONE clock (its own injected one) and the tile needs no reference
    /// back to the canvas — which matters, because `_installLayer` does not set one.
    private(set) var accessibilityAccessCount: UInt64 = 0

    /// Times `hitTest` promoted this tile's surfaced body. Cumulative; the
    /// residency log prints the canvas-wide sum so an idle flap can be attributed
    /// to hit-testing (scroll routing, tooltips, cursor updates) versus AX reads
    /// versus a liveness clause.
    private(set) var qaHitTestPromotionCount: UInt64 = 0
    /// Every tile's hit-test promotions, for the canvas's per-frame gesture
    /// attribution: a promotion costs a reparent, and the scroll router hit-tests
    /// on every pan event, so a frame has to be able to say it paid one.
    static private(set) var hitTestPromotionTotal = 0

    /// **A surfaced tile must hand back its real body before an accessibility client
    /// reads it** — the same trade `hitTest` makes for input, for the same reason.
    ///
    /// Measured, not assumed: with the body parked, the transcript is still reachable
    /// through the park, so VoiceOver finds *something* — at
    /// `{{0, 1132}, {420, 90}}` while its tile is at `{{40, 640}, {420, 300}}`. Wrong
    /// place, wrong size, detached from the tile that owns it. Promoting first puts
    /// the body back where its frames are true.
    ///
    /// This costs nothing when nobody is asking: over a full residency check —
    /// settles, evaluations and six camera steps — AppKit called this **zero** times
    /// with no accessibility client attached.
    /// Is an assistive client — one with a user behind it — actually attached?
    /// The AX API has passive clients too (launchers, window managers, screen
    /// recorders) that walk the whole tree with nobody reading: measured live
    /// (2026-08-19), one such sweep touched all 83 tiles in a single pass and the
    /// promote-on-read rule below turned it into every surface on the canvas
    /// handing its body back at once. Injectable so the witnesses can pin both
    /// answers; static because `_installLayer` gives a tile no canvas reference.
    static var assistiveClientActive: () -> Bool = {
        NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled
    }

    override func accessibilityChildren() -> [Any]? {
        accessibilityAccessCount &+= 1
        // Reads are ALWAYS counted (the residency log attributes sweeps by this
        // number), but the body is handed back only for a client that can see it.
        if surfaceResidency == .surfaced, Self.assistiveClientActive() { promoteBodyToNative() }
        return super.accessibilityChildren()
    }

    final func promoteForIncomingFocus() {
        if surfaceResidency == .surfaced { promoteBodyToNative() }
    }

    func releaseFocus(reason: FocusRequest) {}

    /// Is `responder` this tile, or anything inside it — INCLUDING a body that is
    /// currently parked, which is no longer a descendant of the tile?
    ///
    /// The parked half is the whole point. A focus test that walks only the tile's
    /// own subtree reports "not focused" for a surfaced tile whose composer holds
    /// the cursor, and the residency policy would then keep it surfaced while the
    /// user types into it.
    func containsResponder(_ responder: NSView) -> Bool {
        if responder === self || responder.isDescendant(of: self) { return true }
        if let parkedBody, responder === parkedBody || responder.isDescendant(of: parkedBody) {
            return true
        }
        return false
    }
    func canHandleReservedShortcut(_ shortcut: ReservedShortcut) -> Bool { false }

    /// Resolves the tile owning a responder by walking up the view hierarchy.
    /// The pre-dispatch shortcut monitor uses this to honor a tile's reserved-
    /// shortcut claim from the *live* first responder: clicks inside a WKWebView
    /// (or other body content) never reach `mouseUp`'s focus registration, so
    /// `FocusBroker.activeSurface` can be stale and must not be the sole gate.
    static func enclosingTileId(of responder: NSResponder?) -> UUID? {
        var view = responder as? NSView
        while let current = view {
            if let tileView = current as? TileNSView { return tileView.tile.id }
            view = current.superview
        }
        return nil
    }

    // MARK: - Hit testing

    /// Reclaim the 8pt resize ring from any body content view. Without this
    /// override, body subviews (NSScrollView, NSTextView, WKWebView,
    /// NSOutlineView, etc.) consume edge clicks because they're constrained
    /// from `topAnchor + titleBarHeight` down to `bottomAnchor`, covering the
    /// bottom/left/right ring. Returning self for ring points routes mouseDown
    /// to TileNSView.mouseDown so the existing resize logic fires.
    override func hitTest(_ point: NSPoint) -> NSView? {
        // The world plane passes its child a world (superview) point here.
        // Convert before ring and title-bar math; otherwise a tile's position
        // shifts the accessory hit region and can turn a control click into resize.
        let local = superview.map { convert(point, from: $0) } ?? point
        // A surfaced body is a picture, and a picture swallows clicks. AppKit
        // hit-tests BEFORE it delivers, so promoting here puts the real body back
        // in time to receive this very event — `.plans/34` I7's exactly-once
        // delivery, with no queue and no replay. It matters in the 250 ms settle
        // window after a gesture, when tiles are still surfaced but the user is
        // reaching for one; during the gesture itself it costs one native tile.
        // Counted, because AppKit hit-tests for far more than clicks (scroll
        // routing, tooltips, cursor updates — background windows included), and a
        // resting canvas that flaps between surfaced counts needs its promoter
        // named before it can be fixed.
        if surfaceResidency == .surfaced, bounds.contains(local) {
            qaHitTestPromotionCount &+= 1
            Self.hitTestPromotionTotal &+= 1
            let hitchTag = MainThreadActivity.begin("hit-test-promotion")
            defer { hitchTag.end() }
            promoteBodyToNative()
        }
        // The pinned head is opaque and drawn over everything on the tile, the
        // real bar's controls included while it takes over from that bar: what
        // it covers cannot be pressed through it. Its press is the header's.
        if let stickyHead, stickyHeadShowing, stickyHead.frame.contains(local) {
            return stickyHead
        }
        // The agent's bubble is a grab handle drawn over everything on the tile:
        // it moves the tile, wherever a resize band meets it.
        if agentBubbleContains(local) { return self }
        // "Add to share" (mode B) sits over the body near the top: it wins its
        // own press, ahead of the low-zoom grab strip that would make it a drag.
        if let pill = subviews.last(where: { $0 is SharedPortalAddPill && !$0.isHidden }), pill.frame.contains(local) {
            return pill
        }
        // The under-bar's controls (a shared terminal's Stop sharing,
        // `.plans/114-terminal-sharing`) win their own press, ahead of the
        // resize band at the tile's sides. Its background passes through.
        if let underBar, !underBar.isHidden, underBar.frame.contains(local), let hit = underBar.hitTest(local) {
            return hit
        }
        // Keep the visible close glyph usable when the enlarged corner target
        // overlaps it at low zoom. The outer resize edge still takes precedence.
        let edge = resizeMarginInLocalCoordinates
        if bounds.insetBy(dx: edge, dy: edge).contains(local),
           qaCloseButtonFrame.contains(local), let titleBar {
            return titleBar.hitTest(convert(local, to: titleBar))
        }
        if bounds.contains(local), let edge = resizeEdge(at: local) {
            // Below zoom 1 the top band reaches into the title bar. A control
            // under it (Share, ⋯, the face switch) wins, except at a corner, so
            // a press on it is a press and the rest of the edge still resizes.
            let corner = edge == .topLeft || edge == .topRight || edge == .bottomLeft || edge == .bottomRight
            if !corner, let titleBar, titleBar.bandControlFrames.contains(where: { $0.contains(convert(local, to: titleBar)) }) {
                return titleBar.hitTest(convert(local, to: titleBar))
            }
            return self
        }
        // Floored move-grab strip. At low zoom the title bar is visually enlarged,
        // but body content can still be stacked above it in AppKit's subview order.
        // Claim the entire post-resize grab strip before `super.hitTest` so terminal
        // content cannot swallow title-bar drags. Route through TitleBarView first
        // so close/accessory controls still win; otherwise return self for move.
        // AppKit supplies this point in the receiver's superview coordinates.
        // Resolve controls from the normalized local point only: treating the raw
        // superview point as local can manufacture a close-button hit at extreme
        // zoom and steal the otherwise valid grab strip.
        if let titleBar {
            let titlePoint = convert(local, to: titleBar)
            if let hit = titleBar.hitTest(titlePoint), hit !== titleBar { return hit }
        }
        if bounds.contains(local), local.y < grabHeightInLocalCoordinates {
            return self
        }
        return super.hitTest(point)
    }

    // MARK: - Mouse handling for drag and resize

    private var pendingHeaderClickFocus: DispatchWorkItem?
    /// The pinned head only shows while the camera already frames this tile's
    /// composer end; a click there selects and never reframes
    /// (`--agent-jump-composer-check`).
    private var pressWasOnPinnedHead = false
    /// Where a pinned head was pressed, and whether its drag has eased the
    /// camera out (`CanvasNSView.beginPinnedHeadDragCamera`).
    private var pinnedHeadPressWindowPoint: NSPoint = .zero
    private var pinnedHeadDragCameraStarted = false

    /// A plain single click on the header (no drag) focuses the tile with as
    /// much of it on screen as fits, when Settings allows. On the title it waits
    /// out the double-click interval, because a second click there renames.
    private func requestHeaderClickFocus(for event: NSEvent) {
        guard event.clickCount == 1, !pressWasOnPinnedHead,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                .isDisjoint(with: [.shift, .command, .option, .control]),
              let canvas, canvas.onHeaderClickFocus != nil,
              TileHeaderClickConfig.clickFocuses(defaults: canvas.headerClickDefaults) else { return }
        let id = tile.id
        let local = convert(event.locationInWindow, from: nil)
        guard titleContains(localPoint: local) else {
            canvas.onHeaderClickFocus?(id)
            return
        }
        let work = DispatchWorkItem { [weak self, weak canvas] in
            self?.pendingHeaderClickFocus = nil
            canvas?.onHeaderClickFocus?(id)
        }
        pendingHeaderClickFocus = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
    }

    override func mouseDown(with event: NSEvent) {
        tilePress(with: event)
    }

    /// `onPinnedHead`: the press landed on the pinned head, which is the header
    /// wherever it sits — never a resize, a bubble or a title rename — while the
    /// event keeps its real location for everything the drag reads from it.
    private func tilePress(with event: NSEvent, onPinnedHead: Bool = false) {
        // Any new press supersedes a header-click focus still waiting out the
        // double-click interval: the second click of a title double-click
        // renames, and must not find the camera moved under it.
        pendingHeaderClickFocus?.cancel()
        pendingHeaderClickFocus = nil
        pressWasOnPinnedHead = onPinnedHead
        pinnedHeadPressWindowPoint = event.locationInWindow
        pinnedHeadDragCameraStarted = false
        agentReferenceDrag?.end()
        agentReferenceDrag = nil
        canvas?.tileSelection.preparePointerDown()
        mouseDraggedSinceDown = false
        // A fresh pointer-down is an unconditional gesture boundary. Normally
        // mouseUp/cancellation clears these, but an interrupted AppKit sequence
        // must not make the next drag inherit a target or suppress its preview.
        moveFreeWorldFrame = nil
        resizeFreeFrame = nil
        magneticTarget = nil
        dragSnapTarget = nil
        canvas?.hideDragGhost()
        dragLastWindowPoint = event.locationInWindow
        // Cmd/Space camera gestures must win before stale selection/resize-ring
        // state classifies this press as a tile resize. Limit interception to tile
        // chrome that already routes here; command-clicks and spaces inside terminal/
        // browser/text content retain their native behavior.
        if let canvas, canvas.pointerPanRequested(for: event) {
            dragKind = .canvasPan
            canvas.beginPointerPan(with: event)
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        // The agent's bubble is a grab handle: never a resize, always the header.
        let onBubble = !onPinnedHead && agentBubbleContains(local)
        let edgeAtPress = onBubble || onPinnedHead ? nil : resizeEdge(at: local)
        let onHeader = onPinnedHead || onBubble || local.y < grabHeightInLocalCoordinates
        // A double-click on the title renames what the tile shows, before the
        // selection or a drag can claim the press. Anything else on the bar
        // (and every tile with nothing to rename) keeps the old behaviour.
        if !onPinnedHead, event.clickCount == 2, event.modifierFlags.intersection(.deviceIndependentFlagsMask).isDisjoint(with: [.shift, .command, .option, .control]),
           local.y < grabHeightInLocalCoordinates, titleContains(localPoint: local), beginTitleRename() {
            dragKind = .none
            return
        }
        // A tile lent to a shared area belongs to no project layer: its header
        // drag moves it in the area and its edges resize it there, and the area
        // shares the result.
        if let edge = edgeAtPress, canvas?.beginLentTileDrag(tile.id) == true {
            dragKind = .sharedAreaResize(edge)
            return
        }
        if onHeader, canvas?.beginLentTileDrag(tile.id) == true {
            dragKind = .sharedAreaMove
            return
        }
        if canvas?.tileSelection.mouseDown(on: self, event: event,
                                          isHeader: onHeader,
                                          isResize: edgeAtPress != nil) == true {
            dragKind = .none
            return
        }
        if let edge = edgeAtPress {
            dragKind = .resize(edge)
            ResizeCursors.cursor(for: edge).set()
            canvas?.beginGeometryEdit(.resizeTile, tileIds: [tile.id], includeAllZones: true)
            canvas?.beginAutoLayoutGesture()
            return
        }
        if onHeader {
            dragKind = .move
            canvas?.beginGeometryEdit(.moveTile, tileIds: [tile.id], includeAllZones: true)
            canvas?.beginAutoLayoutGesture()
            if let agent = self as? ManagedAgentTileNSView { agentReferenceDrag = AgentReferenceDrag(source: agent) }
            else if let board = self as? KanbanTileNSView { agentReferenceDrag = AgentReferenceDrag(board: board) }
            return
        }
        // Below the grab strip: defer to subclass / content view.
        dragKind = .none
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if canvas?.tileSelection.mouseDragged(with: event) == true { return }
        mouseDraggedSinceDown = true
        guard let canvas else { return super.mouseDragged(with: event) }
        let dx = event.locationInWindow.x - dragLastWindowPoint.x
        let dy = event.locationInWindow.y - dragLastWindowPoint.y
        // The window y-axis goes UP; the canvas is flipped (y-down). Negate
        // dy so screen-down drags push the world down on the canvas too.
        let delta = CGSize(width: dx, height: -dy)
        dragLastWindowPoint = event.locationInWindow
        switch dragKind {
        case .canvasPan:
            canvas.continuePointerPan(with: event)
        case .sharedAreaMove:
            canvas.dragLentTile(tile.id, screenDelta: delta)
        case .sharedAreaResize(let edge):
            canvas.resizeLentTile(tile.id, screenDelta: delta, edge: edge)
        case .move:
            var freeTile = tile
            freeTile.frame = moveFreeWorldFrame ?? canvas.worldFrame(forTileFrame: tile.frame, tileId: tile.id)
            let free = CanvasEngine.tile(freeTile, draggedByScreenDelta: delta, viewport: canvas.viewport).frame
            moveFreeWorldFrame = free
            if pressWasOnPinnedHead, !pinnedHeadDragCameraStarted,
               hypot(event.locationInWindow.x - pinnedHeadPressWindowPoint.x,
                     event.locationInWindow.y - pinnedHeadPressWindowPoint.y) >= Self.pinnedHeadDragSlop {
                pinnedHeadDragCameraStarted = true
                beginPinnedHeadDragCamera(on: canvas)
            }
            if let referenceDrag = agentReferenceDrag {
                let pointer = CanvasEngine.screenToWorld(canvas.convert(event.locationInWindow, from: nil), viewport: canvas.viewport)
                referenceDrag.setRecipient(referenceDrag.recipient(atWorld: pointer, event: event))
                if let recipient = referenceDrag.recipient {
                    holdForReference(referenceDrag, windowPoint: event.locationInWindow, canvas: canvas)
                    return
                }
            }
            canvas.setAutoLayoutMovePointer(
                windowPoint: event.locationInWindow, preferSwap: event.modifierFlags.contains(.option),
                timestamp: event.timestamp)
            // While the move is latched (a swap partner, or a slot it slides
            // into) the latch owns the destination: no magnetic snap.
            let placement = canvas.autoLayoutLatchedSlot == nil
                ? canvas.magneticPlacement(freeWorldFrame: free, tileId: tile.id, previous: magneticTarget)
                : MagneticPlacement.Result(frame: free, target: nil)
            magneticTarget = placement.target
            // The pointer owns the dragged tile (.plans/107). The magnet may pull
            // it within the release distance, the feel of a snap; a farther
            // target (the escape slot offered while crossing the cluster) is the
            // drop preview only. Holding the tile there trailed the pointer by
            // ~400 pt and then jumped it there in one frame.
            let zoom = canvas.viewport.zoom > 0 ? canvas.viewport.zoom : 1
            let pull = max(abs(placement.frame.x - free.x), abs(placement.frame.y - free.y))
            let live = pull <= DragMagnetizeConfig.snapReleaseScreenPoints / zoom ? placement.frame : free
            var next = tile
            next.frame = canvas.tileFrame(fromWorldFrame: live, tileId: tile.id)
            canvas.updateTile(next, recalculateZoneBounds: false, notifyChange: false)
            if let slot = canvas.autoLayoutLatchedSlot {
                magneticTarget = nil
                dragSnapTarget = nil
                canvas.showDragGhost(at: slot)
            } else if let target = placement.target {
                dragSnapTarget = target.frame
                canvas.showDragGhost(at: target.frame)
            } else {
                dragSnapTarget = nil
                canvas.hideDragGhost()
            }
        case .resize(let edge):
            // Hold the handle's cursor for the whole drag (the rects re-lay as the tile moves).
            ResizeCursors.cursor(for: edge).set()
            // Live resize: the tile previews itself as it sizes. Accumulate the raw,
            // UN-snapped resize in `resizeFreeFrame` (seeded from the current frame on
            // the first event) and apply the snap as a preview on top — so dragging an
            // edge ~past the pull radius pulls it back out of a snap instead of having
            // the committed snap re-capture every event. If the dragged edge is within
            // snap range of a neighbor's edge, snap it flush so the tile matches the
            // neighbor's dimension along that axis. No dwell/ghost.
            var freeTile = tile
            freeTile.frame = resizeFreeFrame ?? canvas.worldFrame(forTileFrame: tile.frame, tileId: tile.id)
            let resizedFree = CanvasEngine.tile(freeTile, resizedByScreenDelta: delta, edge: edge, viewport: canvas.viewport)
            resizeFreeFrame = resizedFree.frame
            var next = resizedFree
            next.frame = canvas.tileFrame(fromWorldFrame: resizedFree.frame, tileId: tile.id)
            if let snapped = canvas.resizeSnapTarget(for: next.frame, edge: edge, kind: tile.kind, excludingTileId: tile.id) {
                next.frame = snapped
            }
            canvas.updateTile(next, notifyChange: false)
            // Live "W × H" readout near the cursor (sense of scale). Pixels =
            // the tile's CONTENT size (world frame minus the chrome bar), uniform
            // for every tile kind — e.g. a browser sized to 1280×720 reads as that.
            canvas.showResizeDimensions(
                widthPx: Int(next.frame.width.rounded()),
                heightPx: Int(max(0, next.frame.height - Double(naturalTitleBarHeight)).rounded()),
                atWindowPoint: event.locationInWindow
            )
        case .none:
            super.mouseDragged(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if canvas?.tileSelection.mouseUp(with: event) == true { return }
        if let referenceDrag = agentReferenceDrag {
            var recipient: ManagedAgentTileNSView?
            if case .move = dragKind, mouseDraggedSinceDown, let canvas {
                let pointer = CanvasEngine.screenToWorld(canvas.convert(event.locationInWindow, from: nil), viewport: canvas.viewport)
                recipient = referenceDrag.recipient(atWorld: pointer, event: event)
                // Released just off a reference target: land the tile under the
                // pointer, not at the rest it was holding.
                if recipient == nil, referenceDrag.recipient != nil { mouseDragged(with: event) }
            }
            referenceDrag.end()
            agentReferenceDrag = nil
            if let recipient {
                canvas?.cancelGeometryEdit()
                _ = canvas?.finishAutoLayoutGesture()
                cancelActiveGeometryGesture()
                referenceDrag.commit(to: recipient)
                return
            }
        }
        let completedDragKind = dragKind
        let wasClick = !mouseDraggedSinceDown
        dragKind = .none
        if completedDragKind.isSharedArea {
            mouseDraggedSinceDown = false
            canvas?.endLentTileDrag(tile.id)
            if wasClick { canvas?.focusBroker?.enterScope(.tile(tile.id), reason: .userClick) }
            return
        }
        mouseDraggedSinceDown = false
        resizeFreeFrame = nil
        // Tear down the live resize readout (no-op if it was never shown).
        canvas?.hideResizeDimensions()

        // A latch the dwell timer found after the last drag event owns the drop,
        // not a magnet target left over from that event (.plans/107).
        if canvas?.autoLayoutLatchedSlot != nil { dragSnapTarget = nil }
        let committedSnap = dragSnapTarget != nil
        let snapStartOrigin = layer?.presentation()?.frame.origin ?? frame.origin
        // Where the user let go, before any magnet snap: only that can break a
        // tile out of its zone.
        let releasedFrame = tile.frame
        // Commit exactly the previewed world destination before settling.
        if case .move = completedDragKind, let target = dragSnapTarget {
            var snapped = tile
            snapped.frame = canvas?.tileFrame(fromWorldFrame: target, tileId: tile.id) ?? target
            canvas?.updateTile(snapped, recalculateZoneBounds: false, notifyChange: false)
        }
        if let canvas { cancelDragGhost(on: canvas) } else { teardownDragGhostState() }

        if case .canvasPan = completedDragKind {
            canvas?.endPointerPan()
            return
        }

        if case .move = completedDragKind, wasClick {
            _ = canvas?.commitGeometryEdit()
            canvas?.focusBroker?.enterScope(.tile(tile.id), reason: .userClick)
            requestHeaderClickFocus(for: event)
            return
        }

        // zone-unify P4: a committed move can change zone membership — drop a tile
        // into a zone to adopt it, or pull a member far past the edge to break out.
        if case .move = completedDragKind, !wasClick {
            canvas?.reevaluateZoneMembership(forMovedTile: tile.id, notifyChange: false,
                                             releasedFrame: committedSnap ? releasedFrame : nil)
            canvas?.settleAutoLayoutAfterMove(tileId: tile.id, honorSnap: committedSnap)
        }

        if !wasClick, case .move = completedDragKind { _ = canvas?.finishAutoLayoutGesture() }
        if case .resize = completedDragKind { _ = canvas?.finishAutoLayoutGesture() }
        // The landing animates before the commit: the commit puts the geometry on
        // screen ahead of its durable write, and a landing set up after that would
        // show the tile at its destination for one frame before it slid in.
        if case .move = completedDragKind, committedSnap {
            canvas?.animateSnapLanding(tileId: tile.id, from: snapStartOrigin)
        }
        if case .move = completedDragKind { _ = canvas?.commitGeometryEdit() }
        if case .resize = completedDragKind { _ = canvas?.commitGeometryEdit() }
        // A pinned head's eased-out camera goes back once the drop has settled
        // the tile, with the point grabbed under the pointer. (A reference
        // returns it exactly, through `cancelActiveGeometryGesture`.)
        if pinnedHeadDragCameraStarted {
            pinnedHeadDragCameraStarted = false
            dragLastWindowPoint = event.locationInWindow
            canvas?.endPinnedHeadDragCamera(restoring: false)
        }

        super.mouseUp(with: event)
    }

    /// Called when the app loses activation mid-drag and AppKit may not deliver
    /// the matching mouse-up. The canvas restores the model snapshot; the tile
    /// clears gesture-only state so a later event cannot recommit the preview.
    func cancelActiveGeometryGesture() {
        let pinnedCamera = pinnedHeadDragCameraStarted
        pinnedHeadDragCameraStarted = false
        defer {
            // After the gesture state is cleared, so the camera returns against
            // the tile where it rests, not where the pointer last held it.
            if pinnedCamera { canvas?.endPinnedHeadDragCamera(restoring: true) }
        }
        agentReferenceDrag?.end()
        agentReferenceDrag = nil
        dragKind = .none
        mouseDraggedSinceDown = false
        resizeFreeFrame = nil
        canvas?.hideResizeDimensions()
        if let canvas { cancelDragGhost(on: canvas) } else { teardownDragGhostState() }
    }

    /// Over a reference target the move stands down: every tile, this one
    /// included, holds where it rested, so the recipient stays under the pointer
    /// and nothing it covers is hidden. A card rides the pointer instead.
    private func holdForReference(_ referenceDrag: AgentReferenceDrag, windowPoint: NSPoint, canvas: CanvasNSView) {
        let rest = referenceDrag.restFrame
        canvas.setAutoLayoutMovePointer(worldPoint: CGPoint(x: rest.x + rest.width / 2, y: rest.y + rest.height / 2))
        var held = tile
        held.frame = canvas.tileFrame(fromWorldFrame: rest, tileId: tile.id)
        canvas.updateTile(held, recalculateZoneBounds: false, notifyChange: false)
        magneticTarget = nil
        dragSnapTarget = nil
        canvas.hideDragGhost()
        referenceDrag.showCard(atWindowPoint: windowPoint, in: canvas)
    }

    private func cancelDragGhost(on canvas: CanvasNSView) {
        teardownDragGhostState()
        canvas.hideDragGhost()
    }

    private func teardownDragGhostState() {
        moveFreeWorldFrame = nil
        magneticTarget = nil
        dragSnapTarget = nil
    }

    // MARK: - Cursor affordance

    /// Make the resize ring discoverable: tracking-area-driven cursor rects
    /// for each edge zone, plus a drag-handle cursor over the title bar so the
    /// user reads it as draggable instead of a thin gray strip.
    /// The cursor over the bubble's square (tile coordinates), for its view's
    /// tracking area: the open hand on the circle, which takes precedence over
    /// resize in mouseDown, and outside it what the tile shows there.
    func agentBubbleCursor(at point: NSPoint) -> NSCursor {
        if agentBubbleContains(point) { return .openHand }
        guard bounds.contains(point) else { return .arrow }
        if let edge = resizeEdge(at: point) {
            return edge == .left || edge == .right ? .resizeLeftRight : .resizeUpDown
        }
        return point.y < grabHeightInLocalCoordinates ? .openHand : .arrow
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        let m = resizeMarginInLocalCoordinates
        // Floor the open-hand cursor band to the grab strip (not the drawn 24-px
        // title bar) so the move affordance matches the floored hit region at
        // low zoom.
        let titleH = grabHeightInLocalCoordinates
        let w = bounds.width
        let h = bounds.height
        guard w > 2 * m, h > titleH + m else { return }

        // Edge bands. Top/bottom span the full width; corner squares follow below.
        addCursorRect(NSRect(x: 0, y: 0, width: w, height: m), cursor: .resizeUpDown)
        addCursorRect(NSRect(x: 0, y: h - m, width: w, height: m), cursor: .resizeUpDown)
        addCursorRect(NSRect(x: 0, y: m, width: m, height: h - 2 * m), cursor: .resizeLeftRight)
        addCursorRect(NSRect(x: w - m, y: m, width: m, height: h - 2 * m), cursor: .resizeLeftRight)

        // Title bar (below the top resize ring) reads as a drag handle.
        let titleDragHeight = max(0, titleH - m)
        if titleDragHeight > 0 {
            addCursorRect(NSRect(x: m, y: m, width: w - 2 * m, height: titleDragHeight), cursor: .openHand)
        }
        // Corners go last so they win over the title strip and the edge bands: the same squares `resizeEdge(at:)` hit-tests, so the diagonal
        // cursor shows exactly where a drag resizes both axes.
        let c = min(max(Self.cornerHoverSize, 2 * m), w / 2, h / 2)
        for (edge, rect) in [
            (ResizeEdge.topLeft, NSRect(x: 0, y: 0, width: c, height: c)),
            (.topRight, NSRect(x: w - c, y: 0, width: c, height: c)),
            (.bottomLeft, NSRect(x: 0, y: h - c, width: c, height: c)),
            (.bottomRight, NSRect(x: w - c, y: h - c, width: c, height: c)),
        ] {
            addCursorRect(rect, cursor: ResizeCursors.cursor(for: edge))
        }

        // The bubble's view classifies its circle on cursor entry and pointer
        // movement, rather than overriding resize with a square rect.

    }

    var resizeMarginInLocalCoordinates: CGFloat {
        guard let zoom = canvas?.viewport.zoom, zoom.isFinite, zoom > 0 else { return Self.resizeMargin }
        return Self.resizeMargin / CGFloat(zoom)
    }

    /// Height (world units) of the move-grab strip from the tile's top edge.
    /// Floored so the strip is never smaller than `minScreenGrabPx` on screen:
    /// at low zoom the constant-px floor (`minScreenGrabPx/zoom` world units)
    /// exceeds the drawn `titleBarHeight`, keeping the move target grabbable.
    /// Mirrors `resizeMarginInLocalCoordinates`'s screen-px-in-world pattern.
    ///
    /// Plan 110 › size: a character's size raises the bar's design height
    /// (24 → 36 → 54 pt); the zoom floor applies on top, the same for every bar,
    /// so zoomed far out every size converges on today's floored bar.
    var grabHeightInLocalCoordinates: CGFloat { max(naturalTitleBarHeight, zoomFloorHeight) }

    /// Today's bar height for this zoom: `titleBarHeight`, floored to
    /// `minScreenGrabPx` on screen.
    var zoomFloorHeight: CGFloat {
        guard let zoom = canvas?.viewport.zoom, zoom.isFinite, zoom > 0 else { return Self.titleBarHeight }
        // The floor is quantised into scale BUCKETS before it is applied. Without
        // this the bar's world height changes on every zoom step, which re-frames
        // the title bar, which lays the whole tile out — measured at one layout
        // pass per tile per step, and the largest single cost of a real pinch.
        // Bucketing makes the bar hold still through a gesture and step only when
        // the bucket changes.
        return max(Self.titleBarHeight, Self.minScreenGrabPx / CGFloat(Self.chromeScaleBucket(for: zoom)))
    }

    /// The zoom chrome scale every bar draws its controls at: the floored grab
    /// height over the natural 24 pt (1 zoomed in, > 1 zoomed out).
    var zoomChromeScale: CGFloat { max(1, zoomFloorHeight / Self.titleBarHeight) }

    /// The hanging icon's zoomed-out taper, from the zoom's chrome bucket so it
    /// steps with the bar and never re-lays the tile on every pinch tick.
    var iconTaper: CGFloat {
        guard let zoom = canvas?.viewport.zoom, zoom.isFinite, zoom > 0 else { return 1 }
        return CGFloat(AgentCharacterConfig.iconTaper(zoom: Self.chromeScaleBucket(for: zoom)))
    }

    /// Plan 110 › size: how much taller this tile's bar is for its character's
    /// size (Small 1, Medium 1.5, Large 2.25); 1 for a tile with no character.
    var titleBarScale: CGFloat { titleBar?.headerScale ?? 1 }

    /// The bar's design height: `titleBarHeight` times `titleBarScale`, before
    /// the zoom floor.
    var naturalTitleBarHeight: CGFloat { Self.titleBarHeight * titleBarScale }

    /// Steps per octave for the chrome floor's scale bucket. Higher is
    /// finer-grained chrome and more layout passes; lower is steadier and fewer.
    static let chromeScaleStepsPerOctave: Double =
        Double(ProcessInfo.processInfo.environment["ARRAY_CHROME_BUCKETS"] ?? "") ?? 4

    /// Quantise the scale for chrome purposes, GEOMETRICALLY and always DOWNWARD.
    ///
    /// Downward is the load-bearing half. The floor exists so the move-grab strip
    /// is never smaller than `minScreenGrabPx` on screen; bucketing to the NEAREST
    /// step can round the scale UP, which makes the strip smaller than the floor
    /// promised and silently breaks the affordance. `--tile-drag-grab-check`
    /// catches exactly that at zoom 0.1. Rounding down can only make the strip
    /// larger than strictly needed, which is safe.
    ///
    /// Geometric rather than linear so the relative step is constant across the
    /// zoom range: a fixed 1/8 step is invisible at zoom 3 and enormous at 0.1.
    static func chromeScaleBucket(for zoom: Double) -> Double {
        guard zoom.isFinite, zoom > 0 else { return 1 }
        let steps = max(1, chromeScaleStepsPerOctave)
        let bucketed = pow(2, ((log2(zoom) * steps).rounded(.down)) / steps)
        return bucketed.isFinite && bucketed > 0 ? min(zoom, bucketed) : zoom
    }

    /// Ceiling companion to `chromeScaleBucket(for:)`: rounds UP to the next
    /// geometric step so dividing a screen-size cap by this bucket never
    /// overshoots the natural screen height while staying quantized during zoom.
    static func chromeScaleCapBucket(for zoom: Double) -> Double {
        guard zoom.isFinite, zoom > 0 else { return 1 }
        let steps = max(1, chromeScaleStepsPerOctave)
        let bucketed = pow(2, ((log2(zoom) * steps).rounded(.up)) / steps)
        return bucketed.isFinite && bucketed > 0 ? max(zoom, bucketed) : zoom
    }

    /// World height the drawn title bar is laid out to. Aliased to the move-grab
    /// floor so the visible bar and the grabbable strip are exactly the same
    /// region — no second divergent floor to drift out of sync.
    var chromeBarHeight: CGFloat { grabHeightInLocalCoordinates }

    /// Preserve the 100% body origin, including the row's existing bottom padding.
    /// When readable chrome grows in world units, reserve that growth too. Only
    /// the height changes: document width and the terminal's column count stay put.
    var contentTopInsetWorldHeight: CGFloat {
        let base = underBarWorldHeight
        let naturalRow = base * Self.underBarMaximumScale
        let inset = naturalTitleBarHeight + naturalRow.rounded(.up)
        guard base > 0 else { return inset }
        let naturalBar = max(naturalTitleBarHeight, Self.minScreenGrabPx)
        let extra = max(0, chromeBarHeight - naturalBar)
            + max(0, base * underBarScale - naturalRow)
        return inset + extra.rounded(.up)
    }

    /// Natural chrome scale at 100%. This caps SCREEN size when zoomed out,
    /// not world size: the latter would make an 11pt label become 3pt at 25%.
    static var underBarMaximumScale: CGFloat { minScreenGrabPx / titleBarHeight }

    private var underBarScale: CGFloat {
        guard let underBar else { return 1 }
        let rawZoom = canvas?.viewport.zoom ?? 1
        let safeZoom = rawZoom.isFinite && rawZoom > 0 ? rawZoom : 1
        let capBucket = CGFloat(Self.chromeScaleCapBucket(for: safeZoom))
        let naturalScale = max(1, min(Self.underBarMaximumScale, bounds.width / max(1, underBar.minimumContentWidth)))
        let screenCap = naturalScale / max(0.01, min(1, capBucket))
        let width = safeZoom < 1 ? max(1, underBar.minimumReadableContentWidth) : underBar.minimumContentWidth
        return max(1, min(zoomChromeScale, screenCap, bounds.width / width))
    }

    // MARK: - Ownership mark (`.plans/105-collaboration/SHARE-REDESIGN.md`, mode A)
    //
    // Whose agent this is when it is shared: a strip under the header with one
    // tab ("Dylan's · runs on Dylan's Mac", "Yours · shared with Sam") and, on
    // someone else's agent, an outline in the owner's colour, dashed while the
    // owner's Mac is offline. The header band keeps its controls; the strip
    // pushes the body down instead of covering it.

    struct OwnershipMark: Equatable {
        var text: String
        /// The tab's dot, and the outline when `outlined`.
        var colour: NSColor
        var outlined: Bool
        var dashed: Bool = false
    }
    static let ownershipStripHeight: CGFloat = 22
    private(set) var ownershipMark: OwnershipMark?
    private var ownershipOutline: TileOwnershipOutlineView?
    var qaOwnershipTabText: String? { ownershipMark == nil ? nil : underBar?.indicatorText }

    // MARK: - Under-bar
    //
    // One row directly under the title bar: the live collaboration indicator at
    // its far left, then the kind's accessory (an agent's branch and managed
    // pills), then a trailing control (a shared terminal's Live badge). It is
    // chrome, like the bar: it sits at `chromeBarHeight`, never under the bar,
    // and draws at the bar's `chromeScale` (its bounds are its unscaled world
    // size), so the two grow together when zoomed out. It used to be two
    // pieces: the ownership strip, pinned at `titleBarHeight` in world units,
    // and the agent's pills inside the body. Neither followed the bar's
    // low-zoom floor, so the bar grew down over them and they shrank with it.

    private var underBar: TileUnderBarView?
    private(set) var underBarAccessoryHeight: CGFloat = 0

    /// The under-bar's height before chrome scale; 0 when it has nothing to show.
    var underBarWorldHeight: CGFloat {
        var height: CGFloat = ownershipMark != nil || underBar?.trailing != nil ? Self.ownershipStripHeight : 0
        if let accessory = underBar?.accessory, !accessory.isHidden { height = max(height, underBarAccessoryHeight) }
        return height
    }

    private func ensureUnderBar() -> TileUnderBarView {
        if let underBar { return underBar }
        let bar = TileUnderBarView(frame: .zero)
        if !isFarParked { addSubview(bar) }
        underBar = bar
        return bar
    }

    /// An agent's checkout row (branch, managed, status) rides the under-bar.
    func setUnderBarAccessory(_ view: NSView, height: CGFloat) {
        underBarAccessoryHeight = height
        ensureUnderBar().accessory = view
        underBarDidChange()
    }

    func setUnderBarAccessoryHeight(_ height: CGFloat) {
        guard height != underBarAccessoryHeight else { return }
        underBarAccessoryHeight = height
        underBarDidChange()
    }

    /// This tile's hidden host for resting views (`RestingHost`): its own, so
    /// one Auto Layout engine never holds every tile's resting views.
    let restingHost = RestingHost()

    /// A resting agent tile draws its pills as a picture (the accessory moves
    /// to the tile's hidden `restingHost`), so the row costs one drawing view,
    /// not the pills' dozen.
    func setUnderBarAccessoryResting(_ resting: Bool) {
        guard let underBar else { return }
        if resting {
            underBar.restAccessory(in: restingHost.view(matching: window))
        } else {
            underBar.wakeAccessory()
        }
    }

    var qaUnderBarAccessoryIsResting: Bool { underBar?.accessoryIsResting == true }

    /// The resting accessory's content changed: lay it out and draw it again.
    func invalidateUnderBarPicture() {
        invalidateAppliedZoomChromeState()
        guard let underBar, underBar.accessoryIsResting else { return }
        underBar.invalidateRestingPicture()
    }

    var liveBadge: SharedTerminalLiveBadge? { underBar?.trailing as? SharedTerminalLiveBadge }

    func installLiveBadge(_ badge: SharedTerminalLiveBadge?) {
        guard badge !== liveBadge else { return }
        if badge == nil, underBar == nil { return }
        ensureUnderBar().setTrailing(badge, width: badge?.preferredWidth ?? 0)
        underBarDidChange()
    }

    /// What the row shows changed: its height may move the body.
    func underBarDidChange() {
        invalidateAppliedZoomChromeState()
        needsLayout = true
        underBar?.needsLayout = true
        underBar?.needsDisplay = true
        layoutUnderBar()
    }

    /// A rect in a view inside the accessory, in this tile's space, whether the
    /// accessory is live on the under-bar or resting in the hidden host.
    func qaUnderBarRect(_ rect: NSRect, in view: NSView) -> NSRect? {
        guard let underBar, let accessory = underBar.accessory else { return nil }
        let local = NativeViewVectorRenderer.convert(rect, from: view, to: accessory)
        let y = accessory.isFlipped == underBar.isFlipped ? local.minY : accessory.bounds.height - local.maxY
        let inBar = NSRect(x: accessory.frame.minX + local.minX, y: accessory.frame.minY + y, width: local.width, height: local.height)
        return underBar.convert(inBar, to: self)
    }

    var qaUnderBarFrame: NSRect? { underBar.flatMap { $0.isHidden ? nil : $0.frame } }
    /// What the under-bar draws at: its world height over its unscaled height.
    var qaUnderBarScale: CGFloat? {
        guard let underBar, !underBar.isHidden, underBar.bounds.height > 0 else { return nil }
        return underBar.frame.height / underBar.bounds.height
    }
    var qaLiveIndicatorFrame: NSRect? {
        guard let underBar, !underBar.isHidden, ownershipMark != nil, let rect = underBar.indicatorRect else { return nil }
        return underBar.convert(rect, to: self)
    }

    /// The title follows its chrome bucket; the under-bar also caps its exact
    /// screen size. Unchanged row geometry is left alone by `place`.
    private func layoutUnderBar() {
        guard let underBar else { return }
        let base = underBarWorldHeight
        if underBar.isHidden != (base == 0) { underBar.isHidden = base == 0 }
        guard base > 0 else { return }
        let bar = chromeBarHeight
        (underBar.accessory as? TileUnderBarAccessory)?.setReadableChrome((canvas?.viewport.zoom ?? 1) < 1)
        // Preserve the chrome's natural screen role size, allowing width pressure
        // to compact the row using the accessory's actual minimum geometry.
        let scale = underBarScale
        // The agent's bubble stays within the bar's height, so the row keeps
        // its whole width.
        underBar.place(frame: NSRect(x: 0, y: bar, width: bounds.width, height: base * scale), unscaledHeight: base)
        underBar.silenceFrameChangeNotifications()
        updatePinnedCompletionBadgeCoverage()
    }

    func setOwnershipMark(_ mark: OwnershipMark?) {
        guard mark != ownershipMark else { return }
        ownershipMark = mark
        if let mark {
            ensureUnderBar().setIndicator(text: mark.text, colour: mark.colour)
            if mark.outlined {
                let outline = ownershipOutline ?? TileOwnershipOutlineView(frame: bounds)
                if !isFarParked, outline.superview == nil { addSubview(outline) }
                ownershipOutline = outline
                outline.apply(colour: mark.colour, dashed: mark.dashed)
            } else {
                ownershipOutline?.removeFromSuperview(); ownershipOutline = nil
            }
        } else {
            underBar?.setIndicator(text: nil, colour: nil)
            ownershipOutline?.removeFromSuperview(); ownershipOutline = nil
        }
        setAccessibilityHelp(mark?.text)
        underBarDidChange()
        layoutOwnershipMark()
    }

    private func layoutOwnershipMark() {
        layoutUnderBar()
        if let outline = ownershipOutline, outline.frame != bounds { outline.frame = bounds }
        guard !isFarParked else { return }
        // Directly above the body, so everything a kind stacks over the body (an
        // agent's awareness border) and the outline stay above the row too.
        if let underBar, let contentView, let index = subviews.firstIndex(of: underBar),
           let body = subviews.firstIndex(of: contentView), index != body + 1 {
            addSubview(underBar, positioned: .above, relativeTo: contentView)
        }
        // The pinned head, once there is one, stays over the outline.
        if let outline = ownershipOutline, subviews.last !== outline, subviews.last !== affordanceOverlay,
           stickyHead == nil || subviews.last !== stickyHead {
            addSubview(outline, positioned: affordanceOverlay == nil ? .above : .below, relativeTo: affordanceOverlay)
        }
    }

    private(set) var qaCanvasLayoutInvalidationCount = 0

    func invalidateForCanvasLayout() {
        qaCanvasLayoutInvalidationCount += 1
        setNeedsDisplay(bounds)
        updateAffordanceOverlay()  // zoom-dependent metrics refresh with the camera
    }

    /// Re-apply ONLY the zoom-dependent chrome floors — the move-grab strip, the
    /// close button and the title bar's world height, each of which is
    /// `max(worldConstant, screenPx / zoom)` so it stays usable when zoomed out.
    ///
    /// The camera used to resize every tile view, which ran the tile's whole
    /// layout as a side effect and refreshed these floors by accident. The
    /// retained world plane deliberately does not, so the canvas calls this on a
    /// zoom change. It is deliberately narrower than `invalidateForCanvasLayout`:
    /// that also marks the tile for display and refreshes the affordance overlay,
    /// which on a 12-tile canvas costs 14,490 prose re-measurements per zoom
    /// sweep — the exact cost the plane exists to remove.
    private struct AppliedZoomChromeState: Equatable {
        var bucket: Double
        var capBucket: Double
        var zoomedOut: Bool
        var size: CGSize
        var underBarHeight: CGFloat
    }
    private var appliedZoomChromeState: AppliedZoomChromeState?

    private func currentZoomChromeState() -> AppliedZoomChromeState {
        let rawZoom = canvas?.viewport.zoom ?? 1
        let zoom = rawZoom.isFinite && rawZoom > 0 ? rawZoom : 1
        return AppliedZoomChromeState(
            bucket: Self.chromeScaleBucket(for: zoom),
            capBucket: Self.chromeScaleCapBucket(for: zoom),
            zoomedOut: zoom < 1,
            size: bounds.size,
            underBarHeight: underBarWorldHeight
        )
    }

    private func invalidateAppliedZoomChromeState() {
        appliedZoomChromeState = nil
    }

    private func recordAppliedZoomChromeState() {
        guard titleBar != nil else { return }
        appliedZoomChromeState = currentZoomChromeState()
    }

    func refreshZoomDependentChrome() {
        guard !isFarParked else { return }
        let state = currentZoomChromeState()
        if appliedZoomChromeState == state { return }
        layoutChrome()
        if state.underBarHeight > 0 {
            if let canvas, canvas.defersPixelGridRetile {
                hasDeferredUnderBarContentLayout = true
                canvas.noteDeferredUnderBarContentLayout(self)
            } else {
                layoutContentView()
            }
        }
        recordAppliedZoomChromeState()
    }

    func flushDeferredUnderBarContentLayout() {
        guard hasDeferredUnderBarContentLayout else { return }
        hasDeferredUnderBarContentLayout = false
        guard !isFarParked else { return }
        layoutContentView()
    }

    /// World edge length for the close button, floored so its on-screen size
    /// stays `>= minScreenCloseButtonPx`. Mirrors the grab-strip floor pattern,
    /// including the scale bucket: on raw zoom this floor moved on every step
    /// below zoom ~1.57, which re-framed the button per tile per step. The
    /// bucket rounds DOWN, so the floor can only overshoot its screen-px
    /// promise, never undercut it.
    var closeButtonWorldSize: CGFloat {
        guard let zoom = canvas?.viewport.zoom, zoom.isFinite, zoom > 0 else { return Self.closeButtonSize }
        return max(Self.closeButtonSize, Self.minScreenCloseButtonPx / CGFloat(Self.chromeScaleBucket(for: zoom)))
    }

    /// World point size for the × glyph, floored so it stays legible on screen
    /// (the glyph scales with the tile-view transform, hence the `/zoom` floor).
    /// Bucketed like the button: on raw zoom this changed on every step below
    /// zoom ~1.22, and each change rebuilt the button's SF Symbol NSImage — one
    /// image mint per tile per zoom step, invisible to every layout counter.
    var closeGlyphWorldPointSize: CGFloat {
        guard let zoom = canvas?.viewport.zoom, zoom.isFinite, zoom > 0 else { return Self.closeGlyphPointSize }
        return max(Self.closeGlyphPointSize, Self.minScreenCloseGlyphPx / CGFloat(Self.chromeScaleBucket(for: zoom)))
    }

    /// The dots keep a 13pt visual width between the same chrome buckets as ×.
    /// This sizes the glyph separately from its larger, existing hit target.
    private var overflowGlyphWorldWidth: CGFloat {
        guard let zoom = canvas?.viewport.zoom, zoom.isFinite, zoom > 0 else { return 13 }
        return max(13, 13 / CGFloat(Self.chromeScaleBucket(for: zoom)))
    }

    func qaResizeEdge(at point: CGPoint) -> ResizeEdge? {
        resizeEdge(at: point)
    }

    /// QA: laid-out title-bar frame (world units). On-screen height is
    /// `height * zoom`. Drives `--tile-chrome-scale-check`.
    var qaTitleBarFrame: CGRect { titleBar?.frame ?? .zero }
    var qaTitleBarWindow: NSWindow? { titleBar?.window }
    /// The state a hover leaves the resize brackets in, all four at once.
    func qaShowCornerBrackets() { cornerOverlay?.qaShowBrackets() }
    /// Redraws the title bar has asked for. A camera move must not raise this.
    var qaTitleBarRedrawCount: Int { titleBar?.qaRedrawInvalidationCount ?? 0 }
    /// Draws the title bar actually EXECUTED — the rasterization side of the
    /// counter above; only a pumped display cycle moves it.
    var qaTitleBarDrawCount: Int { titleBar?.qaDrawCount ?? 0 }

    /// QA: the title's world point size (scales with the bar). On-screen size is
    /// `* zoom`. Drives `--tile-chrome-scale-check`.
    var qaTitleFontWorldSize: CGFloat { titleBar?.titleFontWorldSize ?? 0 }

    /// QA: laid-out close-button frame (world units), converted to the tile
    /// view's own coordinate space. On-screen hit size is `size * zoom`.
    var qaCloseButtonFrame: CGRect {
        guard let titleBar else { return .zero }
        return titleBar.convert(titleBar.qaCloseButtonFrame, to: self)
    }

    /// QA: does a local tile-coordinate click route to this tile's move/resize
    /// handling rather than body content? AppKit calls `hitTest(_:)` with a point
    /// in the receiver's SUPERVIEW coordinates, so this seam converts the desired
    /// local probe before driving the real override. Body content would be a
    /// regression. Drives `--tile-drag-grab-check`.
    func qaHitRoutesToMove(atLocal localPoint: CGPoint) -> Bool {
        guard let superview else { return false }
        let superPoint = convert(localPoint, to: superview)
        let hit = hitTest(superPoint)
        return hit === self || hit === titleBar
    }

    /// QA: resolve the drag classification for a local-coordinate point, using
    /// the same precedence as `mouseDown` (resize ring wins, then the floored
    /// move-grab strip, else body). Drives `--tile-drag-grab-check`.
    func qaDragKindIsMove(at point: CGPoint) -> Bool {
        if agentBubbleContains(point) { return true }
        if resizeEdge(at: point) != nil { return false }
        return point.y < grabHeightInLocalCoordinates
    }

    private func resizeEdge(at point: CGPoint) -> ResizeEdge? {
        // `point`/`bounds` are in world units (the tile view's bounds is set to
        // the world tile size; AppKit scales bounds→frame by the zoom). The edge
        // band `m` is `resizeMargin/zoom`, i.e. a constant 8 *screen* px.
        let m = resizeMarginInLocalCoordinates
        // Corners get a wider band than edges so they're reliably grabbable
        // (an `m×m` corner is a near-impossible ~8px target, smaller when zoomed
        // out). Match the visual `cornerHoverSize` hover region (world units) so
        // what the user sees they can grab, with a screen-space floor of `2*m`
        // (twice the edge band) so the corner never collapses at low zoom.
        let c = max(TileNSView.cornerHoverSize, 2 * m)
        let nearLeft = point.x <= m
        let nearRight = point.x >= bounds.width - m
        let nearTop = point.y <= m
        let nearBottom = point.y >= bounds.height - m
        let nearLeftCorner = point.x <= c
        let nearRightCorner = point.x >= bounds.width - c
        let nearTopCorner = point.y <= c
        let nearBottomCorner = point.y >= bounds.height - c

        switch (nearTop, nearBottom, nearLeft, nearRight) {
        case _ where nearTopCorner && nearLeftCorner:     return .topLeft
        case _ where nearTopCorner && nearRightCorner:    return .topRight
        case _ where nearBottomCorner && nearLeftCorner:  return .bottomLeft
        case _ where nearBottomCorner && nearRightCorner: return .bottomRight
        case (true, _, _, _):     return .top
        case (_, true, _, _):     return .bottom
        case (_, _, true, _):     return .left
        case (_, _, _, true):     return .right
        default:                  return nil
        }
    }

    private enum DragKind {
        case none
        case canvasPan
        case move
        case resize(ResizeEdge)
        case sharedAreaMove
        case sharedAreaResize(ResizeEdge)
        var isSharedArea: Bool {
            switch self { case .sharedAreaMove, .sharedAreaResize: return true; default: return false }
        }
    }
}

/// A plain image control avoids NSButton's bezel/layout machinery during camera
/// scale changes. It retains button accessibility and release-inside activation.
@MainActor
private final class TileCloseControl: NSControl {
    private let glyph = NSImageView(frame: .zero)
    var image: NSImage? {
        get { glyph.image }
        set { glyph.image = newValue }
    }
    var contentTintColor: NSColor? {
        get { glyph.contentTintColor }
        set { glyph.contentTintColor = newValue }
    }
    override init(frame: NSRect) {
        super.init(frame: frame)
        glyph.imageScaling = .scaleProportionallyDown
        glyph.setAccessibilityElement(false)
        addSubview(glyph)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        focusRingType = .exterior
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override var acceptsFirstResponder: Bool { isEnabled }
    override func layout() {
        super.layout()
        if glyph.frame != bounds { glyph.frame = bounds }
    }
    override func mouseDown(with event: NSEvent) {
        guard isEnabled, let window else { return }
        defer { alphaValue = 1 }
        alphaValue = 0.6
        while let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            let inside = bounds.contains(convert(next.locationInWindow, from: nil))
            alphaValue = inside ? 0.6 : 1
            if next.type == .leftMouseUp {
                if inside { _ = sendAction(action, to: target) }
                return
            }
        }
    }
    override func keyDown(with event: NSEvent) {
        guard isEnabled else { return }
        if event.keyCode == 36 || event.keyCode == 49 {
            _ = sendAction(action, to: target)
        } else { super.keyDown(with: event) }
    }
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        return sendAction(action, to: target)
    }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(ovalIn: bounds).fill() }
}

/// Widths of the band's few fixed labels — the status pill and a shell tile's
/// session action — measured once per string and font and
/// scaled, so `TitleBarView.layout()` measures nothing (performance.md: no
/// measurement inside `layout()`; the band lays out on every zoom frame).
/// Text advances scale linearly with point size, so a width measured at the
/// unscaled size serves every chrome scale.
@MainActor
enum BandTextWidth {
    private static var widths: [String: CGFloat] = [:]
    /// QA: how many times a band label was actually measured.
    private(set) static var qaMeasurements = 0

    static func width(_ text: String, font: NSFont, scale: CGFloat = 1) -> CGFloat {
        let key = "\(font.fontName)|\(font.pointSize)|\(text)"
        if let width = widths[key] { return width * scale }
        qaMeasurements += 1
        // A handful of labels in practice; bounded in case one is not.
        if widths.count > 256 { widths.removeAll() }
        let width = (text as NSString).size(withAttributes: [.font: font]).width
        widths[key] = width
        return width * scale
    }
}

/// One compact Terminal toggle. Hand-framed in world units so its hit target
/// keeps the same screen-space floor as × under canvas zoom.
@MainActor
private final class FaceToggleControl: NSControl {
    private(set) var requestedFace: AgentTileFace = .terminal
    private var isTerminal = false
    private var isPending = false
    private var unavailableReason: String?
    private var chromeScale: CGFloat = 1
    private var isPressed = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = true
        autoresizingMask = []
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        setAccessibilityLabel("Terminal view")
        focusRingType = .exterior
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func apply(_ state: TileNSView.FaceSwitchState) {
        isTerminal = state.selected == .terminal
        isPending = state.pendingTerminal
        requestedFace = isTerminal || isPending ? .array : .terminal
        unavailableReason = isTerminal || isPending ? nil : state.unavailableReason
        setAccessibilityValue(isTerminal || isPending ? 1 : 0)
        let verb = isPending ? "Cancel switch to Terminal" : isTerminal ? "Return to chat" : "Switch to Terminal"
        let help = unavailableReason ?? "\(verb) (⌃⌘T)"
        toolTip = help
        setAccessibilityHelp(help)
        needsDisplay = true
    }

    func configure(chromeScale: CGFloat) {
        guard chromeScale != self.chromeScale else { return }
        self.chromeScale = chromeScale
        needsDisplay = true
    }

    nonisolated override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let theme = effectiveTokenTheme
        let radius = CornerStyle.current == .sharp ? 0 : CGFloat(Radius.card) * chromeScale
        if isTerminal || isPending || isPressed {
            AgentSurfaceRole.rowSelected.color.nsColor(for: theme).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        }
        let ink = (isTerminal ? TextToken.textPrimary : TextToken.textSecondary).color.nsColor(for: theme)
            .withAlphaComponent(unavailableReason == nil ? (isPressed ? 0.6 : 1) : 0.45)
        let symbol = isPending ? "ellipsis" : "apple.terminal"
        let side = 13 * chromeScale
        guard let glyph = CanvasSymbolImage.image(named: symbol, pointSize: 11 * chromeScale),
              let context = NSGraphicsContext.current?.cgContext else { return }
        let glyphSize = fitted(glyph.size, into: side)
        let rect = NSRect(x: (bounds.width - glyphSize.width) / 2, y: (bounds.height - glyphSize.height) / 2,
                          width: glyphSize.width, height: glyphSize.height)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        glyph.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        ink.setFill()
        rect.fill(using: .sourceAtop)
        context.endTransparencyLayer()
    }

    private func fitted(_ size: NSSize, into side: CGFloat) -> NSSize {
        guard size.width > 0, size.height > 0 else { return .zero }
        let scale = min(side / size.width, side / size.height)
        return NSSize(width: size.width * scale, height: size.height * scale)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        defer { isPressed = false; needsDisplay = true }
        isPressed = true
        needsDisplay = true
        while let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            let inside = bounds.contains(convert(next.locationInWindow, from: nil))
            if isPressed != inside { isPressed = inside; needsDisplay = true }
            if next.type == .leftMouseUp {
                if inside { _ = sendAction(action, to: target) }
                return
            }
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 49 {
            _ = sendAction(action, to: target)
        } else { super.keyDown(with: event) }
    }

    override func accessibilityPerformPress() -> Bool { sendAction(action, to: target) }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        let radius = CornerStyle.current == .sharp ? 0 : CGFloat(Radius.card) * chromeScale
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
}

/// The band's "Open as agent tile" button (`.plans/79`, edge case 4). Drawn and
/// tracked by hand for the reason `FaceToggleControl` is: the band is framed in
/// world units under the canvas zoom, and the band's own `hitTest` routes to it
/// ahead of the tile drag. Activation is release-inside, like ×.
@MainActor
private final class BandActionControl: NSControl {
    private var title = ""
    private var symbolName = "square.grid.2x2"
    private var labelled = true
    private var chromeScale: CGFloat = 1
    private var isPressed = false
    /// Drawn like the Terminal switch: no fill at rest, secondary ink. Share
    /// is one quiet icon (`.plans/105-collaboration/SHARE-REDESIGN.md`).
    var quiet = false { didSet { if quiet != oldValue { needsDisplay = true } } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = true
        autoresizingMask = []
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        focusRingType = .exterior
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func apply(title: String, symbol: String = "square.grid.2x2") {
        guard title != self.title || symbol != symbolName else { return }
        self.title = title
        symbolName = symbol
        toolTip = title
        setAccessibilityLabel(title)
        needsDisplay = true
    }

    func configure(labelled: Bool, chromeScale: CGFloat) {
        guard labelled != self.labelled || chromeScale != self.chromeScale else { return }
        self.labelled = labelled
        self.chromeScale = chromeScale
        needsDisplay = true
    }

    private static func font(scale: CGFloat) -> NSFont { .systemFont(ofSize: 11 * scale, weight: .semibold) }
    private static func glyphSize(scale: CGFloat) -> CGFloat { 11 * scale }

    func preferredWidth(labelled: Bool, scale: CGFloat, minimum: CGFloat) -> CGFloat {
        let pad = CGFloat(Space.m) * scale
        let glyph = Self.glyphSize(scale: scale) + 2
        guard labelled else { return max(minimum, ceil(glyph + 2 * pad)) }
        let text = BandTextWidth.width(title, font: Self.font(scale: 1), scale: scale)
        return max(minimum, ceil(glyph + CGFloat(Space.s) * scale + text + 2 * pad))
    }

    nonisolated override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let theme = effectiveTokenTheme
        if quiet {
            if isPressed {
                let radius = CornerStyle.current == .sharp ? 0 : CGFloat(Radius.card) * chromeScale
                AgentSurfaceRole.rowSelected.color.nsColor(for: theme).setFill()
                NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
            }
        } else {
            let radius = CornerStyle.current == .sharp ? 0 : bounds.height / 2
            (isPressed ? AgentSurfaceRole.rowSelected : AgentSurfaceRole.rowHover).color.nsColor(for: theme).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        }
        let ink = (quiet ? TextToken.textSecondary : TextToken.textPrimary).color.nsColor(for: theme)
        let attributes: [NSAttributedString.Key: Any] = [.font: Self.font(scale: chromeScale), .foregroundColor: ink]
        let text = labelled ? (title as NSString) : nil
        let textSize = text?.size(withAttributes: attributes) ?? .zero
        let side = Self.glyphSize(scale: chromeScale)
        let glyph = CanvasSymbolImage.image(named: symbolName, pointSize: side)
        let glyphSize = glyph.map { image -> NSSize in
            let fit = min((side + 2) / max(image.size.width, 1), (side + 2) / max(image.size.height, 1))
            return NSSize(width: image.size.width * fit, height: image.size.height * fit)
        } ?? .zero
        let spacing = text == nil ? 0 : CGFloat(Space.s) * chromeScale
        var x = (bounds.width - glyphSize.width - spacing - textSize.width) / 2
        if let glyph, let context = NSGraphicsContext.current?.cgContext {
            let rect = NSRect(x: x, y: (bounds.height - glyphSize.height) / 2,
                              width: glyphSize.width, height: glyphSize.height)
            // Tinted in place, inside a layer so the fill reaches only the glyph.
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            glyph.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            ink.setFill()
            rect.fill(using: .sourceAtop)
            context.endTransparencyLayer()
            x = rect.maxX + spacing
        }
        text?.draw(at: NSPoint(x: x, y: (bounds.height - textSize.height) / 2), withAttributes: attributes)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        defer { isPressed = false; needsDisplay = true }
        isPressed = true
        needsDisplay = true
        while let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            let inside = bounds.contains(convert(next.locationInWindow, from: nil))
            if isPressed != inside { isPressed = inside; needsDisplay = true }
            if next.type == .leftMouseUp {
                if inside { _ = sendAction(action, to: target) }
                return
            }
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 49 {
            _ = sendAction(action, to: target)
        } else { super.keyDown(with: event) }
    }

    override func accessibilityPerformPress() -> Bool { sendAction(action, to: target) }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        let radius = CornerStyle.current == .sharp ? 0 : bounds.height / 2
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
}

/// Lightweight chrome view drawing the tile title, a drag-handle indicator,
/// and a close button. Claims its own clicks (`hitTest` returns self for
/// non-button areas) and forwards mouse events to its parent `TileNSView`,
/// which interprets them as a move-drag. Owning the click here is more robust
/// than `hitTest = nil` fall-through because it is independent of subview
/// ordering and `super.hitTest` walking semantics.
@MainActor
private final class TitleBarView: NSView, TokenThemed, AgentCharacterRevisiting {
    /// Painted first in `draw(_:)`, over the `tileChrome` layer fill and under
    /// everything the bar draws. A user-chosen zone colour, like a zone's tint.
    var identityTint: NSColor? {
        didSet {
            guard identityTint != oldValue else { return }
            needsDisplay = true
            if let stickyMirror, !stickyMirror.isHidden { stickyMirror.needsDisplay = true }
        }
    }
    // Redraw only when the drawn VALUE moved. `CanvasNSView.layoutTile` re-assigns
    // `tile` on every camera event to keep the view's copy current, so an
    // unconditional `needsDisplay` here re-rasterized the title text of every tile
    // on every frame of a trackpad pan — defeating the `invalidateTileDisplay:
    // false` contract `setViewport` states one call up. Zoom is unaffected: the
    // chrome scale is a function of the bar's height, and `layoutChrome`
    // invalidates explicitly when that height changes.
    //
    // The bar draws `title` and `kind` and nothing else of the record. Comparing
    // the whole `Tile` also redrew it whenever the tile MOVED (the frame is part
    // of the record), which made a tidy re-typeset every moved tile's title
    // inside the CA commit that starts the movement — the largest single cost of
    // that commit (`--auto-layout-tidy-latency-check`, sampled).
    var tile: Tile {
        didSet { if tile.title != oldValue.title || tile.kind != oldValue.kind { invalidateChrome() } }
    }
    var agentStatus: AgentStatus? {
        didSet {
            guard agentStatus != oldValue else { return }
            semanticStatusLabel = nil
            invalidateChrome()
            applyBubbleWorking()
            // The pill's width is part of the switch's budget.
            if faceSwitchState != nil || shareControl != nil { needsLayout = true }
        }
    }
    var semanticStatusLabel: String? {
        didSet {
            guard semanticStatusLabel != oldValue else { return }
            invalidateChrome()
            if faceSwitchState != nil { needsLayout = true }
        }
    }
    var showsCompletedBadge = false {
        didSet {
            guard showsCompletedBadge != oldValue, agentStatus == .done else { return }
            invalidateChrome()
            needsLayout = true
        }
    }

    private var displayedPillStatus: AgentStatus? {
        if agentStatus == .done, showsCompletedBadge, !drawsDoneOnPinnedHead { return nil }
        return agentStatus
    }

    private func statusLabel(for status: AgentStatus) -> String {
        semanticStatusLabel ?? StatusChipPresenter.display(for: status).label
    }
    var agentStatusErrorMessage: String? { didSet { toolTip = agentStatusErrorMessage } }

    /// Counts the redraws the bar actually asks for, so a check can witness that a
    /// camera move costs none. Every `needsDisplay` for this bar routes here.
    private(set) var qaRedrawInvalidationCount = 0

    func invalidateChrome() {
        qaRedrawInvalidationCount += 1
        needsDisplay = true
        if let stickyMirror, !stickyMirror.isHidden { stickyMirror.needsDisplay = true }
    }
    /// The tile's pinned head, which draws what this bar draws.
    weak var stickyMirror: NSView?
    var onCloseRequested: (() -> Void)?
    var onStopRunRequested: (() -> Void)?
    var additionalMenuItemsProvider: (() -> [NSMenuItem])?
    private var accessoryView: NSView?
    private var retainedNativeAccessory: NSView?
    var accessoryIsSurfaced: Bool { retainedNativeAccessory != nil }
    var isAccessorySurfaced: Bool { retainedNativeAccessory != nil }
    var nativeAccessory: NSView? { retainedNativeAccessory ?? accessoryView }
    var displayedAccessory: NSView? { accessoryView }
    var surfaceAccessoryBytes: Int {
        guard retainedNativeAccessory != nil, let host = accessoryView as? TileSurfaceHostView else { return 0 }
        return host.surface.width * host.surface.height * 4
    }
    private let providerMarkView = NSImageView(frame: .zero)
    /// Plan 110: the agent's character, on its plate at the start of this
    /// bar. A layer, never drawn in
    /// `draw(_:)`: a sprite frame never invalidates the chrome, and it survives
    /// the controls being drawn inline.
    let characterLayer = CharacterSpriteLayer()
    /// The bubble that holds the character on its plate: a grab handle, hosted
    /// by `TileAgentBubbleView` beside the tile, above every tile. Sized by
    /// this bar's `layout()`.
    lazy var bubble = TileAgentBubbleLayer(sprite: characterLayer)
    /// The agent's identity colour for the bubble; nil for none.
    var bubbleTint: NSColor? {
        didSet { if bubbleTint != oldValue { bubble.setTint(bubbleTint) } }
    }
    private var characterInput: (id: UUID, snapshot: AgentCharacterSnapshot, name: String?)?
    /// A shared agent's host set and character (agent-chrome): drawn from the
    /// host's set, not this Mac's selected one.
    private var sharedCharacter: (set: SharedAgentCharacterSet, assignment: AgentCharacterAssignment)?
    /// The character's size at chrome scale 1 (1 pt per art pixel); nil for none.
    private var characterSize: NSSize?
    /// Plan 110 › size: how much taller than 24 pt this bar is for its character's
    /// size; 1 with no character. Scales the bar, the provider mark, the character
    /// and (by half the step) the title; the band controls keep their size, centred.
    private(set) var headerScale: CGFloat = 1
    var onHeaderScaleChange: (() -> Void)?
    /// The zoom chrome scale, set by the tile: today's floored bar over 24 pt.
    /// Controls (⋯, the pill, the drag dots, gaps) draw at this, as they always
    /// have; a Medium or Large bar's taller height never shrinks them.
    var zoomChromeScale: CGFloat = 1
    /// The hanging icon's size setting (0.8 / 1 / 1.2) and its zoomed-out taper
    /// (`AgentCharacterConfig.iconTaper`), both multiplied into its side.
    var iconScaleFactor: CGFloat { CGFloat(AgentCharacterController.shared.iconScale.factor) }
    var iconTaper: CGFloat = 1 {
        didSet { if iconTaper != oldValue, TileAgentBubbleLayer.Plate.hangs(bubble.bubbleStyle) { needsLayout = true } }
    }
    /// What the mark and the character draw at: the size's factor, or the zoom
    /// chrome scale once the zoom floor is larger, so zoomed far out every size
    /// draws like Small and nothing is ever smaller than Small.
    private var sizeScale: CGFloat { max(headerScale, chromeScale) }
    /// The title grows half as much as the bar: 12, 15 and 19.5 pt at zoom 1,
    /// never below Small's.
    private var titleScale: CGFloat { max(1 + (headerScale - 1) / 2, chromeScale) }
    /// The provider mark's side: a whole point at the size's own scale.
    private var markSide: CGFloat { (14 * headerScale).rounded() * sizeScale / headerScale }
    /// Held still by the tile (far parked).
    private var characterHeld = false
    private var displayTitleOverride: String?
    private var closeActionTitle = "Close tile"
    private var stopActionTitle = "Stop run"
    /// Why this tile cannot stop its run from here (a shared agent's guest);
    /// nil offers Stop as usual.
    var stopActionUnavailableReason: String?

    var whereMarker: String? {
        didSet { if whereMarker != oldValue { invalidateChrome() } }
    }

    private var displayedTitle: String {
        displayTitleOverride ?? (tile.kind == .managedAgent && !tile.title.isEmpty
            ? tile.title : "\(tile.kind.displayName) · \(tile.title)")
    }

    var snapshot: TileNSView.ChromeSnapshot {
        TileNSView.ChromeSnapshot(
            title: displayedTitle,
            providerModel: providerMarkView.toolTip,
            showsProviderMark: !providerMarkView.isHidden,
            agentStatus: agentStatus,
            agentStatusLabel: agentStatus.map { statusLabel(for: $0) },
            agentStatusErrorMessage: agentStatusErrorMessage
        )
    }

    // MARK: - Drawn controls (ARRAY_TRANSCRIPT_RENDERER=canvas)

    /// While true the bar's controls are detached from the window and drawn by
    /// the bar itself, so a camera step re-displays one view instead of nine.
    var drawsControlsInline = false {
        didSet {
            guard drawsControlsInline != oldValue else { return }
            if drawsControlsInline { detachInlineControls() } else { reattachInlineControls() }
            needsDisplay = true
        }
    }
    var onDrawnControlsPress: ((NSEvent) -> Bool)?

    /// In the order they were first added, which is their z-order when live.
    private var inlineControls: [NSView] {
        [providerMarkView, closeButton, actionsButton, faceToggle, sessionActionControl, shareControl]
            .compactMap { $0 }
    }

    var qaDetachedInlineControls: [NSView] {
        drawsControlsInline ? inlineControls.filter { $0.superview == nil } : []
    }

    private func detachInlineControls() {
        for control in inlineControls where control.superview === self {
            control.appearance = effectiveAppearance
            control.removeFromSuperview()
        }
    }

    private func reattachInlineControls() {
        for control in inlineControls where control.superview == nil {
            control.appearance = nil
            addSubview(control)
        }
        layoutSubtreeIfNeeded()
    }

    private var actionsMenuController: ChoiceMenuController?
    var actionsMenuControllerForQA: ChoiceMenuController? { actionsMenuController }
    var actionsMenuIsPresented: Bool { actionsMenuController?.isPresented == true }
    var onActionsMenuPresentationChange: ((Bool) -> Void)?
    private var actionsButton: AgentTileOverflowButton?
    var actionsButtonForQA: NSView? { actionsButton }
    var usesCustomActionsForQA: Bool { actionsButton.map { $0.subviews.allSatisfy { !($0 is NSButton) } } ?? false }
    var actionsFrame: NSRect? { actionsButton?.frame }

    func enableActions() {
        guard actionsButton == nil else { return }
        let button = AgentTileOverflowButton(frame: .zero)
        button.target = self
        button.action = #selector(showTileActions(_:))
        button.toolTip = "Agent actions"
        button.setAccessibilityLabel("Agent actions")
        addSubview(button)
        actionsButton = button
        needsLayout = true
    }

    func applyOverflowGlyphWidth(_ width: CGFloat) {
        actionsButton?.applyChromeGlyphWidth(width)
    }

    @objc private func showTileActions(_ sender: AgentTileOverflowButton) {
        if actionsMenuController?.isPresented == true { dismissActionsMenu(); return }
        let menu = makeTileContextMenu()
        if let present = TileNSView.qaMenuPresenter { present(menu); return }
        // The cached renderer can retain the control outside the view tree.
        // Wake it before anchoring; the header remains a valid fallback anchor.
        onActionsMenuPresentationChange?(true)
        let anchor: NSView = sender.window == nil ? self : sender
        presentStyledActions(menu, anchor: anchor, rect: anchor === sender ? sender.bounds : sender.frame)
    }

    func showStyledContextActions(at point: NSPoint) {
        showStyledContextActions(at: point, anchor: self)
    }

    /// The same menu anchored on another view — the pinned head, while this bar
    /// is off screen.
    fileprivate func showStyledContextActions(at point: NSPoint, anchor: NSView) {
        onActionsMenuPresentationChange?(true)
        presentStyledActions(makeTileContextMenu(), anchor: anchor, rect: NSRect(origin: point, size: NSSize(width: 1, height: 1)))
    }

    private func presentStyledActions(_ menu: NSMenu, anchor: NSView, rect: NSRect) {
        if actionsMenuController == nil { actionsMenuController = ChoiceMenuController() }
        actionsButton?.setMenuPresented(true)
        actionsMenuController?.present(menu: menu, relativeTo: anchor, anchorRect: rect) { [weak self] in
            self?.actionsButton?.setMenuPresented(false)
            self?.onActionsMenuPresentationChange?(false)
        }
        if actionsMenuController?.isPresented != true { dismissActionsMenu() }
    }

    func dismissActionsMenu() { actionsMenuController?.dismiss() }

    // MARK: - Face switch (.plans/79-session-handoff)
    //
    // A third band control beside × and ⋯: framed by hand, floored at the same
    // 22px on screen, and claimed by its own branch in `hitTest`. NOT the
    // accessory slot — a segmented control there was swallowed by the tile drag
    // (083d7ba6), and the slot has no on-screen floor.

    enum FaceSwitchMode: String { case icon, hidden }
    private var faceToggle: FaceToggleControl?
    private var faceSwitchState: TileNSView.FaceSwitchState?
    var onFaceTogglePressed: ((AgentTileFace) -> Void)?
    private(set) var faceSwitchMode: FaceSwitchMode = .hidden
    /// False when the width budget gave the status pill's room to the switch.
    /// The header below the band still shows the status.
    private var budgetAllowsStatusPill = true

    /// What the title always keeps, at chrome scale 1, before the switch may
    /// take the rest. It is also the band's grab area: a band that is all
    /// controls cannot be dragged.
    private static let titleMinimumWidth: CGFloat = 104

    func setFaceSwitch(_ state: TileNSView.FaceSwitchState?) {
        guard state != faceSwitchState else { return }
        faceSwitchState = state
        if let state {
            if faceToggle == nil {
                let toggle = FaceToggleControl(frame: .zero)
                toggle.target = self
                toggle.action = #selector(handleFaceToggle(_:))
                addSubview(toggle)
                faceToggle = toggle
            }
            faceToggle?.apply(state)
        } else {
            faceToggle?.removeFromSuperview()
            faceToggle = nil
            faceSwitchMode = .hidden
            budgetAllowsStatusPill = true
        }
        needsLayout = true
        invalidateChrome()
    }

    func setBandAccessibilityActions(_ actions: [NSAccessibilityCustomAction]?) {
        closeButton.setAccessibilityCustomActions(actions)
        actionsButton?.setAccessibilityCustomActions(actions)
    }

    @objc private func handleFaceToggle(_ sender: FaceToggleControl) {
        onFaceTogglePressed?(sender.requestedFace)
    }

    /// One square icon slot, with the same usable hit floor as ×. Give the
    /// title a grab area first; the menu still offers switching when it cannot fit.
    private func layoutFaceSwitch(trailingEdge: CGFloat) {
        budgetAllowsStatusPill = true
        guard faceSwitchState != nil, let faceToggle else {
            faceSwitchMode = .hidden
            return
        }
        let scale = chromeScale
        let gap = CGFloat(Space.s) * scale
        let side = closeButtonWorldSize
        let titleFloor = titleLeadingX + Self.titleMinimumWidth * scale
        let available = trailingEdge - gap - side - gap
        let fits = available >= titleFloor
        faceSwitchMode = fits ? .icon : .hidden
        faceToggle.isHidden = !fits
        guard fits else { return }
        let pill = agentStatus.map { statusPillWidth(for: $0) + gap } ?? 0
        budgetAllowsStatusPill = available - pill >= titleFloor
        faceToggle.configure(chromeScale: scale)
        faceToggle.frame = NSRect(x: trailingEdge - gap - side, y: (bounds.height - side) / 2, width: side, height: side)
    }

    // MARK: - Session action (.plans/79, edge case 4)
    //
    // "✦ Claude Code  [⊞ Open as agent tile]" on a shell tile whose terminal
    // runs claude. Framed by hand with the face switch's 22px floor and its own
    // `hitTest` branch; as the band narrows the quiet label goes first, then
    // the button's words, then the button — and the tile menu offers it always.

    enum SessionActionMode: String { case labelled, button, icon, hidden }
    private var sessionActionControl: BandActionControl?
    private var sessionActionState: TileNSView.SessionActionState?
    private(set) var sessionActionMode: SessionActionMode = .hidden
    var qaSessionActionTitle: String? { sessionActionState?.action }
    /// Where the quiet "✦ Claude Code" draws, when the budget left room for it.
    private var sessionLabelRect: NSRect?
    var onSessionActionPressed: (() -> Void)?

    func setSessionAction(_ state: TileNSView.SessionActionState?) {
        guard state != sessionActionState else { return }
        sessionActionState = state
        if let state {
            let control = sessionActionControl ?? {
                let control = BandActionControl(frame: .zero)
                control.target = self
                control.action = #selector(handleSessionAction(_:))
                addSubview(control)
                sessionActionControl = control
                return control
            }()
            control.apply(title: state.action)
        } else {
            sessionActionControl?.removeFromSuperview()
            sessionActionControl = nil
            sessionActionMode = .hidden
            sessionLabelRect = nil
        }
        needsLayout = true
        invalidateChrome()
    }

    @objc private func handleSessionAction(_ sender: BandActionControl) {
        onSessionActionPressed?()
    }

    private func sessionLabelAttributes(theme: TokenTheme) -> [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: 11 * chromeScale, weight: .medium),
         .foregroundColor: TextToken.textSecondary.color.nsColor(for: theme)]
    }

    private var sessionLabelGlyphSide: CGFloat { 10 * chromeScale }
    /// The quiet label's line height, from its font's own metrics: no
    /// measurement in `layout()`.
    private var sessionLabelLineHeight: CGFloat {
        let font = NSFont.systemFont(ofSize: 11 * chromeScale, weight: .medium)
        return font.ascender - font.descender + font.leading
    }

    private func layoutSessionAction(trailingEdge: CGFloat) {
        sessionLabelRect = nil
        guard let state = sessionActionState, let control = sessionActionControl else {
            sessionActionMode = .hidden
            return
        }
        let scale = chromeScale
        let gap = CGFloat(Space.s) * scale
        let height = closeButtonWorldSize
        let titleFloor = titleLeadingX + Self.titleMinimumWidth * scale
        let labelText = NSSize(
            width: BandTextWidth.width(state.label, font: .systemFont(ofSize: 11, weight: .medium), scale: scale),
            height: sessionLabelLineHeight)
        let labelWidth = ceil(sessionLabelGlyphSide + CGFloat(Space.xs) * scale + labelText.width)
        let full = control.preferredWidth(labelled: true, scale: scale, minimum: height)
        let icon = control.preferredWidth(labelled: false, scale: scale, minimum: height)
        func fits(_ used: CGFloat) -> Bool { trailingEdge - gap - used - gap >= titleFloor }
        let mode: SessionActionMode
        if fits(full + gap + labelWidth) {
            mode = .labelled
        } else if fits(full) {
            mode = .button
        } else if fits(icon) {
            mode = .icon
        } else {
            mode = .hidden
        }
        sessionActionMode = mode
        control.isHidden = mode == .hidden
        guard mode != .hidden else { return }
        let width = mode == .icon ? icon : full
        control.configure(labelled: mode != .icon, chromeScale: scale)
        control.frame = NSRect(x: trailingEdge - gap - width, y: (bounds.height - height) / 2, width: width, height: height)
        if mode == .labelled {
            sessionLabelRect = NSRect(
                x: control.frame.minX - gap - labelWidth, y: (bounds.height - labelText.height) / 2,
                width: labelWidth, height: labelText.height)
        }
    }

    private func drawSessionLabel(theme: TokenTheme) {
        guard let rect = sessionLabelRect, let state = sessionActionState else { return }
        let attributes = sessionLabelAttributes(theme: theme)
        let side = sessionLabelGlyphSide
        if let glyph = CanvasSymbolImage.image(named: "sparkle", pointSize: side),
           let context = NSGraphicsContext.current?.cgContext {
            let glyphRect = NSRect(x: rect.minX, y: rect.midY - side / 2, width: side, height: side)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            glyph.draw(in: glyphRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            TextToken.textSecondary.color.nsColor(for: theme).setFill()
            glyphRect.fill(using: .sourceAtop)
            context.endTransparencyLayer()
        }
        (state.label as NSString).draw(
            at: NSPoint(x: rect.minX + side + CGFloat(Space.xs) * chromeScale, y: rect.minY), withAttributes: attributes)
    }

    /// Where the bar's leading content (the provider mark, else the title)
    /// starts: a tight gap after the icon when it shows, so the two read as one
    /// identifier.
    private var leadingInset: CGFloat {
        let inset = CGFloat(Space.m) * chromeScale
        // A plate hanging off the corner reserves nothing: the title keeps its
        // normal start.
        guard let bubble = bubbleRect, !TileAgentBubbleLayer.Plate.hangs(self.bubble.bubbleStyle) else { return inset }
        return max(inset, bubble.maxX + CGFloat(Space.s) * titleScale)
    }

    /// Where the title starts: past the provider mark.
    private var titleLeadingX: CGFloat {
        providerMarkView.isHidden
            ? leadingInset
            : providerMarkView.frame.maxX + CGFloat(Space.s) * chromeScale
    }

    /// The bubble, in this bar's coordinates: a plate on the title's line,
    /// sized from the title (`Plate.titleRatio` of its point size) so it grows
    /// and shrinks with the title and never outweighs it, and never taller than
    /// the bar. Centred on the title's capitals, so the two share a line.
    ///
    /// The Orb and the Squircle hang off the tile's top-left corner instead
    /// (`Plate.hangs`): sized from the title too (`Plate.hangRatio`), never
    /// more than `Plate.hangMaxBarRatio` of the bar, its centre just outside
    /// the corner. When the title outgrows the bar's chrome (a Large
    /// character), it hangs further out so its inside part never reaches the
    /// title's start.
    private var bubbleRect: NSRect? {
        guard characterSize != nil else { return nil }
        let backing = backingScaleForCharacter
        func snap(_ value: CGFloat) -> CGFloat { (value * backing).rounded() / backing }
        let height = bounds.height > 0 ? bounds.height : 24 * sizeScale
        if TileAgentBubbleLayer.Plate.hangs(bubble.bubbleStyle) {
            let side = snap(min(titleFontWorldSize * TileAgentBubbleLayer.Plate.hangRatio,
                                                height * TileAgentBubbleLayer.Plate.hangMaxBarRatio)
                            * iconScaleFactor * iconTaper)
            let inset = CGFloat(Space.m) * chromeScale
            // Its inside part stops short of the title's start (`leadingInset`).
            let reach = max(side * TileAgentBubbleLayer.Plate.hangOverflow, side - inset * 1.2)
            let origin = -snap(reach)
            return NSRect(x: origin, y: origin, width: side, height: side)
        }
        let font = NSFont.systemFont(ofSize: titleFontWorldSize, weight: .medium)
        let side = snap(min(titleFontWorldSize * TileAgentBubbleLayer.Plate.titleRatio,
                            height - 2 * TileAgentBubbleLayer.Plate.barInset * chromeScale))
        // The title is centred in the bar on its line height; its capitals'
        // middle sits half a cap height above the baseline.
        let line = font.ascender - font.descender + font.leading
        let capMiddle = (height - line) / 2 + font.ascender - font.capHeight / 2
        let top = min(max(0, capMiddle - side / 2), max(0, height - side))
        return NSRect(x: snap(TileAgentBubbleLayer.Plate.leading * chromeScale), y: snap(top), width: side, height: side)
    }

    /// Where the band's controls stop on the right.
    private var trailingInset: CGFloat { Self.closeButtonTrailingInset }

    /// The character's frame: its typical pose fitted to its plate, its body
    /// centred there, cropped by the plate's shape.
    ///
    /// Fitted to the typical pose, not the frame: frames carry wide motion
    /// margins, so a frame-sized fit draws the resting art as a speck; the
    /// motion frames are cropped by the plate instead. No size floor of its
    /// own: the art follows its plate, which follows the title. Exact, not
    /// whole device pixels: a title-sized plate is a few dozen device pixels,
    /// where a whole-pixel step is half the art's size (and canvas zoom makes
    /// art pixels fractional on screen anyway). Never under one device pixel
    /// per art pixel ON SCREEN, from a device-pixel origin, drawn
    /// nearest-neighbour.
    private var characterRect: NSRect? {
        guard let size = characterSize, let bubble = bubbleRect, let art = characterArt else { return nil }
        let backing = backingScaleForCharacter
        func snap(_ value: CGFloat) -> CGFloat { (value * backing).rounded() / backing }
        let perArt = max(minimumPerArt, bubble.height * TileAgentBubbleLayer.Plate.artFit / art.typicalSide)
        return NSRect(x: snap(bubble.midX - art.body.x * perArt), y: snap(bubble.midY - art.body.y * perArt),
                      width: size.width * perArt, height: size.height * perArt)
    }
    /// Where the character's opaque pixels sit in its frame, its typical
    /// pose's longest side, and its body's centre (the median frame's), in
    /// points at 1 pt per art pixel; nil for none.
    private var characterArt: (ink: CGRect, typicalSide: CGFloat, body: CGPoint)?
    var qaCharacterRect: NSRect? { characterLayer.isHidden ? nil : characterRect }
    /// QA: where the art's body centre really is (its layer, relative to the
    /// plate), in this bar's coordinates, and where it belongs: the plate's
    /// centre.
    var qaCharacterBody: (body: NSPoint, target: NSPoint)? {
        guard !characterLayer.isHidden, let art = characterArt, let size = characterSize,
              let bubble = bubbleRect, size.width > 0 else { return nil }
        let frame = characterLayer.frame.offsetBy(dx: bubble.minX, dy: bubble.minY)
        let perArt = frame.width / size.width
        return (NSPoint(x: frame.minX + art.body.x * perArt, y: frame.minY + art.body.y * perArt),
                NSPoint(x: bubble.midX, y: bubble.midY))
    }
    /// QA: how much of the plate's side the art's typical pose fills, from
    /// the sprite layer's real frame.
    var qaArtFill: CGFloat? {
        guard let scale = qaArtScale, let art = characterArt, let bubble = bubbleRect, bubble.height > 0 else { return nil }
        return art.typicalSide * scale.perArt / bubble.height
    }
    /// QA: the sprite layer's real points per art pixel, and the backing scale.
    var qaArtScale: (perArt: CGFloat, backing: CGFloat)? {
        guard !characterLayer.isHidden, let size = characterSize, size.width > 0 else { return nil }
        return (characterLayer.frame.width / size.width, backingScaleForCharacter)
    }
    /// QA: the title's capitals' middle in this bar, as drawn.
    var qaTitleCapMiddle: CGFloat? {
        let font = NSFont.systemFont(ofSize: titleFontWorldSize, weight: .medium)
        let rect = titleRect(theme: effectiveTokenTheme)
        guard rect.width > 0 else { return nil }
        return rect.minY + font.ascender - font.capHeight / 2
    }
    /// QA: the bubble in this bar's coordinates, while it shows.
    var qaBubbleRect: NSRect? { bubble.isHidden ? nil : bubbleRect }
    /// Where the bubble goes in this bar whenever the tile has an icon, before
    /// the bar has laid it out or shown it: its view is placed from this.
    var bubbleRectInBar: NSRect? { bubbleRect }
    var qaProviderMarkRect: NSRect? { providerMarkView.isHidden ? nil : providerMarkView.frame }
    /// The provider mark beside the title shows in every style (Minimal's plate
    /// holds the agent's character, like the Orb and Squircle).
    private func syncProviderMark() {
        let hidden = providerMarkView.image == nil
        guard providerMarkView.isHidden != hidden else { return }
        providerMarkView.isHidden = hidden
        needsLayout = true
        invalidateChrome()
    }

    func setCharacter(agentID: UUID?, snapshot: AgentCharacterSnapshot?, characterName: String?,
                      shared: (set: SharedAgentCharacterSet, assignment: AgentCharacterAssignment)? = nil, now: Date) {
        if let agentID, let snapshot { characterInput = (agentID, snapshot, characterName) } else { characterInput = nil }
        sharedCharacter = shared
        refreshCharacter(now: now)
    }

    /// Resolve and show the character; lays out only when the slot appears or goes.
    func refreshCharacter(now: Date) {
        let controller = AgentCharacterController.shared
        let appearance = AgentCharacterController.appearance(of: self)
        guard let input = characterInput,
              let atlas = sharedCharacter.map({ controller.atlas(shared: $0.set, assignment: $0.assignment, appearance: appearance) })
                ?? controller.atlas(for: input.id, appearance: appearance, name: input.name) else {
            controller.scheduleRevisit(for: self, at: nil)
            if characterSize != nil {
                characterSize = nil
                characterArt = nil
                characterLayer.clear()
                characterLayer.isHidden = true
                bubble.setShown(false)
                needsLayout = true
                invalidateChrome()
                onBubbleChange?()
            }
            syncProviderMark()
            setHeaderScale(1)
            return
        }
        let plan = controller.plan(for: input.snapshot, now: now)
        characterLayer.show(plan, sprite: atlas, phase: controller.phase(for: input.id), now: now)
        controller.scheduleRevisit(for: self, at: plan.revisitAt)
        let scale = CGFloat(sharedCharacter?.set.theme.scale ?? controller.theme?.scale ?? 1)
        let size = NSSize(width: CGFloat(atlas.atlas.frameWidth) / scale, height: CGFloat(atlas.atlas.frameHeight) / scale)
        let ink = atlas.inkRect
        let art = (ink: CGRect(x: ink.minX / scale, y: ink.minY / scale, width: ink.width / scale, height: ink.height / scale),
                   typicalSide: max(1, atlas.typicalInkSide / scale),
                   body: CGPoint(x: atlas.bodyCentre.x / scale, y: atlas.bodyCentre.y / scale))
        if characterArt?.ink != art.ink || characterArt?.typicalSide != art.typicalSide || characterArt?.body != art.body {
            characterArt = art
            needsLayout = true
        }
        if characterSize != size {
            characterSize = size
            needsLayout = true
            invalidateChrome()
            onBubbleChange?()
        }
        if bubble.bubbleStyle != controller.bubbleStyle {
            bubble.setStyle(controller.bubbleStyle)
            // Each style's plate has its own shape.
            needsLayout = true
            invalidateChrome()
            onBubbleChange?()
        }
        syncProviderMark()
        if iconScaleFactor != lastIconScale {
            lastIconScale = iconScaleFactor
            needsLayout = true
            invalidateChrome()
            onBubbleChange?()
        }
        applyBubbleWorking()
        setHeaderScale(controller.layoutFactor)
        reconcileCharacterVisibility()
    }

    /// Told when the bubble appears, goes or moves: the tile places its view.
    var onBubbleChange: (() -> Void)?
    private var lastIconScale: CGFloat = 1
    /// The bubble rect last handed to the tile.
    private var placedBubbleRect: NSRect?

    /// The sidebar's working light on the bubble: shown while the agent works,
    /// in the sidebar's chosen style, on the agent's own phase of the shared clock.
    private func applyBubbleWorking() {
        guard let input = characterInput else { return }
        let working = agentStatus == .working || agentStatus == .configuring
        // Reduce Motion as the characters read it (injectable for checks).
        bubble.reduceMotion = AgentCharacterController.shared.reduceMotion
        bubble.setWorking(working, style: AgentCharacterController.shared.workingStyle.rawValue,
                          phase: InboxOwnershipClock.phase(for: input.id))
    }

    private var backingScaleForCharacter: CGFloat {
        TileNSView.qaCharacterBackingOverride ?? window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    /// One device pixel per art pixel on screen, in world points. The zoom is
    /// the chrome floor's bucket (`TileNSView.chromeScaleBucket`), which never
    /// exceeds the real zoom, read back from the floored bar: so the art never
    /// drops under a device pixel, and a camera step inside a bucket moves
    /// nothing.
    private var minimumPerArt: CGFloat {
        let zoom = min(1, TileNSView.minScreenGrabPx / TileNSView.titleBarHeight / max(chromeScale, 1))
        return 1 / (backingScaleForCharacter * zoom)
    }

    private func setHeaderScale(_ scale: CGFloat) {
        guard scale != headerScale else { return }
        headerScale = scale
        needsLayout = true
        invalidateChrome()
        onHeaderScaleChange?()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        // A Medium or Large sprite's whole-device-pixel size depends on the
        // display. Canvas zoom also lands here (it moves the effective backing
        // scale), so only a new WINDOW scale re-lays the bar.
        let scale = backingScaleForCharacter
        guard scale != laidOutBackingScale else { return }
        laidOutBackingScale = scale
        // Every size fits its art to whole device pixels, Small included.
        if characterSize != nil { needsLayout = true }
    }
    private var laidOutBackingScale: CGFloat = 0

    func revisitCharacter(now: Date) { refreshCharacter(now: now) }

    func setCharacterHeld(_ held: Bool) {
        guard held != characterHeld else { return }
        characterHeld = held
        reconcileCharacterVisibility()
    }

    func reconcileCharacterVisibility() {
        let visible = window.map { AgentCharacterController.shared.windowIsVisible($0) } ?? false
        characterLayer.setPaused(characterHeld || !visible || isHiddenOrHasHiddenAncestor)
        bubble.setPaused(characterHeld || !visible || isHiddenOrHasHiddenAncestor)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        reconcileCharacterVisibility()
    }

    override func viewDidHide() {
        super.viewDidHide()
        reconcileCharacterVisibility()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        reconcileCharacterVisibility()
    }

    @objc private func agentCharactersDidChange() { refreshCharacter(now: Date()) }
    @objc private func agentCharacterVisibilityDidChange() { reconcileCharacterVisibility() }

    /// The leftmost band control on screen — what the pill and title stop at.
    private var leadingBandControlX: CGFloat {
        (qaVisibleControls.filter { $0.name != "share" }.map(\.frame.minX)
            + [sessionLabelRect?.minX].compactMap { $0 }).min() ?? bounds.width
    }

    /// Where the band's controls sit, drawn or live: the tile's resize band
    /// yields to them. Not ×, which keeps its own rule (the outer edge wins).
    var bandControlFrames: [NSRect] { qaVisibleControls.filter { $0.name != "close" }.map(\.frame) }

    /// QA: the band's controls that are on screen, by name.
    var qaVisibleControls: [(name: String, frame: NSRect)] {
        var controls: [(String, NSRect)] = [("close", closeButton.frame)]
        if let actionsButton, !actionsButton.isHidden { controls.append(("actions", actionsButton.frame)) }
        if let faceToggle, !faceToggle.isHidden {
            controls.append(("face.toggle", faceToggle.frame))
        }
        if let sessionActionControl, !sessionActionControl.isHidden {
            controls.append(("sessionAction", sessionActionControl.frame))
        }
        if let shareControl, !shareControl.isHidden {
            controls.append(("share", shareControl.frame))
        }
        return controls
    }

    // MARK: - Share (.plans/105-collaboration/IN-CANVAS.md, round 2 panel 1)
    //
    // A quiet Share button left of the status pill, framed like the session
    // action with its own `hitTest` branch. It is the first thing the band gives
    // up when narrow; the sidebar row still offers Share.

    private var shareControl: BandActionControl?
    var onSharePressed: (() -> Void)?
    var qaShareControl: NSView? { shareControl.flatMap { $0.isHidden ? nil : $0 } }

    func setShareAction(_ shown: Bool) {
        guard shown != (shareControl != nil) else { return }
        if shown {
            let control = BandActionControl(frame: .zero)
            control.target = self
            control.action = #selector(handleShare(_:))
            control.apply(title: "Share", symbol: "square.and.arrow.up")
            control.quiet = true
            control.setAccessibilityHelp("Share this tile by link")
            addSubview(control)
            shareControl = control
        } else {
            shareControl?.removeFromSuperview()
            shareControl = nil
        }
        needsLayout = true
        invalidateChrome()
    }

    @objc private func handleShare(_ sender: BandActionControl) { onSharePressed?() }

    /// Left of the pill when there is one, else left of the band controls,
    /// and only while the title keeps its floor.
    private func layoutShare(theme: TokenTheme) {
        guard let control = shareControl else { return }
        let scale = chromeScale
        let gap = CGFloat(Space.s) * scale
        let height = closeButtonWorldSize
        // Icon only, square, like the Terminal switch beside it.
        let width = height
        var edge = displayedPillStatus.flatMap { statusPillRect(for: $0, theme: theme)?.minX }
            ?? min(qaDragHandleLeadingX, leadingBandControlX)
        // A tile with a header accessory (a note's mode switch) keeps it whole:
        // Share goes to its left, and gives way when there is no room.
        if let accessory = accessoryView, !accessory.isHidden {
            let accessoryTrailing = bounds.width - (Self.closeButtonTrailingInset + TileNSView.closeButtonSize + 34)
            edge = min(edge, accessoryTrailing - max(160, accessory.fittingSize.width))
        }
        let x = edge - gap - width
        control.isHidden = x - gap < titleLeadingX + Self.titleMinimumWidth * scale
        guard !control.isHidden else { return }
        control.configure(labelled: false, chromeScale: scale)
        control.frame = NSRect(x: x, y: (bounds.height - height) / 2, width: width, height: height)
    }

    private let closeButton: TileCloseControl
    /// Desired close-button edge length (world units) + glyph point size, set
    /// from the parent tile's `layout()` so the × holds a usable on-screen size
    /// across zoom (see `applyCloseButtonSizing`). Manual framing keeps these
    /// dimensions in world coordinates, like the tile body.
    private var closeButtonWorldSize: CGFloat = TileNSView.closeButtonSize
    private var closeGlyphPointSize: CGFloat = TileNSView.closeGlyphPointSize
    /// Trailing inset of the close button from the bar's right edge (world).
    private static let closeButtonTrailingInset: CGFloat = 10

    init(tile: Tile, agentStatus: AgentStatus? = nil) {
        self.tile = tile
        self.agentStatus = agentStatus
        let btn = TileCloseControl(frame: .zero)
        // Plain `xmark` (not `xmark.circle.fill`) is a monochrome SF symbol
        // that respects contentTintColor — the filled multicolor variant
        // renders red regardless of tint, which read as "alert" inside a
        // dark, dense canvas.
        btn.image = Self.closeGlyphImage(pointSize: TileNSView.closeGlyphPointSize)
        btn.translatesAutoresizingMaskIntoConstraints = false
        self.closeButton = btn

        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        characterLayer.isHidden = true
        characterLayer.hostIsFlipped = isFlipped
        NotificationCenter.default.addObserver(
            self, selector: #selector(agentCharactersDidChange),
            name: AgentCharacterController.didChangeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(agentCharacterVisibilityDidChange),
            name: AgentCharacterController.visibilityDidChangeNotification, object: nil)
        providerMarkView.imageScaling = .scaleProportionallyDown
        providerMarkView.setAccessibilityElement(false)
        providerMarkView.isHidden = true
        addSubview(providerMarkView)
        applyTokens()

        btn.target = self
        btn.action = #selector(handleClose(_:))
        btn.setAccessibilityLabel(closeActionTitle)
        btn.setAccessibilityHelp("Close this tile.")
        btn.toolTip = closeActionTitle
        btn.translatesAutoresizingMaskIntoConstraints = true
        btn.autoresizingMask = []
        addSubview(btn)
    }

    /// P1.11. The bar's fill is `tileChrome` — one step off the body's `tileBody`,
    /// which is what makes a header read as a header instead of as part of the
    /// content. `contentTintColor` is not a layer colour, but it is a resolved
    /// `NSColor` all the same, so it belongs here for the same reason: nothing else
    /// re-assigns it when the appearance moves.
    ///
    /// `needsDisplay` because this bar draws its title, its drag dots and its
    /// bottom hairline in `draw(_:)` from `effectiveTokenTheme` — re-applying the
    /// layer fill without re-drawing would leave a dark title on a light bar.
    func applyTokens() {
        layer?.backgroundColor = SurfaceToken.tileChrome.color.cgColor(in: self)
        closeButton.contentTintColor = TextToken.textSecondary.color.nsColor(in: self)
        providerMarkView.contentTintColor = BrandMark96.foreground(in: self)
        let theme = effectiveTokenTheme
        bubble.apply(TileAgentBubbleLayer.Palette(
            dark: theme != .light,
            tileChrome: SurfaceToken.tileChrome.color.nsColor(for: theme),
            tileBody: SurfaceToken.tileBody.color.nsColor(for: theme),
            textPrimary: TextToken.textPrimary.color.nsColor(for: theme),
            textSecondary: TextToken.textSecondary.color.nsColor(for: theme),
            providerForeground: BrandToken.providerForeground.nsColor(for: theme),
            orbRimColors: AgentIconMaterialToken.orbRimCGColors))
        if let titleEditor { styleTitleEditor(titleEditor) }
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if drawsControlsInline {
            for control in inlineControls where control.superview == nil { control.appearance = effectiveAppearance }
        }
        applyTokens()
        if characterInput != nil { refreshCharacter(now: Date()) }
    }

    /// One bitmap × image per bucketed glyph point size, shared across every
    /// tile's bar. The symbol's vector recipe is consumed here once, rather than
    /// re-rasterized by AppKit at every effective backing scale during zoom.
    static func closeGlyphImage(pointSize: CGFloat) -> NSImage? {
        CanvasSymbolImage.image(named: "xmark", pointSize: pointSize, weight: .semibold)
    }

    /// Set the close button's edge length (world units) and glyph point size.
    /// Called from the tile's `layout()` so both track the current zoom; the
    /// control is then framed in `layout()`. The glyph is only re-imaged when its
    /// size changes (rebuilding the NSImage is needless churn on identity layout).
    func applyCloseButtonSizing(buttonSize: CGFloat, glyphPointSize: CGFloat) {
        if closeButtonWorldSize != buttonSize {
            closeButtonWorldSize = buttonSize
            needsLayout = true
        }
        if closeGlyphPointSize != glyphPointSize {
            closeGlyphPointSize = glyphPointSize
            closeButton.image = Self.closeGlyphImage(pointSize: glyphPointSize)
        }
    }

    /// QA: how many times the band has laid out.
    private(set) var qaLayoutPasses = 0

    override func layout() {
        super.layout()
        qaLayoutPasses += 1
        // Right-align + vertically center the close button at its (zoom-floored)
        // world size. Manual framing so the size is exactly what we set.
        let size = closeButtonWorldSize
        closeButton.frame = NSRect(
            x: bounds.width - trailingInset - size,
            y: (bounds.height - size) / 2,
            width: size,
            height: size
        )
        let markSize = markSide
        providerMarkView.frame = NSRect(
            x: leadingInset,
            y: (bounds.height - markSize) / 2,
            width: markSize,
            height: markSize
        )
        // The bubble's and the character's frames, only when they moved (a zoom
        // step can move them; a sprite frame never does). The bubble lives in a
        // view beside the tile, which the tile places from `bubbleRect`.
        if let rect = bubbleRect, let sprite = characterRect {
            let local = sprite.offsetBy(dx: -rect.minX, dy: -rect.minY)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bubble.setGeometry(tileRadius: superview?.layer?.cornerRadius ?? CGFloat(Radius.container), scale: chromeScale)
            if rect != placedBubbleRect {
                placedBubbleRect = rect
                onBubbleChange?()
            }
            if characterLayer.frame != local { characterLayer.frame = local }
            if characterLayer.isHidden { characterLayer.isHidden = false }
            CATransaction.commit()
            bubble.setShown(true)
            characterLayer.refreshOrientation()
        }
        var trailingEdge = closeButton.frame.minX
        if let actionsButton {
            // ⋯ sits left of × and never on it. It used to hang off the drag-dot
            // cluster, which grows with the chrome scale faster than × does, so
            // at zoom 0.1 on a 320pt tile the two overlapped. Where the band
            // has no room left for it, it leaves; the band's context menu is
            // the same menu.
            let x = min(qaDragHandleLeadingX - 4, closeButton.frame.minX - CGFloat(Space.xs) * chromeScale - size)
            actionsButton.isHidden = x < 0
            actionsButton.frame = NSRect(x: x, y: (bounds.height - size) / 2, width: size, height: size)
            if !actionsButton.isHidden { trailingEdge = x }
            actionsButton.applyTokens()
        }
        layoutFaceSwitch(trailingEdge: trailingEdge)
        // Left of the switch when there is one; without ⋯, left of the drag
        // dots, which are the band's grab affordance.
        let switchEdge = faceToggle.flatMap { $0.isHidden ? nil : $0.frame.minX }
        layoutSessionAction(trailingEdge: switchEdge
            ?? (actionsButton == nil ? min(trailingEdge, qaDragHandleLeadingX) : trailingEdge))
        layoutShare(theme: effectiveTokenTheme)
        // A control added while drawn (⋯, the face switch) joins the drawn set.
        if drawsControlsInline { detachInlineControls() }
        if retainedNativeAccessory != nil { layoutSurfacedAccessory() }
    }

    /// QA: the close button's laid-out frame (world units) so the parent's
    /// self-check can assert its on-screen hit size stays in a usable band.
    var qaCloseButtonFrame: CGRect { closeButton.frame }

    func setActionLabels(close: String, stop: String) {
        closeActionTitle = close
        stopActionTitle = stop
        closeButton.setAccessibilityLabel(close)
        closeButton.setAccessibilityHelp(close == "Detach agent view"
            ? "Detach this view without stopping, archiving, or deleting the agent."
            : "Close this tile.")
        closeButton.toolTip = close
    }

    private var identityProviderModel: String?
    private var hasIdentity = false

    func setIdentity(title: String?, providerModel: String?) {
        let normalized = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = normalized.flatMap { $0.isEmpty ? nil : $0 }
        guard !hasIdentity || title != displayTitleOverride || providerModel != identityProviderModel else { return }
        hasIdentity = true
        identityProviderModel = providerModel
        displayTitleOverride = title
        if let providerModel, let source = BrandMark96.mark(forModel: providerModel),
           let image = source.copy() as? NSImage {
            image.isTemplate = true
            providerMarkView.image = image
            providerMarkView.toolTip = providerModel
            providerMarkView.isHidden = false
        } else {
            providerMarkView.image = nil
            providerMarkView.toolTip = providerModel
            providerMarkView.isHidden = true
        }
        syncProviderMark()
        applyTokens()
        needsLayout = true
        invalidateChrome()
    }

    /// Quiet previews retain the toolbar's pixels as well as the document.
    /// Native title controls otherwise relayout on every backing-scale change,
    /// even with the body surfaced (128 file tiles cost ~108 ms per zoom step).
    @discardableResult
    func surfaceAccessory() -> Bool {
        if retainedNativeAccessory != nil { return true }
        guard let native = accessoryView,
              native.window != nil, native.bounds.width >= 1, native.bounds.height >= 1 else { return false }
        if let responder = window?.firstResponder as? NSView,
           responder === native || responder.isDescendant(of: native) { return false }
        func isTracking(_ view: NSView) -> Bool {
            if let control = view as? NSControl, control.cell?.isHighlighted == true { return true }
            return view.subviews.contains(where: isTracking)
        }
        guard !isTracking(native) else { return false }
        native.layoutSubtreeIfNeeded()
        guard let rep = native.bitmapImageRepForCachingDisplay(in: native.bounds) else { return false }
        native.cacheDisplay(in: native.bounds, to: rep)
        guard let image = rep.cgImage, !TileSurfaceStore.isUniform(rep) else { return false }
        let host = TileSurfaceHostView(surface: image,
            bakedScale: CGFloat(rep.pixelsWide) / native.bounds.width,
            backingScale: window?.backingScaleFactor ?? 2)
        host.frame = NSRect(origin: native.frame.origin, size: native.frame.size)
        setAccessory(host, useConstraints: false)
        retainedNativeAccessory = native
        layoutSurfacedAccessory()
        return true
    }

    private func layoutSurfacedAccessory() {
        guard retainedNativeAccessory != nil, let host = accessoryView else { return }
        let width = host.frame.width
        let height = host.frame.height > 0 ? host.frame.height : 18
        let trailingEdge = bounds.width - (Self.closeButtonTrailingInset + TileNSView.closeButtonSize + 34)
        let nextFrame = NSRect(
            x: trailingEdge - width,
            y: ((bounds.height - height) / 2).rounded(),
            width: width,
            height: height
        )
        if host.frame != nextFrame { host.frame = nextFrame }
    }

    func restoreAccessory() {
        guard let native = retainedNativeAccessory else { return }
        setAccessory(native)
        // The bar's chrome floor may have moved while zooming. Hit testing must
        // see the restored controls at today's position on the very first click.
        layoutSubtreeIfNeeded()
    }

    func setAccessory(_ accessory: NSView?, useConstraints: Bool = true) {
        retainedNativeAccessory = nil
        accessoryView?.removeFromSuperview()
        accessoryView = accessory
        guard let accessory else { return }
        if !useConstraints {
            accessory.translatesAutoresizingMaskIntoConstraints = true
            addSubview(accessory)
            return
        }
        accessory.translatesAutoresizingMaskIntoConstraints = false
        addSubview(accessory)
        // Anchor to the bar's trailing edge (not the now-manually-framed close
        // button): inset past the button's zoom-1 footprint + the original gap.
        NSLayoutConstraint.activate([
            accessory.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(Self.closeButtonTrailingInset + TileNSView.closeButtonSize + 34)),
            accessory.centerYAnchor.constraint(equalTo: centerYAnchor),
            accessory.widthAnchor.constraint(greaterThanOrEqualToConstant: 160),
            accessory.heightAnchor.constraint(equalToConstant: 18)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    nonisolated override var isFlipped: Bool { true }

    /// Claim every title-bar click for ourselves except hits on the close
    /// button. Returning self (rather than nil) means mouseDown fires here;
    /// our overrides forward to the parent TileNSView's mouseDown so the
    /// existing drag-to-move logic runs. This avoids relying on subview-walk
    /// fall-through which was the suspected reason move-drag stopped working
    /// after corner overlay + close button were added.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bounds.contains(point) else { return nil }
        // An open title rename takes its own clicks (caret placement, selection).
        if let titleEditor, titleEditor.frame.contains(point) {
            return titleEditor.hitTest(point) ?? titleEditor
        }
        // Drawn controls are not in the window; never hand one to AppKit.
        if drawsControlsInline { return self }
        if closeButton.frame.contains(point) {
            return closeButton
        }
        if let actionsButton, !actionsButton.isHidden, actionsButton.frame.contains(point) { return actionsButton }
        // The face switch, ahead of the drag fallback below. Without this
        // branch a press on the toggle starts a tile drag.
        if let faceToggle, !faceToggle.isHidden, faceToggle.frame.contains(point) {
            return faceToggle
        }
        // "Open as agent tile", for the same reason.
        if let sessionActionControl, !sessionActionControl.isHidden, sessionActionControl.frame.contains(point) {
            return sessionActionControl
        }
        if let shareControl, !shareControl.isHidden, shareControl.frame.contains(point) {
            return shareControl
        }
        if let accessoryView, accessoryView.frame.contains(point) {
            if retainedNativeAccessory != nil { restoreAccessory() }
            let targetAccessory = self.accessoryView ?? accessoryView
            // NSStackView reports itself for this hierarchy. Return its native
            // leaf control so tracking/action is not swallowed by title-bar drag.
            func deepestAccessoryHit(in view: NSView) -> NSView? {
                if view is NSControl { return view }
                for child in view.subviews.reversed() {
                    let childPoint = child.convert(point, from: self)
                    if child.bounds.contains(childPoint) {
                        return deepestAccessoryHit(in: child) ?? child
                    }
                }
                return nil
            }
            return deepestAccessoryHit(in: targetAccessory) ?? targetAccessory
        }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        if drawsControlsInline, let onDrawnControlsPress, onDrawnControlsPress(event) { return }
        superview?.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        superview?.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        superview?.mouseUp(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        makeTileContextMenu()
    }

    override func rightMouseDown(with event: NSEvent) {
        if let present = TileNSView.qaMenuPresenter {
            present(makeTileContextMenu())
            return
        }
        if tile.kind == .managedAgent {
            showStyledContextActions(at: convert(event.locationInWindow, from: nil))
            return
        }
        super.rightMouseDown(with: event)
    }


    // MARK: - Inline title rename

    /// The bar whose title is being edited, if any. One editor app-wide, like a
    /// zone rename: the key monitor commits it before an app chord consumes the key.
    private(set) static weak var activeTitleEditBar: TitleBarView?
    private var titleEditor: NSTextField?
    private var titleEditInitialText = ""
    private var titleEditCommit: ((String) -> Void)?
    /// `selectText(_:)` ends any current editing synchronously; that end belongs
    /// to the setup, not to the user.
    private var isOpeningTitleEdit = false

    var isEditingTitle: Bool { titleEditor != nil }
    fileprivate var isOpeningTitleEditForDelegate: Bool { isOpeningTitleEdit }
    var titleEditorForQA: NSTextField? { titleEditor }

    /// Open a field over the drawn title, holding `text` selected. Enter or focus
    /// loss commits, Escape cancels, and an empty or unchanged name keeps the old
    /// one — the sidebar row's rules (`AgentInboxView.endRename`).
    @discardableResult
    func beginTitleEdit(text: String, onCommit: @escaping (String) -> Void) -> Bool {
        guard titleEditor == nil, window != nil else { return false }
        Self.activeTitleEditBar?.endTitleEdit(commit: true)
        let theme = effectiveTokenTheme
        let scale = chromeScale
        let title = titleRect(theme: theme)
        let inset = CGFloat(Space.xs) * scale
        let height = min(bounds.height - 2, title.height + 2 * inset)
        // At least the title's guaranteed width, so a narrow pill-crowded bar
        // still gets a usable field; never past the bar.
        let leading = max(0, title.minX - inset)
        let width = min(bounds.width - leading, max(title.width + 2 * inset, Self.titleMinimumWidth * scale))
        let field = NSTextField(frame: NSRect(
            x: leading, y: (bounds.height - height) / 2, width: max(1, width), height: height))
        field.stringValue = text
        field.font = NSFont.systemFont(ofSize: titleFontWorldSize, weight: .medium)
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = true
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.wantsLayer = true
        field.layer?.applyCorner(.control)
        field.layer?.masksToBounds = true
        field.layer?.borderWidth = CGFloat(LineWidth.hairline)
        field.delegate = self
        field.setAccessibilityIdentifier("ContinuumAgentTileRenameField")
        field.setAccessibilityLabel("Agent name")
        styleTitleEditor(field)
        addSubview(field, positioned: .above, relativeTo: nil)
        titleEditor = field
        titleEditInitialText = text
        titleEditCommit = onCommit
        Self.activeTitleEditBar = self
        isOpeningTitleEdit = true
        defer { isOpeningTitleEdit = false }
        window?.makeFirstResponder(field)
        field.selectText(nil)
        return true
    }

    /// The sidebar's and the zone's pair: an editable field floating over chrome
    /// is an `overlay` surface carrying `textPrimary`, ringed in `focusRing`.
    private func styleTitleEditor(_ field: NSTextField) {
        let text = TextToken.textPrimary.color.nsColor(in: self)
        let surface = SurfaceToken.overlay.color.nsColor(in: self)
        field.textColor = text
        field.backgroundColor = surface
        field.layer?.borderColor = AgentLineRole.focusRing.color.cgColor(in: self)
        // The field editor copied the colours when editing began and paints
        // over the field while it is open; an appearance change must reach it.
        if let editor = field.currentEditor() as? NSTextView {
            editor.textColor = text
            editor.backgroundColor = surface
            editor.insertionPointColor = text
            (editor.enclosingScrollView?.contentView ?? editor.superview as? NSClipView)?.backgroundColor = surface
        }
    }

    /// Close the editor. State is cleared BEFORE the field leaves the bar:
    /// removing a field that holds the field editor posts
    /// `controlTextDidEndEditing` synchronously, which must find nothing to do.
    func endTitleEdit(commit: Bool) {
        guard let field = titleEditor else { return }
        let typed = field.currentEditor()?.string ?? field.stringValue
        let initial = titleEditInitialText
        let onCommit = titleEditCommit
        titleEditor = nil
        titleEditCommit = nil
        if Self.activeTitleEditBar === self { Self.activeTitleEditBar = nil }
        let hadFocus = window?.firstResponder === field.currentEditor()
        field.removeFromSuperview()
        // Hand the keyboard back to the tile rather than leaving it nowhere.
        if hadFocus, let tile = superview { window?.makeFirstResponder(tile) }
        guard commit else { return }
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != initial else { return }
        onCommit?(trimmed)
    }

    func makeTileContextMenu() -> NSMenu {
        let menu = NSMenu(title: "Tile")
        let additionalItems = additionalMenuItemsProvider?() ?? []
        for item in additionalItems {
            menu.addItem(item)
        }
        if !additionalItems.isEmpty {
            menu.addItem(NSMenuItem.separator())
        }
        let stop = ChoiceDetailMenuItem(title: stopActionTitle, action: #selector(handleStopRun(_:)), keyEquivalent: "")
        stop.target = self
        if let reason = stopActionUnavailableReason {
            stop.isEnabled = false
            stop.detail = reason
        }
        menu.addItem(stop)
        menu.addItem(NSMenuItem.separator())
        let close = NSMenuItem(title: closeActionTitle, action: #selector(handleClose(_:)), keyEquivalent: "")
        close.target = self
        menu.addItem(close)
        return menu
    }

    @objc private func handleClose(_ sender: Any?) {
        onCloseRequested?()
    }

    @objc private func handleStopRun(_ sender: Any?) {
        onStopRunRequested?()
    }

    /// Chrome scale: how much taller the (zoom-floored) bar is than its natural
    /// height. 1 when zoomed in (floor inert), > 1 when zoomed out. Title text +
    /// drag dots scale by this so they grow with the tab instead of shrinking to
    /// nothing at low zoom (the bar height is `bounds.height`, set by the parent).
    private var chromeScale: CGFloat { zoomChromeScale }

    /// World point size the title is drawn at (natural 12 × chrome scale). On
    /// screen it renders at `* zoom`. Exposed for the chrome-scale check.
    var titleFontWorldSize: CGFloat { 12 * titleScale }

    /// The attributes the title is drawn with. Truncating-tail, which is the fix for
    /// a real defect the P0.6 baselines caught: the title was drawn at an origin with
    /// no width bound, so on a narrow tile (the ~180pt tiles inside a zone card) the
    /// status pill rendered straight over it. See `qaTitleRect`.
    private func titleAttributes(theme: TokenTheme) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        return [
            .font: NSFont.systemFont(ofSize: titleFontWorldSize, weight: .medium),
            // P1.11: was `.lightGray` — a fixed light grey, so under Aqua the tile
            // title was near-invisible on its own bar.
            .foregroundColor: TextToken.textPrimary.color.nsColor(for: theme),
            .paragraphStyle: paragraph
        ]
    }

    /// The rect the title is drawn into: from the leading inset to whatever comes
    /// next on the right — the status pill if there is one, otherwise the drag dots —
    /// less one `Space.s` gap. Never negative-width, and never STARTING past the
    /// blocker either: on a 180-world tile at deep zoom-out the bucketed chrome
    /// floors legitimately overflow the bar, and an empty title rect whose origin
    /// sits right of the dots still reads as "title under the handle" to the
    /// pill-layout census. The clamp only moves rects that are already empty.
    private var drawingStickyHead = false
    private var drawsDoneOnPinnedHead = false

    private func titleRect(theme: TokenTheme) -> NSRect {
        let scale = chromeScale
        // `+ Space.s`: the gap ⋯ has always kept from the drag dots, so a band
        // whose ⋯ did not move keeps its title rect exactly.
        let blockedFrom = min(displayedPillStatus.flatMap { statusPillRect(for: $0, theme: theme)?.minX }
            ?? min(qaDragHandleLeadingX, leadingBandControlX + CGFloat(Space.s)),
            shareControl.flatMap { $0.isHidden ? nil : $0.frame.minX } ?? .greatestFiniteMagnitude)
        let limit = max(0, blockedFrom - CGFloat(Space.s) * scale)
        let leading = min(titleLeadingX, limit)
        let available = max(0, limit - leading)
        if drawingStickyHead && StickyHeadWorkCounters.isEnabled { StickyHeadWorkCounters.textMeasurements += 1 }
        let height = ("X" as NSString).size(withAttributes: titleAttributes(theme: theme)).height
        return NSRect(
            x: leading, y: max(0, (bounds.height - height) / 2),
            width: available, height: height)
    }

    /// QA: every ACTUAL draw of this bar. `qaRedrawInvalidationCount` counts the
    /// ASK (`needsDisplay`); this counts AppKit executing it. The distinction is
    /// the rasterization witness: a harness that never pumps a display cycle
    /// sees invalidations but zero draws — which is exactly how `canvas.zoom`
    /// reported green while a real pinch was visibly bad.
    private(set) var qaDrawCount = 0

    override func draw(_ dirtyRect: NSRect) {
        qaDrawCount += 1
        if let identityTint {
            identityTint.setFill()
            bounds.fill(using: .sourceOver)
        }
        let scale = chromeScale
        let theme = effectiveTokenTheme
        drawHeadline(theme: theme)

        // Three-dot drag handle indicator, left of the × close button. Sizes +
        // gap scale with the chrome; positioned relative to the floored button.
        let radius: CGFloat = Self.dragDotRadius * scale
        let spacing: CGFloat = Self.dragDotSpacing * scale
        let cy = bounds.midY
        var cx = bounds.width - trailingInset - closeButtonWorldSize - Self.dragDotGap * scale
        TextToken.textSecondary.color.nsColor(for: theme).setFill()
        for _ in 0..<(actionsButton == nil ? Self.dragDotCount : 0) {
            let rect = NSRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2)
            NSBezierPath(ovalIn: rect).fill()
            cx -= spacing
        }

        // 1px hairline along the bottom edge of the title bar — separates
        // chrome from body and reinforces the "this is a header" read. `separator`
        // is the palette's one gated-exempt line for exactly this: it divides
        // content inside a surface `borderStrong` has already delineated.
        LineToken.separator.color.nsColor(for: theme).setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()

        if drawsControlsInline, let context = NSGraphicsContext.current?.cgContext {
            for control in inlineControls where control.superview == nil {
                control.layoutSubtreeIfNeeded()
                NativeViewVectorRenderer.draw(control, in: context, parentIsFlipped: isFlipped)
            }
        }
    }

    /// What a reader of the header reads: the title (with its where marker), the
    /// status pill and the session label. Shared by `draw` and the tile's pinned
    /// head, so the two cannot drift apart.
    private func drawHeadline(theme: TokenTheme) {
        let attrs = titleAttributes(theme: theme)
        let title = NSMutableAttributedString(string: displayedTitle, attributes: attrs)
        if let whereMarker {
            var quiet = attrs
            quiet[.foregroundColor] = TextToken.textSecondary.color.nsColor(for: theme)
            quiet[.font] = NSFont.systemFont(ofSize: titleFontWorldSize * 11 / 12, weight: .regular)
            title.append(NSAttributedString(string: "  ·  \(whereMarker)", attributes: quiet))
        }
        title.draw(in: titleRect(theme: theme))

        if let displayedPillStatus {
            drawAgentStatus(displayedPillStatus)
        }
        drawSessionLabel(theme: theme)
    }

    /// The pinned head's picture of this bar, drawn live in the head's own
    /// `draw` at this bar's size: its fill and identity tint, the provider mark
    /// (the harness), and the headline. Not the drag dots, the controls, the
    /// bottom hairline. The character's existing world-plane view is positioned
    /// beside the head by `placeAgentBubble`, using the header's own layers.
    fileprivate func drawStickyHead(in context: CGContext, theme: TokenTheme, coversCompletedBadge: Bool) {
        drawingStickyHead = true
        drawsDoneOnPinnedHead = coversCompletedBadge
        defer {
            drawingStickyHead = false
            drawsDoneOnPinnedHead = false
        }
        SurfaceToken.tileChrome.color.nsColor(for: theme).setFill()
        bounds.fill()
        if let identityTint {
            identityTint.setFill()
            bounds.fill(using: .sourceOver)
        }
        if !providerMarkView.isHidden {
            NativeViewVectorRenderer.draw(providerMarkView, in: context, parentIsFlipped: isFlipped)
        }
        drawHeadline(theme: theme)
    }

    // MARK: - Status pill geometry (P1.11)
    //
    // These replace the seven unnamed offsets `drawAgentStatus` used to carry
    // (`+18`, `-58`, `y: 4`, `+6`, `-3`, `+15`, `+2`). Each is now either a
    // `Space` rung or DERIVED from one — and the `-58` in particular was an
    // undocumented dependency on the close button plus the drag-dot cluster, so
    // moving either silently slid the pill under the dots. It is now that sum,
    // which is what `runTitleBarPillLayoutCheck` asserts.

    /// Drag-handle dot geometry. 1.5pt radius is off-grid on purpose: it is a
    /// 3pt-diameter dot, and 3 is `Space.s - 1`; the GRID governs gaps, not the
    /// size of a 3px indicator glyph. The gap and count are named so the
    /// cluster's width is computable rather than eyeballed.
    private static let dragDotRadius: CGFloat = 1.5
    private static let dragDotCount = 3
    /// Gap from the close button's leading edge to the first dot's centre.
    private static let dragDotGap = CGFloat(Space.m)
    /// Gap between adjacent dot centres.
    private static let dragDotSpacing = CGFloat(Space.s)
    /// World width the dot cluster occupies at chrome scale 1, from the close
    /// button's leading edge to the outer edge of the leftmost dot.
    private static var dragHandleWidth: CGFloat {
        dragDotGap + CGFloat(dragDotCount - 1) * dragDotSpacing + dragDotRadius
    }
    /// The pill's height and its inner rhythm. Height is one rendered line of
    /// `.caption` plus `Space.s` of vertical padding — a function of the type in
    /// it, per `Metrics`, rather than the old flat 16.
    private static var statusPillHeight: CGFloat { CGFloat(Metrics.lineHeight(for: .caption)) + CGFloat(Space.s) }
    private static let statusPillDotDiameter = CGFloat(Space.m - Space.xs)
    /// Leading pad before the dot, and the gap between dot and label — both
    /// `Space.s`, so the old `+6` / `+15` / `+18` trio collapses into one rung.
    private static let statusPillPad = CGFloat(Space.s)

    /// Right edge of the status pill, measured from the bar's trailing edge: past
    /// the close button, past the drag dots, plus one gap so the pill does not
    /// touch them. Was the bare literal `58`.
    ///
    /// Deliberately an INSTANCE value: the dot cluster scales with `chromeScale`
    /// and the close button carries its own zoom-floored world size, so a static
    /// 58 slid the pill under the dots at low zoom. Both live terms are read here.
    private var statusPillTrailingInset: CGFloat {
        trailingInset + closeButtonWorldSize
            + Self.dragHandleWidth * chromeScale + CGFloat(Space.m)
    }

    /// The pill's text attributes and laid-out rect — one computation, used by
    /// `draw`, by `titleRect` and by the QA accessor, so the three cannot disagree.
    private func statusPillTextAttributes(theme: TokenTheme) -> [NSAttributedString.Key: Any] {
        [
            .font: NSFont.token(.caption),
            .foregroundColor: TextToken.textPrimary.color.nsColor(for: theme)
        ]
    }

    /// `nil` when the pill cannot fit without being clamped on top of something.
    ///
    /// The old code clamped its x to a minimum and drew regardless, which at low zoom
    /// printed the pill over the drag handle AND over the title — the chrome floors
    /// mean a zoomed-out tile's close button and dot cluster take ~135 world points,
    /// so on a 180pt tile at zoom 0.35 there is nothing left. Suppressing beats
    /// overprinting, and costs nothing readable: `Typography.minimumLegibleZoom(for:
    /// .caption)` is 1.0, so a 9pt pill label is already illegible at that zoom.
    private func statusPillRect(for status: AgentStatus, theme: TokenTheme) -> NSRect? {
        if faceSwitchMode != .hidden, !budgetAllowsStatusPill { return nil }
        let pillWidth = statusPillWidth(for: status)
        let pillHeight = Self.statusPillHeight
        // Left of every band control on screen — ⋯ moved left of × at low
        // zoom, and the switch sits left of both.
        let maxX = min(bounds.width - statusPillTrailingInset, leadingBandControlX - CGFloat(Space.s))
        let x = maxX - pillWidth
        guard x >= leadingInset else { return nil }
        return NSRect(
            x: x, y: (bounds.height - pillHeight) / 2,
            width: pillWidth, height: pillHeight)
    }

    private func statusPillWidth(for status: AgentStatus) -> CGFloat {
        let width = BandTextWidth.width(statusLabel(for: status), font: .token(.caption))
        return width + Self.statusPillDotDiameter + 3 * Self.statusPillPad
    }

    private func drawAgentStatus(_ status: AgentStatus) {
        let display = StatusChipPresenter.display(for: status)
        let label = statusLabel(for: status)
        // The dot-and-tint shape, so the accent — now resolved in the bar's OWN
        // theme. It was pinned `.dark` because this bar painted a dark-only
        // white:0.16 literal; P1.11 put the bar on `tileChrome`, which carries a
        // light leaf, so the pin would have been the black-on-dark bug inverted.
        let theme = effectiveTokenTheme
        let color = display.accent.nsColor(for: theme)
        let textAttributes = statusPillTextAttributes(theme: theme)
        if drawingStickyHead && StickyHeadWorkCounters.isEnabled { StickyHeadWorkCounters.textMeasurements += 1 }
        let textSize = (label as NSString).size(withAttributes: textAttributes)
        let dot = Self.statusPillDotDiameter
        let pillHeight = Self.statusPillHeight
        guard let pillRect = statusPillRect(for: status, theme: theme) else { return }
        // The tinted pill body. Kept as an alpha wash over the bar rather than a
        // solid accent fill: `accent`-on-`tileChrome` IS one of P1.3's 104
        // documented pairs, whereas an accent at 16% over a surface is a composite
        // no gate can predict — so the READ comes from the dot and the outline.
        color.withAlphaComponent(0.16).setFill()
        let pillRadius = CornerStyle.current == .sharp ? 0 : pillHeight / 2
        NSBezierPath(roundedRect: pillRect, xRadius: pillRadius, yRadius: pillRadius).fill()
        color.setFill()
        NSBezierPath(ovalIn: NSRect(
            x: pillRect.minX + Self.statusPillPad, y: pillRect.midY - dot / 2,
            width: dot, height: dot)).fill()
        label.draw(
            at: NSPoint(
                x: pillRect.minX + Self.statusPillPad + dot + Self.statusPillPad,
                y: pillRect.midY - textSize.height / 2),
            withAttributes: textAttributes)
    }

    /// QA: the pill's laid-out rect at the current bounds, so the parent's check
    /// can assert it clears the drag dots instead of sliding under them.
    func qaStatusPillRect(for status: AgentStatus) -> NSRect? {
        statusPillRect(for: status, theme: effectiveTokenTheme)
    }

    var drawnStatusPillRect: NSRect? {
        displayedPillStatus.flatMap { statusPillRect(for: $0, theme: effectiveTokenTheme) }
    }

    /// QA: the rect the title is really drawn into, for the assertion that it never
    /// runs under the pill.
    var renderedTitleRect: NSRect { titleRect(theme: effectiveTokenTheme) }
    func qaTitleRect() -> NSRect { renderedTitleRect }

    /// QA: the world x of the leftmost drag dot's outer edge — the thing the pill
    /// must not cross.
    var qaDragHandleLeadingX: CGFloat {
        bounds.width - trailingInset - closeButtonWorldSize - Self.dragHandleWidth * chromeScale
    }

    // P1.8 deleted this bar's private label/colour maps outright — see
    // `StatusChipPresenter`, now the only status→appearance mapping. Not even a
    // wrapper is left behind: both former callers ask the presenter directly.
}

/// Transparent overlay that draws four corner L-brackets. Each corner has its
/// own NSTrackingArea + CAShapeLayer; on mouse-enter the matching bracket
/// fades in, on exit it fades out. The overlay returns nil from hitTest so it
/// doesn't compete with the body or the resize-ring hitTest on the parent
/// TileNSView. Tracking areas use `.inVisibleRect` so we don't churn them
/// every frame during a drag-resize.
@MainActor
private final class CornerOverlayView: NSView, TokenThemed {
    private var cornerLayers: [ResizeEdge: CAShapeLayer] = [:]
    private var cornerAreas: [NSTrackingArea] = []
    private var lastBracketBounds: CGSize = .zero
    private var lastTrackingBounds: CGSize = .zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        let corners: [ResizeEdge] = [.topLeft, .topRight, .bottomLeft, .bottomRight]
        for corner in corners {
            let shape = CAShapeLayer()
            shape.lineWidth = 1.5
            shape.lineCap = .round
            shape.opacity = 0
            layer?.addSublayer(shape)
            cornerLayers[corner] = shape
        }
        applyTokens()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The bracket colours live on sublayers, not on `layer` — same rule: they are
    /// resolved CGColors and nothing else re-assigns them.
    /// P1.11: `borderStrong`. A resize bracket is a focus/affordance indicator, so
    /// it is exactly what that token is for — and the old fixed white@0.85 was
    /// invisible against a light tile body under Aqua.
    func applyTokens() {
        for shape in cornerLayers.values {
            shape.strokeColor = LineToken.borderStrong.color.cgColor(in: self)
            // `nil`, not `.clear`: a bracket is stroke-only, and an explicitly
            // transparent fill is still a fill slot the appearance gate would have
            // to hold an opinion about. Absence is the honest spelling — it drops
            // 4 fill slots from the sweep, which the floor below records.
            shape.fillColor = nil
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTokens()
    }

    nonisolated override var isFlipped: Bool { true }

    /// Pass clicks through. The overlay exists only to draw indicators and
    /// own tracking areas — it must not consume mouse events.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        layoutCornerBrackets()
    }

    private func layoutCornerBrackets() {
        let len = TileNSView.cornerBracketLength
        let inset: CGFloat = 3
        let w = bounds.width
        let h = bounds.height
        guard w > 2 * (inset + len), h > 2 * (inset + len) else { return }
        guard bounds.size != lastBracketBounds else { return }
        lastBracketBounds = bounds.size

        for (corner, shape) in cornerLayers {
            let path = CGMutablePath()
            switch corner {
            case .topLeft:
                path.move(to: CGPoint(x: inset, y: inset + len))
                path.addLine(to: CGPoint(x: inset, y: inset))
                path.addLine(to: CGPoint(x: inset + len, y: inset))
            case .topRight:
                path.move(to: CGPoint(x: w - inset - len, y: inset))
                path.addLine(to: CGPoint(x: w - inset, y: inset))
                path.addLine(to: CGPoint(x: w - inset, y: inset + len))
            case .bottomLeft:
                path.move(to: CGPoint(x: inset, y: h - inset - len))
                path.addLine(to: CGPoint(x: inset, y: h - inset))
                path.addLine(to: CGPoint(x: inset + len, y: h - inset))
            case .bottomRight:
                path.move(to: CGPoint(x: w - inset - len, y: h - inset))
                path.addLine(to: CGPoint(x: w - inset, y: h - inset))
                path.addLine(to: CGPoint(x: w - inset, y: h - inset - len))
            default: break
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            shape.path = path
            shape.frame = bounds
            CATransaction.commit()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard bounds.size != lastTrackingBounds || cornerAreas.isEmpty else { return }
        lastTrackingBounds = bounds.size
        for area in cornerAreas { removeTrackingArea(area) }
        cornerAreas.removeAll()
        let s = TileNSView.cornerHoverSize
        let w = bounds.width
        let h = bounds.height
        let corners: [(ResizeEdge, NSRect)] = [
            (.topLeft,     NSRect(x: 0, y: 0, width: s, height: s)),
            (.topRight,    NSRect(x: w - s, y: 0, width: s, height: s)),
            (.bottomLeft,  NSRect(x: 0, y: h - s, width: s, height: s)),
            (.bottomRight, NSRect(x: w - s, y: h - s, width: s, height: s))
        ]
        for (corner, rect) in corners {
            let area = NSTrackingArea(
                rect: rect,
                options: [.mouseEnteredAndExited, .activeInActiveApp],
                owner: self,
                userInfo: ["corner": Self.cornerKey(corner)]
            )
            addTrackingArea(area)
            cornerAreas.append(area)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        animateCorner(from: event.trackingArea, to: 0.6)
    }

    override func mouseExited(with event: NSEvent) {
        animateCorner(from: event.trackingArea, to: 0)
    }

    private func animateCorner(from area: NSTrackingArea?, to opacity: Float) {
        guard let info = area?.userInfo,
              let key = info["corner"] as? String,
              let corner = Self.cornerFromKey(key),
              let layer = cornerLayers[corner]
        else { return }
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.12)
        layer.opacity = opacity
        CATransaction.commit()
    }

    func qaShowBrackets() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for shape in cornerLayers.values { shape.opacity = 0.6 }
        CATransaction.commit()
    }

    private static func cornerKey(_ edge: ResizeEdge) -> String {
        switch edge {
        case .topLeft: return "topLeft"
        case .topRight: return "topRight"
        case .bottomLeft: return "bottomLeft"
        case .bottomRight: return "bottomRight"
        default: return ""
        }
    }

    private static func cornerFromKey(_ key: String) -> ResizeEdge? {
        switch key {
        case "topLeft": return .topLeft
        case "topRight": return .topRight
        case "bottomLeft": return .bottomLeft
        case "bottomRight": return .bottomRight
        default: return nil
        }
    }
}

/// Live interaction geometry for a tile, in world units plus the derived
/// on-screen pixels (world × zoom). Screen-px values are what the floors in
/// TileNSView are designed to hold constant/minimum across zoom.
struct TileAffordanceMetrics: Equatable {
    var zoom: CGFloat
    var resizeEdgeWorld: CGFloat
    var cornerWorld: CGFloat
    var grabWorld: CGFloat
    var closeWorld: CGFloat
    var closeFrame: CGRect
    var zPosition: FracIndex

    var resizeEdgeScreenPx: CGFloat { resizeEdgeWorld * zoom }
    var cornerScreenPx: CGFloat { cornerWorld * zoom }
    var grabScreenPx: CGFloat { grabWorld * zoom }
    var closeScreenPx: CGFloat { closeWorld * zoom }
}

/// Hit-transparent debug overlay drawing a tile's interaction zones + a live
/// screen-px readout. Draws in the tile's world coordinate space (flipped to
/// match), so the bands are exactly the hit regions `resizeEdge`/`hitTest` use —
/// no re-derivation that could drift from production geometry.
@MainActor
private final class AffordanceOverlayView: NSView {
    var metrics: TileAffordanceMetrics? { didSet { needsDisplay = true } }

    nonisolated override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let m = metrics, m.zoom > 0 else { return }
        let w = bounds.width, h = bounds.height
        let edge = m.resizeEdgeWorld, c = m.cornerWorld, grab = m.grabWorld

        func fill(_ rect: NSRect, _ color: NSColor) { color.setFill(); rect.fill() }

        // Move-grab strip first; resize bands + corners layer on top (matching
        // hit precedence: resize wins over move).
        fill(NSRect(x: 0, y: 0, width: w, height: grab), NSColor.systemBlue.withAlphaComponent(0.16))

        let edgeColor = NSColor.systemOrange.withAlphaComponent(0.22)
        fill(NSRect(x: 0, y: 0, width: w, height: edge), edgeColor)
        fill(NSRect(x: 0, y: h - edge, width: w, height: edge), edgeColor)
        fill(NSRect(x: 0, y: edge, width: edge, height: max(0, h - 2 * edge)), edgeColor)
        fill(NSRect(x: w - edge, y: edge, width: edge, height: max(0, h - 2 * edge)), edgeColor)

        let cornerColor = NSColor.systemPink.withAlphaComponent(0.28)
        fill(NSRect(x: 0, y: 0, width: c, height: c), cornerColor)
        fill(NSRect(x: w - c, y: 0, width: c, height: c), cornerColor)
        fill(NSRect(x: 0, y: h - c, width: c, height: c), cornerColor)
        fill(NSRect(x: w - c, y: h - c, width: c, height: c), cornerColor)

        if !m.closeFrame.isEmpty {
            let path = NSBezierPath(rect: m.closeFrame)
            path.lineWidth = max(1, 1.5 / m.zoom)
            NSColor.systemTeal.withAlphaComponent(0.95).setStroke()
            path.stroke()
        }

        drawReadout(m, originX: edge + 6 / m.zoom, originY: grab + 6 / m.zoom)
    }

    private func drawReadout(_ m: TileAffordanceMetrics, originX: CGFloat, originY: CGFloat) {
        // Screen-constant font (≈11px) so the readout stays legible at any zoom.
        let font = NSFont.monospacedSystemFont(ofSize: max(6, 11 / m.zoom), weight: .medium)
        let text = """
        zoom \(String(format: "%.2f", m.zoom))×
        edge \(px(m.resizeEdgeScreenPx))  corner \(px(m.cornerScreenPx))
        grab \(px(m.grabScreenPx))  close \(px(m.closeScreenPx))
        z-position \(String(format: "%.6f", m.zPosition.value))
        """ as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let pad = 5 / m.zoom
        let size = text.size(withAttributes: attrs)
        let bg = NSRect(x: originX, y: originY, width: size.width + pad * 2, height: size.height + pad * 2)
        NSColor.black.withAlphaComponent(0.6).setFill()
        NSBezierPath(roundedRect: bg, xRadius: 4 / m.zoom, yRadius: 4 / m.zoom).fill()
        text.draw(at: NSPoint(x: originX + pad, y: originY + pad), withAttributes: attrs)
    }

    private func px(_ value: CGFloat) -> String { "\(Int(value.rounded()))px" }
}

extension TitleBarView: NSTextFieldDelegate {
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === titleEditorForQA else { return false }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            endTitleEdit(commit: true)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            endTitleEdit(commit: false)
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        // Focus loss commits; the transient end `selectText(_:)` posts while the
        // field is being installed does not.
        guard !isOpeningTitleEditForDelegate, (obj.object as? NSTextField) === titleEditorForQA else { return }
        endTitleEdit(commit: true)
    }
}


/// An under-bar accessory that drops content below some width (an agent's
/// Managed pill yields first); the row keeps it at least that wide.
@MainActor
protocol TileUnderBarAccessory: NSView {
    var minimumWholeWidth: CGFloat { get }
    var minimumReadableWidth: CGFloat { get }
    func setReadableChrome(_ readable: Bool)
}

extension TileUnderBarAccessory {
    var minimumReadableWidth: CGFloat { minimumWholeWidth }
    func setReadableChrome(_ readable: Bool) {}
}

/// The row under a tile's title bar (see `TileNSView` › Under-bar): the live
/// collaboration indicator, the kind's accessory and a trailing control.
@MainActor
final class TileUnderBarView: NSView {
    private(set) var indicatorText: String?
    private var indicatorColour: NSColor = .systemOrange
    private(set) var trailing: NSView?
    private var trailingWidth: CGFloat = 0
    /// Room kept clear at the row's trailing end (bounds units) for the agent's
    /// bubble, which hangs over the tile's corner.
    private(set) var trailingReserve: CGFloat = 0
    nonisolated override var isFlipped: Bool { true }

    private(set) var accessoryIsResting = false
    private var restingDirty = false
    private var lastDrawnFingerprint: Int?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The resting host outlives every tile: a tile closed while its accessory
    /// rested left the accessory there for the life of the app.
    isolated deinit {
        if accessoryIsResting { accessory?.removeFromSuperview() }
    }

    func restAccessory(in host: NSView?) {
        guard let accessory, let host, !accessoryIsResting else { return }
        accessoryIsResting = true
        accessory.appearance = effectiveAppearance
        host.addSubview(accessory)
        lastDrawnFingerprint = nil
        needsLayout = true; needsDisplay = true
    }

    func wakeAccessory() {
        guard let accessory, accessoryIsResting else { return }
        accessoryIsResting = false
        accessory.appearance = nil
        addSubview(accessory)
        needsLayout = true; needsDisplay = true
    }

    /// Fills the space between the indicator and the trailing control.
    var accessory: NSView? {
        didSet {
            guard accessory !== oldValue else { return }
            accessoryIsResting = false
            oldValue?.removeFromSuperview()
            if let accessory {
                accessory.translatesAutoresizingMaskIntoConstraints = true
                accessory.autoresizingMask = []
                addSubview(accessory)
            }
            needsLayout = true
        }
    }

    func setIndicator(text: String?, colour: NSColor?) {
        indicatorText = text
        if let colour { indicatorColour = colour }
        setAccessibilityElement(text != nil); setAccessibilityRole(.group); setAccessibilityLabel(text)
        toolTip = text
        needsLayout = true; needsDisplay = true
    }

    func setTrailing(_ view: NSView?, width: CGFloat) {
        if trailing !== view { trailing?.removeFromSuperview() }
        trailing = view; trailingWidth = width
        if let view, view.superview !== self { addSubview(view) }
        needsLayout = true
    }

    /// `frame` is the scaled world rect in the tile; the bounds keep the row's
    /// unscaled height, so everything inside draws at the bar's chrome scale.
    func place(frame next: NSRect, unscaledHeight: CGFloat, trailingReserve reserve: CGFloat = 0) {
        if frame != next { frame = next }
        let size = NSSize(width: next.width * unscaledHeight / max(next.height, 1), height: unscaledHeight)
        if abs(bounds.width - size.width) > 0.01 || abs(bounds.height - size.height) > 0.01 {
            setBoundsSize(size)
            needsLayout = true; needsDisplay = true
        }
        let inBounds = reserve * size.width / max(next.width, 1)
        if abs(inBounds - trailingReserve) > 0.01 {
            trailingReserve = inBounds
            needsLayout = true; needsDisplay = true
        }
    }

    static let indicatorFont = NSFont.token(.caption)

    static let compactIndicatorWidth: CGFloat = 20
    /// What an accessory keeps before the indicator's text gives way.
    private var accessoryMinimumWidth: CGFloat {
        guard let accessory, !accessory.isHidden else { return 0 }
        return (accessory as? TileUnderBarAccessory)?.minimumWholeWidth ?? 150
    }

    /// The narrowest row that still shows everything that must stay: the
    /// indicator's dot and the trailing control. The tile caps the row's
    /// scale at its width over this.
    var minimumContentWidth: CGFloat {
        var width: CGFloat = 8 + trailingReserve
        if indicatorText != nil { width += Self.compactIndicatorWidth + 8 }
        if trailing != nil { width += trailingWidth + 8 }
        width += accessoryMinimumWidth
        return max(width, 1)
    }

    var minimumReadableContentWidth: CGFloat {
        let compact = (accessory as? TileUnderBarAccessory)?.minimumReadableWidth ?? accessoryMinimumWidth
        // Match layout's actual compact indicator gap (4, not the legacy 8).
        // Two existing border widths leave one at each edge for pixel snapping.
        var width = compact + 2 * CGFloat(LineWidth.hairline) + trailingReserve
        if indicatorText != nil { width += 8 + Self.compactIndicatorWidth + 4 }
        if trailing != nil { width += trailingWidth + 8 }
        return max(1, width)
    }

    /// The indicator pill, far left, in bounds space; nil when unshared. Its
    /// text truncates, then gives way to the dot alone when the row is narrow.
    var indicatorRect: NSRect? {
        guard let text = indicatorText else { return nil }
        let textWidth = ceil((text as NSString).size(withAttributes: [.font: Self.indicatorFont]).width)
        var cap = bounds.width - 16 - trailingReserve - (trailing == nil ? 0 : trailingWidth + 8)
        if let accessory, !accessory.isHidden {
            cap = min(cap, bounds.width * 0.45, bounds.width - accessoryMinimumWidth - 12)
        }
        let width = textWidth + 26 <= cap ? textWidth + 26 : (cap >= 64 ? cap : Self.compactIndicatorWidth)
        let height = Self.indicatorPillHeight
        return NSRect(x: 8, y: (bounds.height - height) / 2, width: width, height: height)
    }

    static let indicatorPillHeight: CGFloat = 16

    func invalidateRestingPicture() {
        restingDirty = true
        needsLayout = true
    }

    private func currentRestingFingerprint() -> Int {
        var hasher = Hasher()
        hasher.combine(effectiveAppearance.name.rawValue)
        hasher.combine(bounds.width)
        hasher.combine(bounds.height)
        hasher.combine(indicatorText)
        hasher.combine(trailingReserve)
        if let accessory {
            hasher.combine(NativeViewVectorRenderer.fingerprint(accessory))
        }
        return hasher.finalize()
    }

    override func layout() {
        super.layout()
        var right = bounds.width - trailingReserve
        if let trailing {
            let height = TileNSView.ownershipStripHeight - 2
            let frame = NSRect(x: right - trailingWidth - 8, y: (bounds.height - height) / 2, width: trailingWidth, height: height)
            if trailing.frame != frame { trailing.frame = frame }
            right = frame.minX
        }
        if let accessory {
            let left = indicatorRect.map { $0.maxX + 4 } ?? 0
            let frame = NSRect(x: left, y: 0, width: max(0, right - left), height: bounds.height)
            if accessory.frame != frame { accessory.frame = frame }
            // Out of the window while resting: nothing else lays it out.
            if accessoryIsResting { accessory.layoutSubtreeIfNeeded() }
        }
        if restingDirty {
            restingDirty = false
            let fingerprint = currentRestingFingerprint()
            if fingerprint != lastDrawnFingerprint
                || (accessory.map { NativeViewVectorRenderer.selfDrawnNeedsDisplay($0) } ?? false) {
                needsDisplay = true
            }
        }
    }

    /// The row's own background never takes a click; its controls do.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if accessoryIsResting { accessory?.appearance = effectiveAppearance; needsLayout = true }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if accessoryIsResting {
            lastDrawnFingerprint = currentRestingFingerprint()
        }
        let theme = effectiveTokenTheme
        SurfaceToken.tileBody.color.nsColor(for: theme).setFill()
        bounds.fill()
        if accessoryIsResting, let accessory, let context = NSGraphicsContext.current?.cgContext {
            NativeViewVectorRenderer.draw(accessory, in: context, parentIsFlipped: isFlipped)
            NativeViewVectorRenderer.markDrawn(accessory)
        }
        guard let text = indicatorText, let pill = indicatorRect else { return }
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [.font: Self.indicatorFont, .paragraphStyle: paragraph,
                                                         .foregroundColor: TextToken.textSecondary.color.nsColor(for: theme)]
        let size = (text as NSString).size(withAttributes: attributes)
        let path = NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2)
        AgentSurfaceRole.rowHover.color.nsColor(for: theme).setFill(); path.fill()
        indicatorColour.withAlphaComponent(0.6).setStroke(); path.lineWidth = 1; path.stroke()
        indicatorColour.setFill()
        guard pill.width > Self.compactIndicatorWidth else {
            NSBezierPath(ovalIn: NSRect(x: pill.midX - 4, y: pill.midY - 4, width: 8, height: 8)).fill()
            return
        }
        NSBezierPath(ovalIn: NSRect(x: pill.minX + 6, y: pill.midY - 4, width: 8, height: 8)).fill()
        (text as NSString).draw(in: NSRect(x: pill.minX + 18, y: pill.midY - size.height / 2, width: pill.width - 22, height: size.height),
                                withAttributes: attributes)
    }
}

/// The ownership mark's outline: the owner's colour round the whole tile,
/// dashed while the owner's Mac is offline. Never takes a click.
@MainActor
final class TileOwnershipOutlineView: NSView {
    private var colour: NSColor = .systemOrange
    private(set) var dashed = false
    nonisolated override var isFlipped: Bool { true }
    func apply(colour: NSColor, dashed: Bool) {
        guard colour != self.colour || dashed != self.dashed else { return }
        self.colour = colour; self.dashed = dashed
        needsDisplay = true
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: Radius.container - 1, yRadius: Radius.container - 1)
        path.lineWidth = 2
        if dashed { path.setLineDash([6, 4], count: 2, phase: 0) }
        colour.withAlphaComponent(0.9).setStroke()
        path.stroke()
    }
}


/// The pinned copy of a tile's header (`TileNSView.setStickyHeadTop`). A real
/// view that draws live from the title bar it mirrors — never a picture of it —
/// at the bar's own size, so it is the header's typography and scale at every
/// zoom. A press on it is a press on the header: the tile's own press handling
/// runs with the press classified as a header press and the event's real
/// location, so a click focuses the tile and a drag moves it, aims auto layout
/// and finds a reference target exactly where the pointer is. A right-click
/// opens the header's menu here. A double-click does not rename: the title it
/// would edit is off screen.
@MainActor
private final class TileStickyHeadView: NSView {
    private weak var tile: TileNSView?
    private weak var bar: TitleBarView?
    var coversCompletedBadge = false {
        didSet { if coversCompletedBadge != oldValue { needsDisplay = true } }
    }
    private var pressing = false
    /// Between this head's press and its release.
    var isPressing: Bool { pressing }

    init(tile: TileNSView, bar: TitleBarView) {
        self.tile = tile
        self.bar = bar
        super.init(frame: .zero)
        if StickyHeadWorkCounters.isEnabled { StickyHeadWorkCounters.allocations += 1 }
        wantsLayer = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    nonisolated override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    override func layout() {
        if StickyHeadWorkCounters.isEnabled { StickyHeadWorkCounters.headLayouts += 1 }
        super.layout()
    }

    override func draw(_ dirtyRect: NSRect) {
        if StickyHeadWorkCounters.isEnabled { StickyHeadWorkCounters.draws += 1 }
        guard let bar, let context = NSGraphicsContext.current?.cgContext else { return }
        bar.drawStickyHead(in: context, theme: effectiveTokenTheme, coversCompletedBadge: coversCompletedBadge)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// QA: presses this head handed to the tile as header presses.
    private(set) var qaForwardedPressCount = 0

    override func mouseDown(with event: NSEvent) {
        guard let tile else { return }
        pressing = true
        qaForwardedPressCount += 1
        tile.stickyHeadMouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard pressing, let tile else { return }
        tile.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        guard pressing, let tile else { return }
        pressing = false
        tile.mouseUp(with: event)
        tile.stickyHeadPressEnded()
    }

    override func menu(for event: NSEvent) -> NSMenu? { bar?.makeTileContextMenu() }

    override func rightMouseDown(with event: NSEvent) {
        guard let bar else { return super.rightMouseDown(with: event) }
        if let present = TileNSView.qaMenuPresenter {
            present(bar.makeTileContextMenu())
            return
        }
        bar.showStyledContextActions(at: convert(event.locationInWindow, from: nil), anchor: self)
    }
}
