import AppKit
import CoreText
import ContinuumRevivedAgentContent
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// The agent transcript as ONE layer-backed view with no subviews, drawn with
/// CoreText.
///
/// Why it exists: `AgentTranscriptListView` is hundreds of AppKit views per tile
/// (collection view, cells, text views, buttons, Auto Layout), and AppKit lays out
/// and redraws every one of them on every canvas zoom step. Measured on Dylan's
/// replayed canvas, Array's own code is ~2% of a zoom frame and the view tree is
/// the rest; with one view per tile the camera reached 60-101 updates/s.
///
/// Dylan's rules for any replacement: full detail always, no pictures or
/// low-resolution stand-ins, and no visible change between moving and still. So
/// this is the ONLY renderer, at rest and in motion: every block is laid out once
/// at the view's width (`LaidBlock`, cached by identity + revision + width +
/// context + presentation), and `draw(_:)` strokes the cached `CTLine`s,
/// decorations and drawn controls that intersect the dirty rect at whatever scale
/// AppKit hands it. A canvas zoom raises the layer's `contentsScale` and the same
/// lines are drawn again, sharp, with no layout.
///
/// Controls (request choices, disclosure chevrons, Copy, Open Review, chips) are
/// drawn rects with hover/pressed state that dispatch the same `AgentRenderAction`s
/// the row renderers do. The only thing this view owns besides its own drawing is
/// one small CALayer for the animated thinking gyro.
///
/// The default renderer since 0.7.32. `ARRAY_TRANSCRIPT_RENDERER=list` or the
/// user default `continuum.transcript.renderer = list` selects the row list
/// instead, read once per tile.
/// Witness: `--transcript-canvas-check` (`TranscriptCanvasChecks`).
@MainActor
final class AgentTranscriptCanvasView: NSView, AgentTranscriptSurface, NSMenuItemValidation, NSDraggingSource, CornerStyled,
    DrawnCornerReporting, ToolRowLiveClockTicking, AgentCharacterRevisiting {
    // MARK: Switch

    static let rendererEnvironmentKey = "ARRAY_TRANSCRIPT_RENDERER"
    static let rendererDefaultsKey = "continuum.transcript.renderer"

    /// Read by the tile once, at construction.
    static var isSelected: Bool {
        if let value = ProcessInfo.processInfo.environment[rendererEnvironmentKey] { return value != "list" }
        return UserDefaults.standard.string(forKey: rendererDefaultsKey) != "list"
    }

    enum UpdateError: Error, Equatable {
        case documentPatchMismatch(document: UInt64, patch: UInt64)
        case versionMismatch(expected: UInt64, actual: UInt64)
    }

    // MARK: Layout model

    /// One laid-out line of selectable text. Every coordinate is block-local.
    struct Line {
        let ctLine: CTLine
        /// In the owning row's string.
        let range: NSRange
        var x: CGFloat
        var top: CGFloat
        let height: CGFloat
        var baseline: CGFloat
        let width: CGFloat
        var fills: [(CGRect, CGColor)]
        var underlines: [(CGRect, CGColor)]

        func shifted(dx: CGFloat, dy: CGFloat) -> Line {
            var copy = self
            copy.x += dx
            copy.top += dy
            copy.baseline += dy
            copy.fills = fills.map { ($0.0.offsetBy(dx: dx, dy: dy), $0.1) }
            copy.underlines = underlines.map { ($0.0.offsetBy(dx: dx, dy: dy), $0.1) }
            return copy
        }
    }

    /// One selectable run of text: a prose row, a code block, a tool title.
    struct TextRow {
        let string: NSAttributedString
        var lines: [Line]
        let links: [AgentTextStyleResolver.LinkRange]
        /// The block's scroll region this row lives in (code, tool output).
        var region: Int? = nil
        /// The block that owns this row's links, when it is not the unit itself
        /// (a block inside a reasoning disclosure).
        var ownerID: AgentNodeID? = nil
    }

    enum Decoration {
        case fill(CGRect, CGColor, radius: CGFloat)
        case stroke(CGRect, CGColor, radius: CGFloat, width: CGFloat)
        /// Non-selectable text (markers, labels, status), drawn at a baseline.
        case text(CTLine, CGPoint)
        case symbol(NSImage, CGRect)
        /// An attachment drawn from its full-resolution source, or its state
        /// label until that source arrives.
        case image(AgentImageAttachmentID, CGRect, placeholder: CTLine?)
        /// Plan 110: another agent's character in an icon slot. A sprite layer
        /// covers `rect` while one shows; otherwise the mark's fallback icon draws.
        case character(CharacterMark, CGRect)
        /// A created file's thumbnail in the Changes card's strip.
        case fileThumb(FileThumb, CGRect)

        func shifted(dx: CGFloat, dy: CGFloat) -> Decoration {
            switch self {
            case let .character(mark, rect):
                var moved = mark
                moved.fallbackRect = mark.fallbackRect.offsetBy(dx: dx, dy: dy)
                return .character(moved, rect.offsetBy(dx: dx, dy: dy))
            case let .fileThumb(thumb, rect): return .fileThumb(thumb, rect.offsetBy(dx: dx, dy: dy))
            case let .fill(rect, color, radius): return .fill(rect.offsetBy(dx: dx, dy: dy), color, radius: radius)
            case let .stroke(rect, color, radius, width):
                return .stroke(rect.offsetBy(dx: dx, dy: dy), color, radius: radius, width: width)
            case let .text(line, point): return .text(line, CGPoint(x: point.x + dx, y: point.y + dy))
            case let .symbol(image, rect): return .symbol(image, rect.offsetBy(dx: dx, dy: dy))
            case let .image(id, rect, placeholder): return .image(id, rect.offsetBy(dx: dx, dy: dy), placeholder: placeholder)
            }
        }
    }

    /// Whose character a slot shows, and today's icon for when none can.
    struct CharacterMark {
        let agentID: UUID
        /// A pose fixed by the document (a provider's own subagent row); nil
        /// resolves the agent's live state through `AgentRenderContext.agentCharacters`.
        let snapshot: AgentCharacterSnapshot?
        let fallback: NSImage?
        var fallbackRect: CGRect
    }

    /// What a drawn thumbnail needs: its picture when the store has one, and the
    /// index of its hit control, which carries its hover state.
    struct FileThumb {
        let picture: FilePreviewPicture?
        /// The file's name and its facts line, set for the frosted band.
        var name: CTLine? = nil
        var facts: CTLine? = nil
        /// The same two lines as text, before truncation (for checks).
        var nameText = ""
        var factsText = ""
        /// The orb of the helper that made the file, on its lead's card.
        var orb: CGColor? = nil
        var madeBy: UUID? = nil
    }

    /// A thumbnail's hover identity: its block and where it sits in it.
    struct ThumbKey: Hashable {
        let blockID: AgentNodeID
        let rect: CGRect
    }

    /// A clipped, independently scrolled part of a block: a code body or a tool's
    /// output pane. Rows assigned to it draw translated by its offset.
    struct ScrollRegion {
        var viewport: CGRect
        var contentSize: CGSize
    }

    enum ControlAction {
        case perform(AgentRenderAction)
        case toggle(AgentNodeID, expanded: Bool)
        /// Writes `text` to the copy pasteboard, then reports `.copy(blockID:)`.
        case copy(String, AgentNodeID)
    }

    enum ControlStyle {
        /// A filled choice (request answers, error recovery): `AgentRequestChoiceButton`.
        case choice
        /// Borderless text: Copy, Open Review.
        case text
        /// The disclosure chevron: ▾ expanded, ▸ collapsed.
        case chevron(expanded: Bool)
        /// An invisible hit area over drawn content (a chip, an image, a sender);
        /// hover paints `hoverFill` when one is given.
        case region(hoverFill: CGColor?, pressedFill: CGColor?, radius: CGFloat)
    }

    struct Control {
        var rect: CGRect
        var title: String = ""
        var style: ControlStyle
        var action: ControlAction
        var enabled = true
        var font: NSFont? = nil
        var tint: NSColor? = nil

        func shifted(dx: CGFloat, dy: CGFloat) -> Control {
            var copy = self
            copy.rect = rect.offsetBy(dx: dx, dy: dy)
            return copy
        }
    }

    /// Everything one unit draws, assembled before it is frozen into a `LaidBlock`.
    struct Builder {
        var rows: [TextRow] = []
        var decorations: [Decoration] = []
        var controls: [Control] = []
        var regions: [ScrollRegion] = []
        var images: [AgentImageMenuTarget] = []
        var containedIDs: Set<AgentNodeID> = []
        /// A tool row's status as drawn ("◐ 1m 12s", "2.1s ✓") and whether the
        /// tool is still running.
        var toolStatus: (text: String, running: Bool)?

        /// Places a laid child at (dx, dy): a block inside a reasoning disclosure.
        mutating func embed(_ child: LaidBlock, dx: CGFloat, dy: CGFloat) {
            let regionBase = regions.count
            regions += child.regions.map {
                ScrollRegion(viewport: $0.viewport.offsetBy(dx: dx, dy: dy), contentSize: $0.contentSize)
            }
            for row in child.rows {
                var moved = row
                moved.lines = row.lines.map { $0.shifted(dx: dx, dy: dy) }
                moved.region = row.region.map { $0 + regionBase }
                moved.ownerID = row.ownerID ?? child.id
                rows.append(moved)
            }
            decorations += child.decorations.map { $0.shifted(dx: dx, dy: dy) }
            controls += child.controls.map { $0.shifted(dx: dx, dy: dy) }
            images += child.images.map { AgentImageMenuTarget(rect: $0.rect.offsetBy(dx: dx, dy: dy), blockID: $0.blockID, attachmentID: $0.attachmentID, snapshot: $0.snapshot) }
            containedIDs.insert(child.id)
            containedIDs.formUnion(child.containedIDs)
        }
    }

    /// An image hit area, for the click and the context menu.
    struct AgentImageMenuTarget {
        let rect: CGRect
        let blockID: AgentNodeID
        let attachmentID: AgentImageAttachmentID
        let snapshot: AgentImageResourceSnapshot
    }

    final class LaidBlock {
        let id: AgentNodeID
        let revision: UInt64
        let width: CGFloat
        let contextSignature: Int
        let role: AgentEntryRole
        /// Everything outside the semantic revision that changes this layout:
        /// disclosure state, live statuses, image snapshots, reasoning duration.
        let variant: Int
        /// The presented copy of a tool/diff block (host-local detail merged in);
        /// compared because detail arrives without a revision.
        let presented: AgentBlockPayload?
        let height: CGFloat
        let rows: [TextRow]
        let decorations: [Decoration]
        let controls: [Control]
        let regions: [ScrollRegion]
        let images: [AgentImageMenuTarget]
        let containedIDs: Set<AgentNodeID>
        let toolStatus: (text: String, running: Bool)?
        let alpha: CGFloat
        let clipsToBounds: Bool
        /// Each row's offset in the block's text; every row is followed by one
        /// separator, which copy renders as a newline.
        let rowOffsets: [Int]
        let textLength: Int

        init(id: AgentNodeID, revision: UInt64, width: CGFloat, contextSignature: Int, role: AgentEntryRole,
             variant: Int = 0, presented: AgentBlockPayload? = nil,
             height: CGFloat, builder: Builder, alpha: CGFloat = 1, clipsToBounds: Bool = false) {
            self.id = id
            self.revision = revision
            self.width = width
            self.contextSignature = contextSignature
            self.role = role
            self.variant = variant
            self.presented = presented
            self.height = height
            self.rows = builder.rows
            self.decorations = builder.decorations
            self.controls = builder.controls
            self.regions = builder.regions
            self.images = builder.images
            self.containedIDs = builder.containedIDs
            self.toolStatus = builder.toolStatus
            self.alpha = alpha
            self.clipsToBounds = clipsToBounds
            var offsets: [Int] = []
            var cursor = 0
            for row in builder.rows {
                offsets.append(cursor)
                cursor += row.string.length + 1
            }
            rowOffsets = offsets
            textLength = cursor
            isReleased = false
        }

        /// True for a block far from the viewport that kept its geometry and
        /// dropped its text layout (`releasingDistantLayout`).
        let isReleased: Bool

        /// The same block without its CoreText: no rows and no decorations, every
        /// measure that places it and every hit area kept. A transcript keeps
        /// one of these for each block far from what it shows, and lays the
        /// block out again before it comes near the viewport.
        func released() -> LaidBlock { LaidBlock(releasing: self) }

        private init(releasing source: LaidBlock) {
            id = source.id
            revision = source.revision
            width = source.width
            contextSignature = source.contextSignature
            role = source.role
            variant = source.variant
            presented = source.presented
            height = source.height
            rows = []
            decorations = []
            controls = source.controls
            regions = source.regions
            images = source.images
            containedIDs = source.containedIDs
            toolStatus = source.toolStatus
            alpha = source.alpha
            clipsToBounds = source.clipsToBounds
            rowOffsets = source.rowOffsets
            textLength = source.textLength
            isReleased = true
        }
    }

    /// A laid block at its document position.
    struct Placed {
        let block: LaidBlock
        let y: CGFloat
        let textStart: Int
        let blockID: AgentNodeID
        let entryID: AgentNodeID
        /// The entry `block` was laid out from in the placed document, to lay a
        /// released block out again (`unit(of:)`). Only an index: a placement
        /// per block, kept for the transcript's life, must stay small.
        let entryIndex: Int
    }

    struct ControlKey: Hashable {
        let blockID: AgentNodeID
        let index: Int
    }

    struct CharacterSlotKey: Hashable {
        let blockID: AgentNodeID
        let agentID: UUID
    }

    struct RegionKey: Hashable {
        let blockID: AgentNodeID
        let index: Int
    }

    // MARK: State

    let toolDetail: AgentTranscriptCanvasToolDetail
    /// The tile's context with this transcript's own disclosure store wired in,
    /// exactly as `AgentTranscriptListView.contextWithDisclosureState` does.
    var renderContext = AgentRenderContext(actions: .disabled, tokens: .transcript, appearance: .dark)
    private let disclosureStateStore = DisclosureStateStore()
    private let disclosureOwnerID = AgentID(rawValue: UUID())
    private let toolClockScope = AgentToolClockScope()
    private let updateScheduler = AgentTranscriptUpdateScheduler()
    private var latestEnqueuedVersion: UInt64?
    private var appliedVersion: UInt64?
    private var document = AgentDocument()
    private var renderingError: Error?
    private var pendingDocument: AgentDocument?
    private var pendingTouchedIDs: Set<AgentNodeID> = []
    private var pendingToolDetailEntries: Set<AgentNodeID> = []
    private var pendingNeedsFullRebuild = false
    private var entryPlacementStarts: [Int] = []
    private var toolEntryIndices: [AgentNodeID: Int] = [:]
    private var historicalChipSources: Set<String> = []
    private var earliestUndatedReasoning: Int?
    private var hasHistoricalReferences = false
    private var hasHistoricalSenders = false
    private var hasHistoricalImages = false

    private var cache: [AgentNodeID: LaidBlock] = [:]
    private var placed: [Placed] = []
    private var contentHeight: CGFloat = 0
    private var blocksBottom: CGFloat = 0
    private var laidWidth: CGFloat = -1
    private var laidPixel: CGFloat = 0
    private var needsDeferredRebuild = false
    private var scrollOffset: CGFloat = 0
    private let nearBottomThreshold = AgentTranscriptScrollController().nearBottomThreshold

    private var tailVisible = false
    private var tailSettled = false
    private var tailText = ""
    private var tailLine: (line: CTLine, top: CGFloat, baseline: CGFloat, x: CGFloat)?
    var onLiveStatusVisibilityChange: (() -> Void)?
    private var lastLiveStatusVisibility = false
    private var turnInFlight = false
    private let gyro = AgentTranscriptCanvasGyroLayer()
    /// Plan 110: one sprite per character slot on screen now, and none for a
    /// slot scrolled out of the viewport (`AgentTranscriptCanvasCharacters.swift`).
    var characterSprites: [CharacterSlotKey: CharacterSpriteLayer] = [:]
    var characterObservers: [NSObjectProtocol] = []

    /// Selection in document text offsets: `anchor` is where the press began.
    private var selectionAnchor: Int?
    private var selectionFocus: Int?
    private var mouseDownIndex: Int?
    private var mouseDragged = false
    private var scrollIndicatorVisibleUntil: Date = .distantPast
    private var scrollIndicatorTimer: Timer?

    private var hoveredControl: ControlKey?
    /// Thumbnail hover animation: the fade and blur clear over `emphasis`.
    private struct ThumbHover { var from: CGFloat; var to: CGFloat; var start: CFTimeInterval }
    private var thumbHovers: [ThumbKey: ThumbHover] = [:]
    private var thumbHoverTimer: Timer?
    private var pressPoint: NSPoint?
    private var pressedControl: ControlKey?
    private var pressedInside = false
    private var focusedControl: ControlKey?
    private var trackingArea: NSTrackingArea?
    private var regionOffsets: [RegionKey: CGPoint] = [:]

    /// Full-resolution image sources by attachment, drawn at whatever scale the
    /// layer is shown. Never a downscaled copy.
    var imageSources: [AgentImageAttachmentID: (revision: UInt64, image: NSImage)] = [:]
    var imageRequests: [AgentImageAttachmentID: AgentImageThumbnailRequest] = [:]
    var imageObservations: [AgentImageAttachmentID: AgentImageResourceObservation] = [:]
    var statusSubscriptions: [UUID: UUID] = [:]
    var statusDependents: [UUID: Set<AgentNodeID>] = [:]
    var senderSubscriptions: [UUID: UUID] = [:]
    var senderDependents: [UUID: Set<AgentNodeID>] = [:]
    var imageDependents: [AgentImageAttachmentID: Set<AgentNodeID>] = [:]
    // During relayout, keep decoded/in-flight resources until surviving image
    // dependencies re-register. Prune candidates only after the transaction.
    var imageOrphanCandidates: Set<AgentImageAttachmentID> = []
    var blockStatusSources: [AgentNodeID: Set<UUID>] = [:]
    var blockSenderSources: [AgentNodeID: Set<UUID>] = [:]
    var blockImageSources: [AgentNodeID: Set<AgentImageAttachmentID>] = [:]
    var imageProviderGeneration: UInt64 = 0
    var imageNextRequestGeneration: UInt64 = 0
    var imageRequestGeneration: [AgentImageAttachmentID: UInt64] = [:]

    private var pendingDirtyMinDocY: CGFloat?
    private var pendingFullDirty = false
    /// The pasteboard Cmd-C and drawn Copy buttons write. Checks substitute a
    /// private one so a witness never touches the user's clipboard.
    var pasteboardForCopy: NSPasteboard = .general

    // MARK: QA counters

    private(set) var qaBlockLayoutCount = 0
    private(set) var qaLastRelaidBlockIDs: [AgentNodeID] = []
    private(set) var qaFullRelayoutCount = 0
    private(set) var qaDrawCount = 0
    /// Documents applied (each a rebuild): the positive control for a witness
    /// that asserts how little each one re-laid.
    private(set) var qaVisualApplyCount = 0
    private(set) var qaToolDetailFullRebuildCount = 0
    private(set) var qaToolDetailUpdatesApplied = 0
    /// Semantic units visited by the most recent presentation rebuild.
    private(set) var qaLastRebuildVisitedBlockCount = 0
    private(set) var qaLastDrawScale: CGFloat = 0
    private(set) var qaLastDrawnLineCount = 0
    private(set) var qaLastDrawnControlCount = 0
    var qaRenderingErrorDescription: String? { renderingError.map(String.init(describing:)) }
    var qaScrollOffset: CGFloat { scrollOffset }
    var qaMaximumScrollOffset: CGFloat { maximumScrollOffset }
    var qaContentHeight: CGFloat { contentHeight }
    var qaPlacedBlockIDs: [AgentNodeID] { placed.map(\.blockID) }
    var qaGyroIsAnimating: Bool { gyro.isAnimating }
    var qaThinkingIndicatorAnimating: Bool { !gyro.isHidden && gyro.qaInstalledAnimationCount > 0 }
    var qaGyroLayer: CALayer { gyro }

    // MARK: Init

    init(toolDetailStore: AgentToolDetailStore? = nil) {
        toolDetail = AgentTranscriptCanvasToolDetail(store: toolDetailStore)
        super.init(frame: .zero)
        wantsLayer = true
        // This view owns scrolling, without an NSClipView. Its viewport must
        // contain partial rows and the gyro sublayer above the tile's chrome.
        clipsToBounds = true
        layer?.masksToBounds = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.addSublayer(gyro)
        gyro.isHidden = true
        updateScheduler.isPresentable = { [weak self] in self?.isOnScreenForVisualUpdates ?? true }
        toolDetail.onPresentationRefresh = { [weak self] entries in
            self?.refreshToolDetails(in: entries)
        }
        renderContext = contextWithDisclosureState(renderContext)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Agent transcript")
        NotificationCenter.default.addObserver(
            self, selector: #selector(accessibilityDisplayOptionsDidChange),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(agentCharactersDidChange),
            name: AgentCharacterController.didChangeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(agentCharacterVisibilityDidChange),
            name: AgentCharacterController.visibilityDidChangeNotification, object: nil)
    }

    @objc private func agentCharactersDidChange(_ notification: Notification) {
        // The slot width is in every block's signature: re-lay them, then re-sync.
        preservingTail { rebuild() }
    }

    @objc private func agentCharacterVisibilityDidChange(_ notification: Notification) {
        syncCharacters()
    }

    @objc private func accessibilityDisplayOptionsDidChange(_ notification: Notification) {
        reconcileGyro()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit {
        for token in statusSubscriptions.values { renderContext.agentStatus.unsubscribe(token) }
        for token in senderSubscriptions.values { renderContext.agentMessageSenders.unsubscribe(token) }
        imageObservations.values.forEach { $0.cancel() }
        imageRequests.values.forEach { $0.cancel() }
    }

    nonisolated override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    var isOnScreenForVisualUpdates: Bool {
        guard window != nil else { return true }
        return !isHiddenOrHasHiddenAncestor && !visibleRect.isEmpty
    }

    /// Far parking moves the body into an off-screen park view in the same window.
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        visibilityMayHaveChanged()
        syncCharacters()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { updateScheduler.flush() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        reconcileGyro()
        syncCharacters()
    }

    override func viewDidHide() {
        super.viewDidHide()
        reconcileGyro()
        syncCharacters()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        visibilityMayHaveChanged()
        reconcileGyro()
        syncCharacters()
    }

    private func contextWithDisclosureState(_ context: AgentRenderContext) -> AgentRenderContext {
        var context = context
        context.toolClockScope = toolClockScope
        context.actions = disclosureStateStore.renderActions(
            for: disclosureOwnerID,
            perform: context.actions.perform,
            invalidatePresentation: { [weak self] id in self?.invalidatePresentation(of: id) }
        )
        return context
    }

    /// A disclosure toggled or a live source moved: re-lay out that unit only and
    /// keep what the reader was looking at where it was.
    func invalidatePresentation(of id: AgentNodeID) {
        invalidatePresentations(of: [id])
    }

    func invalidatePresentations(of ids: Set<AgentNodeID>) {
        guard !ids.isEmpty else { return }
        var discardedIDs = ids
        for (key, block) in cache where ids.contains(key) || !block.containedIDs.isDisjoint(with: ids) {
            discardedIDs.insert(key)
            discardedIDs.formUnion(block.containedIDs)
            cache.removeValue(forKey: key)
        }
        removeDependencies(blockIDs: discardedIDs, preserveImageResources: true)
        pendingFullDirty = true
        rebuild()
        scrollOffset = min(scrollOffset, maximumScrollOffset)
        releasingDistantLayout()
        positionGyro()
        needsDisplay = true
    }

    // MARK: AgentTranscriptSurface

    func enqueue(document: AgentDocument, patch: AgentDocumentPatch, final: Bool = false) throws {
        guard document.version == patch.toVersion else {
            throw UpdateError.documentPatchMismatch(document: document.version, patch: patch.toVersion)
        }
        let expected = latestEnqueuedVersion ?? appliedVersion ?? patch.fromVersion
        guard patch.fromVersion == expected else {
            throw UpdateError.versionMismatch(expected: expected, actual: patch.fromVersion)
        }
        latestEnqueuedVersion = patch.toVersion
        pendingDocument = document
        pendingTouchedIDs.formUnion(patch.inserted)
        pendingTouchedIDs.formUnion(patch.updated)
        if patch.isEmpty || !patch.removed.isEmpty || !patch.moved.isEmpty {
            pendingNeedsFullRebuild = true
        }
        schedulePresentation(final: final)
    }

    private func schedulePresentation(final: Bool = false) {
        updateScheduler.schedule({ [weak self] in self?.applyPendingPresentation() }, final: final)
    }

    private func applyPendingPresentation() {
        let ids = pendingTouchedIDs
        let needsFullRebuild = pendingNeedsFullRebuild
        pendingTouchedIDs.removeAll(keepingCapacity: true)
        pendingNeedsFullRebuild = false
        // New, as-yet-unplaced entries will take the detail on their first
        // layout. For rows already placed, find the earliest affected entry.
        let hasToolDetailUpdates = !pendingToolDetailEntries.isEmpty
        var detailStart: Int?
        var changesFileFold = false
        var unindexedPlaced = false
        for id in pendingToolDetailEntries {
            guard let index = toolEntryIndices[id] else {
                // A detail landing for an entry the document already holds but the
                // placed rows never indexed (a restored step) cannot be patched in
                // place; only a whole rebuild presents it. An entry the document
                // does not hold yet takes its detail on its first layout.
                if document.entries.contains(where: { $0.id == id }) { unindexedPlaced = true }
                continue
            }
            let entry = document.entries[index]
            detailStart = min(detailStart ?? index, index)
            if entry.blocks.contains(where: { $0.kind == .diff }) { changesFileFold = true }
        }
        pendingToolDetailEntries.removeAll(keepingCapacity: true)
        if unindexedPlaced { changesFileFold = true }
        if hasToolDetailUpdates && (detailStart != nil || pendingDocument != nil || unindexedPlaced) { qaToolDetailUpdatesApplied += 1 }
        if let nextDocument = pendingDocument {
            pendingDocument = nil
            let oldCount = document.entries.count
            let oldTail = document.entries.last
            document = nextDocument
            appliedVersion = nextDocument.version
            qaVisualApplyCount += 1
            preservingTail {
                if needsFullRebuild {
                    rebuild()
                } else if changesFileFold {
                    qaToolDetailFullRebuildCount += 1
                    rebuild()
                } else if !rebuildSuffix(oldCount: oldCount, oldTail: oldTail, touched: ids, detailStart: detailStart) {
                    rebuild()
                }
            }
        } else if detailStart != nil || unindexedPlaced {
            preservingTail {
                if changesFileFold || !rebuildPlacements(from: detailStart!) {
                    qaToolDetailFullRebuildCount += 1
                    rebuild()
                }
            }
        }
    }

    func flushPendingVisualUpdate() { updateScheduler.flush() }

    func visibilityMayHaveChanged() { updateScheduler.visibilityMayHaveChanged() }

    func jumpToLatest() {
        scrollOffset = maximumScrollOffset
        positionGyro()
        needsDisplay = true
    }

    func updateRenderContext(_ context: AgentRenderContext) throws {
        let moved = Self.signature(of: context) != Self.signature(of: renderContext)
            || context.tokens != renderContext.tokens
        // Only an explicitly identified, reliably observable provider may
        // retain caches across context changes. Unknown providers can reuse a
        // revision for different pixels and must take the full reset.
        let sameImageProvider = context.imageResources.hasReliableInvalidation
            && renderContext.imageResources.hasReliableInvalidation
            && context.imageResources.identity != nil
            && context.imageResources.identity == renderContext.imageResources.identity
        if !sameImageProvider { imageProviderGeneration &+= 1 }
        for token in statusSubscriptions.values { renderContext.agentStatus.unsubscribe(token) }
        for token in senderSubscriptions.values { renderContext.agentMessageSenders.unsubscribe(token) }
        statusSubscriptions.removeAll()
        senderSubscriptions.removeAll()
        if !sameImageProvider {
            imageObservations.values.forEach { $0.cancel() }
            imageObservations.removeAll()
            imageRequests.values.forEach { $0.cancel() }
            imageRequests.removeAll()
            imageSources.removeAll()
            imageOrphanCandidates.removeAll()
        }
        renderContext = contextWithDisclosureState(context)
        for id in statusDependents.keys { subscribeStatusSource(id) }
        for id in senderDependents.keys { subscribeSenderSource(id) }
        if !sameImageProvider {
            for id in imageDependents.keys { observeImageSource(id) }
            // A new image provider may return the same revision for different data.
            let imageBlocks = Set(imageDependents.values.flatMap { $0 })
            for id in imageBlocks { cache.removeValue(forKey: id) }
            for (key, block) in cache where !block.containedIDs.isDisjoint(with: imageBlocks) { cache.removeValue(forKey: key) }
        }
        gyro.apply(theme: context.appearance)
        guard moved else {
            // A new live source (a chip's status, an image's state) changes no
            // signature; the rebuild re-lays exactly the units whose live
            // variant it moved and answers the rest from the cache.
            preservingTail { rebuild() }
            return
        }
        cache.removeAll()
        // A reader scrolled up keeps the row they were reading under the
        // viewport top, at the same share of its height, as the row list does:
        // a rung or appearance change re-lays out every block, and a kept pixel
        // offset would land them somewhere else in the document.
        let anchor: (id: AgentNodeID, fraction: CGFloat)? = isNearBottom ? nil : {
            let index = firstPlaced(atOrBelow: scrollOffset)
            guard index < placed.count else { return nil }
            let item = placed[index]
            return (item.blockID, item.block.height > 0 ? (scrollOffset - item.y) / item.block.height : 0)
        }()
        preservingTail { rebuild() }
        if let anchor, let item = placed.first(where: { $0.blockID == anchor.id }) {
            scrollOffset = min(max(0, item.y + anchor.fraction * item.block.height), maximumScrollOffset)
            positionGyro()
            needsDisplay = true
        }
    }

    func bindToolDetailAgent(_ agentID: AgentID?) {
        toolDetail.bind(agentID: agentID)
        if let agentID {
            gyro.phaseOffset = DualPlaneGyroTiltedThinkingIndicatorView.phaseOffset(for: agentID.rawValue)
        }
    }

    func setFallbackToolPresentation(_ provider: ((AgentBlock) -> AgentBlock?)?) {
        toolDetail.fallbackPresentation = provider
    }

    func refreshFallbackToolPresentation() { preservingTail { rebuild() } }

    func refreshFallbackToolPresentation(for entries: Set<AgentNodeID>) {
        refreshToolDetails(in: entries)
    }

    private func refreshToolDetails(in entries: Set<AgentNodeID>) {
        guard !entries.isEmpty else { return }
        pendingToolDetailEntries.formUnion(entries)
        schedulePresentation()
    }

    func captureRuntimeObservation(_ observation: AgentRuntimeObservation) {
        toolDetail.captureRuntimeObservation(observation)
    }

    @discardableResult
    func captureRuntimeEvent(_ event: AgentRuntimeEvent) -> AgentToolDetailKey? {
        toolDetail.captureRuntimeEvent(event)
    }

    func bindToolDetailIdentity(_ identity: AgentToolDetailKey, to entryID: AgentNodeID) -> Bool {
        toolDetail.bindIdentity(identity, to: entryID)
    }

    func setThinkingIndicatorVisible(_ visible: Bool) {
        let changed = tailVisible != visible || tailSettled
        tailSettled = false
        tailVisible = visible
        if !visible { tailText = "" }
        if changed { preservingTail { placeTail() } }
        reconcileGyro()
    }

    func setTurnInFlight(_ inFlight: Bool) { turnInFlight = inFlight }

    func setThinkingStatusText(_ text: String?) {
        let resolved = text ?? ""
        guard resolved != tailText else { return }
        tailText = resolved
        if tailVisible { placeTail(); needsDisplay = true }
    }

    func setTurnPresence(_ presence: AgentTurnPresence?) {}

    func setSettledTailStatus(_ text: String) {
        tailSettled = true
        tailText = text
        if !tailVisible {
            tailVisible = true
            preservingTail { placeTail() }
        } else {
            placeTail()
            needsDisplay = true
        }
        reconcileGyro()
    }

    var qaTailStatusText: String { tailText }

    /// The working tail is placed in the drawn document (gyro and words), not
    /// settled; in a window, its gyro layer is showing too. The list's reading
    /// of the same state is `tailThinkingIndicatorIsVisible && !gyro.isHidden`.
    var qaThinkingIndicatorVisible: Bool {
        tailVisible && !tailSettled && tailLine != nil && (window == nil || !gyro.isHidden)
    }

    var transcriptScrollOrigin: CGPoint { CGPoint(x: 0, y: scrollOffset) }

    func scrollTranscript(toY y: CGFloat) {
        scrollOffset = min(max(0, y), maximumScrollOffset)
        positionGyro()
        needsDisplay = true
    }

    // MARK: Geometry

    var insets: NSEdgeInsets {
        let value = CGFloat(renderContext.pageZoom.scaled(12))
        return NSEdgeInsets(top: value, left: value, bottom: value, right: value)
    }

    private var columnWidth: CGFloat { max(1, bounds.width - insets.left - insets.right) }

    private var maximumScrollOffset: CGFloat { max(0, contentHeight - bounds.height) }

    private var isNearBottom: Bool { maximumScrollOffset - scrollOffset <= nearBottomThreshold }

    /// Runs a geometry change; a reader at the bottom stays at the bottom, anyone
    /// else keeps their offset (clamped).
    func preservingTail(_ change: () -> Void) {
        let stick = isNearBottom
        let oldScroll = scrollOffset
        let oldContentHeight = contentHeight
        pendingDirtyMinDocY = nil
        pendingFullDirty = false
        change()
        scrollOffset = stick ? maximumScrollOffset : min(scrollOffset, maximumScrollOffset)
        // Here as well as before drawing: a transcript the canvas is not
        // drawing (a resting tile, a far zoom) still takes every update.
        releasingDistantLayout()
        positionGyro()
        if pendingFullDirty || scrollOffset != oldScroll {
            needsDisplay = true
        } else {
            if let minDocY = pendingDirtyMinDocY {
                let viewY = max(0, floor(minDocY - scrollOffset) - 2)
                if viewY < bounds.maxY {
                    setNeedsDisplay(NSRect(x: 0, y: viewY, width: bounds.width, height: bounds.maxY - viewY))
                }
            }
            if contentHeight != oldContentHeight {
                setNeedsDisplay(NSRect(x: max(0, bounds.width - 14), y: 0, width: 14, height: bounds.height))
            }
        }
    }

    /// The same band `AssistantProseView` uses: pixel snapping during a camera
    /// zoom re-rounds widths by about a device pixel, and that must not re-shape
    /// every line. Lines are drawn at the width they were laid out at.
    private var widthHysteresis: CGFloat {
        AssistantProseView.widthTolerance(in: self, measuredPixel: laidPixel)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let oldSize = frame.size
        let stick = isNearBottom
        super.setFrameSize(newSize)
        if abs(newSize.width - oldSize.width) > 0.01 { needsLayout = true }
        if newSize.height != oldSize.height {
            scrollOffset = stick ? maximumScrollOffset : min(scrollOffset, maximumScrollOffset)
            positionGyro()
            needsDisplay = true
        }
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0 else { return }
        if needsDeferredRebuild || laidWidth < 0 || abs(columnWidth - laidWidth) > widthHysteresis {
            preservingTail { rebuild() }
        }
    }

    // MARK: Build

    static func signature(of context: AgentRenderContext) -> Int {
        var hasher = Hasher()
        hasher.combine(context.appearance.rawValue)
        hasher.combine(context.pageZoom.percent)
        hasher.combine(context.canRespondToRequests)
        // Every drawn radius is resolved from `CornerRole` at layout time, so a
        // laid block is only valid for the corner style it was laid out in.
        hasher.combine(CornerStyle.current.rawValue)
        // Plan 110: a character slot is as wide as the selected set's art while
        // characters show; on, off or a new set re-lays every block once.
        let characters = AgentCharacterController.shared
        hasher.combine(characters.isEnabled)
        hasher.combine(characters.theme?.frameWidth)
        hasher.combine(characters.theme?.frameHeight)
        hasher.combine(characters.theme?.scale)
        return hasher.finalize()
    }

    /// Settings › Appearance › Corner style changed: the corner-style walk calls
    /// this. Radii are baked into each `LaidBlock`, and nothing else re-lays a
    /// block whose content did not move, so re-lay them all now.
    func applyCornerStyle() {
        preservingTail { rebuild() }
    }

    /// One thing the transcript draws: a block, or a finished reasoning entry.
    enum Unit {
        case block(AgentBlock, AgentEntry)
        case reasoning(AgentEntry, duration: TimeInterval?)

        var id: AgentNodeID {
            switch self {
            case let .block(block, _): return block.id
            case let .reasoning(entry, _): return entry.id
            }
        }
    }

    /// Rebuild a verified tail only. A reducer patch is the authority on which
    /// nodes changed; missing or ambiguous locality always takes the full walk.
    private func rebuildSuffix(oldCount: Int, oldTail: AgentEntry?, touched: Set<AgentNodeID>, detailStart: Int?) -> Bool {
        let entries = document.entries
        guard oldCount > 0, entries.count >= oldCount,
              entryPlacementStarts.count == oldCount, let oldTail,
              entries[oldCount - 1].id == oldTail.id,
              bounds.width > 0, laidWidth > 0,
              abs(columnWidth - laidWidth) <= widthHysteresis,
              !touched.isEmpty else { return false }
        // External sources are allowed to change independently of the document.
        // A source without a change contract must retain the full identity walk.
        if hasHistoricalImages && !renderContext.imageResources.hasReliableInvalidation { return false }
        if hasHistoricalSenders && !renderContext.agentMessageSenders.hasReliableNotifications { return false }
        if hasHistoricalReferences && !renderContext.agentStatus.hasReliableNotifications { return false }

        let start = oldCount - 1
        let suffix = entries[start...]
        var suffixIDs: Set<AgentNodeID> = []
        var containsReference = false
        var containsSender = false
        var containsImage = false
        func collect(_ block: AgentBlock) {
            suffixIDs.insert(block.id)
            switch block.payload {
            case .agentReference: containsReference = true
            case .agentMessage: containsSender = true
            case .image, .imageGallery: containsImage = true
            default: break
            }
            block.children.forEach(collect)
        }
        // A created file joins its turn's one Changes card, which may sit in an
        // earlier entry: the full planner owns every change to a diff block.
        if (Array(suffix) + [oldTail]).contains(where: { $0.blocks.contains { if case .diff = $0.payload { return true }; return false } }) {
            return false
        }
        for entry in suffix {
            suffixIDs.insert(entry.id)
            entry.blocks.forEach(collect)
            if case let .providerItem(_, source?) = entry.provenance,
               historicalChipSources.contains(source) { return false }
        }
        // A new/changed chip may supersede an old provider row or join an old
        // run. The full planner owns those cases.
        var oldContainsReference = false
        func inspectOld(_ block: AgentBlock) {
            if case .agentReference = block.payload { oldContainsReference = true }
            block.children.forEach(inspectOld)
        }
        oldTail.blocks.forEach(inspectOld)
        guard !containsReference, !oldContainsReference, touched.isSubset(of: suffixIDs),
              suffixIDs.isDisjoint(with: chipFold.superseded) else { return false }
        // A previously undated reasoning span may end at a later dated entry,
        // even across several undated entries.
        if let unresolved = earliestUndatedReasoning, unresolved < start,
           suffix.contains(where: { $0.createdAt != nil }) { return false }

        guard rebuildPlacements(from: min(start, detailStart ?? start)) else { return false }
        hasHistoricalSenders = hasHistoricalSenders || containsSender
        hasHistoricalImages = hasHistoricalImages || containsImage
        return true
    }

    /// Keep the placed prefix; only a change that could affect a fold outside
    /// the suffix needs a full document rebuild.
    private func rebuildPlacements(from start: Int) -> Bool {
        let entries = document.entries
        guard entryPlacementStarts.indices.contains(start), entries.indices.contains(start),
              bounds.width > 0, laidWidth > 0, abs(columnWidth - laidWidth) <= widthHysteresis else { return false }
        let first = entryPlacementStarts[start]
        guard first <= placed.count else { return false }
        let oldSuffixTop = first < placed.count ? placed[first].y : blocksBottom
        var oldSuffixIDs: Set<AgentNodeID> = []
        for item in placed[first...] {
            oldSuffixIDs.insert(item.blockID)
            runningToolUnits.removeValue(forKey: item.blockID)
        }
        placed.removeSubrange(first...)
        entryPlacementStarts.removeSubrange(start...)
        var y = placed.last.map { $0.y + $0.block.height } ?? insets.top
        var text = placed.last.map { $0.textStart + $0.block.textLength } ?? 0
        var previousEntryID = placed.last?.entryID
        let signature = Self.signature(of: renderContext)
        let rowSpacing = CGFloat(renderContext.pageZoom.scaled(8))
        let turnSpacing = CGFloat(renderContext.pageZoom.scaled(Double(AgentTranscriptLayout.interTurnSpacing)))
        var relaid: [AgentNodeID] = []
        qaLastRebuildVisitedBlockCount = 0
        let earlierUnresolved = earliestUndatedReasoning.flatMap { $0 < start ? $0 : nil }
        earliestUndatedReasoning = earlierUnresolved
        var laterDate = false
        for index in entries[start...].indices.reversed() {
            let entry = entries[index]
            if entry.role == .reasoning, entry.createdAt != nil, !laterDate {
                earliestUndatedReasoning = index
            }
            if entry.createdAt != nil { laterDate = true }
        }
        for index in start..<entries.count {
            let entry = entries[index]
            entryPlacementStarts.append(placed.count)
            indexToolPresentation(of: entry, at: index)
            qaLastRebuildVisitedBlockCount += max(1, entry.blocks.count)
            for unit in units(of: entries, at: index) {
                oldSuffixIDs.remove(unit.id)
                let (revision, presented, variant) = identity(of: unit)
                let laid: LaidBlock
                if let cached = cache[unit.id], cached.revision == revision, cached.width == laidWidth,
                   cached.contextSignature == signature, cached.role == entry.role,
                   cached.variant == variant, cached.presented == presented {
                    laid = cached
                } else {
                    if let stale = cache[unit.id] {
                        removeDependencies(blockIDs: stale.containedIDs.union([unit.id]), preserveImageResources: true)
                    }
                    laid = layoutUnit(unit, width: laidWidth, signature: signature, variant: variant)
                    relaid.append(unit.id)
                }
                cache[unit.id] = laid
                if laid.toolStatus?.running == true { runningToolUnits[unit.id] = unit }
                if !placed.isEmpty {
                    y += entry.role == .user && previousEntryID != entry.id ? turnSpacing : rowSpacing
                }
                placed.append(Placed(block: laid, y: y, textStart: text, blockID: unit.id,
                                     entryID: entry.id, entryIndex: index))
                y += laid.height
                text += laid.textLength
                previousEntryID = entry.id
            }
        }
        for id in oldSuffixIDs {
            if let stale = cache.removeValue(forKey: id) {
                removeDependencies(blockIDs: stale.containedIDs.union([id]))
            }
        }
        blocksBottom = y
        let newSuffixTop = first < placed.count ? placed[first].y : blocksBottom
        let dirtyTop = min(oldSuffixTop, newSuffixTop)
        pendingDirtyMinDocY = min(pendingDirtyMinDocY ?? .greatestFiniteMagnitude, dirtyTop)
        pruneTransientImageResources()
        if !runningToolUnits.isEmpty { ToolRowLiveClock.shared.add(self) }
        qaBlockLayoutCount += relaid.count
        qaLastRelaidBlockIDs = relaid
        // A reader may stay on old history while the tail grows. Release new
        // distant layouts without making every streamed delta scan the prefix.
        distantLayoutDirtyStart = min(distantLayoutDirtyStart ?? first, first)
        placeTail()
        if let anchor = selectionAnchor, anchor > text { selectionAnchor = nil; selectionFocus = nil }
        return true
    }

    private func indexToolPresentation(of entry: AgentEntry, at index: Int) {
        guard case .providerItem = entry.provenance else { return }
        if entry.blocks.contains(where: { $0.kind == .toolCall || $0.kind == .diff }) {
            toolEntryIndices[entry.id] = index
        } else {
            toolEntryIndices[entry.id] = nil
        }
    }

    /// What one entry draws, as units, in order.
    private func units(of entries: [AgentEntry], at entryIndex: Int) -> [Unit] {
        let entry = entries[entryIndex]
        if entry.role == .reasoning {
            // Open reasoning is shown by the tail status, as in the list.
            guard entry.lifecycle == .finished, !entry.blocks.isEmpty else { return [] }
            return [.reasoning(entry, duration: Self.reasoningDuration(entries, at: entryIndex))]
        }
        return entry.blocks.compactMap { block in
            // A delegation is one row: its superseded tool row and the
            // chips that follow a run's first chip draw nowhere else.
            if chipFold.superseded.contains(block.id) || chipFold.leaderByFollower[block.id] != nil { return nil }
            if fileFold.followers.contains(block.id) { return nil }
            if let followers = chipFold.followersByLeader[block.id] {
                return .block(Self.presentedChipRun(block, followers: followers), entry)
            }
            return .block(block, entry)
        }
    }

    /// The unit a placed block was laid out from: the placed document is the
    /// current one, since every document change places again.
    private func unit(of item: Placed) -> Unit? {
        guard document.entries.indices.contains(item.entryIndex),
              document.entries[item.entryIndex].id == item.entryID else { return nil }
        return units(of: document.entries, at: item.entryIndex).first { $0.id == item.blockID }
    }

    /// Walk the document; lay out only units the cache cannot answer; place all.
    /// Never called from `draw`.
    func rebuild() {
        pendingFullDirty = true
        guard bounds.width > 0 else { needsDeferredRebuild = true; return }
        // A whole rebuild already reads the latest tool details for the current
        // entries. Keep any queued document; its new rows read them on insertion.
        pendingToolDetailEntries.removeAll(keepingCapacity: true)
        qaDocumentRebuildCount += 1
        needsDeferredRebuild = false
        qaLastRebuildVisitedBlockCount = 0
        let width = (laidWidth > 0 && abs(columnWidth - laidWidth) <= widthHysteresis) ? laidWidth : columnWidth
        if width != laidWidth {
            qaFullRelayoutCount += 1
            laidPixel = AssistantProseView.devicePixelWidth(in: self)
        }
        laidWidth = width
        let signature = Self.signature(of: renderContext)
        let zoom = renderContext.pageZoom
        let rowSpacing = CGFloat(zoom.scaled(8))
        let turnSpacing = CGFloat(zoom.scaled(Double(AgentTranscriptLayout.interTurnSpacing)))

        var next: [AgentNodeID: LaidBlock] = [:]
        var running: [AgentNodeID: Unit] = [:]
        var relaid: [AgentNodeID] = []
        var result: [Placed] = []
        var y = insets.top
        var text = 0
        var previousEntryID: AgentNodeID?
        let entries = document.entries
        chipFold = Self.foldDelegations(entries)
        fileFold = foldFileCreations(entries)
        entryPlacementStarts.removeAll(keepingCapacity: true)
        toolEntryIndices.removeAll(keepingCapacity: true)
        historicalChipSources.removeAll(keepingCapacity: true)
        earliestUndatedReasoning = nil
        hasHistoricalReferences = false
        hasHistoricalSenders = false
        hasHistoricalImages = false
        func inspectDependencies(_ block: AgentBlock) {
            switch block.payload {
            case .agentReference: hasHistoricalReferences = true
            case .agentMessage: hasHistoricalSenders = true
            case .image, .imageGallery: hasHistoricalImages = true
            default: break
            }
            block.children.forEach(inspectDependencies)
        }
        var hasLaterDate = false
        for index in entries.indices.reversed() {
            let entry = entries[index]
            if entry.role == .reasoning, entry.createdAt != nil, !hasLaterDate {
                earliestUndatedReasoning = index
            }
            if entry.createdAt != nil { hasLaterDate = true }
            for block in entry.blocks {
                inspectDependencies(block)
                if case let .agentReference(reference) = block.payload,
                   let source = reference.sourceItemID, !source.isEmpty {
                    historicalChipSources.insert(source)
                }
            }
        }
        for (entryIndex, entry) in entries.enumerated() {
            entryPlacementStarts.append(result.count)
            indexToolPresentation(of: entry, at: entryIndex)
            qaLastRebuildVisitedBlockCount += max(1, entry.blocks.count)
            for unit in units(of: entries, at: entryIndex) {
                let (revision, presented, variant) = identity(of: unit)
                let laid: LaidBlock
                if let cached = cache[unit.id], cached.revision == revision, cached.width == width,
                   cached.contextSignature == signature, cached.role == entry.role,
                   cached.variant == variant, cached.presented == presented {
                    laid = cached
                } else {
                    if let stale = cache[unit.id] {
                        removeDependencies(blockIDs: stale.containedIDs.union([unit.id]), preserveImageResources: true)
                    }
                    laid = layoutUnit(unit, width: width, signature: signature, variant: variant)
                    relaid.append(unit.id)
                }
                next[unit.id] = laid
                if laid.toolStatus?.running == true { running[unit.id] = unit }
                if !result.isEmpty {
                    // A user prompt after anything else opens a turn (the list's
                    // `startsTurn`): the wider gap.
                    let startsTurn = entry.role == .user && previousEntryID != entry.id
                    y += startsTurn ? turnSpacing : rowSpacing
                }
                result.append(Placed(block: laid, y: y, textStart: text, blockID: unit.id,
                                     entryID: entry.id, entryIndex: entryIndex))
                y += laid.height
                text += laid.textLength
                previousEntryID = entry.id
            }
        }
        cache = next
        placed = result
        placedGeneration &+= 1
        distantLayoutDirtyStart = nil
        blocksBottom = y
        runningToolUnits = running
        if !running.isEmpty { ToolRowLiveClock.shared.add(self) }
        qaBlockLayoutCount += relaid.count
        qaLastRelaidBlockIDs = relaid
        placeTail()
        if let anchor = selectionAnchor, anchor > text { selectionAnchor = nil; selectionFocus = nil }
        let liveBlocks = Set(next.keys)
        regionOffsets = regionOffsets.filter { liveBlocks.contains($0.key.blockID) }
        var liveDependencyBlocks = liveBlocks
        for block in next.values { liveDependencyBlocks.formUnion(block.containedIDs) }
        reconcileDependencies(liveBlockIDs: liveDependencyBlocks)
        pruneTransientImageResources()
    }

    // MARK: Running tool clocks

    /// The units of tool rows still running, from the last rebuild.
    private var runningToolUnits: [AgentNodeID: Unit] = [:]
    private(set) var qaLiveClockRelayoutCount = 0

    /// One tick of `ToolRowLiveClock`: each running row whose drawn second moved
    /// is re-laid alone, in place (its height cannot change: the clock is in the
    /// fixed-height header), and only its rect is redrawn. False once nothing
    /// here runs, which takes this transcript off the tick.
    func tickLiveClock(at now: Date) -> Bool {
        guard !runningToolUnits.isEmpty, laidWidth > 0 else { return false }
        let signature = Self.signature(of: renderContext)
        var displaced = false
        for (index, item) in placed.enumerated() {
            guard let unit = runningToolUnits[item.blockID] else { continue }
            // A released row is far from the viewport: its clock shows when it
            // is laid out again, and re-laying it here every second would keep it.
            guard !item.block.isReleased else { continue }
            let (_, _, variant) = identity(of: unit)
            guard variant != item.block.variant else { continue }
            let laid = layoutUnit(unit, width: laidWidth, signature: signature, variant: variant)
            guard abs(laid.height - item.block.height) < 0.01 else {
                displaced = true
                break
            }
            cache[item.blockID] = laid
            placed[index] = Placed(block: laid, y: item.y, textStart: item.textStart, blockID: item.blockID,
                                   entryID: item.entryID, entryIndex: item.entryIndex)
            qaLiveClockRelayoutCount += 1
            setNeedsDisplay(NSRect(x: 0, y: item.y - scrollOffset, width: bounds.width, height: laid.height))
        }
        if displaced { preservingTail { rebuild() } }
        return !runningToolUnits.isEmpty
    }

    // MARK: Distant layout

    /// Bumped by every full rebuild; suffix updates mark only their changed range.
    private var placedGeneration = 0
    private var releasedGeneration = -1
    private var releasedAtOffset: CGFloat = 0
    private var distantLayoutDirtyStart: Int?
    private(set) var qaLastDistantReleaseVisitedBlockCount = 0
    private(set) var qaDistantReleaseVisitedBlockCount = 0
    private(set) var qaDistantMaterializeVisitedBlockCount = 0
    private(set) var qaDocumentRebuildCount = 0
    private(set) var qaDeferredReleaseRelayoutScheduleCount = 0
    private var relayoutAfterReleaseScheduled = false
    /// Counted now, not remembered from the last release pass: a reader that
    /// lays released blocks out and keeps them shows here at once.
    var qaReleasedBlockCount: Int { placed.reduce(0) { $0 + ($1.block.isReleased ? 1 : 0) } }

    /// How far around the viewport blocks stay laid out: at least a screenful.
    private var layoutSpan: CGFloat { max(bounds.height, 400) }

    /// The placed block at `index` with its full layout, laying it out again if
    /// the transcript released it. Everything that reads rows or decorations of
    /// a block it did not just draw goes through here.
    @discardableResult
    private func materialize(_ index: Int) -> Placed {
        let item = placed[index]
        guard item.block.isReleased else { return item }
        guard let laid = laidOut(item) else {
            // The placed document no longer has this unit, which a rebuild
            // always follows; place everything again rather than draw a gap.
            scheduleRelayoutAfterRelease()
            return item
        }
        let full = Placed(block: laid, y: item.y, textStart: item.textStart, blockID: item.blockID,
                          entryID: item.entryID, entryIndex: item.entryIndex)
        cache[item.blockID] = laid
        placed[index] = full
        if abs(laid.height - item.block.height) >= 0.01 || laid.textLength != item.block.textLength {
            // Something changed since the block was placed without a rebuild
            // noticing; place everything again on the next turn of the run loop.
            scheduleRelayoutAfterRelease()
        }
        return full
    }

    /// A released block laid out again without keeping it: for readers of
    /// distant text (copy, QA) that must not undo the window. Nil only when the
    /// placed document no longer holds the unit.
    private func laidOut(_ item: Placed) -> LaidBlock? {
        guard item.block.isReleased else { return item.block }
        guard let unit = unit(of: item) else { return nil }
        let (_, _, variant) = identity(of: unit)
        return layoutUnit(unit, width: item.block.width, signature: item.block.contextSignature, variant: variant)
    }

    private func scheduleRelayoutAfterRelease() {
        guard !relayoutAfterReleaseScheduled else { return }
        qaDeferredReleaseRelayoutScheduleCount += 1
        relayoutAfterReleaseScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.relayoutAfterReleaseScheduled = false
            self.preservingTail { self.rebuild() }
        }
    }

    /// Every placed block with its full layout, laid out for the caller and
    /// not kept: what the QA readers see, so a released block cannot pass a
    /// witness by drawing nothing.
    private var qaPlaced: [Placed] {
        placed.map { item in
            guard item.block.isReleased, let laid = laidOut(item) else { return item }
            return Placed(block: laid, y: item.y, textStart: item.textStart, blockID: item.blockID,
                          entryID: item.entryID, entryIndex: item.entryIndex)
        }
    }

    /// Windowed history: lay out every block near the viewport, and release
    /// the text layout of blocks far from it. A viewed transcript used to keep
    /// every line it ever drew as CoreText (runs, glyphs, fonts), so its memory
    /// grew with its history (`--long-session-memory-check`). Released blocks
    /// keep their height, text length and hit areas, so placement, scrolling,
    /// selection offsets and copy are unchanged; they are laid out again before
    /// they come within a screenful of the viewport, from `viewWillDraw`.
    ///
    /// Laying out near the viewport costs a window of blocks. Full rebuilds and
    /// large scrolls release across the document; incremental updates only visit
    /// their changed suffix so streaming does not regain a history-sized scan.
    func releasingDistantLayout() {
        qaLastDistantReleaseVisitedBlockCount = 0
        // A zero-width document rebuild is deferred, so its old placements may
        // no longer name current units. Wait for width instead of materializing
        // them and scheduling the same deferred rebuild again.
        // Not `bounds.height > 0`: a resting tile's transcript has no height
        // and still takes every update. Its window is a screenful at its offset.
        guard bounds.width > 0, !placed.isEmpty else { return }
        let span = layoutSpan
        var index = firstPlaced(atOrBelow: scrollOffset - span)
        while index < placed.count, placed[index].y <= scrollOffset + bounds.height + span {
            qaDistantMaterializeVisitedBlockCount += 1
            materialize(index)
            index += 1
        }
        let needsFullPass = placedGeneration != releasedGeneration || abs(scrollOffset - releasedAtOffset) > span
        guard needsFullPass || distantLayoutDirtyStart != nil else { return }
        let releaseStart = needsFullPass ? placed.startIndex : min(distantLayoutDirtyStart ?? placed.endIndex, placed.endIndex)
        if needsFullPass {
            releasedGeneration = placedGeneration
            releasedAtOffset = scrollOffset
        }
        distantLayoutDirtyStart = nil
        let keepLow = scrollOffset - 3 * span
        let keepHigh = scrollOffset + bounds.height + 3 * span
        for index in releaseStart..<placed.endIndex {
            qaLastDistantReleaseVisitedBlockCount += 1
            qaDistantReleaseVisitedBlockCount += 1
            let item = placed[index]
            if item.block.isReleased { continue }
            guard item.y + item.block.height < keepLow || item.y > keepHigh else { continue }
            let stub = item.block.released()
            cache[item.blockID] = stub
            placed[index] = Placed(block: stub, y: item.y, textStart: item.textStart, blockID: item.blockID,
                                   entryID: item.entryID, entryIndex: item.entryIndex)
        }
    }

    override func viewWillDraw() {
        releasingDistantLayout()
        super.viewWillDraw()
    }

    // MARK: Delegations

    /// How the transcript folds delegations, as `AgentTranscriptListView` does
    /// (`supersededID`, `rebuildChipRuns`, `presentedChipRun`).
    struct ChipFold {
        /// Tool rows a chip stands for: the provider call that spawned it.
        var superseded: Set<AgentNodeID> = []
        /// A run's first chip → the chips after it, in order.
        var followersByLeader: [AgentNodeID: [AgentBlock]] = [:]
        var leaderByFollower: [AgentNodeID: AgentNodeID] = [:]
    }

    private var chipFold = ChipFold()

    /// A chip whose `sourceItemID` is the provider's call id supersedes the first
    /// row that call produced (never itself), and consecutive chips — rows
    /// already superseded are transparent, any other row ends the run — share
    /// the first chip's row. A document with no chip costs one scan.
    nonisolated static func foldDelegations(_ entries: [AgentEntry]) -> ChipFold {
        var fold = ChipFold()
        guard entries.contains(where: { entry in
            entry.role != .reasoning && entry.blocks.contains { if case .agentReference = $0.payload { return true }; return false }
        }) else { return fold }
        var order: [(id: AgentNodeID, chip: AgentBlock?)] = []
        var unitBySource: [String: AgentNodeID] = [:]
        for entry in entries {
            var source: String?
            if case let .providerItem(_, itemID?) = entry.provenance { source = itemID }
            if entry.role == .reasoning {
                guard entry.lifecycle == .finished, !entry.blocks.isEmpty else { continue }
                order.append((entry.id, nil))
                if let source, unitBySource[source] == nil { unitBySource[source] = entry.id }
                continue
            }
            for block in entry.blocks {
                var chip: AgentBlock?
                if case .agentReference = block.payload { chip = block }
                order.append((block.id, chip))
                if let source, unitBySource[source] == nil { unitBySource[source] = block.id }
            }
        }
        for unit in order {
            guard let chip = unit.chip, case let .agentReference(payload) = chip.payload,
                  let source = payload.sourceItemID, !source.isEmpty,
                  let mapped = unitBySource[source], mapped != chip.id else { continue }
            fold.superseded.insert(mapped)
        }
        var leader: AgentNodeID?
        for unit in order where !fold.superseded.contains(unit.id) {
            guard let chip = unit.chip else {
                leader = nil
                continue
            }
            if let leader {
                fold.followersByLeader[leader, default: []].append(chip)
                fold.leaderByFollower[chip.id] = leader
            } else {
                leader = chip.id
            }
        }
        return fold
    }

    /// The run's first chip carrying its followers as presentation-only
    /// `children` for the chip flow. Membership is folded into the revision so
    /// the cache re-lays the row when the run changes; live statuses are in the
    /// unit's variant.
    static func presentedChipRun(_ block: AgentBlock, followers: [AgentBlock]) -> AgentBlock {
        var presented = block
        presented.children = followers
        var identity = Hasher()
        for member in [block] + followers {
            identity.combine(member.id)
            identity.combine(member.revision)
        }
        presented.revision = UInt64(bitPattern: Int64(identity.finalize()))
        return presented
    }

    // MARK: Created files

    /// One turn's created files share one Changes card and one strip, as the
    /// approved stills draw it, instead of a card per Write. The turn's first
    /// file-creating card carries every created file; the later ones draw
    /// nowhere else. Edits to existing files keep their own cards.
    struct FileFold {
        /// A turn's first created-file card → that card with every created file.
        var merged: [AgentNodeID: AgentBlock] = [:]
        var followers: Set<AgentNodeID> = []
    }

    private var fileFold = FileFold()

    private static func isCreation(_ files: [AgentDiffFileSummary]) -> Bool {
        !files.isEmpty && files.allSatisfy { $0.action == .add || $0.action == .write }
    }

    private func foldFileCreations(_ entries: [AgentEntry]) -> FileFold {
        var fold = FileFold()
        guard entries.contains(where: { $0.blocks.contains { if case .diff = $0.payload { return true }; return false } }) else {
            return fold
        }
        var turn: [AgentBlock] = []
        func flush() {
            defer { turn.removeAll() }
            guard let leader = turn.first, case var payload = leader.payload, case .diff(var diff) = payload else { return }
            var files: [AgentDiffFileSummary] = []
            var slot: [String: Int] = [:]
            var identity = Hasher()
            var canOpenReview = false
            for block in turn {
                guard case let .diff(member) = block.payload else { continue }
                identity.combine(block.id); identity.combine(block.revision)
                canOpenReview = canOpenReview || member.canOpenReview
                for file in member.files {
                    let key = file.fileURL?.path ?? file.displayName
                    if let index = slot[key] {
                        // Made in this turn and then rewritten is still made in this turn.
                        var latest = file
                        if files[index].action == .add, file.action == .write { latest.action = .add }
                        files[index] = latest
                    } else { slot[key] = files.count; files.append(file) }
                }
                if block.id != leader.id { fold.followers.insert(block.id) }
            }
            diff.files = files
            diff.summary = nil
            diff.text = ""
            diff.canOpenReview = canOpenReview
            diff.presentedFilesArePending = false
            payload = .diff(diff)
            var merged = leader
            merged.payload = payload
            merged.revision = UInt64(bitPattern: Int64(identity.finalize()))
            fold.merged[leader.id] = merged
        }
        for entry in entries {
            if entry.role == .user { flush(); continue }
            if entry.role == .reasoning { continue }
            for block in entry.blocks {
                guard case .diff = block.payload else { continue }
                let presented = toolDetail.presented(block, in: entry)
                guard case let .diff(diff) = presented.payload, Self.isCreation(diff.files) else { continue }
                turn.append(presented)
            }
        }
        flush()
        return fold
    }

    /// The block as the transcript draws it: a turn's merged created-file card
    /// when it leads one, else its own presentation from the detail store.
    func presentedBlock(_ block: AgentBlock, in entry: AgentEntry) -> AgentBlock {
        fileFold.merged[block.id] ?? toolDetail.presented(block, in: entry)
    }

    var qaSupersededBlockIDs: Set<AgentNodeID> { chipFold.superseded }
    var qaChipRunLeaderByFollower: [AgentNodeID: AgentNodeID] { chipFold.leaderByFollower }

    /// The parts of a unit's identity the cache compares.
    private func identity(of unit: Unit) -> (revision: UInt64, presented: AgentBlockPayload?, variant: Int) {
        var hasher = Hasher()
        hasher.combine(renderContext.actions.presentationRevision(blockID: unit.id))
        switch unit {
        case let .reasoning(entry, duration):
            hasher.combine(duration.map { UntrustedNumber.wholeSeconds($0) } ?? -1)
            for block in entry.blocks { hasher.combine(renderContext.actions.presentationRevision(blockID: block.id)) }
            return (entry.revision, nil, hasher.finalize())
        case let .block(block, entry):
            let presented = presentedBlock(block, in: entry)
            combineLiveVariant(of: presented, into: &hasher)
            switch presented.payload {
            case .toolCall, .diff: return (block.revision, presented.payload, hasher.finalize())
            default: return (block.revision, nil, hasher.finalize())
            }
        }
    }

    /// The list's `reasoningDuration`: the next dated entry's start minus this
    /// one's, when at least a second.
    private static func reasoningDuration(_ entries: [AgentEntry], at index: Int) -> TimeInterval? {
        guard let start = entries[index].createdAt else { return nil }
        guard let next = entries[(index + 1)...].lazy.compactMap(\.createdAt).first else { return nil }
        let duration = next.timeIntervalSince(start)
        return duration >= 1 ? duration : nil
    }

    private func placeTail() {
        let oldTailTop = tailLine?.top ?? blocksBottom
        let hadTailLine = tailLine != nil
        let zoom = renderContext.pageZoom
        var y = blocksBottom
        if tailVisible {
            let side = DualPlaneGyroIndicatorModel.side
            if !placed.isEmpty { y += CGFloat(zoom.scaled(8)) }
            let font = NSFont.token(.caption, zoom: zoom)
            let color = renderContext.tokens.secondaryText.color.nsColor(for: renderContext.appearance)
            let line = CTLineCreateWithAttributedString(Self.coreTextString(
                NSAttributedString(string: tailText, attributes: [.font: font, .foregroundColor: color])))
            let baseline = y + (side - (font.ascender - font.descender)) / 2 + font.ascender
            tailLine = (line, y, baseline, insets.left + side + CGFloat(zoom.scaled(Space.s)))
            y += side
        } else {
            tailLine = nil
        }
        let newTailTop = tailLine?.top ?? blocksBottom
        if hadTailLine || tailLine != nil {
            pendingDirtyMinDocY = min(pendingDirtyMinDocY ?? .greatestFiniteMagnitude, min(oldTailTop, newTailTop))
        }
        contentHeight = y + insets.bottom
    }

    // MARK: Gyro

    /// The tail's working gyro: shown only while a turn is working, the view is
    /// in a window and not hidden; animated unless the reader prefers reduced
    /// motion, which holds the list gyro's fixed pose instead. A settled tail
    /// keeps its words, not the gyro.
    private func reconcileGyro() {
        let show = tailVisible && !tailSettled && window != nil && !isHiddenOrHasHiddenAncestor
        gyro.isHidden = !show
        positionGyro()
        if !show {
            gyro.stop()
        } else if AgentTranscriptMotion.prefersReducedMotion() {
            gyro.holdStill()
        } else {
            gyro.start()
        }
    }

    /// Every scroll, resize and rebuild comes through here: the gyro and the
    /// character sprites follow the drawn document together.
    var isLiveStatusVisible: Bool {
        guard tailVisible, !tailSettled, let tail = tailLine,
              !isHiddenOrHasHiddenAncestor else { return false }
        let viewport = visibleRect
        let top = tail.top - scrollOffset
        return !viewport.isEmpty && top < viewport.maxY
            && top + DualPlaneGyroIndicatorModel.side > viewport.minY
    }

    private func positionGyro() {
        if let onLiveStatusVisibilityChange {
            let visible = isLiveStatusVisible
            if lastLiveStatusVisibility != visible {
                lastLiveStatusVisibility = visible
                onLiveStatusVisibilityChange()
            }
        }
        syncCharacters()
        guard let tail = tailLine, !gyro.isHidden else { return }
        let side = DualPlaneGyroIndicatorModel.side
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gyro.frame = CGRect(x: insets.left, y: tail.top - scrollOffset, width: side, height: side)
        CATransaction.commit()
    }

    // MARK: Characters (plan 110)

    /// A character sprite on screen now: whose, in which block, where (view space).
    struct QACharacterSprite {
        let blockID: AgentNodeID
        let agentID: UUID
        let layer: CharacterSpriteLayer
    }

    var qaCharacterSprites: [QACharacterSprite] {
        characterSprites.map { QACharacterSprite(blockID: $0.key.blockID, agentID: $0.key.agentID, layer: $0.value) }
    }

    /// Every icon slot drawn as a character slot, laid out anywhere in the document.
    var qaCharacterSlotCount: Int {
        qaPlaced.reduce(0) { count, item in
            count + item.block.decorations.filter { if case .character = $0 { return true } else { return false } }.count
        }
    }

    /// The drawn SF Symbol icons, in view space, of every placed block.
    var qaSymbolRects: [CGRect] {
        qaPlaced.flatMap { item in
            item.block.decorations.compactMap { decoration -> CGRect? in
                guard case let .symbol(_, rect) = decoration else { return nil }
                return rect.offsetBy(dx: insets.left, dy: item.y - scrollOffset)
            }
        }
    }

    /// Put one sprite on every character slot inside the viewport, posed from
    /// the agent's state now, and drop the rest: a slot scrolled away owns no
    /// layer and costs nothing. Sprites move only when the document does (the
    /// gyro's path); their animation runs on the render server.
    func syncCharacters(now: Date = Date()) {
        let controller = AgentCharacterController.shared
        guard controller.isEnabled, window != nil, bounds.width > 0 else {
            if !characterSprites.isEmpty {
                characterSprites.values.forEach { $0.clear(); $0.removeFromSuperlayer() }
                characterSprites.removeAll()
                needsDisplay = true
            }
            controller.scheduleRevisit(for: self, at: nil)
            return
        }
        let appearance: AgentCharacterAtlas.Appearance = theme == .light ? .light : .dark
        let viewport = CGRect(x: 0, y: scrollOffset, width: bounds.width, height: bounds.height)
        let paused = !controller.windowIsVisible(window!) || isHiddenOrHasHiddenAncestor || visibleRect.isEmpty
        var seen: Set<CharacterSlotKey> = []
        var revisit: Date?
        var changedFallback = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var index = firstPlaced(atOrBelow: viewport.minY)
        while index < placed.count {
            let item = placed[index]
            index += 1
            if item.y > viewport.maxY { break }
            for decoration in materialize(index - 1).block.decorations {
                guard case let .character(mark, rect) = decoration else { continue }
                let docRect = rect.offsetBy(dx: insets.left, dy: item.y)
                guard docRect.intersects(viewport) else { continue }
                let key = CharacterSlotKey(blockID: item.blockID, agentID: mark.agentID)
                let source = renderContext.agentCharacters.current(mark.agentID)
                let live = mark.snapshot == nil ? source : nil
                // A shared agent's guest draws the host's set and character.
                let shared = source?.shared
                guard let atlas = shared.map({ controller.atlas(shared: $0.set, assignment: $0.assignment, appearance: appearance) })
                        ?? controller.atlas(for: mark.agentID, appearance: appearance, name: live?.characterName) else { continue }
                // Nothing known about the agent: its own character, standing idle.
                let snapshot = mark.snapshot ?? live?.snapshot ?? AgentCharacterSnapshot(state: .ready)
                let plan = controller.plan(for: snapshot, now: now)
                let sprite: CharacterSpriteLayer
                if let existing = characterSprites[key] {
                    sprite = existing
                } else {
                    sprite = CharacterSpriteLayer()
                    sprite.hostIsFlipped = true
                    layer?.addSublayer(sprite)
                    characterSprites[key] = sprite
                    changedFallback = true
                }
                let frame = docRect.offsetBy(dx: 0, dy: -scrollOffset)
                if sprite.frame != frame { sprite.frame = frame }
                let opacity = Float(item.block.alpha)
                if sprite.opacity != opacity { sprite.opacity = opacity }
                sprite.show(plan, sprite: atlas, phase: controller.phase(for: mark.agentID), now: now)
                sprite.setPaused(paused, now: now)
                seen.insert(key)
                if let at = plan.revisitAt { revisit = min(revisit ?? at, at) }
            }
        }
        for (key, sprite) in characterSprites where !seen.contains(key) {
            sprite.clear()
            sprite.removeFromSuperlayer()
            characterSprites[key] = nil
            changedFallback = true
        }
        CATransaction.commit()
        controller.scheduleRevisit(for: self, at: revisit)
        if changedFallback { needsDisplay = true }
    }

    func revisitCharacter(now: Date) { syncCharacters(now: now) }

    // MARK: Drawing

    var theme: TokenTheme { renderContext.appearance }
    func color(_ token: TextToken) -> NSColor { token.color.nsColor(for: theme) }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        // Visibility culling admits whole lines/cards crossing either edge;
        // trim their ink as well, including direct/offscreen drawing contexts.
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: bounds)
        qaDrawCount += 1
        // The device transform carries the layer's contentsScale (the CTM does
        // not, under Core Animation's drawing contexts).
        let device = context.userSpaceToDeviceSpaceTransform
        qaLastDrawScale = hypot(device.a, device.b)
        gyro.matchContentsScale(qaLastDrawScale)
        let x0 = insets.left
        let visible = dirtyRect.offsetBy(dx: 0, dy: scrollOffset)
        let selection = selectedRange
        let highlight = NSColor.selectedTextBackgroundColor.cgColor
        var drawnLines = 0
        var drawnControls = 0
        let recordsCorners = DrawnCornerCensus.isRecording
        if recordsCorners { qaDrawnCornerRecord = [] }
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        var index = firstPlaced(atOrBelow: visible.minY)
        while index < placed.count {
            let item = placed[index]
            index += 1
            if item.y > visible.maxY { break }
            guard item.y + item.block.height >= visible.minY else { continue }
            // `viewWillDraw` lays out everything near the viewport; a draw
            // AppKit started without it still draws text, never a gap.
            let block = item.block.isReleased ? materialize(index - 1).block : item.block
            context.saveGState()
            context.translateBy(x: x0, y: item.y - scrollOffset)
            if block.alpha < 1 { context.setAlpha(block.alpha) }
            let localVisible = visible.offsetBy(dx: -x0, dy: -item.y)
            for decoration in block.decorations {
                switch decoration {
                case let .fill(rect, color, radius) where rect.intersects(localVisible):
                    context.setFillColor(color)
                    if radius > 0 {
                        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
                        if recordsCorners { recordCorner("fill", item.blockID, rect, path) }
                        context.addPath(path)
                        context.fillPath()
                    } else {
                        if recordsCorners { recordCorner("fill", item.blockID, rect, CGPath(rect: rect, transform: nil)) }
                        context.fill(rect)
                    }
                case let .stroke(rect, color, radius, width) where rect.intersects(localVisible):
                    context.setStrokeColor(color)
                    context.setLineWidth(width)
                    let inset = rect.insetBy(dx: width / 2, dy: width / 2)
                    let path = CGPath(roundedRect: inset, cornerWidth: max(0, radius - width / 2),
                                      cornerHeight: max(0, radius - width / 2), transform: nil)
                    if recordsCorners { recordCorner("stroke", item.blockID, rect, path) }
                    context.addPath(path)
                    context.strokePath()
                default:
                    continue
                }
            }
            for (controlIndex, control) in block.controls.enumerated() where control.rect.intersects(localVisible) {
                if let path = drawControlBackground(control, key: ControlKey(blockID: item.blockID, index: controlIndex), in: context),
                   recordsCorners {
                    recordCorner("control", item.blockID, control.rect, path)
                }
            }
            if block.clipsToBounds { context.clip(to: CGRect(x: 0, y: 0, width: block.width, height: block.height)) }
            for (rowIndex, row) in block.rows.enumerated() {
                let rowStart = item.textStart + block.rowOffsets[rowIndex]
                var offset = CGPoint.zero
                if let region = row.region, block.regions.indices.contains(region) {
                    offset = regionOffsets[RegionKey(blockID: item.blockID, index: region)] ?? .zero
                    context.saveGState()
                    context.clip(to: block.regions[region].viewport)
                    context.translateBy(x: -offset.x, y: -offset.y)
                }
                let rowVisible = localVisible.offsetBy(dx: offset.x, dy: offset.y)
                for line in row.lines {
                    guard line.top + line.height >= rowVisible.minY, line.top <= rowVisible.maxY else { continue }
                    if let selection {
                        let lineStart = rowStart + line.range.location
                        let lineEnd = lineStart + line.range.length
                        let lo = max(selection.location, lineStart)
                        let hi = min(NSMaxRange(selection), lineEnd)
                        // A selection running past this line paints to its end,
                        // the way a text view shows the line break as selected.
                        let continues = NSMaxRange(selection) > lineEnd && selection.location <= lineEnd
                        if lo < hi || (continues && selection.location < lineStart) {
                            let a = CTLineGetOffsetForStringIndex(line.ctLine, lo - rowStart, nil)
                            let b = continues ? line.width + 4 : CTLineGetOffsetForStringIndex(line.ctLine, hi - rowStart, nil)
                            context.setFillColor(highlight)
                            context.fill(CGRect(x: line.x + a, y: line.top, width: max(0, b - a), height: line.height))
                        }
                    }
                    for (rect, color) in line.fills {
                        context.setFillColor(color)
                        context.addPath(CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil))
                        context.fillPath()
                    }
                    context.textPosition = CGPoint(x: line.x, y: line.baseline)
                    CTLineDraw(line.ctLine, context)
                    drawnLines += 1
                    for (rect, color) in line.underlines {
                        context.setFillColor(color)
                        context.fill(rect)
                    }
                }
                if row.region != nil { context.restoreGState() }
            }
            for decoration in block.decorations {
                switch decoration {
                case .fill, .stroke: continue
                case let .text(line, origin):
                    context.textPosition = origin
                    CTLineDraw(line, context)
                case let .symbol(image, rect):
                    guard rect.intersects(localVisible) else { continue }
                    SymbolRasterCache.draw(image, in: rect)
                case let .character(mark, rect):
                    // A sprite layer shows the character; with none, today's icon.
                    guard rect.intersects(localVisible), let image = mark.fallback,
                          characterSprites[CharacterSlotKey(blockID: item.blockID, agentID: mark.agentID)] == nil
                    else { continue }
                    image.draw(in: mark.fallbackRect, from: .zero, operation: .sourceOver, fraction: 1,
                               respectFlipped: true, hints: nil)
                case let .fileThumb(thumb, rect):
                    guard rect.intersects(localVisible) else { continue }
                    drawFileThumb(thumb, rect: rect, key: ThumbKey(blockID: item.blockID, rect: rect), in: context)
                case let .image(attachmentID, rect, placeholder):
                    guard rect.intersects(localVisible) else { continue }
                    if let source = imageSources[attachmentID]?.image {
                        context.saveGState()
                        context.interpolationQuality = .high
                        source.draw(in: Self.aspectFit(source.size, in: rect), from: .zero, operation: .sourceOver,
                                    fraction: 1, respectFlipped: true, hints: nil)
                        context.restoreGState()
                    } else if let placeholder {
                        let width = CGFloat(CTLineGetTypographicBounds(placeholder, nil, nil, nil))
                        context.textPosition = CGPoint(x: rect.midX - width / 2, y: rect.midY + 4)
                        CTLineDraw(placeholder, context)
                    }
                }
            }
            for (controlIndex, control) in block.controls.enumerated() where control.rect.intersects(localVisible) {
                drawControlForeground(control, key: ControlKey(blockID: item.blockID, index: controlIndex), in: context)
                drawnControls += 1
            }
            context.restoreGState()
        }
        if let tail = tailLine, tail.top - scrollOffset <= dirtyRect.maxY {
            context.textPosition = CGPoint(x: tail.x, y: tail.baseline - scrollOffset)
            CTLineDraw(tail.line, context)
        }
        drawScrollIndicator(in: context)
        qaLastDrawnLineCount = drawnLines
        qaLastDrawnControlCount = drawnControls
    }

    // MARK: File thumbnails (AgentFileStripView)

    private func thumbHoverValue(_ key: ThumbKey) -> CGFloat {
        guard let hover = thumbHovers[key] else { return 0 }
        let t = AgentTranscriptMotion.shouldAnimate
            ? min(1, max(0, (CACurrentMediaTime() - hover.start) / AgentTranscriptMotion.emphasis)) : 1
        // The ease-out the sidebar's hover card uses.
        let eased = 1 - (1 - t) * (1 - t)
        return hover.from + (hover.to - hover.from) * CGFloat(eased)
    }

    /// Every Changes card the transcript draws, in document order.
    var qaChangesCards: [AgentDiffPayload] {
        qaPlaced.compactMap { item in
            if case let .diff(payload)? = item.block.presented { return payload }
            return nil
        }
    }

    /// Every tool row the transcript draws, as presented (name, summary, shell).
    var qaToolCalls: [AgentToolCallPayload] {
        qaPlaced.compactMap { item in
            if case let .toolCall(payload)? = item.block.presented { return payload }
            return nil
        }
    }

    /// Every drawn thumbnail in document order: its hit centre in view
    /// coordinates, how much fade and blur still cover it (1 at rest, 0 while
    /// hovered), and whether its picture has arrived.
    var qaFileThumbs: [(center: NSPoint, cover: CGFloat, hasPicture: Bool)] {
        qaPlaced.flatMap { item in
            item.block.decorations.compactMap { decoration -> (NSPoint, CGFloat, Bool)? in
                guard case let .fileThumb(thumb, rect) = decoration else { return nil }
                return (NSPoint(x: insets.left + rect.midX, y: item.y + rect.midY - scrollOffset),
                        1 - thumbHoverValue(ThumbKey(blockID: item.blockID, rect: rect)), thumb.picture != nil)
            }
        }
    }

    /// Every drawn thumbnail's band text, in document order.
    var qaFileThumbText: [(name: String, facts: String)] {
        qaPlaced.flatMap { item in
            item.block.decorations.compactMap { decoration -> (String, String)? in
                guard case let .fileThumb(thumb, _) = decoration else { return nil }
                return (thumb.nameText, thumb.factsText)
            }
        }
    }

    /// Every drawn thumbnail's maker and whether its orb is drawn, in document order.
    var qaFileThumbMakers: [(madeBy: UUID?, hasOrb: Bool)] {
        qaPlaced.flatMap { item in
            item.block.decorations.compactMap { decoration -> (UUID?, Bool)? in
                guard case let .fileThumb(thumb, _) = decoration else { return nil }
                return (thumb.madeBy, thumb.orb != nil)
            }
        }
    }

    private func thumbKey(for key: ControlKey?) -> ThumbKey? {
        guard let key, let control = control(for: key), case .perform(.openLocalFile) = control.action else { return nil }
        return ThumbKey(blockID: key.blockID, rect: control.rect)
    }

    private func retargetThumbHover(from old: ControlKey?, to new: ControlKey?) {
        let now = CACurrentMediaTime()
        for (key, target) in [(thumbKey(for: old), CGFloat(0)), (thumbKey(for: new), CGFloat(1))] {
            guard let key else { continue }
            thumbHovers[key] = ThumbHover(from: thumbHoverValue(key), to: target, start: now)
        }
        guard AgentTranscriptMotion.shouldAnimate, thumbHoverTimer == nil else { return }
        thumbHoverTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickThumbHover() }
        }
    }

    private func tickThumbHover() {
        needsDisplay = true
        let now = CACurrentMediaTime()
        thumbHovers = thumbHovers.filter { _, hover in
            now - hover.start < AgentTranscriptMotion.emphasis || hover.to > 0
        }
        if thumbHovers.values.allSatisfy({ CACurrentMediaTime() - $0.start >= AgentTranscriptMotion.emphasis }) {
            thumbHoverTimer?.invalidate()
            thumbHoverTimer = nil
        }
    }

    private func drawFileThumb(_ thumb: FileThumb, rect: CGRect, key: ThumbKey, in context: CGContext) {
        let radius = CGFloat(zoom.scaled(CornerRole.artifact.radius))
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        context.saveGState()
        context.addPath(path)
        context.clip()
        let cover = thumb.picture == nil ? 1 : 1 - thumbHoverValue(key)
        func fill(_ image: CGImage) {
            let iw = CGFloat(image.width), ih = CGFloat(image.height)
            let scale = max(rect.width / iw, rect.height / ih)
            let target = CGRect(x: rect.midX - iw * scale / 2, y: rect.midY - ih * scale / 2,
                                width: iw * scale, height: ih * scale)
            NSImage(cgImage: image, size: NSSize(width: iw, height: ih))
                .draw(in: target, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        if let picture = thumb.picture {
            context.interpolationQuality = .high
            fill(picture.image)
        } else {
            // A quiet placeholder while the picture is made: no spinner.
            context.setFillColor(AgentSurfaceRole.codeSubdued.color.cgColor(for: theme))
            context.fill(rect)
        }
        if cover > 0 {
            // The frosted band: the picture's own blurred copy, then a tint of the
            // card surface, both coming in over a short feather above the band.
            let (band, feather) = AgentFileStripView.band(in: rect, zoom: zoom)
            let from = CGPoint(x: rect.midX, y: band.minY - feather)
            let to = CGPoint(x: rect.midX, y: band.minY)
            context.setAlpha(cover)
            if let picture = thumb.picture {
                context.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
                fill(picture.blurred)
                context.setBlendMode(.destinationIn)
                if let mask = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(),
                                         colors: [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 1)] as CFArray,
                                         locations: [0, 1]) {
                    // Clear above the feather, full below it: the blur is the band only.
                    context.drawLinearGradient(mask, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                }
                context.endTransparencyLayer()
            }
            let surface = renderContext.tokens.artifactSurface.color.cgColor(for: theme)
            if let tint = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                     colors: [surface.copy(alpha: 0) ?? surface,
                                              surface.copy(alpha: AgentFileStripView.bandTintAlpha) ?? surface] as CFArray,
                                     locations: [0, 1]) {
                context.drawLinearGradient(tint, start: from, end: to, options: [.drawsAfterEndLocation])
            }
            let padding = AgentFileStripView.bandPadding(zoom: zoom)
            let lines = AgentFileStripView.baselines(in: rect, zoom: zoom)
            if let orb = thumb.orb {
                context.setFillColor(orb)
                context.fillEllipse(in: AgentFileStripView.orbRect(in: rect, zoom: zoom))
            }
            let nameX = AgentFileStripView.nameInset(hasOrb: thumb.orb != nil, zoom: zoom)
            for (line, x, baseline) in [(thumb.name, nameX, lines.name), (thumb.facts, padding, lines.facts)] {
                guard let line else { continue }
                context.textPosition = CGPoint(x: rect.minX + x, y: baseline)
                CTLineDraw(line, context)
            }
        }
        context.restoreGState()
        context.setStrokeColor(renderContext.tokens.decorativeLine.color.cgColor(for: theme))
        context.setLineWidth(CGFloat(LineWidth.hairline))
        context.addPath(CGPath(roundedRect: rect.insetBy(dx: CGFloat(LineWidth.hairline) / 2, dy: CGFloat(LineWidth.hairline) / 2),
                               cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.strokePath()
    }

    static func aspectFit(_ size: CGSize, in rect: CGRect) -> CGRect {
        guard size.width > 0, size.height > 0 else { return rect }
        let scale = min(rect.width / size.width, rect.height / size.height)
        let fitted = CGSize(width: size.width * scale, height: size.height * scale)
        return CGRect(x: rect.midX - fitted.width / 2, y: rect.midY - fitted.height / 2,
                      width: fitted.width, height: fitted.height)
    }

    /// Fills a control's surface; returns the path it filled, if any.
    @discardableResult
    private func drawControlBackground(_ control: Control, key: ControlKey, in context: CGContext) -> CGPath? {
        let hovered = hoveredControl == key && control.enabled
        let pressed = pressedControl == key && pressedInside && control.enabled
        let path: CGPath
        switch control.style {
        case .choice:
            // `AgentRequestChoiceButton`: every idle choice has equal emphasis;
            // hover (and press) alone use the selected fill.
            let surface = (hovered || pressed) ? AgentSurfaceRole.rowSelected.color : SurfaceToken.overlay.color
            context.setFillColor(surface.cgColor(for: theme))
            let radius = CGFloat(renderContext.pageZoom.scaled(CornerRole.card.radius))
            path = CGPath(roundedRect: control.rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        case let .region(hoverFill, pressedFill, radius):
            guard let fill = pressed ? (pressedFill ?? hoverFill) : (hovered ? hoverFill : nil) else { return nil }
            context.setFillColor(fill)
            path = CGPath(roundedRect: control.rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        case .text, .chevron:
            return nil
        }
        context.addPath(path)
        context.fillPath()
        return path
    }

    // MARK: Drawn corners (QA)

    /// What the last `draw(_:)` filled or stroked as a surface, while
    /// `DrawnCornerCensus.isRecording`: the corner census measures these paths,
    /// because a drawn card has no layer whose `cornerRadius` it could read.
    private var qaDrawnCornerRecord: [(key: String, path: CGPath)] = []
    var qaDrawnCorners: [(key: String, path: CGPath)] { qaDrawnCornerRecord }

    private func recordCorner(_ kind: String, _ blockID: AgentNodeID, _ rect: CGRect, _ path: CGPath) {
        qaDrawnCornerRecord.append(("\(kind) \(blockID.rawValue) \(rect.integral)", path))
    }

    private func drawControlForeground(_ control: Control, key: ControlKey, in context: CGContext) {
        let pressed = pressedControl == key && pressedInside && control.enabled
        let zoom = renderContext.pageZoom
        let title: String
        switch control.style {
        case let .chevron(expanded): title = expanded ? "\u{25BE}" : "\u{25B8}"
        case .choice, .text: title = control.title
        case .region: title = ""
        }
        if !title.isEmpty {
            let font = control.font ?? NSFont.token(.label, zoom: zoom)
            var tint = control.tint ?? color(control.style.isChoice ? renderContext.tokens.primaryText : renderContext.tokens.secondaryText)
            if !control.enabled { tint = tint.withAlphaComponent(0.4) } else if pressed { tint = tint.withAlphaComponent(0.6) }
            let line = Self.line(title, font: font, color: tint)
            let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let x = control.rect.midX - width / 2
            context.textPosition = CGPoint(x: x, y: Self.centredBaseline(font: font, top: control.rect.minY, height: control.rect.height))
            CTLineDraw(line, context)
        }
        if focusedControl == key {
            context.setStrokeColor(NSColor.keyboardFocusIndicatorColor.cgColor)
            context.setLineWidth(2)
            let ring = control.rect.insetBy(dx: -2, dy: -2)
            context.addPath(CGPath(roundedRect: ring, cornerWidth: 5, cornerHeight: 5, transform: nil))
            context.strokePath()
        }
    }

    private func drawScrollIndicator(in context: CGContext) {
        guard contentHeight > bounds.height, Date() < scrollIndicatorVisibleUntil else { return }
        let knobHeight = max(24, bounds.height * bounds.height / contentHeight)
        let travel = bounds.height - knobHeight - 4
        let fraction = maximumScrollOffset > 0 ? scrollOffset / maximumScrollOffset : 0
        let rect = CGRect(x: bounds.maxX - 9, y: 2 + travel * fraction, width: 6, height: knobHeight)
        context.setFillColor(color(renderContext.tokens.secondaryText).withAlphaComponent(0.45).cgColor)
        context.addPath(CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil))
        context.fillPath()
    }

    private func showScrollIndicator() {
        scrollIndicatorVisibleUntil = Date().addingTimeInterval(1)
        scrollIndicatorTimer?.invalidate()
        scrollIndicatorTimer = Timer.scheduledTimer(withTimeInterval: 1.05, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in self?.needsDisplay = true }
        }
    }

    /// First placed block whose bottom reaches `y`.
    private func firstPlaced(atOrBelow y: CGFloat) -> Int {
        var low = 0, high = placed.count
        while low < high {
            let mid = (low + high) / 2
            if placed[mid].y + placed[mid].block.height < y { low = mid + 1 } else { high = mid }
        }
        return low
    }

    // MARK: Hit testing

    /// The placed block under a view point, with the point in its local space.
    private func block(at point: NSPoint) -> (index: Int, local: CGPoint)? {
        guard !placed.isEmpty else { return nil }
        let docY = point.y + scrollOffset
        let index = firstPlaced(atOrBelow: docY)
        guard index < placed.count, docY >= placed[index].y else { return nil }
        return (index, CGPoint(x: point.x - insets.left, y: docY - placed[index].y))
    }

    func control(at point: NSPoint) -> (key: ControlKey, control: Control)? {
        guard let hit = block(at: point) else { return nil }
        let item = placed[hit.index]
        for (index, control) in item.block.controls.enumerated().reversed() where control.rect.contains(hit.local) {
            return (ControlKey(blockID: item.blockID, index: index), control)
        }
        return nil
    }

    private func control(for key: ControlKey) -> Control? {
        guard let item = placed.first(where: { $0.blockID == key.blockID }),
              item.block.controls.indices.contains(key.index) else { return nil }
        return item.block.controls[key.index]
    }

    private func region(at point: NSPoint) -> (key: RegionKey, region: ScrollRegion)? {
        guard let hit = block(at: point) else { return nil }
        let item = placed[hit.index]
        for (index, region) in item.block.regions.enumerated() where region.viewport.contains(hit.local) {
            return (RegionKey(blockID: item.blockID, index: index), region)
        }
        return nil
    }

    // MARK: Scrolling

    override func scrollWheel(with event: NSEvent) {
        let precise = event.hasPreciseScrollingDeltas
        let dx = precise ? event.scrollingDeltaX : event.scrollingDeltaX * 16
        let dy = precise ? event.scrollingDeltaY : event.scrollingDeltaY * 16
        let point = convert(event.locationInWindow, from: nil)
        // A code body or output pane scrolls on its own first: sideways whenever
        // its lines are wider than it, vertically while it has room to move.
        if let (key, region) = region(at: point) {
            var offset = regionOffsets[key] ?? .zero
            let maxX = max(0, region.contentSize.width - region.viewport.width)
            let maxY = max(0, region.contentSize.height - region.viewport.height)
            if abs(dx) > abs(dy), maxX > 0 {
                offset.x = min(max(0, offset.x - dx), maxX)
                regionOffsets[key] = offset
                needsDisplay = true
                return
            }
            if abs(dy) >= abs(dx), maxY > 0 {
                let next = min(max(0, offset.y - dy), maxY)
                if next != offset.y {
                    offset.y = next
                    regionOffsets[key] = offset
                    needsDisplay = true
                    return
                }
            }
        }
        guard maximumScrollOffset > 0 else {
            super.scrollWheel(with: event)
            return
        }
        scrollTranscript(toY: scrollOffset - dy)
        showScrollIndicator()
    }

    var qaRegionOffsets: [RegionKey: CGPoint] { regionOffsets }

    // MARK: Selection

    private var selectedRange: NSRange? {
        guard let anchor = selectionAnchor, let focus = selectionFocus, anchor != focus else { return nil }
        return NSRange(location: min(anchor, focus), length: abs(anchor - focus))
    }

    /// The document text offset nearest `point` (view coordinates).
    func characterIndex(at point: NSPoint) -> Int? {
        guard !placed.isEmpty else { return nil }
        let docY = point.y + scrollOffset
        var index = min(firstPlaced(atOrBelow: docY), placed.count - 1)
        if docY < placed[index].y, index > 0, docY - (placed[index - 1].y + placed[index - 1].block.height) < placed[index].y - docY {
            index -= 1
        }
        let item = materialize(index)
        let local = CGPoint(x: point.x - insets.left, y: docY - item.y)
        var best: (row: Int, line: Line, offset: CGPoint, distance: CGFloat)?
        for (rowIndex, row) in item.block.rows.enumerated() {
            let offset = row.region.map { regionOffsets[RegionKey(blockID: item.blockID, index: $0)] ?? .zero } ?? .zero
            let y = local.y + offset.y
            for line in row.lines {
                let distance = y < line.top ? line.top - y : max(0, y - (line.top + line.height))
                if best == nil || distance < best!.distance { best = (rowIndex, line, offset, distance) }
            }
        }
        guard let best else { return item.textStart }
        var offset = CTLineGetStringIndexForPosition(best.line.ctLine, CGPoint(x: local.x + best.offset.x - best.line.x, y: 0))
        if offset == kCFNotFound { offset = best.line.range.location }
        offset = min(max(offset, best.line.range.location), NSMaxRange(best.line.range))
        return item.textStart + item.block.rowOffsets[best.row] + offset
    }

    /// The row holding document offset `index`.
    private func row(containing index: Int) -> (placed: Placed, row: Int, local: Int)? {
        var low = 0, high = placed.count
        while low < high {
            let mid = (low + high) / 2
            if placed[mid].textStart + placed[mid].block.textLength <= index { low = mid + 1 } else { high = mid }
        }
        guard low < placed.count else { return nil }
        let item = materialize(low)
        for rowIndex in item.block.rows.indices.reversed() where item.textStart + item.block.rowOffsets[rowIndex] <= index {
            return (item, rowIndex, index - item.textStart - item.block.rowOffsets[rowIndex])
        }
        return nil
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let hit = control(at: point)
        let key = hit.flatMap { $0.control.enabled ? $0.key : nil }
        if key != hoveredControl {
            retargetThumbHover(from: hoveredControl, to: key)
            hoveredControl = key
            needsDisplay = true
        }
        let overLink = key == nil && characterIndex(at: point).flatMap { link(at: $0) } != nil
            && isPointOverText(point)
        (key != nil || overLink ? NSCursor.pointingHand : NSCursor.arrow).set()
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredControl != nil {
            retargetThumbHover(from: hoveredControl, to: nil)
            hoveredControl = nil
            needsDisplay = true
        }
        NSCursor.arrow.set()
    }

    private func isPointOverText(_ point: NSPoint) -> Bool {
        guard let index = characterIndex(at: point), let hit = row(containing: index) else { return false }
        let row = hit.placed.block.rows[hit.row]
        let local = CGPoint(x: point.x - insets.left, y: point.y + scrollOffset - hit.placed.y)
        return row.lines.contains { CGRect(x: $0.x, y: $0.top, width: $0.width, height: $0.height).contains(local) }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        if let hit = control(at: point), hit.control.enabled {
            pressedControl = hit.key
            pressPoint = point
            pressedInside = true
            focusedControl = nil
            needsDisplay = true
            return
        }
        focusedControl = nil
        let index = characterIndex(at: point)
        mouseDragged = false
        if event.modifierFlags.contains(.shift), selectionAnchor != nil, let index {
            selectionFocus = index
            mouseDownIndex = nil
        } else {
            mouseDownIndex = index
            selectionAnchor = index
            selectionFocus = index
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let pressed = pressedControl {
            if let start = pressPoint, hypot(point.x - start.x, point.y - start.y) > 4,
               let control = control(for: pressed), case let .perform(.openLocalFile(_, destination)) = control.action {
                // Past a click: hand the real file to whatever it is dropped on.
                pressedControl = nil
                needsDisplay = true
                let url = URL(fileURLWithPath: destination)
                let item = NSDraggingItem(pasteboardWriter: url as NSURL)
                let size = NSSize(width: control.rect.width, height: control.rect.height)
                item.setDraggingFrame(NSRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                             width: size.width, height: size.height),
                                      contents: dragImage(size))
                beginDraggingSession(with: [item], event: event, source: self)
                return
            }
            let inside = control(at: point)?.key == pressed
            if inside != pressedInside {
                pressedInside = inside
                needsDisplay = true
            }
            return
        }
        guard selectionAnchor != nil else { return }
        mouseDragged = true
        if point.y < bounds.minY { scrollTranscript(toY: scrollOffset - (bounds.minY - point.y)) }
        if point.y > bounds.maxY { scrollTranscript(toY: scrollOffset + (point.y - bounds.maxY)) }
        if let index = characterIndex(at: point) { selectionFocus = index }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if let pressed = pressedControl {
            let point = convert(event.locationInWindow, from: nil)
            pressedControl = nil
            needsDisplay = true
            if control(at: point)?.key == pressed, let control = control(for: pressed) {
                perform(control.action)
            }
            return
        }
        defer { mouseDownIndex = nil }
        guard !mouseDragged, let index = mouseDownIndex else { return }
        selectionAnchor = nil
        selectionFocus = nil
        needsDisplay = true
        if isPointOverText(convert(event.locationInWindow, from: nil)) { _ = activateLink(at: index) }
    }

    private func dragImage(_ size: NSSize) -> NSImage {
        let color = AgentSurfaceRole.artifact.color.nsColor(for: theme)
        return NSImage(size: size, flipped: false) { rect in
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
            return true
        }
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }

    /// The one dispatch for every drawn control.
    func perform(_ action: ControlAction) {
        switch action {
        case let .perform(renderAction):
            renderContext.actions.perform(renderAction)
        case let .toggle(id, expanded):
            renderContext.actions.setExpanded(expanded, blockID: id)
        case let .copy(text, blockID):
            pasteboardForCopy.clearContents()
            pasteboardForCopy.setString(text, forType: .string)
            renderContext.actions.perform(.copy(blockID: blockID))
        }
    }

    // MARK: Keyboard

    /// Today's controls are NSButtons: reachable with Tab (under Full Keyboard
    /// Access) and pressed with Space or Return. The drawn controls keep that:
    /// Tab and Shift-Tab walk the enabled controls in document order with a focus
    /// ring; past either end focus leaves the transcript as it would.
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 48: // Tab
            if moveFocus(backward: event.modifierFlags.contains(.shift)) { return }
        case 49, 36, 76: // Space, Return, Enter
            if let key = focusedControl, let control = control(for: key), control.enabled {
                perform(control.action)
                return
            }
        case 53: // Escape
            if focusedControl != nil || selectedRange != nil {
                focusedControl = nil
                selectionAnchor = nil
                selectionFocus = nil
                needsDisplay = true
                return
            }
        default:
            break
        }
        super.keyDown(with: event)
    }

    private var focusOrder: [ControlKey] {
        placed.flatMap { item in
            item.block.controls.enumerated().compactMap { index, control in
                control.enabled ? ControlKey(blockID: item.blockID, index: index) : nil
            }
        }
    }

    @discardableResult
    func moveFocus(backward: Bool) -> Bool {
        let order = focusOrder
        guard !order.isEmpty else { return false }
        let next: Int
        if let current = focusedControl, let position = order.firstIndex(of: current) {
            next = backward ? position - 1 : position + 1
        } else {
            next = backward ? order.count - 1 : 0
        }
        guard order.indices.contains(next) else {
            focusedControl = nil
            needsDisplay = true
            return false
        }
        focusedControl = order[next]
        needsDisplay = true
        return true
    }

    var qaFocusedControlTitle: String? { focusedControl.flatMap { control(for: $0)?.title } }

    // MARK: Links

    private func link(at index: Int) -> (blockID: AgentNodeID, link: AgentTextStyleResolver.LinkRange)? {
        guard let hit = row(containing: index) else { return nil }
        let row = hit.placed.block.rows[hit.row]
        guard let link = row.links.first(where: { NSLocationInRange(hit.local, $0.range) }) else { return nil }
        return (row.ownerID ?? hit.placed.blockID, link)
    }

    /// The same policy `RichInlineTextView.activateLink` applies, re-evaluated at
    /// action time, through the same render actions.
    @discardableResult
    func activateLink(at index: Int, target requestedTarget: AgentLinkOpenTarget? = nil) -> Bool {
        guard let hit = link(at: index) else { return false }
        let blockID = hit.blockID, link = hit.link
        let disposition = AgentLinkPolicy.disposition(for: link.destination)
        if disposition == .openLocalFile {
            renderContext.actions.perform(.openLocalFile(blockID: blockID, destination: link.destination))
            return true
        }
        guard disposition == .openExternally || disposition == .openInternally,
              let url = URL(string: link.destination) else { return false }
        let target: AgentLinkOpenTarget
        if let requestedTarget {
            target = requestedTarget
        } else if disposition == .openExternally, NSApp.currentEvent?.modifierFlags.contains(.command) == true {
            target = .systemBrowser
        } else {
            target = .array
        }
        renderContext.actions.perform(.activateLink(blockID: blockID, url: url, target: target))
        return true
    }

    // MARK: Copy

    /// The selected text, rows joined by newlines.
    var selectedText: String? {
        guard let selection = selectedRange else { return nil }
        var pieces: [String] = []
        let end = NSMaxRange(selection)
        for index in placed.indices where placed[index].textStart < end
            && placed[index].textStart + placed[index].block.textLength > selection.location {
            let item = placed[index]
            // Laid out for the copy and not kept: selecting everything must not
            // lay out the whole history for good.
            guard let block = laidOut(item) else { continue }
            for (rowIndex, row) in block.rows.enumerated() {
                let rowStart = item.textStart + block.rowOffsets[rowIndex]
                let lo = max(selection.location, rowStart)
                let hi = min(end, rowStart + row.string.length)
                guard rowStart < end, rowStart + row.string.length + 1 > selection.location else { continue }
                pieces.append(lo < hi ? (row.string.string as NSString).substring(with: NSRange(location: lo - rowStart, length: hi - lo)) : "")
            }
        }
        return pieces.joined(separator: "\n")
    }

    func select(range: NSRange) {
        selectionAnchor = range.location
        selectionFocus = NSMaxRange(range)
        needsDisplay = true
    }

    @objc func copy(_ sender: Any?) {
        guard let text = selectedText, !text.isEmpty else { return }
        pasteboardForCopy.clearContents()
        pasteboardForCopy.setString(text, forType: .string)
    }

    @objc override func selectAll(_ sender: Any?) {
        guard let last = placed.last else { return }
        select(range: NSRange(location: 0, length: last.textStart + last.block.textLength - 1))
    }

    @objc private func copyLinkFromMenu(_ sender: NSMenuItem) {
        guard let destination = sender.representedObject as? String else { return }
        pasteboardForCopy.clearContents()
        pasteboardForCopy.setString(destination, forType: .string)
    }

    @objc private func openLinkFromMenu(_ sender: NSMenuItem) {
        guard let index = sender.representedObject as? Int else { return }
        activateLink(at: index)
    }

    @objc private func performImageAction(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? ImageActionBox else { return }
        renderContext.actions.perform(box.action)
    }

    private final class ImageActionBox: NSObject {
        let action: AgentRenderAction
        init(_ action: AgentRenderAction) { self.action = action }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(copy(_:)) { return selectedRange != nil }
        return menuItem.isEnabled
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu(title: "Transcript")
        menu.autoenablesItems = false
        let point = convert(event.locationInWindow, from: nil)
        if let hit = block(at: point),
           let image = placed[hit.index].block.images.first(where: { $0.rect.contains(hit.local) }) {
            // `AgentImageCellView`'s menu: each item enabled by what the host can do.
            let available = image.snapshot.state == .available
            let items: [(String, AgentRenderAction, Bool)] = [
                ("Preview", .previewImage(blockID: image.blockID, attachmentID: image.attachmentID), available && image.snapshot.canPreview),
                ("Copy Image", .copyImage(blockID: image.blockID, attachmentID: image.attachmentID), available && image.snapshot.canCopy),
                ("Save As…", .saveImageAs(blockID: image.blockID, attachmentID: image.attachmentID), available && image.snapshot.canSave),
                ("Reveal in Finder", .revealImage(blockID: image.blockID, attachmentID: image.attachmentID), available && image.snapshot.canReveal),
            ]
            for (title, action, enabled) in items {
                let item = NSMenuItem(title: title, action: #selector(performImageAction(_:)), keyEquivalent: "")
                item.representedObject = ImageActionBox(action)
                item.target = self
                item.isEnabled = enabled
                menu.addItem(item)
            }
            return menu
        }
        let copy = NSMenuItem(title: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
        copy.target = self
        copy.isEnabled = selectedRange != nil
        menu.addItem(copy)
        if let index = characterIndex(at: point), isPointOverText(point), let link = link(at: index)?.link {
            menu.addItem(.separator())
            let copyLink = NSMenuItem(title: "Copy Link", action: #selector(copyLinkFromMenu(_:)), keyEquivalent: "")
            copyLink.representedObject = link.destination
            copyLink.target = self
            menu.addItem(copyLink)
            let open = NSMenuItem(title: "Open Link", action: #selector(openLinkFromMenu(_:)), keyEquivalent: "")
            open.representedObject = index
            open.target = self
            menu.addItem(open)
        }
        return menu
    }

    // MARK: QA

    /// Every laid row's text in document order, rows joined by newlines.
    var qaLaidOutText: String {
        qaPlaced.flatMap { $0.block.rows.map(\.string.string) }.joined(separator: "\n")
    }

    /// The view point at the left edge of document offset `index`, mid-line.
    func qaPoint(forCharacterIndex index: Int) -> NSPoint? {
        guard let hit = row(containing: index) else { return nil }
        let row = hit.placed.block.rows[hit.row]
        guard let line = row.lines.last(where: { $0.range.location <= hit.local }) ?? row.lines.first else { return nil }
        let offset = row.region.map { regionOffsets[RegionKey(blockID: hit.placed.blockID, index: $0)] ?? .zero } ?? .zero
        let x = CTLineGetOffsetForStringIndex(line.ctLine, hit.local, nil)
        return NSPoint(x: insets.left + line.x + x + 0.5 - offset.x,
                       y: hit.placed.y + line.top + line.height / 2 - scrollOffset - offset.y)
    }

    /// Every tool row's drawn status, in document order.
    var qaToolStatuses: [(blockID: AgentNodeID, text: String, running: Bool)] {
        qaPlaced.compactMap { item in item.block.toolStatus.map { (item.blockID, $0.text, $0.running) } }
    }

    /// Every drawn control as (block, title, style name, centre point in view
    /// coordinates), so a witness can press one through the window.
    var qaControls: [(blockID: AgentNodeID, title: String, kind: String, center: NSPoint)] {
        qaPlaced.flatMap { item in
            item.block.controls.map { control in
                let kind: String
                switch control.style {
                case .choice: kind = "choice"
                case .text: kind = "text"
                case let .chevron(expanded): kind = expanded ? "chevron.expanded" : "chevron.collapsed"
                case .region: kind = "region"
                }
                return (item.blockID, control.title, kind,
                        NSPoint(x: insets.left + control.rect.midX, y: item.y + control.rect.midY - scrollOffset))
            }
        }
    }

    /// The titles of the choices drawn for `requestID`, in order.
    func qaRequestChoiceTitles(requestID: String) -> [String] {
        qaPlaced.flatMap { item in
            item.block.controls.compactMap { control -> String? in
                guard case let .perform(.submitResponse(id, _)) = control.action, id == requestID else { return nil }
                return control.title
            }
        }
    }

    /// Clicks the drawn choice that answers `requestID` with `value`: reveals its
    /// block, then sends a mouse down and up at the choice's centre through the
    /// view's own hit testing and press handling (a disabled choice ignores it,
    /// as a disabled button does). False when no such choice is drawn.
    @discardableResult
    func qaPressRequestChoice(requestID: String, value: String) -> Bool {
        guard let item = qaPlaced.first(where: { item in
            item.block.controls.contains { control in
                guard case let .perform(.submitResponse(id, choice)) = control.action else { return false }
                return id == requestID && choice == value
            }
        }) else { return false }
        qaReveal(blockID: item.blockID)
        guard let target = qaControls.first(where: { $0.blockID == item.blockID
            && $0.title == ApprovalDecision.displayTitle(forChoice: value) && $0.kind == "choice" }) else { return false }
        return qaSendClick(at: target.center)
    }

    /// A mouse down and up at `point` (view coordinates), handed to this view's
    /// own handlers: hit testing, press state, and what a click there does.
    @discardableResult
    func qaSendClick(at point: NSPoint) -> Bool {
        let location = convert(point, to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0) else { return false }
            if type == .leftMouseDown { mouseDown(with: event) } else { mouseUp(with: event) }
        }
        return true
    }

    /// The pointer moving to `point` (view coordinates), or leaving the view,
    /// through this view's own tracking handlers.
    func qaSendHover(at point: NSPoint?) {
        let location = point.map { convert($0, to: nil) } ?? .zero
        if point != nil, let event = NSEvent.mouseEvent(
            with: .mouseMoved, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) {
            mouseMoved(with: event)
        } else if point == nil, let event = NSEvent.enterExitEvent(
            with: .mouseExited, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window?.windowNumber ?? 0, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil) {
            mouseExited(with: event)
        }
    }

    /// The control the pointer is over, if it paints a hover state.
    var qaHoveredControlTitle: String? { hoveredControl.flatMap { control(for: $0)?.title } }

    /// The enabled control at a view point, if any.
    func qaControlTitle(at point: NSPoint) -> String? { control(at: point).map(\.control.title) }

    /// One drawn subagent chip, in its run's coordinates.
    struct QAChip {
        let blockID: AgentNodeID
        let agentID: UUID
        let rect: CGRect
        let title: String
        /// The title line as drawn.
        let titleRect: CGRect
        let titleLine: CTLine
        /// The whole title is drawn: the line was not truncated to fit.
        let titleFits: Bool
        let glyphRect: CGRect?
        /// The capsule's drawn outline.
        let strokeRadius: CGFloat?
        let strokeWidth: CGFloat?
    }

    /// One drawn chip run: a placed block whose controls reveal subagents.
    struct QAChipRun {
        let leaderID: AgentNodeID
        /// The run's (0, 0) in view coordinates.
        let origin: CGPoint
        let size: CGSize
        let chips: [QAChip]
    }

    /// Every chip run as laid and drawn, in document order. Read from the laid
    /// block itself: each chip appends one reveal control and one title row,
    /// in order, plus its outline and glyph decorations.
    var qaChipRuns: [QAChipRun] {
        qaPlaced.compactMap { item -> QAChipRun? in
            let block = item.block
            let reveals: [(rect: CGRect, agentID: UUID, blockID: AgentNodeID)] = block.controls.compactMap { control in
                guard case let .perform(.revealAgent(blockID, agentID, _)) = control.action else { return nil }
                return (control.rect, agentID, blockID)
            }
            guard !reveals.isEmpty, block.rows.count == reveals.count else { return nil }
            let chips = reveals.enumerated().map { index, reveal -> QAChip in
                let row = block.rows[index]
                let line = row.lines.first
                let full = Self.width(of: CTLineCreateWithAttributedString(Self.coreTextString(row.string)))
                var glyph: CGRect?
                var stroke: (CGFloat, CGFloat)?
                for decoration in block.decorations {
                    switch decoration {
                    case let .symbol(_, rect) where reveal.rect.contains(CGPoint(x: rect.midX, y: rect.midY)):
                        glyph = rect
                    case let .character(_, rect) where reveal.rect.contains(CGPoint(x: rect.midX, y: rect.midY)):
                        glyph = rect
                    case let .stroke(rect, _, radius, width) where rect == reveal.rect:
                        stroke = (radius, width)
                    default:
                        break
                    }
                }
                return QAChip(
                    blockID: reveal.blockID, agentID: reveal.agentID, rect: reveal.rect, title: row.string.string,
                    titleRect: line.map { CGRect(x: $0.x, y: $0.top, width: $0.width, height: $0.height) } ?? .zero,
                    titleLine: line?.ctLine ?? CTLineCreateWithAttributedString(NSAttributedString()),
                    titleFits: line.map { $0.width >= full - 0.5 } ?? false,
                    glyphRect: glyph, strokeRadius: stroke?.0, strokeWidth: stroke?.1)
            }
            return QAChipRun(leaderID: item.blockID, origin: CGPoint(x: insets.left, y: item.y - scrollOffset),
                             size: CGSize(width: block.width, height: block.height), chips: chips)
        }
    }

    /// Nil when the incremental placement equals a from-scratch layout of the
    /// same document at the same width; otherwise what differs. Cheap and WRONG
    /// is the failure a cost witness cannot see.
    func qaFreshLayoutMismatch() -> String? {
        let incremental = placed.map { ($0.blockID, $0.y, $0.block.height, $0.textStart) }
        cache.removeAll()
        rebuild()
        let fresh = placed.map { ($0.blockID, $0.y, $0.block.height, $0.textStart) }
        guard incremental.count == fresh.count else {
            return "\(incremental.count) placed blocks incrementally, \(fresh.count) from scratch"
        }
        for (a, b) in zip(incremental, fresh) where a.0 != b.0 || abs(a.1 - b.1) > 0.01 || abs(a.2 - b.2) > 0.01 || a.3 != b.3 {
            return "block \(a.0.rawValue) at y \(a.1) h \(a.2) text \(a.3) incrementally, \(b.0.rawValue) at y \(b.1) h \(b.2) text \(b.3) from scratch"
        }
        return nil
    }

    /// Every semantic link laid out on a drawn line, in document order, with
    /// the document offset of its first character.
    var qaDrawnLinks: [(destination: String, index: Int)] {
        qaPlaced.flatMap { item in
            item.block.rows.enumerated().flatMap { rowIndex, row in
                row.links.compactMap { link -> (destination: String, index: Int)? in
                    guard row.lines.contains(where: { NSLocationInRange(link.range.location, $0.range) }) else { return nil }
                    return (link.destination, item.textStart + item.block.rowOffsets[rowIndex] + link.range.location)
                }
            }
        }
    }

    /// Clicks the drawn text of the link at document offset `index`: scrolls its
    /// line into view, then clicks it through the view's own mouse handling, so
    /// the click resolves the link from the drawn line as a reader's would.
    @discardableResult
    func qaClickLink(atCharacterIndex index: Int) -> Bool {
        guard var point = qaPoint(forCharacterIndex: index) else { return false }
        if point.y < 0 || point.y > bounds.height {
            scrollTranscript(toY: scrollOffset + point.y - bounds.height / 2)
            guard let revealed = qaPoint(forCharacterIndex: index) else { return false }
            point = revealed
        }
        // Inside the first character, not on its leading edge.
        return qaSendClick(at: NSPoint(x: point.x + 1.5, y: point.y))
    }

    /// Scrolls so the given block's top is in view.
    func qaReveal(blockID: AgentNodeID) {
        guard let item = placed.first(where: { $0.blockID == blockID }) else { return }
        scrollTranscript(toY: item.y - insets.top)
    }

    func qaHeight(of blockID: AgentNodeID) -> CGFloat? { qaPlaced.first { $0.blockID == blockID }?.block.height }

    // Renderer-agnostic readbacks for `ManagedAgentTileNSView`'s QA seams: what
    // this view laid out and draws, never what the document says it should.

    /// The block exactly as it was laid out: a tool or diff block carries the
    /// presented payload (host-local detail) its drawing was made from. nil when
    /// the block is not laid out.
    func qaPresentedBlock(for blockID: AgentNodeID) -> AgentBlock? {
        guard let item = qaPlaced.first(where: { $0.blockID == blockID }),
              var block = document.entries.lazy.flatMap(\.blocks).first(where: { $0.id == blockID }) else { return nil }
        if let presented = item.block.presented { block.payload = presented }
        return block
    }

    /// Waits for the tool-detail snapshot in flight, whose landing re-lays out
    /// the presented rows.
    func qaWaitForToolDetailRefresh() async {
        await toolDetail.qaWaitForRefresh()
        updateScheduler.flush()
    }
    func qaAdoptStoreRecords() async { await toolDetail.qaAdoptStoreRecords() }

    /// The tail carries the working gyro: a placed, unsettled tail row, and —
    /// once the view is in a window, where it can animate — the gyro layer
    /// shown and animating there. (The row list's indicator reads the same
    /// way: its tail row, whether or not a window is there to show it.)
    var qaTailGyroVisible: Bool {
        guard tailLine != nil, !tailSettled else { return false }
        return window == nil || isHiddenOrHasHiddenAncestor || (!gyro.isHidden && gyro.isAnimating)
    }

    /// Every selectable text line drawn inside the view's bounds right now: its
    /// string and its rect in view coordinates (lines clipped by a scroll region's
    /// viewport or the view's edge are left out).
    var qaVisibleTextLines: [(text: String, rect: NSRect)] {
        var result: [(String, NSRect)] = []
        for item in qaPlaced {
            let top = item.y - scrollOffset
            guard top + item.block.height > 0, top < bounds.height else { continue }
            for row in item.block.rows {
                var offset = CGPoint.zero
                var clip = CGRect(x: 0, y: 0, width: item.block.width, height: item.block.height)
                if let region = row.region, item.block.regions.indices.contains(region) {
                    offset = regionOffsets[RegionKey(blockID: item.blockID, index: region)] ?? .zero
                    clip = item.block.regions[region].viewport
                }
                for line in row.lines {
                    let local = CGRect(x: line.x - offset.x, y: line.top - offset.y, width: line.width, height: line.height)
                    guard clip.contains(local) else { continue }
                    let rect = local.offsetBy(dx: insets.left, dy: top)
                    guard bounds.contains(rect) else { continue }
                    let text = (row.string.string as NSString).substring(with: line.range)
                    result.append((text, rect))
                }
            }
        }
        return result
    }

    /// A one-line boundary block (session boundary, compaction) as drawn: its
    /// label, the width the label was drawn at and the width it needs, the
    /// block's width, and the rules painted beside it.
    struct QABoundary {
        let text: String
        let drawnWidth: CGFloat
        let neededWidth: CGFloat
        let width: CGFloat
        let ruleRects: [CGRect]
        let symbolRects: [CGRect]
    }

    /// A tool row's header as drawn, in view coordinates: the block's frame and
    /// its gaps to its neighbours, the title (string and fonts) and its line
    /// rect, the icon's rect, and the status line's rect and font.
    struct QAToolHeader {
        let frame: NSRect
        let gapAbove: CGFloat?
        let gapBelow: CGFloat?
        let title: NSAttributedString
        let titleRect: NSRect
        let iconRect: NSRect?
        let statusRect: NSRect?
        let statusFont: NSFont?
    }

    func qaToolHeader(for blockID: AgentNodeID) -> QAToolHeader? {
        guard let index = qaPlaced.firstIndex(where: { $0.blockID == blockID }) else { return nil }
        let item = qaPlaced[index]
        guard let row = item.block.rows.first, let line = row.lines.first else { return nil }
        let origin = CGPoint(x: insets.left, y: item.y - scrollOffset)
        let frame = NSRect(x: origin.x, y: origin.y, width: item.block.width, height: item.block.height)
        let gapAbove = index > 0 ? item.y - (qaPlaced[index - 1].y + qaPlaced[index - 1].block.height) : nil
        let gapBelow = index + 1 < qaPlaced.count ? qaPlaced[index + 1].y - (item.y + item.block.height) : nil
        var icon: NSRect?
        var status: (NSRect, NSFont?)?
        for decoration in item.block.decorations {
            switch decoration {
            case let .symbol(_, rect) where icon == nil:
                icon = rect.offsetBy(dx: origin.x, dy: origin.y)
            case let .character(_, rect) where icon == nil:
                icon = rect.offsetBy(dx: origin.x, dy: origin.y)
            case let .text(ctLine, baseline) where status == nil:
                var ascent: CGFloat = 0, descent: CGFloat = 0
                let width = CGFloat(CTLineGetTypographicBounds(ctLine, &ascent, &descent, nil))
                let runs = CTLineGetGlyphRuns(ctLine) as? [CTRun] ?? []
                let font = runs.first.flatMap {
                    (CTRunGetAttributes($0) as NSDictionary)[kCTFontAttributeName as String] as? NSFont
                }
                status = (NSRect(x: origin.x + baseline.x, y: origin.y + baseline.y - ascent,
                                 width: width, height: ascent + descent), font)
            default:
                continue
            }
        }
        return QAToolHeader(
            frame: frame, gapAbove: gapAbove, gapBelow: gapBelow,
            title: row.string.attributedSubstring(from: line.range),
            titleRect: NSRect(x: origin.x + line.x, y: origin.y + line.top, width: line.width, height: line.height),
            iconRect: icon, statusRect: status?.0, statusFont: status?.1)
    }

    /// The units at least partly inside the view's bounds right now, each as
    /// the text of its rows.
    var qaVisibleUnitTexts: [String] {
        qaPlaced.filter { item in
            let top = item.y - scrollOffset
            return top < bounds.height && top + item.block.height > 0
        }.map { $0.block.rows.map(\.string.string).joined(separator: " ") }
    }

    var qaAppliedVersion: UInt64 { latestEnqueuedVersion ?? appliedVersion ?? 0 }
    var qaPageZoomPercent: Int { renderContext.pageZoom.percent }
    /// The disclosure state the transcript holds for a block (default closed).
    func qaIsExpanded(_ blockID: AgentNodeID) -> Bool { renderContext.actions.isExpanded(blockID: blockID, default: false) }
    var qaIsNearBottom: Bool { isNearBottom }

    /// The unit under the viewport's top edge, and how far into it the edge is.
    var qaTopBlock: (id: AgentNodeID, offset: CGFloat)? {
        let index = firstPlaced(atOrBelow: scrollOffset)
        guard index < qaPlaced.count else { return nil }
        return (qaPlaced[index].blockID, scrollOffset - qaPlaced[index].y)
    }

    /// How far the widest laid line's glyphs reach past the column's right edge
    /// (0 or less when every line fits). Lines in a scroll region (code, output) are
    /// left out: those panes scroll sideways by design.
    var qaWidestLineOverflow: CGFloat {
        var worst = -CGFloat.greatestFiniteMagnitude
        for item in qaPlaced {
            for row in item.block.rows where row.region == nil {
                for line in row.lines {
                    // Trailing whitespace is measured but never drawn.
                    let inked = line.width - CGFloat(CTLineGetTrailingWhitespaceWidth(line.ctLine))
                    worst = max(worst, line.x + inked - item.block.width)
                }
            }
        }
        return worst
    }

    /// The point size of the first laid line's first run in a unit.
    func qaFirstLineFontSize(of blockID: AgentNodeID) -> CGFloat? {
        guard let row = qaPlaced.first(where: { $0.blockID == blockID })?.block.rows.first,
              let font = row.string.length > 0 ? row.string.attribute(.font, at: 0, effectiveRange: nil) as? NSFont : nil
        else { return nil }
        return font.pointSize
    }

    /// The drawn control that opens `agentID`'s tile (a subagent reference
    /// chip), in view coordinates; nil when none is laid out inside the bounds.
    func qaRevealAgentControlRect(agentID: UUID) -> NSRect? {
        for item in qaPlaced {
            for control in item.block.controls {
                guard case let .perform(.revealAgent(_, target, _)) = control.action, target == agentID else { continue }
                let rect = control.rect.offsetBy(dx: insets.left, dy: item.y - scrollOffset)
                return bounds.intersects(rect) ? rect : nil
            }
        }
        return nil
    }

    /// The rows a laid-out unit draws, as strings, in order.
    func qaRowStrings(of blockID: AgentNodeID) -> [String] {
        qaPlaced.first { $0.blockID == blockID }?.block.rows.map(\.string.string) ?? []
    }

    /// Every row the user's own prompts draw (prose laid out as a user prompt,
    /// as `UserPromptView` shows it), joined by newlines.
    var qaUserText: String {
        let prose = Set(document.entries.filter { $0.role == .user }.flatMap(\.blocks)
            .filter { AssistantProseRenderer.supportedKinds.contains($0.kind) }.map(\.id))
        return qaPlaced.filter { prose.contains($0.blockID) }.flatMap { $0.block.rows.map(\.string.string) }
            .joined(separator: "\n")
    }

    /// An agent-message card as drawn: its header and body rows, whether every
    /// body line sits inside the card, the colour of its full border (nil when it
    /// wears no agent's colour, only the decorative line), and the centre of
    /// its reveal control, if it drew one.
    struct QAMessageCard {
        let blockID: AgentNodeID
        let frame: NSRect
        let header: String
        let body: String
        let bodyFits: Bool
        let accent: CGColor?
        let revealPoint: NSPoint?
    }

    func qaMessageCard(for blockID: AgentNodeID) -> QAMessageCard? {
        guard let item = qaPlaced.first(where: { $0.blockID == blockID }), item.block.rows.count >= 2 else { return nil }
        let fills: [(CGRect, CGColor)] = item.block.decorations.compactMap {
            if case let .fill(rect, color, _) = $0 { return (rect, color) }
            return nil
        }
        guard let card = fills.first?.0 else { return nil }
        let plain = renderContext.tokens.decorativeLine.color.nsColor(for: theme).cgColor
        let edge = item.block.decorations.compactMap { decoration -> CGColor? in
            if case let .stroke(_, color, _, _) = decoration { return color }
            return nil
        }.first
        let bodyRow = item.block.rows[1]
        let fits = bodyRow.lines.allSatisfy { card.contains(CGRect(x: $0.x, y: $0.top, width: $0.width, height: $0.height)) }
        let reveal = item.block.controls.first { control in
            if case .perform(.revealMessageSender) = control.action { return true }
            return false
        }
        return QAMessageCard(
            blockID: blockID, frame: card.offsetBy(dx: insets.left, dy: item.y - scrollOffset),
            header: item.block.rows[0].string.string, body: bodyRow.string.string, bodyFits: fits,
            accent: edge == plain ? nil : edge,
            revealPoint: reveal.map { NSPoint(x: insets.left + $0.rect.midX, y: item.y + $0.rect.midY - scrollOffset) })
    }

    func qaBoundary(for blockID: AgentNodeID) -> QABoundary? {
        guard let item = qaPlaced.first(where: { $0.blockID == blockID }),
              let row = item.block.rows.first, let line = row.lines.first else { return nil }
        let needed = Self.width(of: CTLineCreateWithAttributedString(Self.coreTextString(row.string)))
        let rules: [CGRect] = item.block.decorations.compactMap {
            if case let .fill(rect, _, _) = $0, rect.width > 0, rect.height > 0 { return rect }
            return nil
        }
        let symbols: [CGRect] = item.block.decorations.compactMap {
            if case let .symbol(_, rect) = $0, rect.width > 0, rect.height > 0 { return rect }
            return nil
        }
        return QABoundary(text: row.string.string, drawnWidth: line.width, neededWidth: needed,
                          width: item.block.width, ruleRects: rules, symbolRects: symbols)
    }
}

extension AgentTranscriptCanvasView.ControlStyle {
    var isChoice: Bool { if case .choice = self { return true }; return false }
}
