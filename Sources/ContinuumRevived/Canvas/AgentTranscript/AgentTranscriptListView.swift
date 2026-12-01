import AppKit
import ContinuumRevivedAgentContent
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

@MainActor
private final class AgentTranscriptTailItem: NSCollectionViewItem {
    private weak var installedIndicator: DualPlaneGyroTiltedThinkingIndicatorView?
    private weak var installedStatusLabel: NSTextField?

    override func loadView() {
        view = NSView(frame: .zero)
    }

    /// The live status rides the gyro: the spinning element and the words that
    /// describe it are one object, at the end of the transcript where the next
    /// output will appear. The label is owned by the list (so its text can be
    /// re-driven without rebuilding the item) and merely hosted here.
    func install(indicator: DualPlaneGyroTiltedThinkingIndicatorView, statusLabel: NSTextField) {
        installedIndicator?.removeFromSuperview()
        installedStatusLabel?.removeFromSuperview()
        installedIndicator = indicator
        installedStatusLabel = statusLabel
        indicator.removeFromSuperview()
        statusLabel.removeFromSuperview()
        indicator.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(indicator)
        view.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            indicator.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            indicator.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            indicator.widthAnchor.constraint(equalToConstant: DualPlaneGyroIndicatorModel.side),
            indicator.heightAnchor.constraint(equalToConstant: DualPlaneGyroIndicatorModel.side),
            statusLabel.leadingAnchor.constraint(equalTo: indicator.trailingAnchor, constant: CGFloat(Space.s)),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: indicator.centerYAnchor),
        ])
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        installedIndicator?.removeFromSuperview()
        installedIndicator = nil
        installedStatusLabel?.removeFromSuperview()
        installedStatusLabel = nil
    }
}

@MainActor
private final class AgentTranscriptCollectionItem: NSCollectionViewItem {
    private(set) var hostView: AgentBlockHostView?
    private(set) var reasoningDisclosureView: CompletedReasoningDisclosureView?

    override func loadView() {
        view = NSView(frame: .zero)
    }

    func installHost(registry: AgentBlockRendererRegistry, cache: AgentBlockMeasurementCache) -> AgentBlockHostView {
        reasoningDisclosureView?.removeFromSuperview()
        reasoningDisclosureView = nil
        if let hostView { return hostView }
        let host = AgentBlockHostView(registry: registry, measurementCache: cache)
        host.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.topAnchor.constraint(equalTo: view.topAnchor),
            host.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        hostView = host
        return host
    }

    func installCompletedReasoningDisclosure() -> CompletedReasoningDisclosureView {
        hostView?.resetForReuse()
        hostView?.removeFromSuperview()
        hostView = nil
        if let reasoningDisclosureView { return reasoningDisclosureView }
        let disclosure = CompletedReasoningDisclosureView(frame: .zero)
        disclosure.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(disclosure)
        NSLayoutConstraint.activate([
            disclosure.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            disclosure.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            disclosure.topAnchor.constraint(equalTo: view.topAnchor),
            disclosure.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        reasoningDisclosureView = disclosure
        return disclosure
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        hostView?.resetForReuse()
        reasoningDisclosureView?.apply(entry: nil, authoritativeDuration: nil, context: .init(
            actions: .disabled, tokens: .transcript, appearance: .dark
        ))
    }
}

/// The live semantic transcript (P5.5 acceptance): the virtualized collection
/// list every managed-agent tile renders. The legacy card-stack transcript and
/// its fixture flag were deleted at that gate.
@MainActor
final class AgentTranscriptListView: NSView, RichInlineTextSelectionContainer {
    enum UpdateError: Error, CustomStringConvertible {
        case versionMismatch(expected: UInt64, actual: UInt64)
        case documentPatchMismatch(document: UInt64, patch: UInt64)
        case duplicateTopLevelBlock(AgentNodeID)
        case missingQARow(AgentNodeID)
        case renderer(Error)

        var description: String {
            switch self {
            case let .versionMismatch(expected, actual):
                return "transcript patch starts at version \(actual), expected \(expected)"
            case let .documentPatchMismatch(document, patch):
                return "document version \(document) does not match patch version \(patch)"
            case let .duplicateTopLevelBlock(id):
                return "duplicate top-level transcript block ID \(id.rawValue)"
            case let .missingQARow(id):
                return "missing transcript QA row \(id.rawValue)"
            case let .renderer(error):
                return "transcript renderer failed: \(error)"
            }
        }
    }

    struct Row {
        enum Content: Equatable {
            case block(AgentBlock)
            case completedReasoning(AgentEntry)
        }

        let content: Content
        let role: AgentEntryRole
        /// `.plans/45` T3. Which entry this row belongs to.
        ///
        /// Entry identity previously lived only in `rowPositions`, which the
        /// layout cannot see. Without it here, two consecutive assistant entries
        /// are indistinguishable from one entry's two paragraphs — so a turn
        /// boundary cannot be found at the point where spacing is decided.
        let entryID: AgentNodeID

        var id: AgentNodeID {
            switch content {
            case let .block(block): return block.id
            case let .completedReasoning(entry): return entry.id
            }
        }

        var block: AgentBlock? {
            guard case let .block(block) = content else { return nil }
            return block
        }

        var entry: AgentEntry? {
            guard case let .completedReasoning(entry) = content else { return nil }
            return entry
        }

        var copyBlocks: [AgentBlock] {
            switch content {
            case let .block(block): return [block]
            case let .completedReasoning(entry): return entry.blocks
            }
        }
    }

    let scrollView = NSScrollView(frame: .zero)
    let collectionView = NSCollectionView(frame: .zero)
    let transcriptLayout = AgentTranscriptLayout()
    /// Which grammar this transcript renders — see
    /// `AgentTranscriptPresentationStyle.current`, the one switch point.
    let presentationStyle: AgentTranscriptPresentationStyle
    private var isTurnCards: Bool { presentationStyle == .turnCards }

    private let registry: AgentBlockRendererRegistry
    private let measurementCache: AgentBlockMeasurementCache
    /// Host-local, non-semantic tool detail composition. The actor store is
    /// intentionally owned outside the document; this cache contains only the
    /// already-sanitized records used for the current host view.
    private let toolDetailStore: AgentToolDetailStore?
    private var fallbackToolPresentation: ((AgentBlock) -> AgentBlock?)?
    private let toolDetailProvider: ((AgentToolDetailKey) -> AgentToolDetailRecord?)?
    private var toolDetailsByID: [AgentToolDetailKey: AgentToolDetailRecord] = [:]
    private var toolDetailRefreshTask: Task<Void, Never>?
    private var toolDetailIDByBlockID: [AgentNodeID: AgentToolDetailKey] = [:]
    /// Immutable host-local bindings are supplied at the composition boundary;
    /// they are never inferred from the current turn while flattening history.
    private var toolDetailIdentityByEntryID: [AgentNodeID: AgentToolDetailKey] = [:]
    private var toolDetailEntryLifecycleByID: [AgentNodeID: AgentEntry] = [:]
    private var runtimeIdentities: Set<AgentToolDetailKey> = []
    private var activeRuntimeScope: AgentToolDetailScope?
    private let toolDetailClock: @Sendable () -> Date
    private let toolDetailTimeToLive: TimeInterval?
    /// The list owns the view-state binding because the existing tile context
    /// deliberately carries only semantic render actions. Entry IDs remain the
    /// disclosure key; this opaque owner token prevents state crossing lists.
    private let disclosureStateStore = DisclosureStateStore()
    private let disclosureOwnerID: AgentID
    private let toolClockScope = AgentToolClockScope()
    private var toolDetailAgentID: AgentID?
    /// Observations parked before their `.itemStarted` arrives (pi publishes
    /// out of order, and `.plans/45` S2 gives every tool BOTH a `.toolActivity`
    /// and a `.toolDetail` start). Replayed in arrival order once the item is
    /// known; a later turn can never consume them (scope-keyed).
    private var pendingRuntimeObservations: [AgentToolDetailKey: [AgentRuntimeObservation]] = [:]
    /// `.toolDetail(.ended)` buffered until `.itemCompleted`, so the store gets
    /// ONE recordEnd carrying output+exitCode+endedAt+status together — a
    /// status-only end with a nil endedAt would LOSE the merge to an earlier
    /// timestamped end (store semantics, `.plans/45` S3).
    private var pendingEndDetails: [AgentToolDetailKey: AgentToolDetailObservation] = [:]
    /// The normalized item title per identity, so activity/detail merges never
    /// stomp the row's name with an operation gerund (C2a).
    private var runtimeTitles: [AgentToolDetailKey: String] = [:]
    /// Identities started but not yet completed — swept with the turn (S5), so
    /// the row's trailing glyph agrees with the projection's swept status.
    private var identitiesAwaitingEnd: Set<AgentToolDetailKey> = []
    private let tailThinkingIndicator = DualPlaneGyroTiltedThinkingIndicatorView()
    /// The live phase text that rides the gyro (e.g. "Reading Agent.swift · 12s").
    /// Owned here so a tick can re-drive the words without rebuilding the item.
    private let tailStatusLabel = NSTextField(labelWithString: "")
    private let tailThinkingIndicatorID = AgentNodeID(rawValue: "__agent_transcript_tail_thinking_indicator__")!
    private var tailThinkingIndicatorIsVisible = false
    /// Whether the gyro tail is a row of the document. Turn cards carry the live
    /// state in the newest turn's work strip instead, under its Ask, so the
    /// present tense is never at the foot of the scroll.
    private var tailRowIsPresented: Bool { tailThinkingIndicatorIsVisible && !isTurnCards }
    var onLiveStatusVisibilityChange: (() -> Void)?
    private var lastLiveStatusVisibility = false

    var isLiveStatusVisible: Bool {
        guard tailThinkingIndicatorIsVisible, !tailIsSettled, !isHiddenOrHasHiddenAncestor else { return false }
        if isTurnCards {
            return collectionView.visibleItems().contains { ($0 as? AgentTurnCardItem)?.stripView?.model.tone == .working }
        }
        return tailStatusLabel.superview != nil && !tailStatusLabel.visibleRect.isEmpty
    }

    @objc private func updateLiveStatusVisibility() {
        guard let onLiveStatusVisibilityChange else { return }
        let visible = isLiveStatusVisible
        guard lastLiveStatusVisibility != visible else { return }
        lastLiveStatusVisibility = visible
        onLiveStatusVisibilityChange()
    }
    /// The tail row is showing a settled "Worked for Ns" (gyro hidden).
    private var tailIsSettled = false
    /// Whether the newest turn is still producing output.
    ///
    /// The fold decision USED to key on the thinking indicator's visibility —
    /// but that flips several times inside one turn (it hides whenever an
    /// assistant/reasoning entry is open and returns between streams), so the
    /// last turn's tool runs folded and unfolded with it. This is set once per
    /// turn boundary instead.
    private var turnIsInFlight = false
    /// Duration is an optional host-attested presentation input. The current
    /// transcript model has no duration field, so the production default is nil
    /// rather than a locally inferred or fabricated clock.
    private let authoritativeReasoningDuration: (AgentEntry) -> TimeInterval?
    private var dataSource: NSCollectionViewDiffableDataSource<Int, AgentNodeID>!
    private var rows: [Row] = []

    /// Hash of the row→entry boundary sequence, maintained at apply time.
    ///
    /// `layout()` needs to know whether a turn rule could have MOVED, and used to
    /// answer by hashing every row's `entryID` — an O(all rows) walk **per display
    /// cycle**, which is `performance.md`'s central sin committed by the very code
    /// whose comment invokes it. It cannot be a plain revision counter: a
    /// content-only delta replaces `rows` without moving a single boundary, and
    /// counting it would rebuild the chrome on every streamed token.
    ///
    /// So it is recomputed only on a FULL walk, which is already O(rows) and is
    /// the only apply that can change the sequence: `incrementallyIndexed`
    /// refuses anything with an insert, a removal, a move, a differing entry
    /// count, or a changed role/lifecycle/block-count, so an incremental apply
    /// provably leaves every boundary where it was.
    private var rowEntryBoundarySignature = 0
    private var rowsByID: [AgentNodeID: Row] = [:]
    /// `.plans/45` T3. Turn chrome, drawn as LAYERS rather than views.
    ///
    /// A separator view per turn and a timestamp label per entry would be two
    /// more AppKit views per content item on the one surface whose view count has
    /// already frozen the app (`performance.md` trap 1; 0.4.16 put 725 of ~750
    /// samples in this file's prose layout). One shape layer holds every rule and
    /// one text layer serves whichever turn the pointer is over.
    private let turnSeparatorLayer = CAShapeLayer()
    private let hoverTimeLayer = CATextLayer()
    private var turnStartRowsByEntry: [(row: Int, entryID: AgentNodeID, date: Date?)] = []
    /// Position of each entry within `turnStartRowsByEntry`.
    ///
    /// The three lookups below were `first(where:)` over that array, and one of
    /// them runs on every `mouseMoved` — a linear scan of the conversation per
    /// pointer sample, on the main thread, purely to answer a question a
    /// dictionary answers in constant time.
    private var turnStartIndexByEntry: [AgentNodeID: Int] = [:]

    /// Memoised cluster header summaries.
    ///
    /// `refreshVisibleClusterHeaders` runs on EVERY apply — i.e. per streamed
    /// token — and recomputes the string for every visible header. Since T3 that
    /// walk is O(members + turn length) rather than O(members). But `foldTurns`
    /// only emits a turn header for turns BEFORE the last, which are settled by
    /// construction, so every execution after the first produces a byte-identical
    /// string. The two inputs that can legitimately change it are the display
    /// projection and the tool-detail records, and both clear this.
    private var clusterSummaryCache: [AgentNodeID: String] = [:]

    // MARK: Turn cards (`.plans/70` S8) — state

    /// What each display item is to a turn card, rebuilt with the plan (O(items),
    /// never per delta) so `spacingBefore` — called per item in `prepare()` —
    /// is an array read.
    enum TurnCardRole: Equatable {
        case turnHead
        case strip
        case log
        case answer
        case outcome
    }
    fileprivate var turnCardRoles: [TurnCardRole] = []
    /// Per-turn facts a card reads (ticks, counts, span, Ask text, chips),
    /// computed lazily for VISIBLE cards and dropped with the plan or a
    /// tool-detail refresh — the only two inputs that can move them.
    fileprivate var turnCardStatsCache: [AgentNodeID: TurnCardStats] = [:]
    /// Measured Ask / outcome heights, keyed by id, width, rung and expansion.
    /// Kept across plans: a settled turn's heading does not change, and
    /// re-measuring every turn on every structural delta would be O(history).
    fileprivate var turnCardHeightCache: [String: CGFloat] = [:]
    /// The tile's one answer to "what is my message doing" (`AgentTurnPresence`).
    fileprivate var turnPresence: AgentTurnPresence?
    /// The tile's live phase line ("Reading Agent.swift · 12s"), re-driven per tick.
    fileprivate var liveStatusText = ""

    /// Digest of the display sequence, maintained where the sequence is built.
    ///
    /// `AgentTranscriptLayout.prepare()` consults this to decide whether its own
    /// fast path is safe, and `prepare()` runs on every display cycle — so
    /// computing it by walking `displayItems` made the layout's fast path cost
    /// exactly what it was there to avoid. The sequence changes only where it is
    /// planned, and an incremental apply cannot move a boundary, so the digest
    /// belongs next to the plan.
    private var displayBoundarySignature = 0
    /// `.plans/45` S4.3 — the display projection between `rows` and the
    /// diffable snapshot. `rows == flatten(document)` is untouched; these are
    /// rebuilt O(rows) once per visual apply.
    private var displayItems: [AgentTranscriptClusterPlanner.Item] = []
    /// The planner inputs the last plan was built from, kept so a content-only
    /// delta can patch the two slots it touched instead of walking the history.
    private var cachedRowFacts: [AgentTranscriptClusterPlanner.RowFact] = []
    /// Block IDs a later `agentReference` chip already speaks for — the `Agent`
    /// tool call that started the child. Recomputed on a full rebuild and patched
    /// alongside the row dictionary, so it costs the changed set on a delta.
    /// Chips are rare, so this stays a handful of entries even at fan-out scale.
    private var supersededRowIDs: Set<AgentNodeID> = []
    /// T4 (0.7.26) — runs of CONSECUTIVE subagent chips present as ONE row that
    /// flows them left to right (`AgentReferenceRenderer`). Every chip row is a
    /// key here: the run's first chip maps to the rest of its run (empty for a
    /// lone chip). Followers fold out of the display exactly like a superseded
    /// row; the leader's presented block carries them as `children`. `rows`
    /// still equals `flatten(document)`. Rebuilt with the projection; chips are
    /// rare, so this is a handful of entries at fan-out scale.
    private var chipRunFollowersByLeader: [AgentNodeID: [AgentNodeID]] = [:]
    private var chipRunLeaderByFollower: [AgentNodeID: AgentNodeID] = [:]
    /// Leaders whose run changed in the last rebuild: their measured height and
    /// their on-screen row are stale even though their own block is not.
    private var regroupedChipRunLeaders: Set<AgentNodeID> = []
    /// Provider item id → the top-level row id its entry renders as. This is how
    /// a chip's `sourceItemID` (a raw provider tool_use id) resolves to the tool
    /// ROW it supersedes — row node ids are derived from the provider id, never
    /// equal to it. Built by the full walk; entry provenance is immutable and
    /// every structural change re-runs the walk, so the incremental paths read
    /// it as-is.
    private var rowIDBySourceItemID: [String: AgentNodeID] = [:]
    /// The tail-streaming flag the cached plan was built under. A flip is a
    /// projection input, so a patch that finds it changed must replan.
    private var lastPlannedTailStreaming: Bool?
    private var displayIDs: [AgentNodeID] = []
    private var displayIndexByID: [AgentNodeID: Int] = [:]
    private var clusterHeadersByID: [AgentNodeID: AgentTranscriptClusterPlanner.Header] = [:]
    /// Folded member -> its header, for scroll anchors that reference a row
    /// the snapshot no longer contains.
    private var headerIDByFoldedMemberID: [AgentNodeID: AgentNodeID] = [:]
    /// Rows that belong to an EXPANDED cluster — they render indented behind a
    /// rail so the group is still legible once opened.
    private var clusterMemberIDs: Set<AgentNodeID> = []
    /// The store `updatedAt` last presented per tool block, so a refresh can
    /// invalidate only the rows whose detail actually moved.
    private var lastPresentedToolDetailRevisions: [AgentNodeID: Date] = [:]
    private var lastRefreshedToolIdentities: Set<AgentToolDetailKey> = []
    private var lastAppliedDisplayIDs: [AgentNodeID]?
    /// The tail indicator's presence when `lastAppliedDisplayIDs` was applied. It
    /// is part of the snapshot's item list, so it is part of the identity — kept
    /// beside the list instead of concatenated into it.
    private var lastAppliedTailVisible = false
    /// Display IDs the reader has already been shown. New content fades in; the
    /// history a tile opens with does not — a restored transcript that dissolved
    /// into view on every open would be a worse jump than the one this fixes.
    /// Seeded wholesale on the first apply, so only genuinely later arrivals
    /// animate, and never cleared by scrolling (a row scrolled away and back has
    /// still been seen).
    private var arrivedDisplayIDs: Set<AgentNodeID> = []
    private var didSeedArrivedDisplayIDs = false
    private var entryDatesByID: [AgentNodeID: Date?] = [:]
    /// `AgentEntry.finishedAt`, the other endpoint of a turn. Kept beside
    /// `entryDatesByID` and rebuilt with it so the two can never disagree.
    private var entryEndDatesByID: [AgentNodeID: Date?] = [:]
    private var entryTurnTimingsByID: [AgentNodeID: AgentTurnTiming] = [:]
    private var nextEntryDateByEntryID: [AgentNodeID: Date] = [:]
    private var hoveredTurnEntryID: AgentNodeID?
    private var transcriptTrackingArea: NSTrackingArea?
    private var preparedTurnChromeSignature: Int?
    private var topLevelIDsByNodeID: [AgentNodeID: Set<AgentNodeID>] = [:]

    /// Where a presented row lives in the applied document, so a delta that names
    /// its changed nodes can fetch their new content in O(1) instead of walking
    /// the conversation.
    ///
    /// Every position is VERIFIED against the incoming document before it is
    /// trusted — a position that no longer holds the same id makes the delta fall
    /// back to a full rebuild rather than silently presenting a neighbouring
    /// block's content under this row's identity.
    private struct RowPosition: Equatable {
        let entryID: AgentNodeID
        let entryIndex: Int
        /// `nil` for a `completedReasoning` row, whose content IS the entry.
        let blockIndex: Int?
        /// Index into `rows`. Carried here rather than rebuilt per delta: deriving
        /// it by walking `rows` would reintroduce the O(history) pass this index
        /// exists to remove, which a profile caught it doing.
        let slot: Int
    }

    private var rowPositions: [AgentNodeID: RowPosition] = [:]
    private var entryIndexByID: [AgentNodeID: Int] = [:]
    /// The document the caches above describe. Held so a delta can compare an
    /// entry's old role/lifecycle against the incoming one without a walk.
    private var appliedDocument: AgentDocument?

    private typealias RowIndex = (
        rows: [Row],
        topLevelIDsByNodeID: [AgentNodeID: Set<AgentNodeID>],
        toolDetailIDByBlockID: [AgentNodeID: AgentToolDetailKey],
        positions: [AgentNodeID: RowPosition],
        entryIndexByID: [AgentNodeID: Int]
    )

    private var appliedVersion: UInt64?
    private var latestEnqueuedVersion: UInt64?
    private var renderingError: Error?
    private var lastInvalidatedTopLevelCount = 0
    private var renderContext: AgentRenderContext
    private let updateScheduler = AgentTranscriptUpdateScheduler()
    let scrollController = AgentTranscriptScrollController()
    private lazy var jumpToLatestButton: NSButton = {
        let button = NSButton(title: "Jump to latest", target: self, action: #selector(handleJumpToLatest))
        button.translatesAutoresizingMaskIntoConstraints = false
        button.isBordered = false
        button.bezelStyle = .recessed
        button.font = .token(.label, zoom: renderContext.pageZoom)
        button.setAccessibilityRole(.button)
        button.setAccessibilityLabel("Jump to latest transcript content")
        button.setAccessibilityChildren([])
        button.isHidden = true
        return button
    }()

    /// Weakly tracks every host created by the collection, including hosts AppKit
    /// has moved into its reuse pool. Counting only `visibleItems()` would miss a
    /// regression that permanently retained an offscreen host for every row.
    private final class WeakHost {
        weak var value: AgentBlockHostView?
        init(_ value: AgentBlockHostView) { self.value = value }
    }
    private var trackedHosts: [ObjectIdentifier: WeakHost] = [:]
    private var qaPermanentlyRetainedHosts: [AgentBlockHostView] = []
    private var qaReuseWitnessItem: AgentTranscriptCollectionItem?
    var qaRetainHostForEverySemanticRow = false

    init(
        registry: AgentBlockRendererRegistry = .production,
        renderContext: AgentRenderContext = AgentRenderContext(
            actions: .disabled, tokens: .transcript, appearance: .dark
        ),
        authoritativeReasoningDuration: @escaping (AgentEntry) -> TimeInterval? = { _ in nil },
        toolDetailStore: AgentToolDetailStore? = nil,
        toolDetailProvider: ((AgentToolDetailKey) -> AgentToolDetailRecord?)? = nil,
        toolDetailClock: (@Sendable () -> Date)? = nil,
        toolDetailTimeToLive: TimeInterval? = nil,
        presentationStyle: AgentTranscriptPresentationStyle? = nil
    ) {
        self.presentationStyle = presentationStyle ?? AgentTranscriptPresentationStyle.current
        self.registry = registry
        disclosureOwnerID = AgentID(rawValue: UUID())
        self.renderContext = renderContext
        self.authoritativeReasoningDuration = authoritativeReasoningDuration
        self.toolDetailStore = toolDetailStore
        self.toolDetailProvider = toolDetailProvider
        if let toolDetailClock {
            self.toolDetailClock = toolDetailClock
        } else if let toolDetailStore {
            self.toolDetailClock = toolDetailStore.currentDate
        } else {
            self.toolDetailClock = { Date() }
        }
        if let toolDetailTimeToLive {
            self.toolDetailTimeToLive = max(0, toolDetailTimeToLive)
        } else if let toolDetailStore {
            self.toolDetailTimeToLive = toolDetailStore.timeToLive
        } else {
            self.toolDetailTimeToLive = nil
        }
        measurementCache = AgentBlockMeasurementCache()
        super.init(frame: .zero)
        self.renderContext = contextWithDisclosureState(renderContext)
        configureCollectionView()
        updateScheduler.isPresentable = { [weak self] in self?.isOnScreenForVisualUpdates ?? true }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Agent transcript")
        collectionView.setAccessibilityRole(.list)
        collectionView.setAccessibilityLabel("Transcript entries")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        toolDetailRefreshTask?.cancel()
    }

    /// WS5: the jump button's inset from the transcript's own edge, held so the
    /// page zoom can move it. A literal in an activated constraint is a metric
    /// nothing can rescale.
    private lazy var jumpToLatestTrailing: NSLayoutConstraint =
        jumpToLatestButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12)
    private lazy var jumpToLatestBottom: NSLayoutConstraint =
        jumpToLatestButton.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12)

    private func configureCollectionView() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        // Without this, NSCollectionView paints its DEFAULT background —
        // `windowBackgroundColor`, which macOS tints toward the desktop wallpaper
        // — over the tile's `tileBody` backdrop. Offscreen gate renders resolve
        // that default to a plain dark gray (and the baselines were blessed with
        // it), so only a live desktop shows the wrong color (P5.5 live finding,
        // `plan-P5.5-review-corrections.md` defect 6).
        collectionView.backgroundColors = [.clear]
        scrollView.hasVerticalScroller = true
        collectionView.collectionViewLayout = transcriptLayout
        configureTurnChrome()
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = true
        collectionView.register(
            AgentTranscriptCollectionItem.self,
            forItemWithIdentifier: NSUserInterfaceItemIdentifier("AgentTranscriptCollectionItem")
        )
        collectionView.register(
            AgentTranscriptTailItem.self,
            forItemWithIdentifier: NSUserInterfaceItemIdentifier("AgentTranscriptTailItem")
        )
        collectionView.register(
            AgentToolClusterHeaderItem.self,
            forItemWithIdentifier: AgentToolClusterHeaderItem.reuseIdentifier
        )
        collectionView.register(
            AgentTurnCardItem.self,
            forItemWithIdentifier: AgentTurnCardItem.reuseIdentifier
        )
        if isTurnCards {
            transcriptLayout.contentInsets = NSEdgeInsets(
                top: AgentTurnCardMetrics.cardGap, left: AgentTurnCardMetrics.columnInset,
                bottom: AgentTurnCardMetrics.cardGap, right: AgentTurnCardMetrics.columnInset)
            transcriptLayout.maximumColumnWidth = AgentTurnCardMetrics.maximumColumnWidth
        }
        scrollView.documentView = collectionView
        NotificationCenter.default.addObserver(self, selector: #selector(updateLiveStatusVisibility),
            name: NSScrollView.didLiveScrollNotification, object: scrollView)
        tailThinkingIndicator.isHidden = true
        tailThinkingIndicator.identifier = NSUserInterfaceItemIdentifier("agentTranscript.tailThinkingIndicator")
        tailStatusLabel.isHidden = true
        tailStatusLabel.identifier = NSUserInterfaceItemIdentifier("agentTranscript.tailStatusLabel")
        tailStatusLabel.lineBreakMode = .byTruncatingTail
        tailStatusLabel.setAccessibilityElement(false)
        applyTailStatusTokens()
        addSubview(scrollView)
        addSubview(jumpToLatestButton)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            jumpToLatestTrailing,
            jumpToLatestBottom,
        ])

        transcriptLayout.itemCount = { [weak self] in
            guard let self else { return 0 }
            return displayItems.count + (tailRowIsPresented ? 1 : 0)
        }
        // `.plans/45` T3. Three tiers of separation, decided where the neighbour
        // is known. Inside one prose block AssistantProseView already uses 8pt
        // between its sub-rows, and 12pt separates collection rows; the tier that
        // did not exist was turn -> turn, so a new user prompt carried exactly as
        // much weight as the next paragraph.
        transcriptLayout.spacingBefore = { [weak self] index in
            guard let self else { return nil }
            if isTurnCards { return turnCardSpacing(before: index) }
            return displayStartsTurn(at: index) ? transcriptLayout.scaledInterTurnSpacing : nil
        }
        transcriptLayout.boundarySignature = { [weak self] in
            guard let self else { return 0 }
            // Feeds the prepare() fast path. Without it, a row whose ENTRY changed
            // without the row COUNT changing returns stale geometry, because the
            // guard only compares width bucket and count. The signature hashes
            // the DISPLAY sequence including cluster ids and member counts: a
            // fold changes geometry without changing the row count (S4.3).
            return displayBoundarySignature
        }
        transcriptLayout.measuredHeight = { [weak self] index, width in
            guard let self else { return 1 }
            if index == displayItems.count, tailRowIsPresented {
                return DualPlaneGyroIndicatorModel.side
            }
            guard displayItems.indices.contains(index) else { return 1 }
            let rowIndex: Int
            switch displayItems[index] {
            case let .header(header):
                if let height = turnCardHeight(for: header, width: width) { return height }
                // Fixed constant: no measurement, no cache entry (S4.3).
                // WS5: fixed at a RUNG, not absolutely — the header is a row in
                // the same column as everything else it groups.
                return AgentToolClusterHeaderView.fixedHeight(zoom: renderContext.pageZoom)
            case let .row(semanticIndex):
                rowIndex = semanticIndex
            }
            guard rows.indices.contains(rowIndex) else { return 1 }
            let row = rows[rowIndex]
            do {
                switch row.content {
                case let .block(block):
                    let presented = presentedToolBlock(block)
                    return try measurementCache.height(
                        for: presented,
                        width: width,
                        context: renderContext,
                        entryRole: row.role,
                        // WS5: the zoom rung is part of the measurement identity.
                        // Without it a 150% row reuses the 100% height and the
                        // transcript clips — and the default `.standard` bucket
                        // made that failure silent.
                        contentSizePolicy: pageZoomSizePolicy,
                        renderer: registry.renderer(for: presented.kind, entryRole: row.role)
                    )
                case let .completedReasoning(entry):
                    return CompletedReasoningDisclosureView.measuredHeight(
                        for: entry,
                        authoritativeDuration: reasoningDuration(for: entry),
                        width: width,
                        context: renderContext,
                        registry: registry
                    )
                }
            } catch {
                renderingError = error
                return 24
            }
        }

        dataSource = NSCollectionViewDiffableDataSource<Int, AgentNodeID>(collectionView: collectionView) {
            [weak self] collectionView, indexPath, id in
            guard let self else { return nil }
            if id == tailThinkingIndicatorID {
                let identifier = NSUserInterfaceItemIdentifier("AgentTranscriptTailItem")
                guard let item = collectionView.makeItem(withIdentifier: identifier, for: indexPath)
                    as? AgentTranscriptTailItem else { return nil }
                item.install(indicator: tailThinkingIndicator, statusLabel: tailStatusLabel)
                presentArrival(of: id, in: item)
                return item
            }
            if let header = clusterHeadersByID[id], header.scope.isTurnCard {
                guard let item = collectionView.makeItem(
                    withIdentifier: AgentTurnCardItem.reuseIdentifier, for: indexPath)
                    as? AgentTurnCardItem else { return nil }
                configureTurnCardItem(item, header: header)
                presentArrival(of: id, in: item)
                return item
            }
            if let header = clusterHeadersByID[id] {
                guard let item = collectionView.makeItem(
                    withIdentifier: AgentToolClusterHeaderItem.reuseIdentifier, for: indexPath)
                    as? AgentToolClusterHeaderItem else { return nil }
                let view = item.install()
                view.apply(
                    clusterID: header.id,
                    summary: clusterSummaryText(header),
                    expanded: header.isExpanded,
                    theme: renderContext.appearance,
                    tokens: renderContext.tokens,
                    zoom: renderContext.pageZoom
                )
                view.onToggle = { [weak self] in self?.toggleCluster(header.id) }
                presentArrival(of: id, in: item)
                return item
            }
            guard let row = rowsByID[id] else { return nil }
            let identifier = NSUserInterfaceItemIdentifier("AgentTranscriptCollectionItem")
            guard let item = collectionView.makeItem(withIdentifier: identifier, for: indexPath)
                as? AgentTranscriptCollectionItem else { return nil }
            do {
                switch row.content {
                case let .block(block):
                    let host = item.installHost(registry: registry, cache: measurementCache)
                    track(host)
                    try host.apply(block: presentedToolBlock(block), entryRole: row.role, context: renderContext)
                case let .completedReasoning(entry):
                    let disclosure = item.installCompletedReasoningDisclosure()
                    disclosure.apply(
                        entry: entry,
                        authoritativeDuration: reasoningDuration(for: entry),
                        context: renderContext,
                        registry: registry
                    )
                }
            } catch {
                renderingError = error
            }
            presentArrival(of: id, in: item)
            return item
        }
    }

    /// A display item the reader has not been shown before fades up instead of
    /// popping in. Recycling is not arrival: an ID already in the set — one
    /// scrolled out of view and back — is materialized at full opacity.
    private func presentArrival(of id: AgentNodeID, in item: NSCollectionViewItem) {
        guard arrivedDisplayIDs.insert(id).inserted, didSeedArrivedDisplayIDs else { return }
        AgentTranscriptMotion.fadeIn(item.view)
    }

    /// Queues one valid reducer result. Every document/patch pair and every
    /// producer version edge is validated before coalescing; only visual work is
    /// skipped. The latest semantic snapshot is diffed against the last painted
    /// rows at flush time, without fabricating a multi-version document patch.
    func enqueue(
        document: AgentDocument,
        patch: AgentDocumentPatch,
        final: Bool = false
    ) throws {
        guard document.version == patch.toVersion else {
            throw UpdateError.documentPatchMismatch(document: document.version, patch: patch.toVersion)
        }
        let expected = latestEnqueuedVersion ?? appliedVersion ?? patch.fromVersion
        guard patch.fromVersion == expected else {
            throw UpdateError.versionMismatch(expected: expected, actual: patch.fromVersion)
        }
        // Union this step into the coalesced description before scheduling. A
        // patch that names nothing, or one that changes structure, poisons the
        // fast path for the whole coalesced window — deliberately, because a
        // partially-known changed set is worse than an unknown one.
        if coalescedFromVersion == nil { coalescedFromVersion = patch.fromVersion }
        let structural = !patch.inserted.isEmpty || !patch.removed.isEmpty || !patch.moved.isEmpty
        if structural || patch.updated.isEmpty {
            coalescedTouchedIDs = nil
        } else if coalescedTouchedIDs != nil {
            coalescedTouchedIDs?.formUnion(patch.updated)
        } else if coalescedFromVersion == patch.fromVersion {
            coalescedTouchedIDs = Set(patch.updated)
        }
        latestEnqueuedVersion = patch.toVersion
        updateScheduler.schedule({ [weak self] in
            guard let self else { return }
            do { try applyCoalesced(document: document) }
            catch { renderingError = error }
        }, final: final)
    }

    /// Presents any enqueued-but-unpresented snapshot immediately. Callers that
    /// need the rendered rows to match the semantic document right now — an
    /// interaction boundary, a probe, a teardown — use this instead of dropping
    /// back to the ungated `apply` path.
    func flushPendingVisualUpdate() { updateScheduler.flush() }

    func visibilityMayHaveChanged() { updateScheduler.visibilityMayHaveChanged() }

    /// On screen: in a window, not hidden or parked, and not clipped out of the
    /// canvas. A view with no window keeps the old behaviour (checks build them).
    var isOnScreenForVisualUpdates: Bool {
        guard window != nil else { return true }
        return !isHiddenOrHasHiddenAncestor && !visibleRect.isEmpty
    }

    var qaVisualApplyCount: Int { updateScheduler.visualApplyCount }
    var qaLastInvalidatedTopLevelCount: Int { lastInvalidatedTopLevelCount }
    var qaRenderingErrorDescription: String? { renderingError.map(String.init(describing:)) }

    /// QA: how much work the row index cost. `qaFlattenNodeVisits` counts every
    /// block node walked including nested children, `qaFlattenedRowCount` the rows
    /// emitted, and `qaFullFlattenCount` the number of whole-document rebuilds.
    /// The streaming contract is that a one-row delta scales with the change and
    /// the visible rows, never with total history, so all three must stay flat as
    /// the transcript grows. Drives `--perf-budget-transcript-delta-check`.
    private(set) var qaFlattenNodeVisits = 0
    private(set) var qaFlattenedRowCount = 0
    private(set) var qaFullFlattenCount = 0

    /// QA: how many times ONE apply walked the whole history.
    ///
    /// The row index made the *index* incremental and the wall clock did not
    /// move, because the presentation half of `applyUnscrolled` kept rebuilding
    /// every per-row structure from scratch — the row dictionary, the cluster
    /// projection's facts, its id list and its index map. Bisected 2026-08-24:
    /// the redo took the 10,000-row delta from 36.4ms to 54.0ms, +9.5ms of it in
    /// the projection alone, while every existing count budget stayed green.
    ///
    /// That is why this counter exists and why it is a COUNT. A millisecond
    /// threshold on shared hardware manufactures flakes; "a content-only delta
    /// walks the history zero times" cannot be satisfied by a fast machine.
    /// The rows the incremental index rebuilt, or nil when the apply was
    /// structural (a full walk). `applyUnscrolled` consumes and clears it: with a
    /// known, small changed set, every per-row structure below can be PATCHED
    /// instead of rebuilt. Nil is always the safe answer — it means "rebuild
    /// everything" — so a new decline path costs correctness nothing.
    private var pendingIncrementalRowIDs: Set<AgentNodeID>?

    /// The union of everything the enqueued-but-unpresented patches touched.
    ///
    /// The 30Hz scheduler presents only the LAST enqueued snapshot, so a
    /// per-enqueue patch cannot describe the step that is actually applied. That
    /// is why this path used to take an empty patch and rediscover the changed
    /// set by walking the whole document — O(history) per streaming chunk, 93ms
    /// per delta at 10,000 rows. Unioning the patches as they arrive describes
    /// the coalesced step exactly, at the cost of a set insert per chunk.
    ///
    /// `nil` means "no usable locality": either nothing has been enqueued, or one
    /// of the coalesced steps was structural, or a caller passed a patch that
    /// named nothing. All three fall back to the full walk, which is always
    /// correct.
    private var coalescedTouchedIDs: Set<AgentNodeID>?
    private var coalescedFromVersion: UInt64?

    private(set) var qaHistoryScanCount = 0

    /// One walk of the whole applied history, named so a failure says which.
    private func recordHistoryScan(_ reason: StaticString) {
        qaHistoryScanCount += 1
        _ = reason
    }

    func qaResetFlattenStats() {
        qaFlattenNodeVisits = 0
        qaFlattenedRowCount = 0
        qaFullFlattenCount = 0
        qaHistoryScanCount = 0
    }

    /// QA: is the live index indistinguishable from a FROM-SCRATCH walk of the
    /// same document? Returns a description of the first difference, or nil.
    ///
    /// This is the oracle that lets the incremental path be trusted at all. Every
    /// count budget in `transcript.delta` would still pass if the fast path
    /// produced the WRONG rows — cheap and wrong is the failure mode a cost
    /// witness cannot see — so correctness is asserted against the full walk,
    /// which stays the reference implementation.
    ///
    /// The perf counters are saved and restored: the reference walk is the
    /// oracle's own work, not the production path's, and must not be reported as
    /// though a delta had paid for it.
    func qaIndexEquivalenceMismatch(for document: AgentDocument) -> String? {
        let savedVisits = qaFlattenNodeVisits
        let savedRows = qaFlattenedRowCount
        let savedFlattens = qaFullFlattenCount
        defer {
            qaFlattenNodeVisits = savedVisits
            qaFlattenedRowCount = savedRows
            qaFullFlattenCount = savedFlattens
        }
        let reference: RowIndex
        do { reference = try flatten(document) } catch { return "reference walk threw: \(error)" }

        guard reference.rows.count == rows.count else {
            return "row count \(rows.count) != reference \(reference.rows.count)"
        }
        for (index, expected) in reference.rows.enumerated() {
            let actual = rows[index]
            guard actual.id == expected.id else {
                return "row \(index) id \(actual.id.rawValue) != reference \(expected.id.rawValue)"
            }
            guard actual.role == expected.role else {
                return "row \(index) (\(actual.id.rawValue)) role \(actual.role) != reference \(expected.role)"
            }
            guard actual.content == expected.content else {
                return "row \(index) (\(actual.id.rawValue)) content differs from reference"
            }
        }
        guard rowsByID.count == rows.count else {
            return "rowsByID holds \(rowsByID.count) for \(rows.count) rows"
        }
        guard topLevelIDsByNodeID == reference.topLevelIDsByNodeID else {
            return "topLevelIDsByNodeID differs from reference"
        }
        guard toolDetailIDByBlockID == reference.toolDetailIDByBlockID else {
            return "toolDetailIDByBlockID differs from reference"
        }
        guard rowPositions == reference.positions else {
            return "row positions differ from reference"
        }
        guard entryIndexByID == reference.entryIndexByID else {
            return "entry index differs from reference"
        }
        return nil
    }

    override func accessibilityChildren() -> [Any]? {
        // Expose the actual virtualized semantic hosts in collection/document
        // order instead of trusting AppKit's reuse-pool traversal order. Each
        // host then forwards its heading/link/code/disclosure/action children.
        let orderedChildren: [(Int, Any)] = collectionView.visibleItems().compactMap { item in
            guard let indexPath = collectionView.indexPath(for: item) else { return nil }
            if let header = item as? AgentToolClusterHeaderItem, let view = header.headerView {
                return (indexPath.item, view as Any)
            }
            guard let item = item as? AgentTranscriptCollectionItem else { return nil }
            if let host = item.hostView { return (indexPath.item, host as Any) }
            if let disclosure = item.reasoningDisclosureView {
                return (indexPath.item, disclosure as Any)
            }
            return nil
        }
        var children: [Any] = orderedChildren.sorted { $0.0 < $1.0 }.map { $0.1 }
        if tailRowIsPresented,
           let item = collectionView.item(at: IndexPath(item: displayItems.count, section: 0)) as? AgentTranscriptTailItem {
            children.append(item)
        }
        if !jumpToLatestButton.isHidden { children.append(jumpToLatestButton) }
        return children
    }

    override var acceptsFirstResponder: Bool { true }

    @objc func copy(_ sender: Any?) {
        // The standard Edit > Copy action reaches this responder when the
        // collection owns block selection. Text renderers still handle native
        // partial text selections in their own NSTextView responder.
        copySelectedBlocks()
    }

    private func hasActiveTextSelection() -> Bool {
        func containsSelection(in view: NSView) -> Bool {
            if let textView = view as? NSTextView, textView.selectedRange().length > 0 {
                return true
            }
            return view.subviews.contains(where: containsSelection)
        }
        return containsSelection(in: collectionView)
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        visibilityMayHaveChanged()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        visibilityMayHaveChanged()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            updateScheduler.flush()
            tailThinkingIndicator.stopAnimating()
        } else if tailRowIsPresented {
            tailThinkingIndicator.startAnimating()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    func jumpToLatest() {
        scrollController.jumpToLatest(in: scrollView)
        jumpToLatestButton.isHidden = true
        updateLiveStatusVisibility()
    }

    @objc private func handleJumpToLatest() { jumpToLatest() }

    private func transcriptID(at y: CGFloat) -> AgentNodeID? {
        // A viewport may begin in the inter-row gap. Anchor to the next visible
        // row rather than falling back to row zero; otherwise insertion above the
        // reader's actual content restores against the wrong semantic ID.
        var lastID: AgentNodeID?
        for (index, id) in displayIDs.enumerated() {
            guard let frame = collectionView.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame else { continue }
            if frame.maxY >= y { return id }
            lastID = id
        }
        return lastID
    }

    private func transcriptY(for id: AgentNodeID) -> CGFloat? {
        if id == tailThinkingIndicatorID, tailRowIsPresented {
            return collectionView.layoutAttributesForItem(
                at: IndexPath(item: displayItems.count, section: 0)
            )?.frame.minY
        }
        // A previously-anchored row may have folded since; its header is the
        // honest restore target (S4.3 — a fold above the viewport must not
        // jump the reader).
        let resolvedID = displayIndexByID[id] != nil
            ? id
            : (headerIDByFoldedMemberID[id] ?? chipRunLeaderByFollower[id] ?? id)
        guard let index = displayIndexByID[resolvedID] else { return nil }
        return collectionView.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame.minY
    }

    func copySelectedBlocks(
        asMarkdown: Bool = false,
        pasteboard: NSPasteboard = .general
    ) {
        // A selected header contributes its members' blocks (S4.3): folding is
        // presentation, and copy must not lose the folded work.
        let selectedRows = collectionView.selectionIndexPaths
            .sorted { $0.item < $1.item }
            .flatMap { path -> [Row] in
                guard displayItems.indices.contains(path.item) else { return [] }
                switch displayItems[path.item] {
                case let .row(index):
                    guard rows.indices.contains(index) else { return [] }
                    // A chip run is one row on screen and every chip in it.
                    let followers = chipRunFollowersByLeader[rows[index].id] ?? []
                    return [rows[index]] + followers.compactMap { rowsByID[$0] }
                case let .header(header):
                    guard header.coversMembers else { return [] }
                    return header.memberIndexes.compactMap {
                        rows.indices.contains($0) ? rows[$0] : nil
                    }
                }
            }
        let selected = selectedRows.flatMap(\.copyBlocks)
        guard !selected.isEmpty else { return }
        if asMarkdown {
            let value = AgentTranscriptCopyController.markdown(for: selected)
            pasteboard.clearContents()
            pasteboard.setString(value, forType: .string)
            pasteboard.setString(value, forType: NSPasteboard.PasteboardType("net.daringfireball.markdown"))
        } else {
            let responseOnly = selectedRows.allSatisfy { $0.role == .assistant || $0.role == .reasoning }
            let stringStyle: AgentTranscriptCopyController.StringPasteboardStyle = responseOnly ? .markdown : .plainText
            AgentTranscriptCopyController.writeToPasteboard(
                blocks: selected,
                pasteboard: pasteboard,
                stringPasteboardStyle: stringStyle
            )
        }
    }

    // Diagnostic counters for the native structural-update witness. In particular,
    // a deferred completion is reported rather than assumed safe for our synchronous
    // scroll policy. The experimental zero-duration path must pass the overlap gate.
    private(set) var qaStructuralSnapshotApplyCount = 0
    private(set) var qaStructuralSnapshotCompletionCount = 0
    private(set) var qaStructuralSnapshotPendingCount = 0
    private(set) var qaStructuralSnapshotMaximumPendingCount = 0
    private(set) var qaStructuralSnapshotCompletedBeforeReturnCount = 0

    private func applyStructuralSnapshot(_ snapshot: NSDiffableDataSourceSnapshot<Int, AgentNodeID>) {
        qaStructuralSnapshotApplyCount += 1
        qaStructuralSnapshotPendingCount += 1
        qaStructuralSnapshotMaximumPendingCount = max(
            qaStructuralSnapshotMaximumPendingCount, qaStructuralSnapshotPendingCount)
        var completed = false
        // AppKit's false flag reloads the collection, even for unchanged IDs.
        // Retain the diff while suppressing its visual transition. No view pooling
        // or relaxation of the host's clean-reuse boundary is involved.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            dataSource.apply(snapshot, animatingDifferences: true) { [weak self] in
                completed = true
                self?.qaStructuralSnapshotCompletionCount += 1
                self?.qaStructuralSnapshotPendingCount -= 1
            }
        }
        if completed { qaStructuralSnapshotCompletedBeforeReturnCount += 1 }
        // The diff preserves existing cells without dirtying their parent. Our
        // layout owns the document height: size it before the caller restores
        // the reader's anchor or bottom position, not on a later display pass.
        needsLayout = true
    }

    /// Applies one reducer result. Diffable snapshots preserve item identity for
    /// unchanged IDs; reconfiguration is limited to rows touched by the patch.
    /// There is intentionally no reloadData path after (or before) initial load.
    private func applyCoalesced(document: AgentDocument) throws {
        let touched = coalescedTouchedIDs
        let from = coalescedFromVersion
        coalescedTouchedIDs = nil
        coalescedFromVersion = nil

        // The content-only fast path. `touched` is the union of the reducer's own
        // patches across everything the scheduler coalesced, so it describes the
        // step being applied exactly — no walk required to discover it, and the
        // per-row structures below can be patched rather than rebuilt.
        if let touched, !touched.isEmpty, let from, from == appliedVersion,
           let patch = try? AgentDocumentPatch(
               fromVersion: from, toVersion: document.version, updated: Array(touched)),
           let flattened = try incrementallyIndexed(document: document, patch: patch) {
            prepareToolDetailLifecycle(for: document, updatedNodeIDs: Array(touched))
            captureTurnTimes(from: document, updatedNodeIDs: Array(touched))
            try applyWithScroll(
                document: document, flattened: flattened, changedNodeIDs: touched)
            return
        }

        // The fallback, and it must stay correct rather than fast: with no usable
        // locality the changed set can only be found by comparing against the
        // cached rows, which needs the full walk.
        prepareToolDetailLifecycle(for: document)
        captureTurnTimes(from: document)
        let flattened = try flatten(document)
        let oldIndexes = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($0.element.id, $0.offset) })
        let changedNodeIDs = Set(flattened.rows.compactMap { row -> AgentNodeID? in
            guard let old = rowsByID[row.id] else { return nil }
            return old.content != row.content || old.role != row.role ? row.id : nil
        })
        let moved = flattened.rows.enumerated().compactMap { index, row -> AgentNodeID? in
            guard let oldIndex = oldIndexes[row.id], oldIndex != index else { return nil }
            return row.id
        }
        try applyWithScroll(document: document, flattened: flattened, changedNodeIDs: changedNodeIDs.union(moved))
    }

    func apply(document: AgentDocument, patch: AgentDocumentPatch) throws {
        guard document.version == patch.toVersion else {
            throw UpdateError.documentPatchMismatch(document: document.version, patch: patch.toVersion)
        }
        if let appliedVersion, patch.fromVersion != appliedVersion {
            throw UpdateError.versionMismatch(expected: appliedVersion, actual: patch.fromVersion)
        }
        // A content-only patch cannot add, remove or reorder an entry, so the
        // lifecycle pass only has to look at the entries the patch names.
        let contentOnly = patch.inserted.isEmpty && patch.removed.isEmpty && patch.moved.isEmpty
        prepareToolDetailLifecycle(for: document, updatedNodeIDs: contentOnly ? patch.updated : nil)
        captureTurnTimes(from: document, updatedNodeIDs: contentOnly ? patch.updated : nil)
        // The patch already names the nodes that changed, so a local delta rebuilds
        // only those rows. The full walk is the FALLBACK, not the default: it runs
        // whenever `incrementallyIndexed` declines, which it does for anything
        // structural or anything it cannot verify against the incoming document.
        let flattened = try incrementallyIndexed(document: document, patch: patch) ?? flatten(document)
        try applyWithScroll(
            document: document,
            flattened: flattened,
            changedNodeIDs: Set(patch.updated + patch.moved)
        )
        latestEnqueuedVersion = document.version
    }

    private func applyWithScroll(
        document: AgentDocument,
        flattened: RowIndex,
        changedNodeIDs: Set<AgentNodeID>
    ) throws {
        try scrollController.apply(
            in: scrollView,
            idAtY: { [weak self] y in self?.transcriptID(at: y) },
            yForID: { [weak self] id in self?.transcriptY(for: id) },
            isSelecting: { [weak self] in self?.hasActiveTextSelection() ?? false },
            update: { [weak self] in
                guard let self else { return }
                try applyUnscrolled(
                    document: document,
                    flattened: flattened,
                    changedNodeIDs: changedNodeIDs
                )
            }
        )
        jumpToLatestButton.isHidden = !scrollController.showsJumpToLatest
    }

    private func applyUnscrolled(
        document: AgentDocument,
        flattened: RowIndex,
        changedNodeIDs: Set<AgentNodeID>
    ) throws {
        // The rows the incremental index rebuilt, or nil when the index took the
        // full walk. Consumed here and cleared: with a known, small changed set
        // every per-row structure below is PATCHED rather than rebuilt, which is
        // what takes a content-only delta from six walks of the whole history to
        // none. Nil always means "rebuild everything", so a new decline path in
        // `incrementallyIndexed` stays correct here without being taught about.
        let incrementalRowIDs = pendingIncrementalRowIDs
        pendingIncrementalRowIDs = nil
        // Every promised slot is verified BEFORE anything is mutated, so the
        // fallback starts from an untouched cache instead of a half-patched one.
        var incrementalSlots: [(id: AgentNodeID, slot: Int)]?
        if let incrementalRowIDs {
            var pairs: [(id: AgentNodeID, slot: Int)] = []
            pairs.reserveCapacity(incrementalRowIDs.count)
            var verified = true
            for id in incrementalRowIDs {
                guard let slot = flattened.positions[id]?.slot,
                      flattened.rows.indices.contains(slot),
                      flattened.rows[slot].id == id
                else { verified = false; break }
                pairs.append((id, slot))
            }
            if verified { incrementalSlots = pairs }
        }
        // Capturing the WHOLE row dictionary is free only when it is about to be
        // REPLACED. The patched path mutates it in place, and a copy-on-write of
        // a 10,000-key dictionary is itself a walk of the history, so capture
        // only the rows that can differ.
        var oldRowsByID: [AgentNodeID: Row] = [:]
        if let incrementalSlots {
            oldRowsByID.reserveCapacity(incrementalSlots.count)
            for pair in incrementalSlots { oldRowsByID[pair.id] = rowsByID[pair.id] }
        } else {
            oldRowsByID = rowsByID
        }
        if incrementalRowIDs == nil {
            // Only REMOVED reasoning entries need their disclosure state purged.
            // The incremental index refuses every structural patch, so on that
            // path the row identities are unchanged by construction, the removed
            // set is empty, and this whole diff is provably a no-op.
            recordHistoryScan("reasoning-entry diff")
            let oldReasoningEntries = Dictionary(
                uniqueKeysWithValues: rows.compactMap { row in
                    row.entry.map { ($0.id, $0) }
                }
            )
            let newReasoningIDs = Set(flattened.rows.compactMap(\.entry).map(\.id))
            let removedReasoningIDs = Set(oldReasoningEntries.keys).subtracting(newReasoningIDs)
            if flattened.rows.isEmpty, !rows.isEmpty {
                // resetProjection presents an empty document before replaying the
                // next session. Clear the complete owner scope as well as the
                // individual removals so a reused entry ID cannot inherit the old
                // session's preference.
                disclosureStateStore.removeAll(for: disclosureOwnerID)
            } else {
                for id in removedReasoningIDs {
                    guard let entry = oldReasoningEntries[id] else { continue }
                    var descendantIDs: Set<AgentNodeID> = []
                    func collect(_ block: AgentBlock) {
                        descendantIDs.insert(block.id)
                        block.children.forEach(collect)
                    }
                    entry.blocks.forEach(collect)
                    disclosureStateStore.removeSubtree(
                        for: disclosureOwnerID,
                        rootID: id,
                        descendantIDs: descendantIDs
                    )
                }
            }
        }
        rows = flattened.rows
        if incrementalSlots == nil {
            recordHistoryScan("turn chrome boundary hash")
            var boundaries = Hasher()
            for row in rows { boundaries.combine(row.entryID) }
            rowEntryBoundarySignature = boundaries.finalize()
        }
        if let incrementalSlots {
            for pair in incrementalSlots { rowsByID[pair.id] = flattened.rows[pair.slot] }
            patchDisplayProjection(changedRowIDs: Set(incrementalSlots.map(\.id)))
        } else {
            recordHistoryScan("rowsByID rebuild")
            rowsByID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
            rebuildDisplayProjection()
        }
        topLevelIDsByNodeID = flattened.topLevelIDsByNodeID
        toolDetailIDByBlockID = flattened.toolDetailIDByBlockID
        // One commit point for the caches AND the document they describe, so a
        // position can never outlive the document it indexes.
        rowPositions = flattened.positions
        entryIndexByID = flattened.entryIndexByID
        appliedDocument = document
        renderingError = nil
        // Refresh only when the set of BOUND tool identities changed (2026-08-24).
        // This used to run on every apply, scheduling a second ungated geometry
        // mutation per 30Hz apply — a main-thread hop out of phase with the one
        // the scheduler had just coalesced, invalidating every tool row's
        // measurement. It cannot simply be dropped: a path that binds an
        // identity and applies a document WITHOUT runtime events (a restored
        // tile, and the tool-detail probe) has no other trigger.
        let boundIdentities = Set(toolDetailIDByBlockID.values)
        if boundIdentities != lastRefreshedToolIdentities {
            lastRefreshedToolIdentities = boundIdentities
            scheduleToolDetailRefresh()
        }

        // Fault injection used only by the deterministic negative witness. It
        // recreates the forbidden permanent-stack architecture directly: one
        // retained host for every semantic row, including all offscreen rows.
        if qaRetainHostForEverySemanticRow, qaPermanentlyRetainedHosts.isEmpty {
            qaPermanentlyRetainedHosts = rows.map { _ in
                let host = AgentBlockHostView(registry: registry, measurementCache: measurementCache)
                track(host)
                return host
            }
        }

        var changedTopLevelIDs = Set(changedNodeIDs.flatMap { topLevelIDsByNodeID[$0] ?? [] })
        // Entry revisions also advance when one child changes. Do not fan that
        // bookkeeping update out to every sibling; only a role change affects all
        // renderer families in the entry.
        if let incrementalSlots {
            // Only a rebuilt row can carry a new role: every other row is the
            // same value it was, by identity.
            for pair in incrementalSlots {
                guard let row = rowsByID[pair.id], let old = oldRowsByID[pair.id],
                      old.role != row.role else { continue }
                changedTopLevelIDs.insert(pair.id)
            }
        } else {
            recordHistoryScan("role-change scan")
            changedTopLevelIDs.formUnion(rows.compactMap { row in
                guard let old = oldRowsByID[row.id], old.role != row.role else { return nil }
                return row.id
            })
        }
        // A follower renders inside its run's leader, so a change to it is a
        // change to the leader's row; and a leader whose run changed must be
        // re-measured and re-presented though its own block did not move.
        for id in changedTopLevelIDs {
            if let leader = chipRunLeaderByFollower[id] { changedTopLevelIDs.insert(leader) }
        }
        changedTopLevelIDs.formUnion(regroupedChipRunLeaders)
        regroupedChipRunLeaders = []
        // `rowsByID` is keyed by exactly the applied row IDs, so membership in it
        // is the same test as membership in `rows.map(\.id)` and costs a walk of
        // the CHANGED set instead of the whole history.
        let survivingChanged = changedTopLevelIDs.filter { rowsByID[$0] != nil }
        lastInvalidatedTopLevelCount = survivingChanged.count
        var changedHeight = false
        if !survivingChanged.isEmpty {
            let width = transcriptLayout.columnWidth(forCollectionWidth: collectionView.bounds.width)
            for id in survivingChanged {
                let oldHeight = try oldRowsByID[id].map { try measuredHeight(for: $0, width: width) }
                measurementCache.invalidate(id: id)
                let newHeight = try rowsByID[id].map { try measuredHeight(for: $0, width: width) }
                if oldHeight == nil || newHeight == nil || abs(oldHeight! - newHeight!) > 0.5 {
                    changedHeight = true
                }
            }
        }

        if !didSeedArrivedDisplayIDs {
            didSeedArrivedDisplayIDs = true
            arrivedDisplayIDs = Set(displayIDs)
            if tailRowIsPresented { arrivedDisplayIDs.insert(tailThinkingIndicatorID) }
        }
        // The identity used to be a CONCATENATED array, so comparing it allocated
        // and walked the whole display sequence on every delta and the snapshot
        // itself was built whether or not it was applied. Comparing the display
        // list directly hits Array's shared-buffer fast path when the projection
        // was skipped, which is the common case for a content-only delta.
        let displayChanged = displayIdentityChanged()
        if displayChanged || appliedVersion == nil {
            // Snapshot identity is the DISPLAY sequence: folded member IDs are
            // absent; the guard above keeps content-only paragraph streams at
            // zero snapshot re-applies (S4.3).
            var snapshot = NSDiffableDataSourceSnapshot<Int, AgentNodeID>()
            snapshot.appendSections([0])
            snapshot.appendItems(displayIDs, toSection: 0)
            if tailRowIsPresented {
                snapshot.appendItems([tailThinkingIndicatorID], toSection: 0)
            }
            applyStructuralSnapshot(snapshot)
            recordAppliedDisplayIdentity()
        }
        // AppKit's snapshot reloadItems replaces NSCollectionViewItem instances.
        // For a content-only patch the snapshot is unchanged and is not re-applied;
        // visible stable-ID hosts update directly, while offscreen rows consume the
        // current row value when reuse materializes them later. A member
        // completing under a visible header updates the header's TEXT directly.
        try updateVisibleHosts(ids: survivingChanged)
        refreshVisibleClusterHeaders()
        if displayChanged {
            transcriptLayout.invalidateForStructureChange()
        } else if changedHeight {
            transcriptLayout.invalidate(changedIDs: survivingChanged)
        }
        appliedVersion = document.version
        layoutSubtreeIfNeeded()
        if let renderingError { throw UpdateError.renderer(renderingError) }
    }

    func updateRenderContext(_ context: AgentRenderContext) throws {
        // This was the one geometry-mutating path in the transcript with NO
        // anchor policy: it drops the whole measurement cache and re-measures
        // every row, so a theme or appearance change mid-read dropped the reader
        // wherever the raw scroll offset landed. Every other mutation
        // (`remeasureDisclosure`, `toggleCluster`, tail visibility) already
        // restores the anchor; this now agrees with them.
        var thrown: Error?
        let zoomMoves = renderContext.pageZoom != context.pageZoom
        let appearanceMoved = renderContext.appearance != context.appearance
        let tokensMoved = renderContext.tokens != context.tokens
        // WS5. A rung change while the reader is TAILING a live turn must keep
        // them tailing. The reader-anchor policy alone cannot: at a bigger rung
        // every row above the anchor grows, so holding the top row still pushes
        // the bottom of the document past the viewport and the live answer walks
        // off the screen — which is the "it jumped away mid-stream" failure.
        // So: pinned readers stick, everyone else keeps their anchor. A theme or
        // appearance change keeps the shipped anchor-only behaviour untouched.
        let stickToBottom = zoomMoves && scrollController.isNearBottom(in: scrollView)
        let apply: (@escaping () -> Void) -> Void = { [weak self] update in
            guard let self else { return }
            if stickToBottom {
                scrollController.apply(
                    in: scrollView,
                    idAtY: { [weak self] y in self?.transcriptID(at: y) },
                    yForID: { [weak self] id in self?.transcriptY(for: id) },
                    // A rung change is not a content arrival, so a live selection
                    // must not suppress the stick the way a streaming delta does.
                    isSelecting: { false },
                    update: update
                )
            } else {
                scrollController.applyPreservingReaderAnchor(
                    in: scrollView,
                    idAtY: { [weak self] y in self?.transcriptID(at: y) },
                    yForID: { [weak self] id in self?.transcriptY(for: id) },
                    update: update
                )
            }
        }
        apply({ [weak self] in
                guard let self else { return }
                let zoomMoved = zoomMoves
                renderContext = contextWithDisclosureState(context)
                // WS5: the layout's geometry and the measurement identity both
                // read the rung, so both are updated INSIDE the anchored
                // transaction — the anchor restore below reads the re-measured
                // geometry immediately after this closure returns.
                transcriptLayout.pageZoom = context.pageZoom
                if zoomMoved {
                    qaPageZoomTransitionCount += 1
                    applyPageZoomToOwnChrome(context.pageZoom)
                }
                // WS5. A rung change does NOT drop the cache. The rung is part
                // of the measurement key (`AgentContentSizePolicy.scaleBucket`),
                // so a 150% row can never read a 100% height, and returning to a
                // rung the reader has already visited costs no measurement at
                // all. Dropping it here would make that key dead code — and a
                // dead key is exactly how the shipped default `.standard` bucket
                // stayed invisible.
                //
                // Every OTHER context change still drops it, unchanged: the key
                // carries `appearance`, but the shipped behaviour on a theme flip
                // is a full re-measure and this ticket is not the one to change it.
                let contextMovedBeyondZoom =
                    appearanceMoved || tokensMoved || !zoomMoved
                if contextMovedBeyondZoom { measurementCache.removeAll() }
                transcriptLayout.invalidateForStructureChange()
                do { try updateVisibleHosts(ids: Set(rowsByID.keys)) }
                catch { thrown = error }
                refreshVisibleTurnCards(force: true)
                // The anchor restore reads `transcriptY(for:)` immediately after
                // this closure; the re-measured geometry has to be current for
                // that to be a position rather than a guess.
                layoutSubtreeIfNeeded()
        })
        if let thrown { throw thrown }
    }

    /// Binds host-local tool detail to the managed agent identity. This is
    /// deliberately separate from semantic entries so the agent ID never enters
    /// Codable transcript state.
    func setFallbackToolPresentation(_ provider: ((AgentBlock) -> AgentBlock?)?) {
        fallbackToolPresentation = provider
    }

    func refreshFallbackToolPresentation() { refreshToolDetailPresentation() }

    func bindToolDetailAgent(_ agentID: AgentID?) {
        toolDetailAgentID = agentID
        // The tail gyro rides this agent's own point on the shared cycle, the same
        // point its sidebar row uses. Two tiles side by side then read as two
        // agents working rather than one animation shown twice.
        if let agentID {
            tailThinkingIndicator.setPhaseOffset(
                DualPlaneGyroTiltedThinkingIndicatorView.phaseOffset(for: agentID.rawValue))
        }
        activeRuntimeScope = nil
        runtimeIdentities.removeAll()
        pendingRuntimeObservations.removeAll()
        pendingEndDetails.removeAll()
        runtimeTitles.removeAll()
    }

    /// The selected production thinking indicator is transcript-owned, not part
    /// of the compact status row. It is a tail decoration so the status/composer
    /// region retains its measured height and accessibility children.
    /// One call per turn boundary from the tile. Distinct from the indicator,
    /// which is a presentation detail of the same turn.
    func setTurnInFlight(_ inFlight: Bool) {
        guard turnIsInFlight != inFlight else { return }
        turnIsInFlight = inFlight
        applyTailVisibilityWithScrollPreservation()
    }

    var qaTurnIsInFlightForChecks: Bool { turnIsInFlight }

    func setThinkingIndicatorVisible(_ visible: Bool) {
        // The tail reads Reduce Motion from the transcript's one source (the
        // system setting, injectable for witnesses), as the drawn tail does.
        tailThinkingIndicator.setReducedMotion(AgentTranscriptMotion.prefersReducedMotion())
        let wasSettled = tailIsSettled
        tailIsSettled = false
        guard tailThinkingIndicatorIsVisible != visible else {
            if visible, wasSettled {
                // Settled -> working reuses the existing tail row: wake the gyro.
                tailThinkingIndicator.isHidden = false
                if !isTurnCards { tailThinkingIndicator.startAnimating() }
            }
            refreshVisibleTurnCards()
            return
        }
        tailThinkingIndicatorIsVisible = visible
        tailThinkingIndicator.isHidden = !visible
        tailStatusLabel.isHidden = !visible
        if visible {
            // Turn cards never install the gyro; animating it would run a
            // display link for a view no one can see.
            if !isTurnCards { tailThinkingIndicator.startAnimating() }
        } else {
            tailThinkingIndicator.stopAnimating()
            tailStatusLabel.stringValue = ""
        }
        applyTailVisibilityWithScrollPreservation()
    }

    /// `.plans/45` S6 (Dylan's design 3) — the settled turn's "Worked for Ns":
    /// the tail row stays, the gyro stops and hides, the words remain. Cleared
    /// by the next `setThinkingIndicatorVisible` call in either direction.
    func setSettledTailStatus(_ text: String) {
        tailIsSettled = true
        tailThinkingIndicator.stopAnimating()
        tailThinkingIndicator.isHidden = true
        tailStatusLabel.isHidden = false
        tailStatusLabel.stringValue = text
        tailStatusLabel.toolTip = text
        if !tailThinkingIndicatorIsVisible {
            tailThinkingIndicatorIsVisible = true
            applyTailVisibilityWithScrollPreservation()
        }
        refreshVisibleTurnCards()
    }

    var qaTailIsSettled: Bool { tailIsSettled }
    var qaTailThrobberPhaseOffset: CGFloat { tailThinkingIndicator.qaPhaseOffset }
    /// The phase the tail gyro's INSTALLED animation presents at `time`, or nil
    /// when it is not animating.
    func qaTailThrobberPresentedPhase(at time: CFTimeInterval) -> CGFloat? {
        tailThinkingIndicator.qaPresentedPhase(at: time)
    }

    /// Re-drives the words beside the gyro without touching the snapshot: the
    /// elapsed tick calls this once a second, and rebuilding the collection item
    /// at that rate would fight scrolling and text selection.
    func setThinkingStatusText(_ text: String?) {
        let resolved = text ?? ""
        if isTurnCards, liveStatusText != resolved {
            liveStatusText = resolved
            refreshVisibleTurnCards()
        }
        guard tailStatusLabel.stringValue != resolved else { return }
        tailStatusLabel.stringValue = resolved
        tailStatusLabel.toolTip = resolved.isEmpty ? nil : resolved
    }

    /// Text colour only — the label paints no layer, so this view stays off the
    /// TokenThemed census while still following the appearance.
    func applyTailStatusTokens() {
        tailStatusLabel.font = .token(.caption)
        tailStatusLabel.textColor = TextToken.textSecondary.color.nsColor(for: effectiveTokenTheme)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTailStatusTokens()
    }

    // QA seams for the tail status.
    var qaTailStatusText: String { tailStatusLabel.stringValue }
    var qaTailStatusIsVisible: Bool { !tailStatusLabel.isHidden }

    private func applyTailVisibilityWithScrollPreservation() {
        guard dataSource != nil else { return }
        scrollController.apply(
            in: scrollView,
            idAtY: { [weak self] y in self?.transcriptID(at: y) },
            yForID: { [weak self] id in self?.transcriptY(for: id) },
            isSelecting: { [weak self] in self?.hasActiveTextSelection() ?? false },
            update: { [weak self] in
                guard let self else { return }
                // The streaming flag is a fold input: the last turn's settled
                // run folds only when the turn does (S4.3).
                rebuildDisplayProjection()
                // Same identity guard `applyUnscrolled` uses (the tail's own id
                // is part of the identity here, since its presence changes the
                // item list). Re-applying an unchanged snapshot on every
                // indicator flip was a full re-prepare and a visible cut.
                guard displayIdentityChanged() else {
                    layoutSubtreeIfNeeded()
                    return
                }
                var snapshot = NSDiffableDataSourceSnapshot<Int, AgentNodeID>()
                snapshot.appendSections([0])
                snapshot.appendItems(displayIDs, toSection: 0)
                if tailRowIsPresented {
                    snapshot.appendItems([tailThinkingIndicatorID], toSection: 0)
                }
                applyStructuralSnapshot(snapshot)
                recordAppliedDisplayIdentity()
                transcriptLayout.invalidateForStructureChange()
                layoutSubtreeIfNeeded()
            }
        )
        jumpToLatestButton.isHidden = !scrollController.showsJumpToLatest
        refreshVisibleClusterHeaders()
    }

    var qaThinkingIndicatorVisible: Bool { tailThinkingIndicatorIsVisible && !tailThinkingIndicator.isHidden }
    var qaThinkingIndicatorAnimating: Bool {
        qaThinkingIndicatorVisible && tailThinkingIndicator.qaActiveAnimationCount > 0
    }
    var qaTailIsVirtualDocumentRow: Bool {
        tailRowIsPresented &&
            collectionView.item(at: IndexPath(item: displayItems.count, section: 0)) is AgentTranscriptTailItem
    }
    var qaTranscriptDocumentHeight: CGFloat {
        layoutSubtreeIfNeeded()
        return transcriptLayout.collectionViewContentSize.height
    }
    var qaUserRowIndexesForChecks: [Int] {
        rows.enumerated().filter { $0.element.role == .user }.map(\.offset)
    }
    var qaPendingRuntimeObservationCount: Int {
        pendingRuntimeObservations.values.reduce(0) { $0 + $1.count }
    }
    var qaThinkingIndicatorFrame: NSRect {
        guard tailThinkingIndicator.superview != nil else { return .zero }
        return tailThinkingIndicator.convert(tailThinkingIndicator.bounds, to: self)
    }

    private func contextWithDisclosureState(_ context: AgentRenderContext) -> AgentRenderContext {
        var context = context
        context.toolClockScope = toolClockScope
        context.actions = disclosureStateStore.renderActions(
            for: disclosureOwnerID,
            perform: context.actions.perform,
            invalidatePresentation: { [weak self] id in
                self?.remeasureDisclosure(id: id)
            }
        )
        return context
    }

    private func measuredHeight(for row: Row, width: CGFloat) throws -> CGFloat {
        switch row.content {
        case let .block(block):
            do {
                let presented = presentedToolBlock(block)
                let renderer = try registry.renderer(for: presented.kind, entryRole: row.role)
                return measurementCache.height(
                    for: presented,
                    width: width,
                    context: renderContext,
                    entryRole: row.role,
                    contentSizePolicy: pageZoomSizePolicy,
                    renderer: renderer
                )
            } catch {
                throw UpdateError.renderer(error)
            }
        case let .completedReasoning(entry):
            return CompletedReasoningDisclosureView.measuredHeight(
                for: entry,
                authoritativeDuration: reasoningDuration(for: entry),
                width: width,
                context: renderContext,
                registry: registry
            )
        }
    }

    private func updateVisibleHosts(ids: Set<AgentNodeID>) throws {
        for case let item as AgentTranscriptCollectionItem in collectionView.visibleItems() {
            guard let id = item.hostView?.representedID ?? item.reasoningDisclosureView?.presentation?.entryID,
                  ids.contains(id), let row = rowsByID[id] else { continue }
            do {
                switch row.content {
                case let .block(block):
                    let host = item.installHost(registry: registry, cache: measurementCache)
                    try host.apply(block: presentedToolBlock(block), entryRole: row.role, context: renderContext)
                case let .completedReasoning(entry):
                    let disclosure = item.installCompletedReasoningDisclosure()
                    disclosure.apply(
                        entry: entry,
                        authoritativeDuration: reasoningDuration(for: entry),
                        context: renderContext,
                        registry: registry
                    )
                }
            } catch {
                throw UpdateError.renderer(error)
            }
        }
    }

    private func remeasureDisclosure(id: AgentNodeID) {
        // Renderer callbacks carry the toggled block ID. A tool/command inside
        // a reasoning disclosure is not itself a collection item; route it back
        // through the flattened ownership map so the outer entry is remeasured.
        let topLevelIDs = topLevelIDsByNodeID[id] ?? []
        let affectedIDs = Set(topLevelIDs.filter { rowsByID[$0] != nil })
        guard !affectedIDs.isEmpty else { return }
        // The host clears its cached height only after this callback returns.
        for affectedID in affectedIDs { measurementCache.invalidate(id: affectedID) }
        scrollController.applyPreservingReaderAnchor(
            in: scrollView,
            idAtY: { [weak self] y in self?.transcriptID(at: y) },
            yForID: { [weak self] id in self?.transcriptY(for: id) },
            update: { [weak self] in
                guard let self else { return }
                transcriptLayout.invalidate(changedIDs: affectedIDs)
                // A retained cell takes its new frame from our layout pass.
                needsLayout = true
                layoutSubtreeIfNeeded()
            }
        )
        jumpToLatestButton.isHidden = !scrollController.showsJumpToLatest
    }

    /// QA: layout passes this transcript has been put through. The profile of a
    /// real zoom names this method directly (~960 samples), so the tile body owns
    /// a real share of the traversal, not just AppKit's recursion around it.
    private(set) var qaLayoutPassCount = 0
    /// Every list's layout passes, read per frame by the motion benchmark.
    static private(set) var qaTotalLayoutPasses = 0

    override func layout() {
        qaLayoutPassCount += 1
        Self.qaTotalLayoutPasses += 1
        super.layout()
        let clipSize = scrollView.contentView.bounds.size
        if abs(collectionView.frame.width - clipSize.width) > 0.5 {
            collectionView.setFrameSize(NSSize(
                width: clipSize.width, height: max(collectionView.frame.height, clipSize.height)
            ))
            transcriptLayout.invalidateForStructureChange()
        }
        // Materialize visible items in THIS pass: a live window's display cycle
        // does it on its own, but offscreen renders (baselines, Component Lab)
        // never run one — a document applied while the tile was still zero-sized
        // snapshots as an applied-but-EMPTY collection (P5.5 removal finding:
        // rows and layout attributes existed, live hosts were zero).
        collectionView.layoutSubtreeIfNeeded()
        // A structural update goes through the diffable source's ANIMATED apply
        // (zero duration, so unchanged cells are retained), and AppKit creates
        // the inserted items only in a display cycle. Offscreen nothing runs one,
        // so a delegated child's first rows stayed itemless: laid out at real
        // frames, drawn as nothing (`--agent-message-card-check`). Ask for the
        // visible items explicitly; a live window already has them.
        collectionView.prepareContent(in: collectionView.visibleRect)
        // And drive the layout's own prepare pass: offscreen, AppKit neither
        // re-prepares an invalidated layout nor repositions materialized items —
        // both only happen in a live display cycle — so a probe re-hosted at a
        // new width otherwise snapshots 560pt-wide rows spilling out of a 320pt
        // tile. Both calls are idempotent in a live window (the width bucket and
        // the frames already match).
        transcriptLayout.prepare()
        for indexPath in collectionView.indexPathsForVisibleItems() {
            guard let item = collectionView.item(at: indexPath),
                  let attributes = transcriptLayout.layoutAttributesForItem(at: indexPath),
                  item.view.frame != attributes.frame else { continue }
            item.view.frame = attributes.frame
        }

        // `.plans/45` T3. Turn chrome is rebuilt only when something that can
        // MOVE a rule changed — the boundary set or the width. Rebuilding a
        // CGPath on every display cycle would be work proportional to content
        // repeated per display cycle, which is `performance.md`'s whole thesis.
        // It must run AFTER `transcriptLayout.prepare()` above: the rules are
        // positioned from PREPARED attributes, and reading them before the
        // prepare pass returns nothing, so the path came out empty.
        var hasher = Hasher()
        hasher.combine(rowEntryBoundarySignature)
        hasher.combine(Int(collectionView.bounds.width.rounded()))
        let signature = hasher.finalize()
        if signature != preparedTurnChromeSignature {
            preparedTurnChromeSignature = signature
            refreshTurnChrome()
        }

        // NSCollectionView's custom layout reports the scrollable content height,
        // but the document view still needs that height in AppKit's clip
        // coordinates. Keeping it at the viewport height makes offscreen layout
        // attributes unreachable even though they exist.
        collectionView.layoutSubtreeIfNeeded()
        let contentHeight = max(clipSize.height, transcriptLayout.collectionViewContentSize.height)
        if abs(collectionView.frame.height - contentHeight) > 0.5 {
            collectionView.setFrameSize(NSSize(width: clipSize.width, height: contentHeight))
        }
        updateLiveStatusVisibility()
    }

    /// Binds a transcript entry to its immutable host-local provider identity.
    /// A conflicting lifecycle rebind is rejected; preserving the original
    /// binding keeps already-rendered and cached identity from being rewritten.
    @discardableResult
    func bindToolDetailIdentity(_ identity: AgentToolDetailKey, to entryID: AgentNodeID) -> Bool {
        if let toolDetailAgentID,
           identity.scope.agentID != toolDetailAgentID.rawValue.uuidString {
            return false
        }
        guard let existing = toolDetailIdentityByEntryID[entryID] else {
            toolDetailIdentityByEntryID[entryID] = identity
            return true
        }
        return existing == identity
    }

    /// The restricted lifecycle pass: examine only the entries a content-only
    /// patch could have touched, and patch the cache instead of rebuilding it.
    ///
    /// Returns false when anything cannot be verified against the cached indexes,
    /// in which case the caller pays the full pass. Every guard here is allowed to
    /// be conservative: declining costs one walk and nothing else.
    private func prepareToolDetailLifecycleIncrementally(
        document: AgentDocument,
        updatedNodeIDs: [AgentNodeID]
    ) -> Bool {
        // The indexes read here describe the APPLIED document, which is the right
        // frame: the ids being mapped are the ones the patch names in it.
        var candidateEntryIDs: Set<AgentNodeID> = []
        for id in updatedNodeIDs {
            if toolDetailEntryLifecycleByID[id] != nil {
                candidateEntryIDs.insert(id)
                continue
            }
            guard let owningRowIDs = topLevelIDsByNodeID[id], !owningRowIDs.isEmpty else {
                return false
            }
            for rowID in owningRowIDs {
                guard let entryID = rowPositions[rowID]?.entryID else { return false }
                candidateEntryIDs.insert(entryID)
            }
        }
        var invalidatedEntryIDs: Set<AgentNodeID> = []
        var removedBlockIDsByEntry: [AgentNodeID: Set<AgentNodeID>] = [:]
        var replacements: [AgentNodeID: AgentEntry] = [:]
        for entryID in candidateEntryIDs {
            guard let oldEntry = toolDetailEntryLifecycleByID[entryID],
                  let entryIndex = entryIndexByID[entryID],
                  document.entries.indices.contains(entryIndex)
            else { return false }
            let newEntry = document.entries[entryIndex]
            guard newEntry.id == entryID else { return false }
            replacements[entryID] = newEntry
            guard oldEntry.role == newEntry.role,
                  oldEntry.provenance == newEntry.provenance else {
                invalidatedEntryIDs.insert(entryID)
                continue
            }
            let oldBlockIDs = toolDetailBlockIDs(in: oldEntry)
            let newBlockIDs = toolDetailBlockIDs(in: newEntry)
            let removedBlockIDs = oldBlockIDs.subtracting(newBlockIDs)
            guard !removedBlockIDs.isEmpty else { continue }
            let removedToolBlockIDs = toolBlockIDs(in: oldEntry).subtracting(toolBlockIDs(in: newEntry))
            if !removedToolBlockIDs.isEmpty || oldBlockIDs.isDisjoint(with: newBlockIDs) {
                invalidatedEntryIDs.insert(entryID)
            } else {
                removedBlockIDsByEntry[entryID] = removedBlockIDs
            }
        }
        if !invalidatedEntryIDs.isEmpty {
            purgeToolDetailState(for: invalidatedEntryIDs)
        }
        for (entryID, blockIDs) in removedBlockIDsByEntry where !invalidatedEntryIDs.contains(entryID) {
            purgeToolDetailBlockState(for: blockIDs)
        }
        for (entryID, entry) in replacements {
            toolDetailEntryLifecycleByID[entryID] = entry
        }
        return true
    }

    /// `updatedNodeIDs` is the patch's changed set when the patch is
    /// content-only, and nil otherwise. Nil is the full O(entries) pass and is
    /// always correct; the restricted path below refuses anything it cannot
    /// verify and falls back to it.
    private func prepareToolDetailLifecycle(
        for document: AgentDocument,
        updatedNodeIDs: [AgentNodeID]? = nil
    ) {
        if let updatedNodeIDs,
           !toolDetailEntryLifecycleByID.isEmpty,
           !document.entries.isEmpty,
           toolDetailEntryLifecycleByID.count == document.entries.count,
           prepareToolDetailLifecycleIncrementally(
               document: document, updatedNodeIDs: updatedNodeIDs) {
            return
        }
        recordHistoryScan("tool-detail lifecycle")
        let incoming = Dictionary(uniqueKeysWithValues: document.entries.map { ($0.id, $0) })
        var invalidatedEntryIDs = Set(toolDetailEntryLifecycleByID.keys).subtracting(incoming.keys)
        var removedBlockIDsByEntry: [AgentNodeID: Set<AgentNodeID>] = [:]
        for (id, oldEntry) in toolDetailEntryLifecycleByID {
            guard let newEntry = incoming[id] else { continue }
            guard oldEntry.role == newEntry.role,
                  oldEntry.provenance == newEntry.provenance else {
                invalidatedEntryIDs.insert(id)
                continue
            }
            let oldBlockIDs = toolDetailBlockIDs(in: oldEntry)
            let newBlockIDs = toolDetailBlockIDs(in: newEntry)
            let removedBlockIDs = oldBlockIDs.subtracting(newBlockIDs)
            guard !removedBlockIDs.isEmpty else { continue }
            // A removed/replaced tool block invalidates the owning entry even
            // when a paragraph or another sibling survives. The provider
            // identity is entry-scoped, so a selective child purge would let
            // that identity/cache/runtime binding reach the replacement tool.
            let removedToolBlockIDs = toolBlockIDs(in: oldEntry).subtracting(toolBlockIDs(in: newEntry))
            if !removedToolBlockIDs.isEmpty || oldBlockIDs.isDisjoint(with: newBlockIDs) {
                invalidatedEntryIDs.insert(id)
            } else {
                // Non-tool sibling removal has no provider identity of its own;
                // retain the entry binding while clearing its local disclosure.
                removedBlockIDsByEntry[id] = removedBlockIDs
            }
        }
        if !invalidatedEntryIDs.isEmpty {
            purgeToolDetailState(for: invalidatedEntryIDs)
        }
        for (entryID, blockIDs) in removedBlockIDsByEntry where !invalidatedEntryIDs.contains(entryID) {
            purgeToolDetailBlockState(for: blockIDs)
        }
        if incoming.isEmpty {
            runtimeIdentities.removeAll()
            pendingRuntimeObservations.removeAll()
            pendingEndDetails.removeAll()
            runtimeTitles.removeAll()
            activeRuntimeScope = nil
        }
        toolDetailEntryLifecycleByID = incoming
    }

    private func toolDetailBlockIDs(in entry: AgentEntry) -> Set<AgentNodeID> {
        var ids = Set<AgentNodeID>()
        var pendingBlocks = entry.blocks
        while let block = pendingBlocks.popLast() {
            ids.insert(block.id)
            pendingBlocks.append(contentsOf: block.children)
        }
        return ids
    }

    private func toolBlockIDs(in entry: AgentEntry) -> Set<AgentNodeID> {
        var ids = Set<AgentNodeID>()
        var pendingBlocks = entry.blocks
        while let block = pendingBlocks.popLast() {
            switch block.payload {
            case .toolCall, .diff: ids.insert(block.id)
            default: break
            }
            pendingBlocks.append(contentsOf: block.children)
        }
        return ids
    }

    private func purgeToolDetailState(for entryIDs: Set<AgentNodeID>) {
        guard !entryIDs.isEmpty else { return }
        var identities = Set<AgentToolDetailKey>()
        var blockIDs = Set<AgentNodeID>()
        for entryID in entryIDs {
            if let identity = toolDetailIdentityByEntryID.removeValue(forKey: entryID) {
                identities.insert(identity)
            }
            guard let entry = toolDetailEntryLifecycleByID[entryID] else { continue }
            var pendingBlocks = entry.blocks
            var entryBlockIDs = Set<AgentNodeID>()
            while let block = pendingBlocks.popLast() {
                entryBlockIDs.insert(block.id)
                pendingBlocks.append(contentsOf: block.children)
                if let identity = toolDetailIDByBlockID[block.id] {
                    identities.insert(identity)
                }
            }
            blockIDs.formUnion(entryBlockIDs)
            // This method is reached only for removal or an identity-changing
            // replacement. Content updates with the same entry/block IDs never
            // arrive here, so purge the complete old disclosure subtree for all
            // roles, including reasoning, before any ID can be reused.
            disclosureStateStore.removeSubtree(
                for: disclosureOwnerID,
                rootID: entryID,
                descendantIDs: entryBlockIDs
            )
        }
        for blockID in blockIDs {
            toolDetailIDByBlockID.removeValue(forKey: blockID)
        }
        removeToolDetailIdentities(identities)
    }

    private func purgeToolDetailBlockState(for blockIDs: Set<AgentNodeID>) {
        guard !blockIDs.isEmpty else { return }
        for blockID in blockIDs {
            disclosureStateStore.removeState(for: ToolDisclosureKey(
                agentID: disclosureOwnerID,
                blockID: blockID
            ))
            // The owning entry identity still survives this selective diff, so
            // retain its provider record/cache for any surviving sibling block.
            toolDetailIDByBlockID.removeValue(forKey: blockID)
        }
    }

    private func removeToolDetailIdentities(_ identities: Set<AgentToolDetailKey>) {
        for identity in identities {
            toolDetailsByID.removeValue(forKey: identity)
            runtimeIdentities.remove(identity)
        }
    }

    /// The provider tool-detail identity an entry's blocks inherit. Factored out of
    /// `flatten` so the incremental path computes it from the same rules verbatim —
    /// a second copy here is exactly how the two paths would drift apart, which the
    /// equivalence oracle in `--transcript-delta-index-oracle-check` would then
    /// have to catch after the fact.
    private func toolDetailKey(for entry: AgentEntry) -> AgentToolDetailKey? {
        guard case let .providerItem(provider, itemID?) = entry.provenance,
              let itemID = AgentToolDetailID(itemID),
              let candidate = toolDetailIdentityByEntryID[entry.id],
              candidate.providerItemID == itemID,
              (toolDetailAgentID == nil || candidate.scope.agentID == toolDetailAgentID?.rawValue.uuidString),
              candidate.scope.provider == provider
        else { return nil }
        return candidate
    }

    // MARK: - Turn chrome (`.plans/45` T3)

    /// A turn is a user prompt AND the reply it produced — not one entry.
    ///
    /// The first cut treated every entry change as a boundary, which put a rule
    /// between a prompt and its own answer: the transcript grew a horizontal line
    /// after every single message and read as a list of unrelated cards. Caught
    /// by looking at the rendered tour, not by any assertion, because "the gaps
    /// differ" was true of the wrong answer too.
    ///
    /// Consecutive assistant/reasoning entries inside one turn stay at the
    /// ordinary inter-block gap.
    /// Corrected 2026-08-24 (`.plans/45` S4.0): the previous-role clause
    /// suppressed the boundary between two CONSECUTIVE user prompts (queued
    /// sends). The entryID inequality already keeps one prompt's own blocks
    /// together, so a user entry that is not the first row always starts a
    /// turn.
    static func startsTurn(_ rows: [Row], at index: Int) -> Bool {
        guard index > 0, rows.indices.contains(index), rows.indices.contains(index - 1)
        else { return false }
        guard rows[index].entryID != rows[index - 1].entryID else { return false }
        return rows[index].role == .user
    }

    /// Records each entry's `createdAt`. The transcript renders NOTHING for a nil
    /// — `AgentSupervisor.replayCap` bounds a rebuilt tile to the last 500 events
    /// and every transcript persisted before T1 has none, so inventing one would
    /// put a false timestamp on real history.
    private func captureTurnTimes(
        from document: AgentDocument,
        updatedNodeIDs: [AgentNodeID]? = nil
    ) {
        // A content-only patch cannot add, remove or reorder an entry, so the only
        // way these maps can go stale is an updated entry whose `createdAt` moved.
        // Checking that costs the changed set; rebuilding both maps cost the whole
        // history on every delta.
        if let updatedNodeIDs,
           !document.entries.isEmpty,
           entryDatesByID.count == document.entries.count {
            var stale = false
            for id in updatedNodeIDs {
                guard entryDatesByID.index(forKey: id) != nil else { continue }
                guard let index = entryIndexByID[id],
                      document.entries.indices.contains(index),
                      document.entries[index].id == id,
                      document.entries[index].createdAt == (entryDatesByID[id] ?? nil),
                      // `finishedAt` is stamped by `finishEntry`, which reports the
                      // entry in the changed set — so this is exactly where a turn
                      // gaining its end must invalidate the cache. Omitting it
                      // leaves every turn reading time-to-first-token forever.
                      document.entries[index].durationEnd == (entryEndDatesByID[id] ?? nil),
                      document.entries[index].turnTiming == entryTurnTimingsByID[id]
                else { stale = true; break }
            }
            if !stale { return }
        }
        entryDatesByID = Dictionary(
            uniqueKeysWithValues: document.entries.map { ($0.id, $0.createdAt) })
        entryEndDatesByID = Dictionary(
            uniqueKeysWithValues: document.entries.map { ($0.id, $0.durationEnd) })
        entryTurnTimingsByID = Dictionary(uniqueKeysWithValues: document.entries.compactMap { entry in
            entry.turnTiming.map { (entry.id, $0) }
        })
        // `.plans/45` S6 — a reasoning span ends when the NEXT entry begins.
        // Derived from the document alone; an entry with no dated successor
        // gets nil, never a fabricated duration.
        nextEntryDateByEntryID.removeAll(keepingCapacity: true)
        var nextDate: Date?
        for entry in document.entries.reversed() {
            if let nextDate { nextEntryDateByEntryID[entry.id] = nextDate }
            if let createdAt = entry.createdAt { nextDate = createdAt }
        }
    }

    /// `.plans/45` S6 (C5b) — "Thought for Ns". The injected closure stays
    /// authoritative when it answers; otherwise the span is the reasoning
    /// entry's createdAt to the next entry's createdAt, both provider-backed
    /// (T1 supply). Missing either side renders the bare title — the
    /// transcript never invents a timestamp.
    private func reasoningDuration(for entry: AgentEntry) -> TimeInterval? {
        if let authoritative = authoritativeReasoningDuration(entry) { return authoritative }
        guard let start = entry.createdAt,
              let next = nextEntryDateByEntryID[entry.id] else { return nil }
        let interval = next.timeIntervalSince(start)
        // Providers that deliver a whole reasoning item in one frame stamp the
        // reasoning entry and the next entry within the same instant, so the
        // span is real but useless — and "Thought for 0s" reads as a bug.
        return interval >= 1 ? interval : nil
    }

    private func configureTurnChrome() {
        collectionView.wantsLayer = true
        turnSeparatorLayer.fillColor = nil
        turnSeparatorLayer.actions = ["path": NSNull(), "fillColor": NSNull(), "frame": NSNull()]
        hoverTimeLayer.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull()]
        hoverTimeLayer.opacity = 0
        hoverTimeLayer.contentsScale = window?.backingScaleFactor ?? 2
        collectionView.layer?.addSublayer(turnSeparatorLayer)
        collectionView.layer?.addSublayer(hoverTimeLayer)
    }

    /// Rebuilds the separator path from the layout's PREPARED attributes, so the
    /// rule sits in the gap the layout actually left rather than in the gap the
    /// spacing rule intended.
    func refreshTurnChrome() {
        // Two different sets, deliberately. A RULE is drawn between turns, so the
        // first turn has none — there is nothing above it to separate from. But
        // the first turn is still a turn, and hovering it must reveal its time
        // like any other, so the hover anchors include row 0.
        var boundaries: [(row: Int, entryID: AgentNodeID)] = []
        for index in displayItems.indices where displayStartsTurn(at: index) {
            if case let .row(semanticIndex) = displayItems[index] {
                boundaries.append((index, rows[semanticIndex].entryID))
            } else if isTurnCards, let entryID = displayEntryID(at: index) {
                boundaries.append((index, entryID))
            }
        }
        var starts = boundaries
        if let firstEntryID = displayEntryID(at: 0) { starts.insert((0, firstEntryID), at: 0) }
        // A turn card prints its own time beside the Ask; the hover reveal is
        // the row grammar's answer to the same question.
        if isTurnCards { starts = [] }
        turnStartRowsByEntry = starts.map {
            ($0.row, $0.entryID, entryDatesByID[$0.entryID] ?? nil)
        }
        turnStartIndexByEntry = Dictionary(
            turnStartRowsByEntry.enumerated().map { ($0.element.entryID, $0.offset) },
            uniquingKeysWith: { first, _ in first })

        let path = CGMutablePath()
        let inset = transcriptLayout.contentInsets.left
        let width = max(0, collectionView.bounds.width - inset * 2)
        let thickness = max(CGFloat(LineWidth.hairline), 1.0 / (window?.backingScaleFactor ?? 2))
        for boundary in boundaries {
            guard let frame = transcriptLayout.layoutAttributesForItem(
                at: IndexPath(item: boundary.row, section: 0))?.frame else { continue }
            if isTurnCards {
                let gap = AgentTurnCardMetrics.scaled(AgentTurnCardMetrics.turnGap, renderContext.pageZoom)
                let y = frame.minY - gap / 2
                path.addRect(CGRect(x: frame.minX, y: y, width: frame.width, height: thickness))
                continue
            }
            let y = frame.minY - AgentTranscriptLayout.interTurnSpacing / 2
            path.addRect(CGRect(x: inset, y: y, width: width, height: thickness))
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        turnSeparatorLayer.frame = collectionView.bounds
        turnSeparatorLayer.path = path
        turnSeparatorLayer.fillColor = AgentLineRole.decorativeHairline.color
            .cgColor(for: renderContext.appearance)
        CATransaction.commit()
        updateHoverTimeLayer()
    }

    private func updateHoverTimeLayer() {
        guard let hoveredTurnEntryID,
              let turnIndex = turnStartIndexByEntry[hoveredTurnEntryID],
              turnStartRowsByEntry.indices.contains(turnIndex),
              case let turn = turnStartRowsByEntry[turnIndex],
              let date = turn.date,
              let frame = transcriptLayout.layoutAttributesForItem(
                  at: IndexPath(item: turn.row, section: 0))?.frame
        else {
            setHoverTime(opacity: 0)
            return
        }
        hoverTimeLayer.string = NSAttributedString(
            string: Self.hoverTimeFormatter.string(from: date),
            attributes: [
                .font: NSFont.token(.caption, zoom: renderContext.pageZoom),
                .foregroundColor: renderContext.tokens.secondaryText.color
                    .nsColor(for: renderContext.appearance),
            ])
        let size = hoverTimeLayer.preferredFrameSize()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Treat the time as a quiet eyebrow for the turn. The user surface now
        // owns a full-height authorship rule at `frame.minX`; leaving the time
        // in the old left-gutter position put that rule (and the item view that
        // owns it) directly over the label. The inter-turn air already belongs
        // to this boundary, so place the overlay there and align it with the
        // user prose just beyond the rule. It still never participates in text
        // layout or reflows a line.
        hoverTimeLayer.frame = CGRect(
            x: frame.minX + UserPromptView.leadingInset(zoom: renderContext.pageZoom),
            y: max(0, frame.minY - size.height),
            width: size.width,
            height: size.height)
        CATransaction.commit()
        setHoverTime(opacity: 1)
    }

    /// Motion is "short and purposeful, and disabled by Reduce Motion"
    /// (`_DESIGN.md` §11). With that setting on the time still appears — it just
    /// does not fade.
    private func setHoverTime(opacity: Float) {
        guard hoverTimeLayer.opacity != opacity else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hoverTimeLayer.opacity = opacity
            CATransaction.commit()
        } else {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = hoverTimeLayer.opacity
            fade.toValue = opacity
            fade.duration = 0.12
            hoverTimeLayer.opacity = opacity
            hoverTimeLayer.add(fade, forKey: "opacity")
        }
    }

    private static let hoverTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let transcriptTrackingArea { removeTrackingArea(transcriptTrackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        transcriptTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        applyHover(at: collectionView.convert(event.locationInWindow, from: nil))
    }

    private func applyHover(at point: NSPoint) {
        // Nothing here forces a layout pass: the row is found from already
        // prepared attributes, and only a layer's position and opacity change.
        var hovered: AgentNodeID?
        for turn in turnStartRowsByEntry {
            guard let frame = transcriptLayout.layoutAttributesForItem(
                at: IndexPath(item: turn.row, section: 0))?.frame else { continue }
            if point.y >= frame.minY - AgentTranscriptLayout.interTurnSpacing,
               point.y <= frame.maxY {
                hovered = turn.entryID
                break
            }
        }
        guard hovered != hoveredTurnEntryID else { return }
        hoveredTurnEntryID = hovered
        updateHoverTimeLayer()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        guard hoveredTurnEntryID != nil else { return }
        hoveredTurnEntryID = nil
        updateHoverTimeLayer()
    }

    /// QA: the turn rules currently painted, and the hover time's visibility.
    var qaTurnSeparatorCountForChecks: Int {
        guard let path = turnSeparatorLayer.path else { return 0 }
        var count = 0
        path.applyWithBlock { element in
            if element.pointee.type == .moveToPoint { count += 1 }
        }
        return count
    }

    var qaHoverTimeVisibleForChecks: Bool { hoverTimeLayer.opacity > 0 }

    var qaHoverTimeFrameForChecks: CGRect { hoverTimeLayer.frame }

    /// Corrected 2026-08-24 (`.plans/45` S4.0): the old entryID-based QA
    /// bypassed the tracking-area hit-test and its coordinate conversion, so a
    /// conversion bug stayed green. This runs the REAL `mouseMoved` body on a
    /// point in the collection view's coordinate space.
    func qaHoverAtPointForChecks(_ point: NSPoint) {
        applyHover(at: collectionView.convert(point, from: self))
    }

    /// A point (in this view's coordinate space) inside the hover band of the
    /// given turn's start row, or nil when that entry starts no turn — so a
    /// witness can drive the REAL hit-test without inventing geometry.
    func qaTurnStartPointForChecks(entryID: AgentNodeID) -> NSPoint? {
        guard let turnIndex = turnStartIndexByEntry[entryID],
              turnStartRowsByEntry.indices.contains(turnIndex),
              case let turn = turnStartRowsByEntry[turnIndex],
              let frame = transcriptLayout.layoutAttributesForItem(
                  at: IndexPath(item: turn.row, section: 0))?.frame else { return nil }
        return convert(NSPoint(x: frame.midX, y: frame.midY), from: collectionView)
    }

    func qaTurnStartFrameForChecks(entryID: AgentNodeID) -> CGRect? {
        guard let turnIndex = turnStartIndexByEntry[entryID],
              turnStartRowsByEntry.indices.contains(turnIndex),
              case let turn = turnStartRowsByEntry[turnIndex]
        else { return nil }
        return transcriptLayout.layoutAttributesForItem(
            at: IndexPath(item: turn.row, section: 0))?.frame
    }

    private func flatten(_ document: AgentDocument) throws -> RowIndex {
        // A full walk is by definition not incremental: clear any set an earlier
        // decline left behind, so `applyUnscrolled` cannot patch against it.
        pendingIncrementalRowIDs = nil
        var rows: [Row] = []
        var owners: [AgentNodeID: Set<AgentNodeID>] = [:]
        var toolDetailIDs: [AgentNodeID: AgentToolDetailKey] = [:]
        var topLevelIDs: Set<AgentNodeID> = []
        var positions: [AgentNodeID: RowPosition] = [:]
        var entryIndexes: [AgentNodeID: Int] = [:]
        var sourceRowIDs: [String: AgentNodeID] = [:]
        qaFullFlattenCount += 1
        var nodeVisits = 0
        defer {
            qaFlattenNodeVisits += nodeVisits
            qaFlattenedRowCount += rows.count
        }

        func index(_ block: AgentBlock, owner: AgentNodeID, detailID: AgentToolDetailKey?) {
            nodeVisits += 1
            owners[block.id] = [owner]
            if let detailID { toolDetailIDs[block.id] = detailID }
            block.children.forEach { index($0, owner: owner, detailID: detailID) }
        }
        for (entryIndex, entry) in document.entries.enumerated() {
            entryIndexes[entry.id] = entryIndex
            let detailID = toolDetailKey(for: entry)
            if entry.role == .reasoning {
                // Open reasoning is represented by the surrounding activity/status
                // owner, not by a second transcript row. Finished reasoning is one
                // stable entry row whose body remains semantic and role-aware inside
                // CompletedReasoningDisclosureView.
                guard entry.lifecycle == .finished, !entry.blocks.isEmpty else {
                    continue
                }
                guard topLevelIDs.insert(entry.id).inserted else {
                    throw UpdateError.duplicateTopLevelBlock(entry.id)
                }
                positions[entry.id] = RowPosition(entryID: entry.id, entryIndex: entryIndex, blockIndex: nil, slot: rows.count)
                if case let .providerItem(_, itemID?) = entry.provenance, sourceRowIDs[itemID] == nil {
                    sourceRowIDs[itemID] = entry.id
                }
                rows.append(Row(content: .completedReasoning(entry), role: .reasoning, entryID: entry.id))
                owners[entry.id] = [entry.id]
                for block in entry.blocks {
                    index(block, owner: entry.id, detailID: detailID)
                }
                continue
            }

            for (blockIndex, block) in entry.blocks.enumerated() {
                guard topLevelIDs.insert(block.id).inserted else {
                    throw UpdateError.duplicateTopLevelBlock(block.id)
                }
                positions[block.id] = RowPosition(entryID: entry.id, entryIndex: entryIndex, blockIndex: blockIndex, slot: rows.count)
                if case let .providerItem(_, itemID?) = entry.provenance, sourceRowIDs[itemID] == nil {
                    sourceRowIDs[itemID] = block.id
                }
                rows.append(Row(content: .block(block), role: entry.role, entryID: entry.id))
                index(block, owner: block.id, detailID: detailID)
            }
            owners[entry.id] = []
        }
        rowIDBySourceItemID = sourceRowIDs
        return (rows, owners, toolDetailIDs, positions, entryIndexes)
    }

    /// Rebuild ONLY the rows a patch names, using the cached position index.
    ///
    /// Returns `nil` whenever the patch or the document makes that unsafe, and nil
    /// is always a CORRECT answer — it costs one full rebuild and nothing else, so
    /// every guard below can be conservative without risking wrong content. The
    /// structural cases are refused deliberately: an insert, a removal or a move
    /// changes row ORDER, and establishing order is precisely what the full walk
    /// is for.
    private func incrementallyIndexed(document: AgentDocument, patch: AgentDocumentPatch) -> RowIndex? {
        guard patch.inserted.isEmpty, patch.removed.isEmpty, patch.moved.isEmpty else { return nil }
        guard let applied = appliedDocument, !rows.isEmpty else { return nil }
        guard applied.entries.count == document.entries.count else { return nil }

        var owners = topLevelIDsByNodeID
        var toolDetails = toolDetailIDByBlockID
        var rowIDsToRebuild: Set<AgentNodeID> = []

        for id in patch.updated {
            guard let owning = owners[id] else { return nil }
            guard owning.isEmpty else {
                rowIDsToRebuild.formUnion(owning)
                continue
            }
            // An entry owns no row of its own, but its role and lifecycle decide
            // whether and how its blocks present at all, so skipping it is only
            // safe while both are unchanged. A change to either is structural and
            // belongs to the full walk.
            guard let entryIndex = entryIndexByID[id],
                  applied.entries.indices.contains(entryIndex),
                  document.entries.indices.contains(entryIndex)
            else { return nil }
            let old = applied.entries[entryIndex]
            let new = document.entries[entryIndex]
            guard old.id == id, new.id == id,
                  old.role == new.role,
                  old.lifecycle == new.lifecycle,
                  old.blocks.count == new.blocks.count
            else { return nil }
        }

        guard !rowIDsToRebuild.isEmpty else {
            // A bookkeeping-only revision: nothing presented changed.
            pendingIncrementalRowIDs = []
            return (rows, owners, toolDetails, rowPositions, entryIndexByID)
        }

        var newRows = rows

        // Counted into the SAME witness the full walk reports to. A cheaper path
        // that stopped counting its own work would look free instead of local.
        var nodeVisits = 0
        func reindex(_ block: AgentBlock, owner: AgentNodeID, detailID: AgentToolDetailKey?) {
            nodeVisits += 1
            owners[block.id] = [owner]
            // `flatten` builds this map from empty and only ever inserts, so the
            // incremental path has to REMOVE a key it would not have written —
            // otherwise a block that lost its provider identity keeps a stale one.
            if let detailID { toolDetails[block.id] = detailID } else { toolDetails.removeValue(forKey: block.id) }
            block.children.forEach { reindex($0, owner: owner, detailID: detailID) }
        }

        for rowID in rowIDsToRebuild {
            guard let position = rowPositions[rowID],
                  newRows.indices.contains(position.slot),
                  newRows[position.slot].id == rowID,
                  document.entries.indices.contains(position.entryIndex)
            else { return nil }
            let slot = position.slot
            let entry = document.entries[position.entryIndex]
            guard entry.id == position.entryID else { return nil }
            let detailID = toolDetailKey(for: entry)
            if let blockIndex = position.blockIndex {
                guard entry.blocks.indices.contains(blockIndex) else { return nil }
                let block = entry.blocks[blockIndex]
                guard block.id == rowID else { return nil }
                newRows[slot] = Row(content: .block(block), role: entry.role, entryID: entry.id)
                reindex(block, owner: block.id, detailID: detailID)
            } else {
                // A completedReasoning row's content IS the entry, and it stops
                // being a row at all if it is no longer finished or loses its
                // blocks — structural, so refuse rather than present a stale row.
                guard entry.id == rowID, entry.role == .reasoning,
                      entry.lifecycle == .finished, !entry.blocks.isEmpty
                else { return nil }
                newRows[slot] = Row(content: .completedReasoning(entry), role: .reasoning, entryID: entry.id)
                owners[entry.id] = [entry.id]
                for block in entry.blocks { reindex(block, owner: entry.id, detailID: detailID) }
            }
        }

        qaFlattenNodeVisits += nodeVisits
        qaFlattenedRowCount += rowIDsToRebuild.count
        pendingIncrementalRowIDs = rowIDsToRebuild
        return (newRows, owners, toolDetails, rowPositions, entryIndexByID)
    }

    /// Composes sanitized host-local detail into a terminal tool or file-change
    /// block. Active work stays on the semantic activity/status path. The source
    /// document and its Codable payload remain unchanged.
    private func presentedToolBlock(_ block: AgentBlock) -> AgentBlock {
        switch block.payload {
        case .agentReference:
            return presentedChipRun(block)
        case .toolCall, .diff:
            // `.plans/45` S3 (1c.6): in-progress blocks are no longer excluded —
            // the query must show DURING the search, not after it.
            break
        default:
            return block
        }
        guard let providerID = toolDetailIDByBlockID[block.id] else {
            return withClusterMembership(fallbackToolPresentation?(block) ?? block)
        }
        if let cached = toolDetailsByID[providerID],
           let timeToLive = toolDetailTimeToLive,
           (timeToLive <= 0 || toolDetailClock().timeIntervalSince(cached.updatedAt) >= timeToLive) {
            toolDetailsByID.removeValue(forKey: providerID)
        }
        let candidate: AgentToolDetailRecord
        let detail: AgentToolDetailRecord
        if let providerCandidate = toolDetailProvider?(providerID) {
            guard providerCandidate.identity == providerID,
                  let sanitized = AgentToolDetailPresenter.sanitizedProviderRecord(providerCandidate)
            else { return block }
            candidate = providerCandidate
            detail = sanitized
        } else {
            guard let stored = toolDetailsByID[providerID], stored.identity == providerID else {
                return withClusterMembership(fallbackToolPresentation?(block) ?? block)
            }
            // Actor-store snapshots have already crossed the sanitizer that
            // validates affected file URLs. Preserve those host-local paths;
            // applying the untrusted-provider boundary again erased the exact
            // file the disclosure exists to reveal.
            candidate = stored
            detail = stored
        }
        let candidateIsFresh: Bool
        if let timeToLive = toolDetailTimeToLive {
            candidateIsFresh = timeToLive > 0 &&
                toolDetailClock().timeIntervalSince(candidate.updatedAt) < timeToLive
        } else {
            candidateIsFresh = true
        }
        guard candidateIsFresh else { return withClusterMembership(fallbackToolPresentation?(block) ?? block) }
        var presented = block
        let isClusterMember = clusterMemberIDs.contains(block.id)
        switch block.payload {
        case var .toolCall(payload):
            payload.presentedIsClusterMember = isClusterMember
            // `.plans/45` S3 — the action-first row: this EPHEMERAL presented
            // copy's name becomes the sentence ("Searched for ...") and the
            // duration rides the presentation-only trailing field, while the
            // semantic document keeps the tool name. The disclosure keeps only
            // the lines the sentence does not already say.
            let collapsed = AgentToolDetailPresenter.collapsed(detail)
            payload.presentedToolNameText = payload.name
            payload.name = collapsed.actionLine
            // The full disclosure text stays the summary (probes pin that the
            // detail reached presentation); the VIEW suppresses the first line
            // when it repeats the action sentence.
            payload.summary = AgentToolDetailPresenter.observableDisclosureText(detail)
            payload.presentedTrailingDetailText = collapsed.durationText
            // Launch polish, item J — a shell row is drawn from the command it
            // ran, normalised across harnesses. Presentation only, like the
            // fields around it.
            payload.presentedShell = AgentToolDetailPresenter.shellInvocation(detail)
            // `.plans/45` S4.2 — the expanded pane's output, from the store's
            // sanitized bounded text, with its truncation/redaction surfaced
            // honestly (1c.8, 1c.9). Never from `.commandOutput` blocks.
            if let output = detail.output {
                payload.presentedOutputText = output.text
                var notes: [String] = []
                if output.truncatedByBytes { notes.append("truncated by size") }
                if output.truncatedByLines { notes.append("truncated by lines") }
                if output.redacted { notes.append("redacted") }
                payload.presentedOutputNote = notes.isEmpty ? nil : "Output \(notes.joined(separator: ", "))"
            }
            presented.payload = .toolCall(payload)
        case var .diff(payload):
            // A provider-authored semantic file list wins. Otherwise, compose
            // abbreviated host-local targets into this ephemeral presentation.
            // No filesystem capability or absolute path enters AgentDocument.
            if payload.files.isEmpty {
                payload.files = AgentToolDetailPresenter.observableChangedFiles(detail)
            }
            // TR-01 — an operation still running has not finished telling us
            // which files it touched. Saying so is the difference between "not
            // yet" and the card's old claim that it had counted zero files.
            payload.presentedFilesArePending = payload.files.isEmpty
                && (detail.status == .inProgress || detail.status == .pending)
            presented.payload = .diff(payload)
        default:
            return block
        }
        return presented
    }

    /// Refreshes the host-local actor snapshot without putting tool details into
    /// semantic rows, runtime events, or sync payloads. Callers that connect the
    /// provider observer may invoke this after a terminal tool event as well.
    func refreshToolDetailPresentation() {
        scheduleToolDetailRefresh()
    }

    func qaWaitForToolDetailRefresh() async {
        await toolDetailRefreshTask?.value
    }

    /// Everything this list's local tool-detail store is holding right now.
    func qaToolDetailRecords() async -> [AgentToolDetailRecord] {
        await toolDetailStore?.allDetails() ?? []
    }

    private func scheduleToolDetailRefresh() {
        guard let toolDetailStore else {
            refreshVisibleToolDetails()
            return
        }
        toolDetailRefreshTask?.cancel()
        toolDetailRefreshTask = Task { [weak self, toolDetailStore] in
            let details = await toolDetailStore.allDetails()
            guard !Task.isCancelled, let self else { return }
            // `AgentToolDetailStore` owns the sanitizer. Keeping its records
            // intact here is what preserves approved affected-file observations.
            self.toolDetailsByID = Dictionary(uniqueKeysWithValues: details.map { ($0.identity, $0) })
            self.clusterSummaryCache.removeAll(keepingCapacity: true)
            self.turnCardStatsCache.removeAll(keepingCapacity: true)
            self.refreshVisibleToolDetails()
        }
    }

    // MARK: - Cluster projection (`.plans/45` S4.3)

    /// The planner's view of one row. Pure in `rows[index]` and `rows[index - 1]`,
    /// which is exactly why a content-only delta can patch two slots instead of
    /// rebuilding the array.
    /// Has the applied snapshot's item list moved since it was last applied?
    private func displayIdentityChanged() -> Bool {
        lastAppliedTailVisible != tailRowIsPresented
            || lastAppliedDisplayIDs != displayIDs
    }

    private func recordAppliedDisplayIdentity() {
        lastAppliedDisplayIDs = displayIDs
        lastAppliedTailVisible = tailRowIsPresented
    }

    private func rowFact(at index: Int) -> AgentTranscriptClusterPlanner.RowFact {
        let row = rows[index]
        var isToolRow = false
        var isFailure = false
        var isLive = false
        var isDiff = false
        var isBrowserAction = false
        if let block = row.block {
            switch block.payload {
            case .diff:
                isDiff = true
            case let .toolCall(payload):
                isToolRow = true
                isBrowserAction = ArrayWorkspaceTool(toolName: payload.name)?.isBrowser == true
                isFailure = payload.status == .failed || payload.status == .interrupted
                    || payload.status == .cancelled
                isLive = payload.status == .pending || payload.status == .inProgress
            case let .commandOutput(payload):
                isToolRow = true
                isFailure = payload.status == .failed || payload.status == .interrupted
                    || payload.status == .cancelled
                isLive = payload.status == .pending || payload.status == .inProgress
            default:
                break
            }
        }
        return AgentTranscriptClusterPlanner.RowFact(
            isToolRow: isToolRow,
            isFailure: isFailure,
            isLive: isLive,
            startsTurn: Self.startsTurn(rows, at: index),
            id: row.id,
            isSuperseded: supersededRowIDs.contains(row.id) || chipRunLeaderByFollower[row.id] != nil,
            isUser: row.role == .user,
            isUserProse: row.role == .user
                && row.block.map { UserPromptRenderer.supportedKinds.contains($0.kind) } == true,
            isReasoning: row.entry != nil,
            isDiff: isDiff,
            isBrowserAction: isBrowserAction
        )
    }

    /// The tool call a chip supersedes, if this row is a chip naming one.
    ///
    /// A chip's `sourceItemID` is the PROVIDER's tool_use id, verbatim. The tool
    /// row it names carries a node id derived from that (`item:<b64>/child-key:…`),
    /// never the raw id itself — so the two only meet through the provenance map
    /// `flatten` builds. Comparing the raw id against row ids matched nothing,
    /// ever, and the fold shipped dead: one delegation rendered as two rows
    /// (witnessed by `checkADelegationTurnPresentsInteractiveSubagentChips`).
    private func supersededID(of row: Row) -> AgentNodeID? {
        guard let block = row.block, case let .agentReference(payload) = block.payload,
              let source = payload.sourceItemID, !source.isEmpty
        else { return nil }
        // The chip's own entry carries the same provider item id in its
        // provenance; with no tool row in the document the map resolves to the
        // chip itself, and a chip must never supersede itself out of view.
        guard let mapped = rowIDBySourceItemID[source], mapped != row.id else { return nil }
        return mapped
    }

    private func isChipRow(_ row: Row?) -> Bool {
        guard let block = row?.block, case .agentReference = block.payload else { return false }
        return true
    }

    /// Groups chip rows into runs over the CURRENT rows. Rows already folded out
    /// as superseded are transparent — a claude delegation interleaves each
    /// `Agent` tool row with its chip, and those tool rows are exactly the ones
    /// the chips supersede — while any other displayed row ends the run.
    private func rebuildChipRuns() {
        var followersByLeader: [AgentNodeID: [AgentNodeID]] = [:]
        var leaderByFollower: [AgentNodeID: AgentNodeID] = [:]
        var leader: AgentNodeID?
        for row in rows where !supersededRowIDs.contains(row.id) {
            guard isChipRow(row) else {
                leader = nil
                continue
            }
            if let leader {
                followersByLeader[leader, default: []].append(row.id)
                leaderByFollower[row.id] = leader
            } else {
                leader = row.id
                followersByLeader[row.id] = []
            }
        }
        for (id, followers) in followersByLeader where chipRunFollowersByLeader[id] != followers {
            regroupedChipRunLeaders.insert(id)
        }
        chipRunFollowersByLeader = followersByLeader
        chipRunLeaderByFollower = leaderByFollower
    }

    /// The leader's presented block: itself, carrying its run's followers as
    /// presentation-only `children` for `AgentReferenceRenderer` to flow.
    ///
    /// The run's wrapped height depends on what no block revision records — who
    /// is in the run, and each child's live status word, which widens its chip.
    /// Both are folded into the presented revision so the measurement cache keys
    /// on them: a status tick then re-measures this row (the renderer asks for
    /// that when its wrap stops fitting), and a tick that landed while the row
    /// was scrolled away cannot be served a stale height when it returns.
    private func presentedChipRun(_ block: AgentBlock) -> AgentBlock {
        guard let followers = chipRunFollowersByLeader[block.id], !followers.isEmpty else { return block }
        var presented = block
        presented.children = followers.compactMap { rowsByID[$0]?.block }
        var identity = Hasher()
        for member in [block] + presented.children {
            identity.combine(member.id)
            identity.combine(member.revision)
            if case let .agentReference(payload) = member.payload {
                identity.combine(renderContext.agentStatus.current(payload.agentID)?.label)
            }
        }
        presented.revision = UInt64(bitPattern: Int64(identity.finalize()))
        return presented
    }

    /// Patches the projection for a content-only delta instead of rebuilding it.
    ///
    /// S4.3 justified an O(rows) rebuild per visual apply on the grounds that the
    /// 30Hz scheduler coalesces deltas. That is true of a BURST and false of slow
    /// streaming: twenty deltas arriving a second apart are twenty applies, and
    /// each paid the full walk. Bisected 2026-08-24 at +9.5ms of the 10,000-row
    /// delta.
    ///
    /// Only the changed slots and their successors can move — `startsTurn` reads
    /// `rows[index - 1]`. A tool row's STATUS is a projection input and a
    /// content-only delta changes it, so the facts are recomputed and COMPARED,
    /// never assumed stable; when nothing the planner reads has moved, the plan
    /// and every map derived from it are already correct.
    private func patchDisplayProjection(changedRowIDs: Set<AgentNodeID>) {
        guard cachedRowFacts.count == rows.count,
              lastPlannedTailStreaming == turnIsInFlight
        else {
            rebuildDisplayProjection()
            return
        }
        // A chip's run is a fact about its NEIGHBOURS. A changed row that is, or
        // was, a chip can move a run boundary the slot patch below cannot see;
        // chips are rare, so the answer is the full rebuild.
        for id in changedRowIDs where isChipRow(rowsByID[id])
            || chipRunFollowersByLeader[id] != nil || chipRunLeaderByFollower[id] != nil {
            rebuildDisplayProjection()
            return
        }
        var slots: Set<Int> = []
        for id in changedRowIDs {
            guard let slot = rowPositions[id]?.slot, rows.indices.contains(slot) else {
                rebuildDisplayProjection()
                return
            }
            slots.insert(slot)
            if rows.indices.contains(slot + 1) { slots.insert(slot + 1) }
        }
        // A rebuilt row can BECOME a chip, which supersedes an earlier row that
        // is not itself in the changed set — so the affected slot has to join it.
        for id in changedRowIDs {
            guard let row = rowsByID[id], let superseded = supersededID(of: row),
                  supersededRowIDs.insert(superseded).inserted,
                  let slot = rowPositions[superseded]?.slot, rows.indices.contains(slot)
            else { continue }
            slots.insert(slot)
        }
        var factsChanged = false
        for slot in slots {
            let fact = rowFact(at: slot)
            guard fact != cachedRowFacts[slot] else { continue }
            cachedRowFacts[slot] = fact
            factsChanged = true
        }
        guard factsChanged else { return }
        replanDisplayProjection()
    }

    /// Rebuilds the display projection from the CURRENT semantic rows. O(rows),
    /// and after 2026-08-24 no longer on the per-delta path: `applyUnscrolled`
    /// patches instead, and this stays the answer for a structural apply, a tail
    /// flip and a fold toggle.
    private func rebuildDisplayProjection() {
        recordHistoryScan("cluster projection")
        supersededRowIDs = Set(rows.compactMap(supersededID))
        rebuildChipRuns()
        cachedRowFacts = rows.indices.map { rowFact(at: $0) }
        replanDisplayProjection()
    }

    private func replanDisplayProjection() {
        lastPlannedTailStreaming = turnIsInFlight
        let facts = cachedRowFacts
        let clusteredItems = AgentTranscriptClusterPlanner.plan(
            facts: facts,
            tailStreaming: turnIsInFlight,
            isExpanded: { [disclosureStateStore, disclosureOwnerID] id in
                disclosureStateStore.explicitState(
                    for: ToolDisclosureKey(agentID: disclosureOwnerID, blockID: id)) ?? false
            }
        )
        // A4.2 — a second pass, at TURN granularity, over the same [Item] list:
        // folds an entire completed turn under one "Worked for …" header,
        // preserving its terminal answer row. Never touches `rows`.
        defer { recomputeDisplayBoundarySignature() }
        let isExpanded: (AgentNodeID) -> Bool = { [disclosureStateStore, disclosureOwnerID] id in
            disclosureStateStore.explicitState(
                for: ToolDisclosureKey(agentID: disclosureOwnerID, blockID: id)) ?? false
        }
        if isTurnCards {
            // Direction C: the turn is the unit. Replaces the whole-turn
            // "Worked for …" fold, which turn cards subsume.
            displayItems = AgentTranscriptClusterPlanner.turnCards(
                items: clusteredItems,
                facts: facts,
                turnRanges: AgentTranscriptClusterPlanner.turnRanges(facts: facts),
                liveTail: turnIsInFlight,
                isExpanded: isExpanded
            )
        } else {
            displayItems = AgentTranscriptClusterPlanner.foldTurns(
                items: clusteredItems,
                facts: facts,
                turnRanges: AgentTranscriptClusterPlanner.turnRanges(facts: facts),
                isExpanded: isExpanded
            )
        }
        displayIDs = displayItems.map { item in
            switch item {
            case let .row(index): return rows[index].id
            case let .header(header): return header.id
            }
        }
        displayIndexByID = Dictionary(
            displayIDs.enumerated().map { ($0.element, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        clusterHeadersByID = [:]
        clusterSummaryCache.removeAll(keepingCapacity: true)
        turnCardStatsCache.removeAll(keepingCapacity: true)
        headerIDByFoldedMemberID = [:]
        clusterMemberIDs = []
        for item in displayItems {
            guard case let .header(header) = item else { continue }
            clusterHeadersByID[header.id] = header
            guard header.coversMembers else {
                // An outcome stands for nothing; an opened log or cluster
                // renders its members behind the rail.
                guard header.scope != .outcome else { continue }
                for memberIndex in header.memberIndexes where rows.indices.contains(memberIndex) {
                    clusterMemberIDs.insert(rows[memberIndex].id)
                }
                continue
            }
            for memberIndex in header.memberIndexes where rows.indices.contains(memberIndex) {
                headerIDByFoldedMemberID[rows[memberIndex].id] = header.id
            }
        }
        if isTurnCards { rebuildTurnCardRoles() }
    }

    /// Marks a tool row as a member of an EXPANDED cluster without otherwise
    /// touching it — used on every early return out of the detail presentation,
    /// because membership is a fact about the projection, not about the store.
    private func withClusterMembership(_ block: AgentBlock) -> AgentBlock {
        guard clusterMemberIDs.contains(block.id) else { return block }
        guard case var .toolCall(payload) = block.payload else { return block }
        payload.presentedIsClusterMember = true
        var presented = block
        presented.payload = .toolCall(payload)
        return presented
    }

    /// Recomputed with the plan, never from `prepare()`. Hashes the DISPLAY
    /// sequence — cluster ids, member counts, expansion and liveness included —
    /// because a fold changes geometry without changing the row count (S4.3), and
    /// a row whose ENTRY changed without the COUNT changing would otherwise keep
    /// stale geometry through the layout's guard.
    private func recomputeDisplayBoundarySignature() {
        recordHistoryScan("display boundary signature")
        var hasher = Hasher()
        for item in displayItems {
            switch item {
            case let .row(index):
                guard rows.indices.contains(index) else { continue }
                hasher.combine(rows[index].entryID)
            case let .header(header):
                hasher.combine(header.id)
                hasher.combine(header.memberIndexes.count)
                hasher.combine(header.isExpanded)
                hasher.combine(header.isLive)
            }
        }
        displayBoundarySignature = hasher.finalize()
    }

    private func displayStartsTurn(at index: Int) -> Bool {
        guard displayItems.indices.contains(index) else { return false }
        if isTurnCards {
            return index > 0 && turnCardRoles.indices.contains(index) && turnCardRoles[index] == .turnHead
        }
        guard case let .row(semanticIndex) = displayItems[index] else { return false }
        return Self.startsTurn(rows, at: semanticIndex)
    }

    private func displayEntryID(at index: Int) -> AgentNodeID? {
        guard displayItems.indices.contains(index) else { return nil }
        switch displayItems[index] {
        case let .row(semanticIndex):
            return rows.indices.contains(semanticIndex) ? rows[semanticIndex].entryID : nil
        case let .header(header):
            guard let first = header.memberIndexes.first, rows.indices.contains(first) else { return nil }
            return rows[first].entryID
        }
    }

    /// The one line a folded run reads as. Counts bucket by tool kind, the
    /// duration is the SPAN the run occupied (honestly omitted when unknown),
    /// and ✓ appears only when every member completed.
    ///
    /// T3 (2026-08-25). This used to `+=` each member's own
    /// `endedAt - startedAt`, which excluded every gap between tools — all the
    /// model's thinking time. Three 30 ms `Bash` calls read "0.1s" no matter how
    /// long the run actually took, and the turn-scope header's "Worked for …"
    /// used the same sum, so the one figure claiming to describe a whole turn was
    /// the least accurate number on screen. Dylan: "the working time isn't
    /// cumulative, it restarts often?"
    ///
    /// A span needs endpoints, and the two scopes have different ones:
    ///
    /// - A tool cluster spans its members' detail records, earliest `startedAt`
    ///   to latest `endedAt`. Still host-local, still expires with the record.
    /// - A TURN spans its entries' `createdAt`, which is document state and so
    ///   survives what the 1 h detail TTL does not. It is also the same quantity
    ///   the settled tail already reports as "Worked for Ns" from
    ///   `submittedAt → turnCompleted`, so the two agree instead of contradicting
    ///   each other a few rows apart.
    ///
    /// `createdAt` is optional — nil for transcripts persisted before it existed
    /// and beyond `AgentSupervisor.replayCap` — so the clause is omitted rather
    /// than faked. A missing number is honest; a wrong one is what this removes.
    private func clusterSummaryText(_ header: AgentTranscriptClusterPlanner.Header) -> String {
        if header.isLive {
            let count = header.memberIndexes.count
            return "\(count) earlier step\(count == 1 ? "" : "s")"
        }
        var nounOrder: [String] = []
        var nounCounts: [String: Int] = [:]
        var earliestStart: Date?
        var latestEnd: Date?
        var earliestEntryDate: Date?
        var latestEntryDate: Date?
        var allCompleted = true
        for index in header.memberIndexes {
            guard rows.indices.contains(index), let block = rows[index].block else { continue }
            // Member entry dates are the tool cluster's last-resort endpoints
            // once the detail records have expired.
            if let entryDate = entryDatesByID[rows[index].entryID] ?? nil {
                if earliestEntryDate == nil || entryDate < earliestEntryDate! { earliestEntryDate = entryDate }
                if latestEntryDate == nil || entryDate > latestEntryDate! { latestEntryDate = entryDate }
            }
            var name: String?
            switch block.payload {
            case let .toolCall(payload):
                name = payload.name
                if payload.status != .completed { allCompleted = false }
            case let .commandOutput(payload):
                name = "output"
                if payload.status != .completed { allCompleted = false }
            default:
                continue
            }
            let noun = Self.clusterNoun(forToolNamed: name)
            if nounCounts[noun] == nil { nounOrder.append(noun) }
            nounCounts[noun, default: 0] += 1
            if let detailID = toolDetailIDByBlockID[block.id],
               let detail = toolDetailsByID[detailID] {
                if let started = detail.startedAt,
                   earliestStart == nil || started < earliestStart! { earliestStart = started }
                if let ended = detail.endedAt,
                   latestEnd == nil || ended > latestEnd! { latestEnd = ended }
            }
        }
        // A turn's span comes from the document, so it is not lost to the detail
        // TTL and it matches what the settled tail already says. Measured over the
        // turn's whole range, not its folded members: the members are usually all
        // in ONE assistant entry, and the endpoints that carry the duration — the
        // user prompt that opened the turn, and the reply that closed it — are the
        // two rows a turn header deliberately leaves outside itself.
        let turnSpan: TimeInterval? = {
            guard let range = header.turnRange else { return nil }
            var first: Date?
            var last: Date?
            var timing: AgentTurnTiming?
            for index in range where rows.indices.contains(index) {
                let entryID = rows[index].entryID
                if let recorded = entryTurnTimingsByID[entryID] { timing = recorded }
                if let date = entryDatesByID[entryID] ?? nil {
                    if first == nil || date < first! { first = date }
                    if last == nil || date > last! { last = date }
                }
                // A turn ends when its last entry FINISHES, not when that entry
                // began. `createdAt` on an assistant entry is the moment of its
                // first token, so a span that ignores this reports time-to-first-
                // token and contradicts the settled tail a few rows below.
                if let end = entryEndDatesByID[entryID] ?? nil {
                    if last == nil || end > last! { last = end }
                }
            }
            if let timing { return timing.duration }
            guard let first, let last else { return nil }
            let span = last.timeIntervalSince(first)
            return span > 0 ? span : nil
        }()
        // A tool cluster's span is the wall-clock the run occupied, gaps included.
        let clusterSpan: TimeInterval? = {
            guard let start = earliestStart, let end = latestEnd else { return nil }
            let span = end.timeIntervalSince(start)
            return span > 0 ? span : nil
        }()
        if header.scope == .turn {
            let toolCount = nounCounts.values.reduce(0, +)
            var summary = "Worked"
            let hasExplicitTiming = header.turnRange?.contains { index in
                rows.indices.contains(index) && entryTurnTimingsByID[rows[index].entryID] != nil
            } ?? false
            if let span = hasExplicitTiming ? turnSpan : (turnSpan ?? clusterSpan) {
                summary += " for \(Self.formatWorkedDuration(span))"
            }
            if toolCount > 0 { summary += " · \(toolCount) tool\(toolCount == 1 ? "" : "s")" }
            return summary
        }

        let count = header.memberIndexes.count
        let onlyBrowserActions = count > 0 && header.memberIndexes.allSatisfy { index in
            guard rows.indices.contains(index), let block = rows[index].block,
                  case let .toolCall(payload) = block.payload else { return false }
            return ArrayWorkspaceTool(toolName: payload.name)?.isBrowser == true
        }
        var parts = [onlyBrowserActions ? "Used browser \(count) \(count == 1 ? "time" : "times")" : "\(count) step\(count == 1 ? "" : "s")"]
        let buckets = nounOrder.map { noun -> String in
            let n = nounCounts[noun] ?? 0
            return "\(n) \(noun)\(n == 1 ? "" : (noun.hasSuffix("h") ? "es" : "s"))"
        }
        if !onlyBrowserActions, !buckets.isEmpty, buckets != ["\(count) step\(count == 1 ? "" : "s")"] {
            parts.append(buckets.joined(separator: ", "))
        }
        // Falls back to the entry span when the detail records have expired: a
        // fold of a restored transcript still has honest document timestamps.
        let memberEntrySpan: TimeInterval? = {
            guard let first = earliestEntryDate, let last = latestEntryDate else { return nil }
            let span = last.timeIntervalSince(first)
            return span > 0 ? span : nil
        }()
        if let span = clusterSpan ?? memberEntrySpan {
            let formatted = span < 10
                ? String(format: "%.1fs", span)
                : "\(Int(span.rounded()))s"
            parts.append(formatted)
        }
        var summary = parts.joined(separator: " · ")
        if allCompleted { summary += " ✓" }
        return summary
    }

    /// "1m 12s" past a minute, "12s" under one — the turn-fold header's
    /// duration clause. Distinct from the tool-cluster clause above, which
    /// stays sub-minute-oriented ("12.4s") because a single fold rarely
    /// crosses a minute; a whole turn often does.
    static func formatWorkedDuration(_ duration: TimeInterval) -> String {
        let totalSeconds = UntrustedNumber.wholeSeconds(duration.rounded())
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return minutes > 0 ? "\(minutes)m \(seconds)s" : "\(seconds)s"
    }

    /// TR-03 — one classifier, shared with the icon and the action sentence.
    /// This used to be a third raw-substring matcher in a third precedence
    /// order, so a `TodoWrite` folded as an "edit" while its icon said wrench
    /// and its title said "Edited file": three answers about one row.
    ///
    /// The name it is handed is the SEMANTIC one — `clusterSummaryText` reads
    /// `rows[...].block`, and the presented copy is composed later, per host
    /// apply — so this classifies a tool NAME, never an action sentence. The
    /// needles it replaced included `"ran "` and `"read "` with trailing spaces,
    /// which could only ever have matched a sentence: dead weight, like the two
    /// the icon map shed in T2.
    static func clusterNoun(forToolNamed name: String?) -> String {
        guard let name, !name.isEmpty else { return "step" }
        return AgentToolKind.resolve(toolName: name).clusterNoun
    }

    private func toggleCluster(_ id: AgentNodeID) {
        let key = ToolDisclosureKey(agentID: disclosureOwnerID, blockID: id)
        let expanded = disclosureStateStore.explicitState(for: key) ?? false
        disclosureStateStore.setExpanded(!expanded, for: key)
        scrollController.applyPreservingReaderAnchor(
            in: scrollView,
            idAtY: { [weak self] y in self?.transcriptID(at: y) },
            yForID: { [weak self] id in self?.transcriptY(for: id) },
            update: { [weak self] in
                guard let self else { return }
                rebuildDisplayProjection()
                var snapshot = NSDiffableDataSourceSnapshot<Int, AgentNodeID>()
                snapshot.appendSections([0])
                snapshot.appendItems(displayIDs, toSection: 0)
                if tailRowIsPresented {
                    snapshot.appendItems([tailThinkingIndicatorID], toSection: 0)
                }
                applyStructuralSnapshot(snapshot)
                recordAppliedDisplayIdentity()
                transcriptLayout.invalidateForStructureChange()
                layoutSubtreeIfNeeded()
            }
        )
        refreshTurnChrome()
        // Headers and cards keep their IDs across a disclosure change, so the
        // snapshot retains their views. Re-drive the current presentation in place.
        refreshVisibleClusterHeaders()
    }

    /// Re-drive retained cluster presentation from the current projection.
    /// Membership and expansion can change without a semantic row revision.
    private func refreshVisibleClusterHeaders() {
        for item in collectionView.visibleItems() {
            if let row = item as? AgentTranscriptCollectionItem,
               let host = row.hostView, let id = host.representedID,
               let tool = host.rendererView as? ToolCallView {
                tool.updateClusterMembership(clusterMemberIDs.contains(id))
                continue
            }
            guard let item = item as? AgentToolClusterHeaderItem,
                  let view = item.headerView,
                  let clusterID = view.clusterID,
                  let header = clusterHeadersByID[clusterID] else { continue }
            let summary: String
            if let cached = clusterSummaryCache[clusterID] {
                summary = cached
            } else {
                summary = clusterSummaryText(header)
                // A LIVE header is the one that still moves — it counts the steps
                // of the turn in flight — so it is recomputed rather than cached.
                if !header.isLive { clusterSummaryCache[clusterID] = summary }
            }
            view.updatePresentation(summary: summary, expanded: header.isExpanded)
        }
        refreshVisibleTurnCards()
    }

    /// Opens every disclosure the surface offers — reasoning rows, tool rows and
    /// cluster headers — through their REAL controls, so a render can show the
    /// opened transcript.
    func qaExpandEverythingForChecks() {
        for id in qaClusterHeaderIDsForChecks { toggleCluster(id) }
        layoutSubtreeIfNeeded()
        collectionView.layoutSubtreeIfNeeded()
        for item in collectionView.visibleItems() {
            guard let item = item as? AgentTranscriptCollectionItem else { continue }
            if let disclosure = item.reasoningDisclosureView, !disclosure.isExpanded {
                disclosure.disclosureButton.performClick(nil)
            }
            if let tool = item.hostView?.rendererView as? ToolCallView,
               !tool.disclosureButton.isHidden, !tool.isExpanded {
                tool.disclosureButton.performClick(nil)
            }
        }
        layoutSubtreeIfNeeded()
        collectionView.layoutSubtreeIfNeeded()
    }

    // QA seams for the cluster projection (S4.3).
    var qaDisplayItemCountForChecks: Int { displayItems.count }
    var qaClusterHeaderCountForChecks: Int { clusterHeadersByID.count }
    var qaSnapshotItemCountForChecks: Int { dataSource.snapshot().numberOfItems }
    func qaToggleClusterForChecks(_ id: AgentNodeID) { toggleCluster(id) }
    var qaClusterHeaderIDsForChecks: [AgentNodeID] { displayItems.compactMap {
        if case let .header(header) = $0 { return header.id } else { return nil }
    } }
    /// The row ids the reader actually sees, in display order — after the
    /// superseded fold and clustering, before the tail indicator.
    var qaDisplayedRowIDsForChecks: [AgentNodeID] { displayItems.compactMap {
        if case let .row(index) = $0 { return rows[index].id } else { return nil }
    } }
    var qaSupersededRowIDsForChecks: Set<AgentNodeID> { supersededRowIDs }
    /// Chip-run followers → the displayed leader whose row presents them.
    var qaChipRunLeaderByFollowerForChecks: [AgentNodeID: AgentNodeID] { chipRunLeaderByFollower }
    /// Mirrors `qaIndexEquivalenceMismatch`: nil when the projection, the
    /// snapshot and the semantic rows agree; otherwise a description.
    func qaClusterProjectionMismatch() -> String? {
        var expectedIDs = displayItems.map { item -> AgentNodeID in
            switch item {
            case let .row(index): return rows[index].id
            case let .header(header): return header.id
            }
        }
        if tailRowIsPresented { expectedIDs.append(tailThinkingIndicatorID) }
        let snapshotIDs = dataSource.snapshot().itemIdentifiers
        if snapshotIDs != expectedIDs {
            return "snapshot [\(snapshotIDs.count)] diverged from display projection [\(expectedIDs.count)]"
        }
        // Every semantic row is either displayed or covered by exactly one
        // collapsed header; nothing is dropped and nothing is doubled.
        var covered = Set<AgentNodeID>()
        var displayed = Set<AgentNodeID>()
        for item in displayItems {
            switch item {
            case let .row(index): displayed.insert(rows[index].id)
            case let .header(header):
                guard header.coversMembers else { continue }
                if header.isLive || header.memberIndexes.count >= 2 || header.scope.isTurnCard {
                    for index in header.memberIndexes { covered.insert(rows[index].id) }
                } else {
                    return "header \(header.id.rawValue) covers \(header.memberIndexes.count) member(s)"
                }
            }
        }
        for row in rows {
            let isDisplayed = displayed.contains(row.id)
            let isCovered = covered.contains(row.id)
            if isDisplayed == isCovered {
                return "row \(row.id.rawValue) displayed=\(isDisplayed) covered=\(isCovered)"
            }
        }
        return nil
    }

    /// Composition seam for review fixtures (`.plans/45` S4.2): inject records
    /// that HAVE crossed the real store's sanitizer, exactly as the async
    /// refresh above does — never raw provider values. The untrusted-provider
    /// closure path deliberately re-neutralizes URL-bearing output, which is
    /// correct for closures and wrong for store snapshots; a synchronous
    /// fixture has no way to await the actor, so this is the snapshot
    /// equivalent.
    func seedStoreSanitizedToolDetails(_ records: [AgentToolDetailKey: AgentToolDetailRecord]) {
        toolDetailsByID = records
        clusterSummaryCache.removeAll(keepingCapacity: true)
        turnCardStatsCache.removeAll(keepingCapacity: true)
        refreshVisibleToolDetails()
    }

    private func refreshVisibleToolDetails() {
        // Only the blocks whose PRESENTED record actually moved. This used to
        // invalidate every tool block on every refresh — O(tools x cache) per
        // pass, and a geometry change for rows whose text had not changed.
        let changedBlockIDs = toolDetailIDByBlockID.filter { blockID, identity in
            let previous = lastPresentedToolDetailRevisions[blockID]
            let current = toolDetailsByID[identity]?.updatedAt
            return previous != current
        }.map(\.key)
        guard !changedBlockIDs.isEmpty else { return }
        for blockID in changedBlockIDs {
            lastPresentedToolDetailRevisions[blockID] = toolDetailIDByBlockID[blockID]
                .flatMap { toolDetailsByID[$0]?.updatedAt }
        }
        let changed = Set(changedBlockIDs.compactMap { topLevelIDsByNodeID[$0]?.first })
        guard !changed.isEmpty else { return }
        for blockID in changedBlockIDs { measurementCache.invalidate(id: blockID) }
        do {
            try scrollController.apply(
                in: scrollView,
                idAtY: { [weak self] y in self?.transcriptID(at: y) },
                yForID: { [weak self] id in self?.transcriptY(for: id) },
                isSelecting: { [weak self] in self?.hasActiveTextSelection() ?? false },
                update: { [weak self] in
                    guard let self else { return }
                    transcriptLayout.invalidate(changedIDs: changed)
                    try updateVisibleHosts(ids: changed)
                    // Lay the re-measured rows out INSIDE the update, as the document
                    // path does. The stick-to-bottom below reads the document height
                    // right after this returns; left to the next layout pass, a failed
                    // row opening on its output grew after the reader had been scrolled
                    // to the old end, and the next arrival raised "Jump to latest".
                    layoutSubtreeIfNeeded()
                }
            )
        } catch {
            renderingError = UpdateError.renderer(error)
        }
        refreshVisibleClusterHeaders()
        jumpToLatestButton.isHidden = !scrollController.showsJumpToLatest
    }

    /// Runtime capture remains a host-local adapter: only a non-Codable scoped
    /// key, sanitized tool name, lifecycle status, and approved path observation
    /// enter the actor. Raw runtime payloads never cross into this view or the
    /// document. Runtime events already carry thread/turn routing; this adapter
    /// derives local scope from them instead of widening their Codable shape.
    @discardableResult
    func captureRuntimeEvent(_ event: AgentRuntimeEvent) -> AgentToolDetailKey? {
        guard let toolDetailStore else { return nil }
        switch event {
        case let .turnStarted(threadID, turnID):
            // A new immutable scope invalidates every unmatched observation from
            // the prior turn. The provider may reuse item IDs, but it may never
            // reuse a complete scope.
            let newScope = runtimeScope(threadID: threadID, turnID: turnID)
            activeRuntimeScope = newScope
            pendingRuntimeObservations = pendingRuntimeObservations.filter {
                $0.key.scope == newScope
            }
            pendingEndDetails = pendingEndDetails.filter { $0.key.scope == newScope }
            runtimeTitles = runtimeTitles.filter { $0.key.scope == newScope }
            return nil
        case let .itemStarted(threadID, itemID, kind, title):
            guard Self.isToolDetailKind(kind),
                  let providerID = AgentToolDetailID(itemID),
                  let activeRuntimeScope,
                  activeRuntimeScope.threadID == threadID else { return nil }
            let identity = AgentToolDetailKey(scope: activeRuntimeScope, providerItemID: providerID)
            runtimeIdentities.insert(identity)
            identitiesAwaitingEnd.insert(identity)
            let resolvedTitle = title ?? "Tool"
            runtimeTitles[identity] = resolvedTitle
            let pending = pendingRuntimeObservations.removeValue(forKey: identity) ?? []
            let starts = [AgentToolDetailStart(identity: identity, toolName: resolvedTitle)]
                + pending.compactMap { self.detailStart(for: identity, observation: $0, title: resolvedTitle) }
            for case let .toolDetail(_, detail) in pending where detail.phase == .ended {
                bufferEndDetail(detail, identity: identity)
            }
            Task { [weak self, toolDetailStore] in
                for start in starts {
                    _ = await toolDetailStore.recordStart(start)
                }
                self?.refreshToolDetailPresentation()
            }
            return identity
        case let .itemCompleted(threadID, itemID, kind, status):
            guard Self.isToolDetailKind(kind),
                  let providerID = AgentToolDetailID(itemID),
                  let scope = activeRuntimeScope,
                  scope.threadID == threadID else { return nil }
            let identity = AgentToolDetailKey(scope: scope, providerItemID: providerID)
            guard runtimeIdentities.contains(identity) else { return nil }
            let mapped: AgentItemStatus = status == .failed ? .failed : (status == .declined ? .cancelled : .completed)
            // One combined recordEnd: the buffered `.toolDetail(.ended)` supplies
            // output/exitCode/endedAt, this event supplies the status. Split
            // calls would race the store's last-writer-wins end merge.
            let endDetail = pendingEndDetails.removeValue(forKey: identity)
            identitiesAwaitingEnd.remove(identity)
            Task { [weak self, toolDetailStore] in
                _ = await toolDetailStore.recordEnd(AgentToolDetailEnd(
                    identity: identity,
                    output: endDetail?.outputPreview,
                    status: mapped,
                    exitCode: endDetail?.exitCode,
                    endedAt: endDetail?.observedAt,
                    shellOutcome: endDetail?.shellOutcome,
                    reportedDuration: endDetail?.reportedDuration
                ))
                self?.refreshToolDetailPresentation()
            }
        case let .turnCompleted(threadID, _, outcome, _):
            // `.plans/45` S5 — mirror the projection's sweep into the detail
            // store: an item the turn ended without completing gets a
            // status-only recordEnd so its trailing glyph agrees with the
            // swept row.
            guard let scope = activeRuntimeScope, scope.threadID == threadID else { break }
            let swept = identitiesAwaitingEnd.filter { $0.scope == scope }
            guard !swept.isEmpty else { break }
            identitiesAwaitingEnd.subtract(swept)
            let sweptStatus: AgentItemStatus = outcome == .completed ? .completed : .interrupted
            Task { [weak self, toolDetailStore] in
                for identity in swept.sorted(by: { $0.providerItemID.rawValue < $1.providerItemID.rawValue }) {
                    _ = await toolDetailStore.recordEnd(AgentToolDetailEnd(identity: identity, status: sweptStatus))
                }
                self?.refreshToolDetailPresentation()
            }
        default:
            break
        }
        return nil
    }

    func captureRuntimeObservation(_ observation: AgentRuntimeObservation) {
        guard let toolDetailStore else { return }
        let itemID: String
        switch observation {
        case let .toolActivity(id, _): itemID = id
        case let .toolDetail(id, _): itemID = id
        default: return
        }
        guard let providerID = AgentToolDetailID(itemID),
              let scope = activeRuntimeScope else { return }
        let identity = AgentToolDetailKey(scope: scope, providerItemID: providerID)
        guard runtimeIdentities.contains(identity) else {
            // Providers may publish their private observations before the
            // normalized item event (pi does; claude's toolDetail rides the
            // same frame). Hold them ALL, in arrival order, under the complete
            // immutable agent/thread/turn/provider/item scope; a later turn can
            // never consume these values, even if the provider reuses item IDs.
            pendingRuntimeObservations[identity, default: []].append(observation)
            return
        }
        if case let .toolDetail(_, detail) = observation, detail.phase == .ended {
            bufferEndDetail(detail, identity: identity)
            return
        }
        guard let start = detailStart(
            for: identity, observation: observation, title: runtimeTitles[identity] ?? "Tool"
        ) else { return }
        Task { [weak self, toolDetailStore] in
            _ = await toolDetailStore.recordStart(start)
            self?.refreshToolDetailPresentation()
        }
    }

    /// The store-facing start for one parked or live observation.
    /// `.toolActivity` contributes files only — its toolName is the item title
    /// and its timestamp stays nil so it can never win the name/argument merge
    /// away from a richer `.toolDetail` start (C2a, `.plans/45` S3).
    private func detailStart(
        for identity: AgentToolDetailKey,
        observation: AgentRuntimeObservation,
        title: String
    ) -> AgentToolDetailStart? {
        switch observation {
        case let .toolActivity(_, activity):
            return AgentToolDetailStart(
                identity: identity,
                toolName: title,
                affectedFiles: activity.targetPath.map { [$0] } ?? []
            )
        case let .toolDetail(_, detail) where detail.phase == .started:
            return AgentToolDetailStart(
                identity: identity,
                toolName: detail.toolName ?? title,
                arguments: detail.fields.map { AgentToolDetailField(key: $0.key, value: $0.value) },
                affectedFiles: detail.affectedFiles,
                fileChanges: detail.fileChanges,
                parentItemID: detail.parentItemID,
                startedAt: detail.observedAt
            )
        default:
            return nil
        }
    }

    /// Latest end detail wins, but an output/exitCode from an earlier one is
    /// kept when the newer carries none — the pair is combined into ONE
    /// recordEnd at `.itemCompleted`.
    private func bufferEndDetail(_ detail: AgentToolDetailObservation, identity: AgentToolDetailKey) {
        if let existing = pendingEndDetails[identity] {
            pendingEndDetails[identity] = AgentToolDetailObservation(
                phase: .ended,
                toolName: detail.toolName ?? existing.toolName,
                fields: detail.fields.isEmpty ? existing.fields : detail.fields,
                outputPreview: detail.outputPreview ?? existing.outputPreview,
                exitCode: detail.exitCode ?? existing.exitCode,
                fileChanges: detail.fileChanges.isEmpty ? existing.fileChanges : detail.fileChanges,
                parentItemID: detail.parentItemID ?? existing.parentItemID,
                shellOutcome: detail.shellOutcome ?? existing.shellOutcome,
                reportedDuration: detail.reportedDuration ?? existing.reportedDuration,
                observedAt: detail.observedAt
            )
        } else {
            pendingEndDetails[identity] = detail
        }
    }

    private func runtimeScope(threadID: String, turnID: String) -> AgentToolDetailScope? {
        guard let toolDetailAgentID else { return nil }
        return AgentToolDetailScope(
            agentID: toolDetailAgentID.rawValue.uuidString,
            threadID: threadID,
            turnID: turnID,
            provider: "runtime"
        )
    }

    /// TR-03 — the predicate itself moved to `AgentToolDetailPolicy` in Core so
    /// `ComponentLab`'s review fixture reads the same one instead of its own
    /// hand-copied list, and so it can be witnessed without a view.
    private static func isToolDetailKind(_ kind: ItemKind) -> Bool {
        AgentToolDetailPolicy.carriesHostLocalDetail(kind)
    }

    private func track(_ host: AgentBlockHostView) {
        let identity = ObjectIdentifier(host)
        if trackedHosts[identity] == nil { trackedHosts[identity] = WeakHost(host) }
    }

    // Deterministic fixture observations; no production owner depends on these.
    var qaSemanticRowCount: Int { rows.count }
    /// WS5 anchor readback. The SAME derivation the anchor policy uses, read
    /// from the live scroll view — not a re-derivation that could agree with a
    /// policy nothing consults.
    var qaScrollViewForChecks: NSScrollView { scrollView }
    /// The version this view has actually painted — a fixture must patch FROM it,
    /// not from a version it assumed.
    var qaAppliedVersion: UInt64 { appliedVersion ?? 0 }
    var qaEnqueuedVersion: UInt64 { latestEnqueuedVersion ?? appliedVersion ?? 0 }
    var qaTopSemanticID: AgentNodeID? { transcriptID(at: scrollView.contentView.bounds.minY) }
    var qaTopSemanticOffset: CGFloat? {
        guard let id = qaTopSemanticID, let y = transcriptY(for: id) else { return nil }
        return scrollView.contentView.bounds.minY - y
    }
    var qaIsNearBottom: Bool { scrollController.isNearBottom(in: scrollView) }
    func qaMeasuredRowHeights() -> [CGFloat] {
        transcriptLayout.prepare()
        return (0..<transcriptLayout.itemCount()).compactMap { index in
            transcriptLayout.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame.height
        }
    }
    func qaDisclosureState(for blockID: AgentNodeID) -> Bool? {
        disclosureStateStore.explicitState(for: ToolDisclosureKey(
            agentID: disclosureOwnerID, blockID: blockID
        ))
    }
    func qaSetDisclosureState(for blockID: AgentNodeID, expanded: Bool) {
        disclosureStateStore.setExpanded(
            expanded,
            for: ToolDisclosureKey(agentID: disclosureOwnerID, blockID: blockID)
        )
    }
    func qaDisclosureRevision(for blockID: AgentNodeID) -> UInt64 {
        disclosureStateStore.presentationRevision(for: ToolDisclosureKey(
            agentID: disclosureOwnerID, blockID: blockID
        ))
    }
    func qaTranscriptRowHeight(for id: AgentNodeID) -> CGFloat? {
        layoutSubtreeIfNeeded()
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return nil }
        return collectionView.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame.height
    }
    /// The tool row a reader actually sees for `id`: the recycled `ToolCallView`
    /// inside its collection item, its frame in the list's own coordinates, and
    /// the gaps the layout left above and below it. Nil when the row is folded
    /// out of the display or off screen.
    func qaOnScreenToolRowForChecks(for id: AgentNodeID)
        -> (view: ToolCallView, frameInList: NSRect, gapAbove: CGFloat?, gapBelow: CGFloat?)? {
        layoutSubtreeIfNeeded()
        collectionView.layoutSubtreeIfNeeded()
        guard let index = displayIndexByID[id],
              let item = collectionView.item(at: IndexPath(item: index, section: 0)) as? AgentTranscriptCollectionItem,
              let tool = item.hostView?.rendererView as? ToolCallView else { return nil }
        tool.layoutSubtreeIfNeeded()
        return (tool, tool.convert(tool.bounds, to: self),
                transcriptLayout.qaGapAboveForChecks(index),
                transcriptLayout.qaGapAboveForChecks(index + 1))
    }
    @discardableResult
    func qaRevealToolRowForChecks(_ id: AgentNodeID) -> Bool {
        guard let index = displayIndexByID[id] else { return false }
        collectionView.scrollToItems(at: [IndexPath(item: index, section: 0)], scrollPosition: .top)
        layoutSubtreeIfNeeded(); collectionView.layoutSubtreeIfNeeded()
        return true
    }

    @discardableResult
    func qaPerformToolDisclosureClick(for id: AgentNodeID) -> Bool {
        // DISPLAY index, not the semantic row index: with clustering the two
        // differ the moment anything folds above this row (S4.3).
        guard let index = displayIndexByID[id],
              let item = collectionView.item(at: IndexPath(item: index, section: 0)) as? AgentTranscriptCollectionItem,
              let tool = item.hostView?.rendererView as? ToolCallView else { return false }
        tool.disclosureButton.performClick(nil)
        layoutSubtreeIfNeeded()
        return true
    }

    /// Clicks a completed-reasoning row's real disclosure control and returns
    /// the row's measured height before and after, so a witness can assert the
    /// row actually GREW — the body is clipped to the item, so a toggle that
    /// does not remeasure renders the thinking text outside its own bounds.
    func qaPerformReasoningDisclosureClick(for entryID: AgentNodeID) -> (before: CGFloat, after: CGFloat)? {
        guard let index = displayIndexByID[entryID],
              let item = collectionView.item(at: IndexPath(item: index, section: 0)) as? AgentTranscriptCollectionItem,
              let disclosure = item.reasoningDisclosureView else { return nil }
        let before = transcriptLayout.layoutAttributesForItem(
            at: IndexPath(item: index, section: 0))?.frame.height ?? 0
        disclosure.disclosureButton.performClick(nil)
        layoutSubtreeIfNeeded()
        collectionView.layoutSubtreeIfNeeded()
        let after = transcriptLayout.layoutAttributesForItem(
            at: IndexPath(item: index, section: 0))?.frame.height ?? 0
        return (before, after)
    }

    func qaReasoningBodyGeometryForChecks(for entryID: AgentNodeID)
        -> (viewWidth: CGFloat, containerWidth: CGFloat, hostWidths: [CGFloat])? {
        guard let index = displayIndexByID[entryID],
              let item = collectionView.item(at: IndexPath(item: index, section: 0)) as? AgentTranscriptCollectionItem,
              let disclosure = item.reasoningDisclosureView else { return nil }
        return disclosure.qaBodyGeometryForChecks
    }

    func qaReasoningBodyDiagnosticForChecks(for entryID: AgentNodeID) -> String? {
        guard let index = displayIndexByID[entryID],
              let item = collectionView.item(at: IndexPath(item: index, section: 0)) as? AgentTranscriptCollectionItem,
              let disclosure = item.reasoningDisclosureView else { return nil }
        return disclosure.qaBodyDiagnosticForChecks
    }

    /// The reasoning body's rendered rect, in the row view's own space, so a
    /// witness can prove it is INSIDE the row rather than drawn over its
    /// neighbours (the artifacting Dylan photographed).
    func qaReasoningBodyOverflowForChecks(for entryID: AgentNodeID) -> CGFloat? {
        guard let index = displayIndexByID[entryID],
              let item = collectionView.item(at: IndexPath(item: index, section: 0)) as? AgentTranscriptCollectionItem,
              let disclosure = item.reasoningDisclosureView else { return nil }
        return disclosure.qaBodyOverflowForChecks
    }

    /// Production-route probe: returns the exact compact text supplied to the
    /// renderer, never the actor record or semantic payload. This lets geometry
    /// and privacy probes prove that terminal detail composes while active work
    /// remains summary/status-only.
    func qaPresentedToolSummary(for blockID: AgentNodeID) -> String? {
        guard let block = rows.compactMap(\.block).first(where: { $0.id == blockID }),
              case let .toolCall(payload) = presentedToolBlock(block).payload else { return nil }
        return payload.summary
    }
    /// Production-route probe: the presented row's TITLE (the action
    /// sentence `collapsed(_:).actionLine` composes into, or the tool-name
    /// fallback when there is nothing to say) — distinct from
    /// `qaPresentedToolSummary`'s disclosure body, so a witness can tell
    /// "the sentence rendered as the title" apart from "the same words showed
    /// up echoed as a body argument line".
    func qaPresentedToolTitle(for blockID: AgentNodeID) -> String? {
        guard let block = rows.compactMap(\.block).first(where: { $0.id == blockID }),
              case let .toolCall(payload) = presentedToolBlock(block).payload else { return nil }
        return payload.name
    }
    /// The whole presented tool block, exactly as the host hands it to
    /// `ToolCallRenderer`, so a witness can render the real row from it and read
    /// the words a reader sees.
    func qaPresentedToolBlock(for blockID: AgentNodeID) -> AgentBlock? {
        guard let block = rows.compactMap(\.block).first(where: { $0.id == blockID }) else { return nil }
        let presented = presentedToolBlock(block)
        guard case .toolCall = presented.payload else { return nil }
        return presented
    }
    #if ARRAY_FILM
    /// Film build only: the presented title of the tool row for one provider item id
    /// (the tool_use id a runner reported), or nil when no row carries it.
    func qaPresentedToolTitle(forProviderItemID itemID: String) -> String? {
        guard let blockID = toolDetailIDByBlockID.first(where: { $0.value.providerItemID.rawValue == itemID })?.key else { return nil }
        return qaPresentedToolTitle(for: blockID)
    }
    #endif
    /// TR-01 — the whole presented diff payload, so a witness can drive the real
    /// renderer with it and assert the SENTENCE the user reads, not just the
    /// array behind it.
    func qaPresentedDiffPayload(for blockID: AgentNodeID) -> AgentDiffPayload? {
        guard let block = rows.compactMap(\.block).first(where: { $0.id == blockID }),
              case let .diff(payload) = presentedToolBlock(block).payload else { return nil }
        return payload
    }

    func qaPresentedDiffFiles(for blockID: AgentNodeID) -> [AgentDiffFileSummary]? {
        guard let block = rows.compactMap(\.block).first(where: { $0.id == blockID }),
              case let .diff(payload) = presentedToolBlock(block).payload else { return nil }
        return payload.files
    }
    func richInlineTextViewsInSelectionOrder() -> [RichInlineTextView] {
        var found: [RichInlineTextView] = []
        func collect(_ view: NSView) {
            if let text = view as? RichInlineTextView { found.append(text) }
            view.subviews.forEach(collect)
        }
        collect(collectionView)
        return found.sorted { lhs, rhs in
            let left = lhs.convert(lhs.bounds, to: collectionView)
            let right = rhs.convert(rhs.bounds, to: collectionView)
            if abs(left.minY - right.minY) > 0.5 { return left.minY < right.minY }
            return left.minX < right.minX
        }
    }
    var qaLiveHostCount: Int {
        trackedHosts = trackedHosts.filter { $0.value.value != nil }
        return trackedHosts.count
    }
    var qaRepresentedHostIdentities: [AgentNodeID: ObjectIdentifier] {
        trackedHosts.values.reduce(into: [:]) { result, weakHost in
            guard let host = weakHost.value, let id = host.representedID else { return }
            result[id] = ObjectIdentifier(host)
        }
    }
    func qaHostIdentity(for id: AgentNodeID) -> ObjectIdentifier? {
        qaRepresentedHostIdentities[id]
    }
    /// Exercises the collection item's real reset/rebind path with an offscreen
    /// retained item, so incremental identity checks include a reused host that is
    /// not discoverable through `visibleItems()`.
    func qaExerciseReuseBoundary(from oldID: AgentNodeID, to newID: AgentNodeID) throws {
        guard let oldRow = rowsByID[oldID], let oldBlock = oldRow.block else {
            throw UpdateError.missingQARow(oldID)
        }
        guard let newRow = rowsByID[newID], let newBlock = newRow.block else {
            throw UpdateError.missingQARow(newID)
        }
        let item = AgentTranscriptCollectionItem()
        _ = item.view
        let host = item.installHost(registry: registry, cache: measurementCache)
        track(host)
        do {
            try host.apply(block: oldBlock, entryRole: oldRow.role, context: renderContext)
            item.prepareForReuse()
            try host.apply(block: newBlock, entryRole: newRow.role, context: renderContext)
        } catch {
            throw UpdateError.renderer(error)
        }
        qaReuseWitnessItem = item
    }
    /// WS5: the measurement identity contributed by the page zoom. One place,
    /// so a new measurement call site cannot silently fall back to `.standard`.
    private var pageZoomSizePolicy: AgentContentSizePolicy {
        AgentContentSizePolicy(scaleBucket: renderContext.pageZoom.percent)
    }

    /// The transcript's OWN chrome — the parts that are not a renderer's.
    private func applyPageZoomToOwnChrome(_ zoom: AgentPageZoom) {
        jumpToLatestButton.font = .token(.label, zoom: zoom)
        jumpToLatestTrailing.constant = -CGFloat(zoom.scaled(Double(Space.l)))
        jumpToLatestBottom.constant = -CGFloat(zoom.scaled(Double(Space.l)))
        tailStatusLabel.font = .token(.label, zoom: zoom)
        // A cluster header is NOT an `AgentBlockHostView`, so the visible-host
        // refresh below never reaches it. A visible header would otherwise keep
        // the previous rung's font until AppKit happened to recycle it.
        for case let item as AgentToolClusterHeaderItem in collectionView.visibleItems() {
            guard let view = item.headerView,
                  let clusterID = view.clusterID,
                  let header = clusterHeadersByID[clusterID] else { continue }
            view.apply(
                clusterID: clusterID,
                summary: clusterSummaryText(header),
                expanded: header.isExpanded,
                theme: renderContext.appearance,
                tokens: renderContext.tokens,
                zoom: zoom
            )
        }
        refreshVisibleTurnCards(force: true)
    }

    /// WS5 positive control. Counts the times the tile actually pushed a NEW
    /// rung through this view — a witness that asserts "nothing moved" is
    /// worthless without proof the path ran at all.
    private(set) var qaPageZoomTransitionCount = 0
    var qaPageZoomPercent: Int { renderContext.pageZoom.percent }
    var qaLayoutPageZoomPercent: Int { transcriptLayout.pageZoom.percent }
    var qaMeasurementMissCount: Int { measurementCache.measurementMissCount }
    /// The scale bucket this view hands the measurement cache. Read back rather
    /// than re-derived: the failure this exists for is the SHIPPED default
    /// (`.standard`, 100) being used at every rung, which no height comparison
    /// can see while the scaled content insets also move the width bucket.
    var qaMeasurementScaleBucket: Int { pageZoomSizePolicy.scaleBucket }
    var qaScaledRowSpacing: CGFloat { transcriptLayout.scaledRowSpacing }
    var qaScaledInterTurnSpacing: CGFloat { transcriptLayout.scaledInterTurnSpacing }
    var qaScaledContentInsets: NSEdgeInsets { transcriptLayout.scaledContentInsets }
    var qaJumpToLatestFontSize: CGFloat { jumpToLatestButton.font?.pointSize ?? 0 }
    var qaCachedMeasurementCount: Int { measurementCache.cachedMeasurementCount }
    var qaLayoutPreparePassCount: Int { transcriptLayout.preparePassCount }
    var qaShowsJumpToLatest: Bool { !jumpToLatestButton.isHidden }
    var qaVisibleItemCountForChecks: Int { collectionView.visibleItems().count }
    var qaCollectionDiagnosticsForChecks: String {
        let rect = collectionView.visibleRect
        return "frame=\(collectionView.frame) visible=\(rect) hidden=\(collectionView.isHiddenOrHasHiddenAncestor) window=\(collectionView.window != nil) attributes=\(transcriptLayout.layoutAttributesForElements(in: rect).count)"
    }

    var qaVisibleAccessibilityText: [String] {
        collectionView.visibleItems().compactMap { item in
            guard let item = item as? AgentTranscriptCollectionItem,
                  let renderer = item.hostView?.rendererView else { return nil }
            return [renderer.accessibilityLabel(), renderer.accessibilityValue() as? String]
                .compactMap { $0 }
                .joined(separator: " ")
        }
    }

    var qaVisibleAccessibilityOrder: [AgentNodeID] {
        collectionView.visibleItems().compactMap { item -> (Int, AgentNodeID)? in
            guard let item = item as? AgentTranscriptCollectionItem,
                  let indexPath = collectionView.indexPath(for: item),
                  let id = item.hostView?.representedID else { return nil }
            return (indexPath.item, id)
        }.sorted { $0.0 < $1.0 }.map(\.1)
    }
}

// MARK: - Turn cards (`.plans/70` S8, direction C)

/// What one turn amounts to, for the pieces of its card. Built lazily for
/// cards on screen and cached until the plan or the tool details move.
struct TurnCardStats: Equatable {
    var askText = ""
    var timeText: String?
    var ticks: [AgentWorkTick] = []
    var steps = 0
    var files = 0
    var failures = 0
    var errorLine: String?
    var span: TimeInterval?
    var answerLead: String?
    var chips: [AgentTurnOutcomeModel.Chip] = []
}

extension AgentTranscriptListView {
    fileprivate typealias Header = AgentTranscriptClusterPlanner.Header

    fileprivate func rebuildTurnCardRoles() {
        var roles: [TurnCardRole] = []
        roles.reserveCapacity(displayItems.count)
        var inLog = false
        for item in displayItems {
            switch item {
            case let .header(header):
                switch header.scope {
                case .ask, .foldedTurn:
                    roles.append(.turnHead)
                    inLog = false
                case .workStrip:
                    roles.append(.strip)
                    inLog = header.isExpanded
                case .outcome:
                    roles.append(.outcome)
                    inLog = false
                case .toolCluster, .turn:
                    roles.append(inLog ? .log : .answer)
                }
            case let .row(index):
                if inLog, cachedRowFacts.indices.contains(index), cachedRowFacts[index].isWork {
                    roles.append(.log)
                } else {
                    inLog = false
                    roles.append(.answer)
                }
            }
        }
        turnCardRoles = roles
    }

    /// The air above a display item. The card's parts sit `cardGap` apart, an
    /// opened log is dense, and a turn starts after `turnGap` with the rule in
    /// its middle. Nil is the ordinary row gap (answer → answer).
    fileprivate func turnCardSpacing(before index: Int) -> CGFloat? {
        guard index > 0, turnCardRoles.indices.contains(index) else { return nil }
        let zoom = renderContext.pageZoom
        let previous = turnCardRoles[index - 1]
        switch turnCardRoles[index] {
        case .turnHead:
            return AgentTurnCardMetrics.scaled(AgentTurnCardMetrics.turnGap, zoom)
        case .strip, .outcome:
            return AgentTurnCardMetrics.scaled(AgentTurnCardMetrics.cardGap, zoom)
        case .log:
            return AgentTurnCardMetrics.scaled(
                previous == .strip ? AgentTurnCardMetrics.logGap * 2 : AgentTurnCardMetrics.logGap, zoom)
        case .answer:
            return previous == .answer ? nil : AgentTurnCardMetrics.scaled(AgentTurnCardMetrics.cardGap, zoom)
        }
    }

    // MARK: Facts

    private func isNewestTurn(_ header: Header) -> Bool {
        header.turnRange?.upperBound == rows.count
    }

    private func turnKey(_ header: Header) -> AgentNodeID {
        guard let range = header.turnRange, rows.indices.contains(range.lowerBound) else { return header.id }
        return rows[range.lowerBound].id
    }

    fileprivate func turnCardStats(for header: Header) -> TurnCardStats {
        let key = turnKey(header)
        if let cached = turnCardStatsCache[key] { return cached }
        var stats = TurnCardStats()
        guard let range = header.turnRange else { return stats }
        var askBlocks: [AgentBlock] = []
        var askOpen = true
        var fileNames = Set<String>()
        var leadAfterLastStep: String?
        var firstLead: String?
        var first: Date?
        var last: Date?
        var timing: AgentTurnTiming?
        for index in range where rows.indices.contains(index) {
            let row = rows[index]
            if let recorded = entryTurnTimingsByID[row.entryID] { timing = recorded }
            if let date = entryDatesByID[row.entryID] ?? nil {
                if first == nil || date < first! { first = date }
                if last == nil || date > last! { last = date }
            }
            if let end = entryEndDatesByID[row.entryID] ?? nil, last == nil || end > last! { last = end }
            if askOpen, row.role == .user, let block = row.block,
               UserPromptRenderer.supportedKinds.contains(block.kind),
               index == range.lowerBound || !Self.startsTurn(rows, at: index) {
                askBlocks.append(block)
                continue
            }
            askOpen = false
            guard !supersededRowIDs.contains(row.id), let block = row.block else { continue }
            switch block.payload {
            case let .toolCall(payload):
                let failed = payload.status == .failed
                stats.steps += 1
                if failed { stats.failures += 1 }
                stats.ticks.append(.of(toolName: payload.name, failed: failed))
                leadAfterLastStep = nil
            case let .commandOutput(payload):
                let failed = payload.status == .failed
                stats.steps += 1
                if failed { stats.failures += 1 }
                stats.ticks.append(failed ? .failed : .run)
                leadAfterLastStep = nil
            case .diff:
                // A file change is a step too: presence counts it, and it is
                // the step the reader most wants to see on the barcode.
                stats.steps += 1
                stats.ticks.append(.edit)
                leadAfterLastStep = nil
                guard case let .diff(payload) = presentedToolBlock(block).payload else { break }
                if payload.files.isEmpty {
                    // The provider's own safe label until (or unless) the file
                    // list arrives — never a guessed path or count.
                    let label = Self.firstLine(payload.summary ?? payload.text)
                    stats.chips.append(.init(
                        title: label.count > 48 ? String(label.prefix(47)) + "\u{2026}" : label,
                        added: nil, removed: nil, blockID: block.id))
                }
                for file in payload.files {
                    fileNames.insert(file.displayName)
                    stats.chips.append(.init(
                        title: (file.displayName as NSString).lastPathComponent,
                        added: file.addedLineCount, removed: file.removedLineCount, blockID: block.id))
                }
            case .error:
                if stats.errorLine == nil {
                    stats.errorLine = Self.firstLine(AgentTranscriptCopyController.plainText(for: [block]))
                }
            default:
                guard row.role == .assistant, UserPromptRenderer.supportedKinds.contains(block.kind) else { break }
                let text = AgentTranscriptCopyController.plainText(for: [block])
                if firstLead == nil { firstLead = text }
                if leadAfterLastStep == nil { leadAfterLastStep = text }
            }
        }
        stats.files = fileNames.count
        stats.askText = AgentTranscriptCopyController.plainText(for: askBlocks)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if rows.indices.contains(range.lowerBound),
           let date = entryDatesByID[rows[range.lowerBound].entryID] ?? nil {
            stats.timeText = Self.hoverTimeFormatter.string(from: date)
        }
        if let timing { stats.span = timing.duration }
        else if let first, let last, last.timeIntervalSince(first) > 0 { stats.span = last.timeIntervalSince(first) }
        stats.answerLead = (leadAfterLastStep ?? firstLead).map(Self.firstSentence)
        turnCardStatsCache[key] = stats
        return stats
    }

    static func firstLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return line.trimmingCharacters(in: .whitespaces)
    }

    /// The answer's first sentence, for a folded turn's outcome line.
    static func firstSentence(_ text: String) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        var end = flat.endIndex
        for terminator in [". ", "! ", "? "] {
            if let range = flat.range(of: terminator), range.lowerBound < end { end = range.lowerBound }
        }
        var sentence = String(flat[..<end])
        if end < flat.endIndex { sentence += "." }
        return sentence.count > 120 ? String(sentence.prefix(119)) + "\u{2026}" : sentence
    }

    private static func workTail(_ stats: TurnCardStats, liveSteps: Int? = nil) -> [String] {
        let steps = max(stats.steps, liveSteps ?? 0)
        var parts: [String] = []
        if steps > 0 { parts.append("\(steps) step\(steps == 1 ? "" : "s")") }
        if stats.files > 0 { parts.append("\(stats.files) file\(stats.files == 1 ? "" : "s")") }
        if stats.failures > 0 { parts.append("\(stats.failures) failed") }
        return parts
    }

    // MARK: Models

    /// Whether the newest turn is open right now, by the best authority
    /// available: the tile's presence, else the turn boundary it reported.
    private var newestTurnIsLive: Bool {
        if let turnPresence, turnPresence.phase != .idle { return turnPresence.isLive }
        return turnIsInFlight || (tailThinkingIndicatorIsVisible && !tailIsSettled)
    }

    /// What the strip says while the turn is open. Never empty: the tile's own
    /// phase line when it has one, otherwise the presence phase on its clock.
    private func liveStripText(now: Date = AgentElapsedClock.now()) -> String {
        let tile = liveStatusText.trimmingCharacters(in: .whitespaces)
        if !tile.isEmpty { return tile }
        guard let presence = turnPresence, presence.isLive else { return "Working" }
        var text: String
        switch presence.phase {
        case .starting: text = presence.startupDetail ?? "Starting\u{2026}"
        case .thinking: text = "Thinking"
        case let .tool(tool): text = "Running \(ManagedAgentTileNSView.shortToolTitle(tool))"
        case .writing: text = "Writing"
        case .idle, .settled, .failed: text = "Working"
        }
        if let started = presence.startedAt {
            text += " \u{00B7} \(ManagedAgentTileNSView.liveElapsedText(now.timeIntervalSince(started)))"
        }
        return text
    }

    fileprivate func stripModel(for header: Header) -> AgentWorkStripModel {
        let stats = turnCardStats(for: header)
        let hasWork = !header.memberIndexes.isEmpty
        var model = AgentWorkStripModel(
            tone: .done, text: "", ticks: stats.ticks, countText: nil,
            hasWork: hasWork, isExpanded: header.isExpanded)
        let newest = isNewestTurn(header)
        if newest, newestTurnIsLive {
            let steps = max(stats.steps, turnPresence?.stepCount ?? 0)
            model.tone = .working
            model.text = liveStripText()
            model.countText = steps > 0 ? "\(steps)" : nil
            return model
        }
        if newest, let presence = turnPresence, presence.phase.isTerminal {
            let duration = presence.settledDuration.map(ManagedAgentTileNSView.settledDurationText)
            let tail = Self.workTail(stats, liveSteps: presence.stepCount)
            func joined(_ head: String) -> String { ([head] + tail).joined(separator: " \u{00B7} ") }
            switch presence.phase {
            case .settled(.completed):
                model.tone = .done
                model.text = joined(duration.map { "Worked \($0)" } ?? "Worked")
            case .settled(.stoppedByUser):
                model.tone = .stopped
                model.text = joined(duration.map { "You stopped after \($0)" } ?? "You stopped")
            case .settled(.interrupted):
                model.tone = .stopped
                model.text = joined(duration.map { "Interrupted after \($0)" } ?? "Interrupted")
            case .settled(.processLost):
                model.tone = .failed
                model.text = (duration.map { "Ended after \($0)" } ?? "Ended")
                    + " \u{2014} the agent process exited without finishing"
            case let .failed(message):
                model.tone = .failed
                let reason = (message ?? stats.errorLine).map(Self.firstLine)
                model.text = ([duration.map { "Failed after \($0)" } ?? "Failed"] + (reason.map { [$0] } ?? []))
                    .joined(separator: " \u{00B7} ")
            case .idle, .starting, .thinking, .tool, .writing:
                break
            }
            return model
        }
        // History: what the document itself can say. A missing timestamp
        // drops the clause; it is never invented.
        if let errorLine = stats.errorLine {
            model.tone = .failed
            model.text = "Failed \u{00B7} \(errorLine)"
            return model
        }
        model.tone = .done
        let head = stats.span.map { "Worked \(ManagedAgentTileNSView.settledDurationText($0))" } ?? "Worked"
        model.text = ([head] + Self.workTail(stats)).joined(separator: " \u{00B7} ")
        return model
    }

    fileprivate func askModel(for header: Header) -> AgentTurnAskModel {
        let stats = turnCardStats(for: header)
        return AgentTurnAskModel(
            text: stats.askText, timeText: stats.timeText,
            isExpanded: header.isExpanded, canFold: !isNewestTurn(header))
    }

    fileprivate func foldedModel(for header: Header) -> AgentFoldedTurnModel {
        let stats = turnCardStats(for: header)
        var parts: [String] = []
        let tone: AgentTurnTone
        if let errorLine = stats.errorLine {
            tone = .failed
            parts.append("Failed")
            parts.append(errorLine)
        } else {
            tone = .done
            if let span = stats.span { parts.append(ManagedAgentTileNSView.settledDurationText(span)) }
            parts.append(contentsOf: Self.workTail(stats))
            if let lead = stats.answerLead, !lead.isEmpty { parts.append("\u{201C}\(lead)\u{201D}") }
        }
        if parts.isEmpty { parts.append("Answered") }
        let ask = stats.askText.split(whereSeparator: \.isNewline).joined(separator: " ")
        return AgentFoldedTurnModel(
            askText: ask, timeText: stats.timeText, tone: tone,
            outcomeText: parts.joined(separator: " \u{00B7} "))
    }

    fileprivate func outcomeModel(for header: Header) -> AgentTurnOutcomeModel {
        AgentTurnOutcomeModel(chips: turnCardStats(for: header).chips)
    }

    // MARK: Measurement

    fileprivate func turnCardHeight(for header: Header, width: CGFloat) -> CGFloat? {
        guard header.scope.isTurnCard else { return nil }
        let zoom = renderContext.pageZoom
        switch header.scope {
        case .workStrip:
            return AgentTurnCardMetrics.stripHeight(zoom: zoom)
        case .foldedTurn:
            return AgentTurnCardMetrics.foldedHeight(zoom: zoom)
        case .ask:
            let model = askModel(for: header)
            let key = "\(header.id.rawValue)|\(Int(width.rounded()))|\(zoom.percent)|\(model.isExpanded)|\(model.canFold)|\(model.text.hashValue)|\(model.timeText ?? "")"
            if let cached = turnCardHeightCache[key] { return cached }
            let height = AgentTurnAskView.measure(model, width: width, zoom: zoom).height
            turnCardHeightCache[key] = height
            return height
        case .outcome:
            let model = outcomeModel(for: header)
            var hasher = Hasher()
            hasher.combine(model.chips.count)
            for chip in model.chips {
                hasher.combine(chip.title)
                hasher.combine(chip.added)
                hasher.combine(chip.removed)
            }
            let key = "\(header.id.rawValue)|\(Int(width.rounded()))|\(zoom.percent)|\(hasher.finalize())"
            if let cached = turnCardHeightCache[key] { return cached }
            let height = max(1, AgentTurnOutcomeView.measuredHeight(for: model, width: width, zoom: zoom))
            turnCardHeightCache[key] = height
            return height
        case .toolCluster, .turn:
            return nil
        }
    }

    // MARK: Presentation

    fileprivate func configureTurnCardItem(_ item: AgentTurnCardItem, header: Header) {
        switch header.scope {
        case .ask:
            let view = item.installAsk()
            view.apply(id: header.id, model: askModel(for: header), context: renderContext)
            let foldID = AgentTranscriptClusterPlanner.foldedTurnID(forTurnFirstMember: turnKey(header))
            view.onToggleMore = { [weak self] in self?.toggleCluster(header.id) }
            view.onFold = { [weak self] in self?.toggleCluster(foldID) }
        case .workStrip:
            let view = item.installStrip()
            view.apply(id: header.id, model: stripModel(for: header), context: renderContext)
            view.onToggle = { [weak self] in self?.toggleCluster(header.id) }
        case .foldedTurn:
            let view = item.installFolded()
            view.apply(id: header.id, model: foldedModel(for: header), context: renderContext)
            view.onOpen = { [weak self] in self?.toggleCluster(header.id) }
        case .outcome:
            let view = item.installOutcome()
            view.apply(id: header.id, model: outcomeModel(for: header), context: renderContext)
            view.onOpenChip = { [weak self] chip in
                self?.renderContext.actions.perform(.openDiff(blockID: chip.blockID))
            }
        case .toolCluster, .turn:
            break
        }
    }

    /// The `setThinkingStatusText` move for turn cards: the live strip's words
    /// and every visible card's model are re-driven in place, never through a
    /// snapshot reload. O(visible cards).
    func refreshVisibleTurnCards(force: Bool = false) {
        guard isTurnCards else { return }
        for case let item as AgentTurnCardItem in collectionView.visibleItems() {
            if let view = item.stripView, let id = view.stripID, let header = clusterHeadersByID[id] {
                let model = stripModel(for: header)
                if force { view.apply(id: id, model: model, context: renderContext) }
                else if model != view.model { view.setModel(model) }
            } else if let view = item.askView, let id = view.askID, let header = clusterHeadersByID[id] {
                let model = askModel(for: header)
                if force || model != view.model { view.apply(id: id, model: model, context: renderContext) }
            } else if let view = item.foldedView, let id = view.foldID, let header = clusterHeadersByID[id] {
                let model = foldedModel(for: header)
                if force || model != view.model { view.apply(id: id, model: model, context: renderContext) }
            } else if let view = item.outcomeView, let id = view.outcomeID, let header = clusterHeadersByID[id] {
                let model = outcomeModel(for: header)
                if force || model != view.model { view.apply(id: id, model: model, context: renderContext) }
            }
        }
    }

    /// The tile's presence, pushed wherever it repaints its own status. Equal
    /// values cost nothing.
    func setTurnPresence(_ presence: AgentTurnPresence?) {
        guard isTurnCards, turnPresence != presence else { return }
        turnPresence = presence
        refreshVisibleTurnCards()
    }

    // MARK: QA

    /// Every display item with its turn-card role and frame, in display order.
    var qaTurnCardItemsForChecks: [(id: AgentNodeID, role: TurnCardRole?, scope: AgentTranscriptClusterPlanner.Header.Scope?, frame: CGRect)] {
        transcriptLayout.prepare()
        return displayIDs.enumerated().map { index, id in
            let frame = transcriptLayout.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame ?? .zero
            let role = turnCardRoles.indices.contains(index) ? turnCardRoles[index] : nil
            return (id, role, clusterHeadersByID[id]?.scope, frame)
        }
    }

    /// The model each visible strip is showing right now.
    var qaVisibleWorkStripModelsForChecks: [AgentWorkStripModel] {
        collectionView.visibleItems().compactMap { ($0 as? AgentTurnCardItem)?.stripView?.model }
    }

    /// The strip model the newest turn WOULD show, whether or not it is on screen.
    var qaNewestWorkStripModelForChecks: AgentWorkStripModel? {
        guard let header = displayItems.reversed().compactMap({ item -> Header? in
            if case let .header(header) = item, header.scope == .workStrip { return header }
            return nil
        }).first, isNewestTurn(header) else { return nil }
        return stripModel(for: header)
    }

    var qaTurnCardFoldedModelsForChecks: [AgentFoldedTurnModel] {
        displayItems.compactMap { item in
            guard case let .header(header) = item, header.scope == .foldedTurn else { return nil }
            return foldedModel(for: header)
        }
    }

    var qaVisibleTurnCardItemsForChecks: [AgentTurnCardItem] {
        collectionView.visibleItems().compactMap { $0 as? AgentTurnCardItem }
    }

    var qaTurnCardRolesForChecks: [TurnCardRole] { turnCardRoles }
}
