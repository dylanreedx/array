import AppKit
import ContinuumRevivedAgentContent
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// A view-owned snapshot of composer editing state. Tiles bind to this value;
/// they do not reach through the composer to mutate its NSTextView.
struct AgentComposerDraft: Equatable {
    var text: String
    var selection: NSRange
    var revision: UInt64
    var imageAttachments: [AgentPromptImageAttachment] = []
    var fileReferences: [AgentPromptFileReference] = []
    var agentReferences: [AgentPromptReference] = []
    var boardReferences: [BoardPromptReference] = []
    var taskContext: BoardTaskContext? = nil

    static let empty = AgentComposerDraft(text: "", selection: NSRange(location: 0, length: 0), revision: 0, imageAttachments: [], fileReferences: [])
}

/// Presentation-only composer variants (P4.10 owner direction). The full-turn
/// composer is the agent tile's command surface; the compact freeform shell is
/// the reusable response surface reviewed ahead of any provider response-mode
/// contract. The variant changes shell presentation only — intent, draft-store,
/// history, and action wiring are identical across variants, and nothing here
/// fabricates a response contract that `AgentRequestPayload` does not expose.
enum AgentComposerVariant {
    case fullTurn
    case compactFreeform

    var maximumVisibleLines: Int {
        switch self {
        case .fullTurn: return 8
        case .compactFreeform: return 4
        }
    }

    /// The compact shell completes references only; command completion stays a
    /// full-turn affordance.
    var completionTriggers: Set<Character> {
        switch self {
        case .fullTurn: return AgentCompletionQueryDetector.supportedTriggers
        case .compactFreeform: return ["@", "$"]
        }
    }

    var placeholder: String {
        switch self {
        case .fullTurn: return "Send a prompt to the agent…"
        case .compactFreeform: return "Write a response…"
        }
    }
}

/// Restricts an existing suggestion source to a variant's triggers without
/// duplicating provider logic. An excluded trigger yields no suggestions, so the
/// surface simply never opens for it.
private struct TriggerRestrictedCompletionSource: AgentCompletionSuggestionSource {
    let base: any AgentCompletionSuggestionSource
    let triggers: Set<Character>

    func suggestions(for query: AgentCompletionQuery) async -> [AgentCompletion] {
        guard triggers.contains(query.trigger) else { return [] }
        return await base.suggestions(for: query)
    }
}

/// Isolated custom composer shell. The surface and focus treatment are owned here
/// while `ComposerTextView` remains the native editing engine.
@MainActor
private final class ComposerScrollView: NSScrollView {
    private var retileGuard = CanvasNSView.ScrollViewPixelGridRetileGuard()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let clip = ComposerClipView()
        clip.drawsBackground = false
        contentView = clip
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func tile() {
        guard !retileGuard.shouldDefer(self) else { return }
        super.tile()
        retileGuard.didTile(self)
    }
}

@MainActor
private final class ComposerClipView: NSClipView {
    override func setBoundsOrigin(_ newOrigin: NSPoint) {
        guard !CanvasNSView.shouldDeferSubPixelClipOrigin(self, to: newOrigin) else { return }
        super.setBoundsOrigin(newOrigin)
    }
}

@MainActor
final class AgentComposerView: NSView, TokenThemed, ComposerTextViewObserver, AgentPageZoomScalable {
    let variant: AgentComposerVariant
    let textView: ComposerTextView
    private(set) var scrollView: NSScrollView
    private let placeholderLabel = NSTextField(labelWithString: "")
    private let taskContextButton = NSButton(title: "", target: nil, action: nil)
    private var taskContextHeight: NSLayoutConstraint!
    private let attachmentRail: ComposerImageAttachmentRailView
    private let attachmentRailHeightConstraint: NSLayoutConstraint
    private let fileReferenceRail: ComposerFileReferenceRailView
    private let fileReferenceRailHeightConstraint: NSLayoutConstraint
    private let agentReferenceRail: ComposerFileReferenceRailView
    private let agentReferenceRailHeightConstraint: NSLayoutConstraint
    private let replyOptionRail: ComposerReplyOptionRailView
    private let replyOptionRailHeightConstraint: NSLayoutConstraint
    private var replyOptions: [AgentReplyOption] = []
    /// B4 → T5b — Array's steering and follow-up queue. The composer owns its
    /// state and verbs (↑ and ✎ edit into this draft), but no longer hosts it:
    /// since the 2026-10-13 owner review the tile docks it under the transcript
    /// (`pendingMessageRail`), where pending messages read as messages.
    private let queuedMessageRail: ComposerQueuedMessageRailView
    /// Where a refused rail edit says why. Nothing else: the permanent working
    /// chord line was removed in the 2026-10-13 owner review — the tile's send
    /// choice offers steer/queue/force send once there is a draft.
    private let keyHintLabel = NSTextField(labelWithString: "")
    private var keyHintHeightConstraint: NSLayoutConstraint!
    private var keyHintGapConstraint: NSLayoutConstraint!
    private var transientHint: String?
    private var transientHintToken = 0
    /// DI-01 dictation. The tile's mic pill shows the session; the hint row
    /// says which keys finish and discard it.
    private lazy var dictation = ComposerDictationController(host: self)
    /// True while dictation edits the editor: the draft store must not see a
    /// hypothesis, and the edit is not the user touching the text.
    private var isApplyingDictationEdit = false
    /// The tile mirrors these into the mic and its pill.
    var onDictationStateChange: ((DictationState) -> Void)?
    var onDictationLevel: ((Float) -> Void)?
    var onDictationPreparation: ((_ downloadingModel: Bool) -> Void)?
    /// Names near this agent (its own name, branch, sibling agents), most
    /// relevant first; the composer adds file names from its checkout.
    var onDictationVocabulary: (() -> [String])?
    static let dictationKeyHint = "↩ done · esc discard"
    /// Callbacks the tile wires to `AgentSupervisor`. Direct manipulation of
    /// Array's queue; only send-now on a follow-up touches the turn in flight
    /// (D2's force send).
    var onCancelQueuedMessage: ((UUID) -> Void)?
    var onClearQueuedMessages: (() -> Void)?
    var onResumeQueue: (() -> Void)?
    var onSendQueuedMessageNow: ((UUID) -> Void)?
    var onMoveQueuedMessage: ((UUID, Int) -> Void)?
    /// Removes one item from the queue and hands it back for editing.
    var onTakeQueuedMessageForEditing: ((UUID) async -> AgentComposerQueuedMessage?)?
    /// Paired with take: a rebind returns the original item to its own queue.
    var onRestoreQueuedMessageAfterFailedEdit: ((AgentComposerQueuedMessage) async -> Void)?
    var qaAfterQueuedEditAttachmentLoad: (@MainActor () async -> Void)?
    private var attachmentStore: AgentComposerAttachmentStore?
    private var importedAttachments: [AgentPromptImageAttachment] = []
    private var importedFileReferences: [AgentPromptFileReference] = []
    private var importedAgentReferences: [AgentPromptReference] = []
    private var importedBoardReferences: [BoardPromptReference] = []
    private var imageImportFailureCount = 0
    private var imageImportFailureCategories: [String] = []

    var onDraftChange: ((AgentComposerDraft) -> Void)?
    /// After `apply(_:)` replaced the draft. Presentation only; no draft value,
    /// so it cannot become a binding loop.
    var onDraftApplied: (() -> Void)?
    /// The editor gained (true) or lost (false) first responder.
    var onEditorFocusChange: ((Bool) -> Void)?
    /// Existing fire-and-forget seam retained until live-tile migration. It does
    /// not imply acceptance and therefore never clears a persisted draft.
    var onSubmitPrompt: ((String) -> Void)?
    /// An acceptance-aware seam for owners that can synchronously accept/reject
    /// send intent. Only `true` clears the per-agent draft.
    var onSubmitIntent: ((String) -> Bool)?
    /// Fires only after the supervisor accepts a submission carrying a task.
    /// The context value is captured before the accepted draft is cleared.
    var onAcceptedBoardTask: ((BoardTaskContext) -> Void)?
    /// Non-command semantic completion actions that belong to a provider adapter.
    /// Slash commands edit the draft and use the acceptance-aware action sink on
    /// Enter; the synchronous callback remains for direct file/skill adapters.
    var onCompletionAction: ((AgentCompletionPayload) -> Bool)?
    var onDismissSuggestions: (() -> Void)?
    /// Synchronous visual acknowledgement seam. Fired before draft-journal or
    /// attachment awaits so the transcript can respond in the submit frame.
    var onSubmissionStarted: ((AgentPrompt) -> Void)?
    /// A newly revealed tile accepts draft keys while its saved transcript
    /// loads. Sending waits for the saved history to precede the new turn.
    var initialHistoryPresentation: Task<Void, Never>?
    var onSubmissionFinished: ((Bool) -> Void)?
    /// Why the sink refused the submission, delivered just before
    /// `onSubmissionFinished(false)`. Absent when the submission never reached
    /// the sink at all (a lease or binding failure).
    var onSubmissionRefused: ((IntentRefusal) -> Void)?
    private(set) var draft: AgentComposerDraft = .empty
    private let completionController = CompletionPopoverController()
    // Keep an unbound composer useful as a real surface too. Managed tiles bind
    // their checkout-aware registry later, while palette/component surfaces can
    // still discover Array/provider commands without a separate wiring step.
    private var completionSource: any AgentCompletionSuggestionSource =
        AgentCompletionProviderRegistry(providers: [AgentCommandCompletionProvider()])
    private var completionContext: AgentCompletionContext?
    /// `@` browsing state belongs to the live composer surface, never the draft.
    private var completionNavigationPath: String?
    private var draftStore: AgentComposerDraftStore?
    private var draftAgentID: AgentID?
    private weak var actionSink: (any AgentTileActionSink)?
    private var turnSnapshot: AgentTileTurnSnapshot?
    private var actionTask: Task<Void, Never>?
    private var isPreparingTask = false
    private var restoreTask: Task<Void, Never>?
    private var acceptedDraftClearTask: Task<Void, Never>?
    private var submissionLease: AgentComposerSubmissionLease?
    private var submissionReleaseTask: Task<Void, Never>?
    private var pendingSubmittedPrompt: String?
    private var pendingSubmittedRevision: UInt64?
    private var pendingSubmittedDraft: AgentComposerDraft?
    private var pendingSubmittedDraftAgentID: AgentID?
    private var pendingSubmittedLease: AgentComposerSubmissionLease?
    /// A slash row edits the draft; Enter remains the one submission boundary.
    /// Keeping the typed descriptor beside the draft avoids reparsing ambiguous
    /// aliases while still letting the user add context before sending.
    private var selectedDraftCommand: (invocation: AgentCommandInvocation, token: String)?
    /// Deterministic component-check seam immediately before the draft-store
    /// actor await. Production leaves this nil; checks use it to cancel/rebind
    /// while lease admission is suspended without relying on scheduler timing.
    var qaBeforeSubmissionLeaseAcquisition: (() -> Void)?
    /// Deterministic component-check seam immediately before the sink handoff.
    /// Production leaves this nil; checks use it to cross cancellation/rebind
    /// after lease installation without relying on scheduler timing.
    var qaBeforeSubmissionSinkHandoff: (() -> Void)?
    /// Monotonic binding identity for every async composer task. Agent ID alone
    /// is insufficient when the same composer view is rebound more than once.
    private var bindingGeneration: UInt64 = 0
    private(set) var isEditorFocused = false
    private(set) var referenceDropHighlighted = false

    func setReferenceDropHighlight(_ value: Bool) {
        guard referenceDropHighlighted != value else { return }
        referenceDropHighlighted = value
        applyTokens()
    }
    private var isApplyingDraft = false
    private let heightController: ComposerHeightController
    /// WS5: the tile's page-zoom rung, delivered by the subtree walk.
    private(set) var pageZoom: AgentPageZoom = .default
    /// Constraints whose constant is `+internalPadding`, held so a zoom change
    /// can re-derive them: a constant baked into an activated anchor is
    /// otherwise unreachable.
    private var leadingPaddingConstraints: [NSLayoutConstraint] = []
    /// Constraints whose constant is `-internalPadding`.
    private var trailingPaddingConstraints: [NSLayoutConstraint] = []

    static var cornerRadius: CGFloat { CGFloat(AgentTileRadius.composer) }
    static let internalPadding = CGFloat(Space.l)

    /// `cornerRadius` at a page-zoom rung. Identity at 100%.
    static func cornerRadius(zoom: AgentPageZoom) -> CGFloat {
        CGFloat(zoom.scaled(AgentTileRadius.composer))
    }

    /// `internalPadding` at a page-zoom rung. Identity at 100%.
    static func internalPadding(zoom: AgentPageZoom) -> CGFloat {
        CGFloat(zoom.scaled(Space.l))
    }

    /// The padding ring this shell is currently drawing.
    var internalPadding: CGFloat { Self.internalPadding(zoom: pageZoom) }
    /// Both states draw THE hairline (`LineWidth.hairline`, the app-wide border
    /// ceiling). Focus is carried by the line's colour — `focusRing` against the
    /// resting `decorativeHairline` — not by a 2pt ring, which read as the thick
    /// grey frame the owner asked to remove.
    static let idleBorderWidth = CGFloat(LineWidth.hairline)
    /// Off when a `ComposerInsideCardView` paints the shell around this editor
    /// and its controls; the card then follows `onShellEmphasisChange`.
    var paintsShell = true { didSet { if paintsShell != oldValue { applyTokens() } } }
    /// Focused or drop-highlighted, for the card that paints the shell.
    var onShellEmphasisChange: ((Bool) -> Void)?
    static let focusedBorderWidth = CGFloat(LineWidth.hairline)
    static let maximumVisibleLines = AgentComposerVariant.fullTurn.maximumVisibleLines
    static let compactMaximumVisibleLines = AgentComposerVariant.compactFreeform.maximumVisibleLines

    init(frame frameRect: NSRect, variant: AgentComposerVariant) {
        self.variant = variant
        heightController = ComposerHeightController(
            maximumVisibleLines: variant.maximumVisibleLines
        )
        textView = ComposerTextView(frame: .zero)
        scrollView = ComposerScrollView(frame: .zero)
        attachmentRail = ComposerImageAttachmentRailView(frame: .zero)
        attachmentRailHeightConstraint = attachmentRail.heightAnchor.constraint(equalToConstant: 0)
        fileReferenceRail = ComposerFileReferenceRailView(frame: .zero)
        fileReferenceRailHeightConstraint = fileReferenceRail.heightAnchor.constraint(equalToConstant: 0)
        agentReferenceRail = ComposerFileReferenceRailView(frame: .zero)
        agentReferenceRailHeightConstraint = agentReferenceRail.heightAnchor.constraint(equalToConstant: 0)
        replyOptionRail = ComposerReplyOptionRailView(frame: .zero)
        replyOptionRailHeightConstraint = replyOptionRail.heightAnchor.constraint(equalToConstant: 0)
        queuedMessageRail = ComposerQueuedMessageRailView(frame: .zero)
        super.init(frame: frameRect)

        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.cornerRadius = Self.cornerRadius(zoom: pageZoom)
        layer?.masksToBounds = false

        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = textView
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        attachmentRail.translatesAutoresizingMaskIntoConstraints = false
        attachmentRail.onRemoveAttachment = { [weak self] attachment in
            self?.removeAttachment(attachment)
        }
        fileReferenceRail.translatesAutoresizingMaskIntoConstraints = false
        fileReferenceRail.onRemove = { [weak self] reference in
            self?.removeFileReference(reference)
        }
        agentReferenceRail.translatesAutoresizingMaskIntoConstraints = false
        agentReferenceRail.onRemoveAgent = { [weak self] reference in
            guard let self else { return }
            self.importedAgentReferences.removeAll { $0.agentID == reference.agentID }
            self.draft.revision &+= 1
            self.updateAgentReferenceRail()
            self.publishDraftChange()
        }
        agentReferenceRail.onRemoveBoard = { [weak self] reference in
            guard let self else { return }
            self.importedBoardReferences.removeAll { $0.boardID == reference.boardID && $0.projectID == reference.projectID }
            self.draft.revision &+= 1
            self.updateAgentReferenceRail()
            self.publishDraftChange()
        }
        replyOptionRail.translatesAutoresizingMaskIntoConstraints = false
        replyOptionRail.onSelect = { [weak self] option in
            self?.acceptReplyOption(option)
        }
        replyOptionRail.onCompactNotice = { [weak self] in self?.onCompactContext?() }
        replyOptionRail.onDismissNotice = { [weak self] in self?.onDismissCompactOffer?() }
        replyOptionRail.onRetryStall = { [weak self] in self?.onRetryStalledTurn?() }
        replyOptionRail.onStopStall = { [weak self] in self?.requestStop() }
        queuedMessageRail.onRemove = { [weak self] messageID in
            self?.onCancelQueuedMessage?(messageID)
        }
        queuedMessageRail.onClearAll = { [weak self] in
            self?.onClearQueuedMessages?()
        }
        queuedMessageRail.onResume = { [weak self] in
            self?.onResumeQueue?()
        }
        queuedMessageRail.onSendNow = { [weak self] messageID in
            self?.onSendQueuedMessageNow?(messageID)
        }
        queuedMessageRail.onMove = { [weak self] messageID, index in
            self?.onMoveQueuedMessage?(messageID, index)
        }
        queuedMessageRail.onEdit = { [weak self] messageID in
            self?.editQueuedMessage(messageID)
        }
        taskContextButton.translatesAutoresizingMaskIntoConstraints = false
        taskContextButton.isBordered = false
        taskContextButton.alignment = .left
        taskContextButton.target = self
        taskContextButton.action = #selector(removeTaskContext)
        taskContextButton.isHidden = true
        addSubview(taskContextButton)
        taskContextHeight = taskContextButton.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([taskContextHeight,
            taskContextButton.topAnchor.constraint(equalTo: topAnchor),
            taskContextButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            taskContextButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12)])
        addSubview(replyOptionRail)
        addSubview(fileReferenceRail)
        addSubview(agentReferenceRail)
        addSubview(attachmentRail)
        addSubview(scrollView)
        keyHintLabel.font = .token(.caption, zoom: pageZoom)
        keyHintLabel.lineBreakMode = .byTruncatingTail
        keyHintLabel.translatesAutoresizingMaskIntoConstraints = false
        keyHintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        keyHintLabel.isHidden = true
        addSubview(keyHintLabel)

        placeholderLabel.stringValue = variant.placeholder
        placeholderLabel.font = .token(.body, zoom: pageZoom)
        placeholderLabel.lineBreakMode = .byTruncatingTail
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        placeholderLabel.setAccessibilityElement(false)
        addSubview(placeholderLabel)

        let padding = Self.internalPadding(zoom: pageZoom)
        leadingPaddingConstraints = [
            replyOptionRail.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding),
            fileReferenceRail.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding),
            agentReferenceRail.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding),
            attachmentRail.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding),
            scrollView.topAnchor.constraint(equalTo: attachmentRail.bottomAnchor, constant: padding),
            keyHintLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding),
        ]
        trailingPaddingConstraints = [
            replyOptionRail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padding),
            fileReferenceRail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padding),
            agentReferenceRail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padding),
            attachmentRail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padding),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padding),
            keyHintLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -padding),
        ]
        keyHintHeightConstraint = keyHintLabel.heightAnchor.constraint(equalToConstant: 0)
        keyHintGapConstraint = keyHintLabel.topAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: 0)
        NSLayoutConstraint.activate([
            replyOptionRailHeightConstraint,
            replyOptionRail.topAnchor.constraint(equalTo: taskContextButton.bottomAnchor),
            fileReferenceRailHeightConstraint,
            fileReferenceRail.topAnchor.constraint(equalTo: replyOptionRail.bottomAnchor),
            attachmentRailHeightConstraint,
            agentReferenceRailHeightConstraint,
            agentReferenceRail.topAnchor.constraint(equalTo: fileReferenceRail.bottomAnchor),
            attachmentRail.topAnchor.constraint(equalTo: agentReferenceRail.bottomAnchor),
            keyHintHeightConstraint,
            keyHintGapConstraint,
            keyHintLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -padding),
            placeholderLabel.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: scrollView.trailingAnchor),
            placeholderLabel.topAnchor.constraint(equalTo: scrollView.topAnchor),
        ] + leadingPaddingConstraints + trailingPaddingConstraints)

        textView.composerObserver = self
        for name in [NSNotification.Name.NSUndoManagerWillUndoChange, .NSUndoManagerWillRedoChange] {
            NotificationCenter.default.addObserver(
                self, selector: #selector(undoManagerWillChange(_:)), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(readabilityOptionsDidChange(_:)),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil
        )
        textView.applyTokens()
        updatePlaceholder()
        applyTokens()
    }

    override convenience init(frame frameRect: NSRect) {
        self.init(frame: frameRect, variant: .fullTurn)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var acceptsFirstResponder: Bool { true }

    override var intrinsicContentSize: NSSize {
        // Reads the last layout-pass measurement only. Measuring here would
        // mutate the text container while AppKit may be querying intrinsic size
        // inside a live window display transaction, and the invalidated layout
        // then resizes the text view mid-display — an uncaught AppKit
        // needs-display-during-display exception that killed the v2 boot at the
        // P5.5 installed-candidate launch. Before the first layout pass, fall
        // back to one line of the current font without touching TextKit state.
        let editorHeight: CGFloat
        if let measurement = heightController.measurement {
            editorHeight = measurement.visibleEditorHeight
        } else {
            let font = textView.font
                ?? NSFont.systemFont(ofSize: CGFloat(pageZoom.scaled(Double(NSFont.systemFontSize))))
            editorHeight = textView.layoutManager?.defaultLineHeight(for: font)
                ?? ceil(font.ascender - font.descender + font.leading)
        }
        let railHeight = attachmentRail.isHidden ? 0 : ComposerImageAttachmentRailView.railHeight(zoom: pageZoom) + internalPadding
        let fileRailHeight = fileReferenceRail.isHidden ? 0 : ComposerFileReferenceRailView.railHeight(zoom: pageZoom)
        let optionRailHeight = replyOptionRail.isHidden ? 0 : ComposerReplyOptionRailView.railHeight(zoom: pageZoom)
        let hintHeight = (keyHintHeightConstraint?.constant ?? 0) + (keyHintGapConstraint?.constant ?? 0)
        return NSSize(
            width: NSView.noIntrinsicMetric,
            height: (taskContextHeight?.constant ?? 0) + editorHeight + (internalPadding * 2) + railHeight + fileRailHeight + (agentReferenceRail.isHidden ? 0 : ComposerFileReferenceRailView.railHeight(zoom: pageZoom)) + optionRailHeight + hintHeight - resizeLag.rounded()
        )
    }

    override func layout() {
        super.layout()
        // A step of the height ease changes no text and no width, so the
        // measurement it started from still holds (performance.md trap 2).
        if resizeLag != 0, scrollView.contentSize.width == measuredEditorWidth {
            heightController.keepFittingTextAtTop(in: scrollView)
            return
        }
        updateEditorGeometry()
    }

    // MARK: Height ease

    /// How far the composer's height still trails what its text needs. The whole
    /// column follows the real height on every step, so the transcript's edge
    /// and its drawing stay in register with the box instead of snapping ahead.
    @objc private dynamic var resizeLag: CGFloat = 0 {
        didSet {
            guard resizeLag != oldValue else { return }
            // Whole points: the transcript holds sub-point moves, so a fractional
            // last step would leave it short of the composer's edge.
            if resizeLag.rounded() != oldValue.rounded() { invalidateIntrinsicContentSize() }
            if resizeLag == 0 { needsLayout = true }
        }
    }
    private var measuredEditorWidth: CGFloat = -1

    override class func defaultAnimation(forKey key: NSAnimatablePropertyKey) -> Any? {
        key == #keyPath(resizeLag) ? CABasicAnimation() : super.defaultAnimation(forKey: key)
    }

    /// Ease from the height on screen to the one the lines now need, with the
    /// popover resize's curve and timing. `lag` includes what an ease in flight
    /// had left, so a fast second line carries on from where the box is.
    private func easeHeight(lag: CGFloat) {
        guard abs(lag) >= 1, window != nil, !isHiddenOrHasHiddenAncestor,
              ComposerPopoverMotion.animates, !ComposerPopoverMotion.reducesMotion else { return }
        resizeLag = lag
        NSAnimationContext.runAnimationGroup { context in
            context.duration = ComposerPopoverMotion.resizeDuration
            context.timingFunction = ComposerPopoverMotion.easeOut
            animator().resizeLag = 0
        }
    }

    /// Stop an ease in flight at its destination.
    private func settleHeight() {
        guard resizeLag != 0 else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            animator().resizeLag = 0
        }
        resizeLag = 0
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            dictation.cancel()
            completionController.dismiss()
        } else if isEditorFocused {
            refreshCompletionSuggestions()
        }
    }

    override func becomeFirstResponder() -> Bool {
        // Delegate to the editor WITHOUT reentering makeFirstResponder from
        // inside the window's own makeFirstResponder pass — the outer pass
        // re-installs this shell over the editor after the reentrant call
        // returns, leaving a first responder with no caret that drops
        // keystrokes. Accept, then hand off once the pass has finished.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, window.firstResponder === self else { return }
            window.makeFirstResponder(self.textView)
        }
        return true
    }

    override func mouseDown(with event: NSEvent) {
        // A click on the shell's padding ring must land in the editor, and the
        // event must be CONSUMED: forwarding to super walks the responder chain
        // up to the canvas, whose mouseDown deselects the tile and takes first
        // responder back — the "first click does nothing" of the P5.5 live
        // finding (defect 5). The ring is the only thing this shell hit-tests
        // to itself, so nothing else loses the event.
        window?.makeFirstResponder(textView)
    }

    /// Attaches persistence to agent identity rather than tile identity. Calling
    /// this again is the detach/re-attach seam: the newly bound agent's local
    /// draft replaces the editor contents when its load completes.
    func bindAttachmentStore(_ store: AgentComposerAttachmentStore, agentID: AgentID) {
        if agentID != draftAgentID { dictation.cancel() }
        cancelActionTaskForRebind()
        bindingGeneration &+= 1
        attachmentStore = store
        draftAgentID = agentID
    }

    func bindDraftStore(_ store: AgentComposerDraftStore, agentID: AgentID) {
        if agentID != draftAgentID { dictation.cancel() }
        cancelActionTaskForRebind()
        bindingGeneration &+= 1
        let generation = bindingGeneration
        draftStore = store
        draftAgentID = agentID
        let releaseTask = submissionReleaseTask
        submissionReleaseTask = nil
        restoreTask?.cancel()
        restoreTask = Task { @MainActor [weak self] in
            await releaseTask?.value
            // A relaunch can occur after the supervisor accepted a prompt but
            // before Pi emitted the first turn-start. Recover the durable
            // submission journal before reading the ordinary draft file. A
            // journal still owned by a live submission is deliberately left
            // untouched; completion/error recovery owns that decision.
            let recoveryState = try? await store.submissionRecoveryState(for: agentID)
            let shouldRecover: Bool
            if case .some(.pending(active: true)) = recoveryState {
                shouldRecover = false
            } else if case .some(.confirming(active: true)) = recoveryState {
                shouldRecover = false
            } else {
                shouldRecover = true
            }
            let recovered = shouldRecover ? (try? await store.restoreSubmission(for: agentID)) ?? nil : nil
            let hasRecovery = await store.hasSubmissionRecovery(for: agentID)
            guard !Task.isCancelled, let self,
                  self.isCurrentBinding(agentID: agentID, generation: generation) else { return }
            let stored: ContinuumRevivedCore.AgentComposerDraft?
            if let recovered {
                stored = recovered
            } else if hasRecovery {
                // Keep the ordinary draft hidden while recovery is blocked; a
                // later rebind/relaunch gets another chance without losing refs.
                stored = nil
            } else {
                stored = await store.load(for: agentID)
            }
            guard !Task.isCancelled, self.isCurrentBinding(agentID: agentID, generation: generation) else { return }
            guard let stored else {
                self.importedAttachments = []
                self.importedFileReferences = []
                self.importedAgentReferences = []
                self.importedBoardReferences = []
                self.updateAttachmentRail()
                self.updateFileReferenceRail()
                self.apply(.empty)
                return
            }
            var resolved: [AgentPromptImageAttachment] = []
            let boundAttachmentStore = self.attachmentStore
            if let boundAttachmentStore {
                for attachment in stored.imageAttachments {
                    guard !Task.isCancelled,
                          self.isCurrentBinding(agentID: agentID, generation: generation) else { return }
                    if let storedAttachment = try? await boundAttachmentStore.storedAttachment(for: attachment.attachmentID) {
                        guard !Task.isCancelled,
                              self.isCurrentBinding(agentID: agentID, generation: generation) else { return }
                        resolved.append(storedAttachment.promptAttachment)
                    }
                }
            }
            guard !Task.isCancelled, self.isCurrentBinding(agentID: agentID, generation: generation) else { return }
            let resolvedFileReferences = self.resolvedFileReferences(from: stored.fileReferences)
            self.importedAttachments = resolved
            self.importedFileReferences = resolvedFileReferences
            self.updateAttachmentRail()
            self.updateFileReferenceRail()
            self.apply(AgentComposerDraft(
                text: stored.text,
                selection: NSRange(
                    location: stored.selection.lowerBound,
                    length: stored.selection.count
                ),
                revision: 0,
                imageAttachments: resolved,
                fileReferences: resolvedFileReferences,
                agentReferences: stored.agentReferences, boardReferences: stored.boardReferences,
                taskContext: stored.taskContext
            ))
        }
    }

    private func isCurrentBinding(agentID: AgentID, generation: UInt64) -> Bool {
        draftAgentID == agentID && bindingGeneration == generation
    }

    /// Runtime command/file/skill adapters replace the bounded fixture registry at
    /// this host-local seam. Query text and path suggestions never enter sync data.
    func bindCompletionRegistry(_ registry: AgentCompletionProviderRegistry) {
        bindCompletionSource(registry)
    }

    /// Compiles the agent-owned history seam before P5.4 binds this composer into
    /// the live tile. History remains host-local and separate from draft storage.
    func bindPromptHistory(_ history: AgentPromptHistory, agentID: AgentID) {
        pendingSubmittedPrompt = nil
        textView.bindPromptHistory(history, agentID: agentID)
    }

    /// Binds execution by agent identity. Rebinding cancels only the UI's wait for
    /// acceptance; it never cancels an accepted agent action or the agent itself.
    func bindActionSink(
        _ sink: any AgentTileActionSink,
        agentID: AgentID,
        snapshot: AgentTileTurnSnapshot
    ) {
        if agentID != draftAgentID { dictation.cancel() }
        cancelActionTaskForRebind()
        bindingGeneration &+= 1
        selectedDraftCommand = nil
        actionSink = sink
        draftAgentID = agentID
        turnSnapshot = snapshot
        updateKeyHint()
        updateStallNotice()
    }

    func updateTurnSnapshot(_ snapshot: AgentTileTurnSnapshot) {
        turnSnapshot = snapshot
        updateKeyHint()
        updateStallNotice()
    }

    /// Set by the tile: Retry on a stalled turn's notice.
    var onRetryStalledTurn: (() -> Void)?
    private var shownStall: AgentTurnStall?

    private func updateStallNotice() {
        guard shownStall != turnSnapshot?.stall else { return }
        shownStall = turnSnapshot?.stall
        updateReplyOptionRail()
    }

    /// T5b — the steering/queue rail, from `AgentSupervisor.queueRailState(for:)`.
    /// The rail sizes itself (its intrinsic height) wherever the tile docks it.
    func updateQueueRail(_ state: ComposerQueueRailState) {
        queuedMessageRail.setState(state)
    }

    /// The pending steer/queue rail this composer feeds, for its host to dock
    /// under the transcript. Not a subview of the composer.
    var pendingMessageRail: ComposerQueuedMessageRailView { queuedMessageRail }

    /// Only a transient line (a refused rail edit) ever shows here. A busy
    /// composer, empty or typed, reads exactly like an idle one (2026-10-13).
    private func updateKeyHint() {
        // A live dictation session owns the row; a transient hint waits.
        let hint = dictation.isActive ? Self.dictationKeyHint : transientHint
        keyHintLabel.stringValue = hint ?? ""
        keyHintLabel.toolTip = hint
        keyHintLabel.isHidden = hint == nil
        let occupied = hint != nil
        let lineHeight = ceil(keyHintLabel.font.map { $0.ascender - $0.descender + $0.leading } ?? 0)
        let height = occupied ? lineHeight : 0
        let gap = occupied ? CGFloat(pageZoom.scaled(Space.s)) : 0
        guard keyHintHeightConstraint.constant != height || keyHintGapConstraint.constant != gap else { return }
        keyHintHeightConstraint.constant = height
        keyHintGapConstraint.constant = gap
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    /// A short-lived line in the hint's place, read out to VoiceOver too.
    private func showTransientHint(_ text: String) {
        transientHint = text
        transientHintToken &+= 1
        let token = transientHintToken
        updateKeyHint()
        NSAccessibility.post(
            element: keyHintLabel, notification: .announcementRequested,
            userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.transientHintToken == token else { return }
            self.transientHint = nil
            self.updateKeyHint()
        }
    }

    /// ✎ / ↑ — pull a held steer or queued follow-up back into the draft. A draft
    /// the user is already writing is never replaced or merged: the item stays
    /// queued and the hint line says how to edit it.
    func editQueuedMessage(_ messageID: UUID) {
        guard !hasDraftContent else {
            showTransientHint("Send or clear your draft to edit a queued message")
            return
        }
        guard let take = onTakeQueuedMessageForEditing,
              let restore = onRestoreQueuedMessageAfterFailedEdit,
              let agentID = draftAgentID else { return }
        let generation = bindingGeneration
        let attachments = attachmentStore
        Task { @MainActor [weak self] in
            guard let message = await take(messageID) else { return }
            guard let self, self.isCurrentBinding(agentID: agentID, generation: generation) else {
                await restore(message)
                return
            }
            var images: [AgentPromptImageAttachment] = []
            for attachment in message.imageAttachments {
                if let stored = try? await attachments?.storedAttachment(for: attachment.attachmentID) {
                    images.append(stored.promptAttachment)
                }
            }
            await self.qaAfterQueuedEditAttachmentLoad?()
            guard self.isCurrentBinding(agentID: agentID, generation: generation) else {
                await restore(message)
                return
            }
            // Typed into meanwhile: keep both rather than lose either.
            let current = self.textView.string
            let text = current.isEmpty ? message.text : current + "\n\n" + message.text
            self.apply(AgentComposerDraft(
                text: text, selection: NSRange(location: (text as NSString).length, length: 0),
                revision: self.draft.revision &+ 1,
                imageAttachments: self.importedAttachments + images,
                fileReferences: self.importedFileReferences + self.resolvedFileReferences(from: message.fileReferences),
                agentReferences: AgentPromptReference.unique(self.importedAgentReferences + message.agentReferences),
                boardReferences: BoardPromptReference.unique(self.importedBoardReferences + message.boardReferences),
                taskContext: self.draft.taskContext))
            self.publishDraftChange()
            self.window?.makeFirstResponder(self.textView)
        }
    }

    /// The refused-edit hint has done its job once the draft it was about is gone.
    private func withdrawTransientHintIfDraftCleared() {
        guard transientHint != nil, !hasDraftContent else { return }
        transientHint = nil
        updateKeyHint()
    }

    private var hasDraftContent: Bool {
        !textView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !importedAttachments.isEmpty || !importedFileReferences.isEmpty || !importedAgentReferences.isEmpty || !importedBoardReferences.isEmpty || draft.taskContext != nil
    }

    func unbindActionSink() {
        dictation.cancel()
        cancelActionTaskForRebind()
        bindingGeneration &+= 1
        selectedDraftCommand = nil
        actionSink = nil
        turnSnapshot = nil
        updateQueueRail(.empty)
        updateKeyHint()
        updateStallNotice()
    }

    private func cancelActionTaskForRebind() {
        actionTask?.cancel()
        actionTask = nil
        guard let lease = submissionLease, let store = draftStore else { return }
        submissionLease = nil
        let releaseTask = Task {
            await store.relinquishSubmission(for: lease.agentID, ownership: lease)
            _ = try? await store.restoreSubmission(for: lease.agentID, ownership: lease)
        }
        submissionReleaseTask = releaseTask
        clearPendingSubmission(lease)
    }

    /// Stop follows the same acceptance-aware sink as send. The future primary
    /// action control calls this rather than reaching into AgentSupervisor.
    func requestStop() {
        submitBoundIntent(.stop, submittedPrompt: nil, submittedRevision: draft.revision)
    }

    func apply(_ newDraft: AgentComposerDraft) {
        // A wholesale replacement leaves dictation's ranges pointing nowhere.
        dictation.cancel()
        let utf16Count = (newDraft.text as NSString).length
        let location = min(max(newDraft.selection.location, 0), utf16Count)
        let length = min(max(newDraft.selection.length, 0), utf16Count - location)
        let safeSelection = NSRange(location: location, length: length)

        isApplyingDraft = true
        if textView.string != newDraft.text { textView.string = newDraft.text }
        textView.setSelectedRange(safeSelection)
        importedAttachments = newDraft.imageAttachments
        importedFileReferences = newDraft.fileReferences
        importedAgentReferences = AgentPromptReference.unique(newDraft.agentReferences)
        importedBoardReferences = BoardPromptReference.unique(newDraft.boardReferences)
        updateAttachmentRail()
        updateFileReferenceRail()
        updateAgentReferenceRail()
        draft = AgentComposerDraft(
            text: newDraft.text,
            selection: safeSelection,
            revision: newDraft.revision,
            imageAttachments: importedAttachments,
            fileReferences: importedFileReferences,
            agentReferences: importedAgentReferences, boardReferences: importedBoardReferences,
            taskContext: newDraft.taskContext
        )
        updateTaskContextRail()
        if newDraft.text.isEmpty
            || selectedDraftCommand.map({ !newDraft.text.contains($0.token) }) == true {
            selectedDraftCommand = nil
        }
        isApplyingDraft = false
        updatePlaceholder()
        updateReplyOptionRail()
        withdrawTransientHintIfDraftCleared()
        editorContentsChanged()
        // Model application never echoes through `onDraftChange` (that is the
        // binding contract), but the owner's controls must still follow it — a
        // restore, an edit pulled from the queue, the clear after an accepted
        // send: the busy send choice must not outlive the draft it was for.
        onDraftApplied?()
    }

    private func rescaleRail(_ constraint: NSLayoutConstraint, to height: CGFloat) {
        guard constraint.constant != 0 else { return }
        constraint.constant = height
    }

    func applyPageZoom(_ zoom: AgentPageZoom) {
        let shouldRestoreSuggestions = completionController.isPresented && isEditorFocused
        if shouldRestoreSuggestions { completionController.dismiss() }
        pageZoom = zoom
        layer?.cornerRadius = Self.cornerRadius(zoom: pageZoom)
        let padding = Self.internalPadding(zoom: pageZoom)
        for constraint in leadingPaddingConstraints { constraint.constant = padding }
        for constraint in trailingPaddingConstraints { constraint.constant = -padding }
        // Rescale each rail's BOX without re-publishing its contents: a zero
        // constant means the rail is currently withdrawn, and scaling must not
        // bring it back.
        rescaleRail(replyOptionRailHeightConstraint, to: ComposerReplyOptionRailView.railHeight(zoom: pageZoom))
        rescaleRail(agentReferenceRailHeightConstraint, to: ComposerFileReferenceRailView.railHeight(zoom: pageZoom))
        rescaleRail(fileReferenceRailHeightConstraint, to: ComposerFileReferenceRailView.railHeight(zoom: pageZoom))
        rescaleRail(attachmentRailHeightConstraint, to: ComposerImageAttachmentRailView.railHeight(zoom: pageZoom))
        keyHintLabel.font = .token(.caption, zoom: pageZoom)
        updateKeyHint()
        // The completion popover's content view lives in its own window, so the
        // tile's subtree walk never reaches it. The composer owns the controller,
        // so the composer is where the rung is handed over.
        completionController.pageZoom = pageZoom
        // Re-derives the placeholder/editor fonts, then re-measures the editor
        // at the new line height.
        applyTokens()
        invalidateIntrinsicContentSize()
        needsLayout = true
        // The completion panel is a separate window and cannot participate in
        // the tile subtree's zoom walk. Recreate it after the composer reflows so
        // its fonts, row metrics, anchor and screen bounds all use the new rung.
        if shouldRestoreSuggestions {
            DispatchQueue.main.async { [weak self] in self?.refreshCompletionSuggestions() }
        }
    }

    func applyTokens() {
        layer?.cornerRadius = Self.cornerRadius(zoom: pageZoom)
        let theme = effectiveTokenTheme
        layer?.backgroundColor = AgentSurfaceRole.composer.color.cgColor(for: theme)
        layer?.borderColor = (isEditorFocused || referenceDropHighlighted ? AgentLineRole.focusRing : .decorativeHairline).color.cgColor(for: theme)
        layer?.borderWidth = isEditorFocused || referenceDropHighlighted ? Self.focusedBorderWidth : Self.idleBorderWidth
        if !paintsShell {
            // Inside a `ComposerInsideCardView`: the box paints the one shell
            // for the editor and its controls, and wears the focus ring.
            layer?.backgroundColor = nil
            layer?.borderWidth = 0
            onShellEmphasisChange?(isEditorFocused || referenceDropHighlighted)
        }
        placeholderLabel.font = .token(.body, zoom: pageZoom)
        placeholderLabel.textColor = TextToken.textSecondary.color.nsColor(for: theme)
        if readOnlyReason != nil { applyReadOnlyPlaceholder() }
        keyHintLabel.textColor = TextToken.textSecondary.color.nsColor(for: theme)
        // Update existing draft attributes as well as typing attributes so
        // TextKit line metrics follow token/readability changes immediately.
        let editorFont = NSFont.token(.body, zoom: pageZoom)
        textView.font = editorFont
        if let textStorage = textView.textStorage, textStorage.length > 0 {
            textStorage.addAttribute(
                .font, value: editorFont,
                range: NSRange(location: 0, length: textStorage.length)
            )
        }
        textView.applyTokens()
        textView.layoutManager?.invalidateLayout(
            forCharacterRange: NSRange(location: 0, length: textView.textStorage?.length ?? 0),
            actualCharacterRange: nil
        )
        editorContentsChanged()
        dictation.restyle()
    }

    @objc private func readabilityOptionsDidChange(_ notification: Notification) {
        applyTokens()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTokens()
    }

    func composerTextDidChange(_ textView: ComposerTextView) {
        if !isApplyingDictationEdit, !isApplyingDraft { dictation.userDidTouchText() }
        publishDraftChange()
        updatePlaceholder()
        // The chips withdraw as soon as there is a draft, and come back if the
        // user clears it again.
        updateReplyOptionRail()
        withdrawTransientHintIfDraftCleared()
        editorContentsChanged()
        refreshCompletionSuggestions()
    }

    func composerSelectionDidChange(_ textView: ComposerTextView) {
        if !isApplyingDictationEdit, !isApplyingDraft { dictation.userDidTouchText() }
        publishDraftChange()
        refreshCompletionSuggestions()
    }

    func composerRequestedAttachmentImport(
        _ textView: ComposerTextView,
        intake: ComposerPasteboardIntake
    ) {
        importFileReferences(intake.fileReferences)
        importImages(intake.images)
    }

    private func importImages(_ decoded: [ComposerDecodedImagePasteboardItem]) {
        guard !decoded.isEmpty else { return }
        guard let attachmentStore, let agentID = draftAgentID else {
            recordImageImportFailures(decoded.count, category: "attachment-store-unavailable")
            return
        }
        let generation = bindingGeneration
        Task { @MainActor [weak self] in
            guard let self, self.isCurrentBinding(agentID: agentID, generation: generation) else { return }
            var failures = 0
            for item in decoded {
                guard self.isCurrentBinding(agentID: agentID, generation: generation) else { return }
                do {
                    let validation = try AgentComposerImageValidation(
                        validatedContentType: item.managedContentType,
                        pixelWidth: item.pixelWidth,
                        pixelHeight: item.pixelHeight,
                        byteCount: item.byteCount
                    )
                    let stored: AgentComposerStoredAttachment
                    switch item.source {
                    case .data(let data):
                        stored = try await attachmentStore.importValidatedPastedImage(
                            data, displayName: item.suggestedFilename,
                            validation: validation, forDraftOf: agentID
                        )
                    case .fileURL(let url):
                        stored = try await attachmentStore.importValidatedLocalImageFile(
                            url, displayName: item.suggestedFilename,
                            validation: validation, forDraftOf: agentID
                        )
                    }
                    guard self.isCurrentBinding(agentID: agentID, generation: generation) else { return }
                    self.importedAttachments.append(stored.promptAttachment)
                } catch {
                    // Keep successful siblings, but do not let a rejected item
                    // turn the whole user interaction into an unexplained no-op.
                    failures += 1
                }
            }
            if failures > 0 {
                self.recordImageImportFailures(failures, category: "attachment-store-rejected")
            }
            self.updateAttachmentRail()
            self.publishDraftChange()
            self.editorContentsChanged()
        }
    }

    private func importFileReferences(_ decoded: [AgentPromptFileReference]) {
        guard draftAgentID != nil else { return }
        guard !decoded.isEmpty else { return }
        // Reference-only: no bytes are read or copied. Dedup by path so the same
        // file dropped twice is one chip.
        addFileReferences(decoded)
    }

    private func recordImageImportFailures(_ count: Int, category: String) {
        guard count > 0 else { return }
        imageImportFailureCount += count
        imageImportFailureCategories.append(contentsOf: repeatElement(category, count: count))
        // Deliberately omit filenames, paths, bytes, prompt text, and the raw
        // Error description: attachment-store errors can carry local context.
        NSLog("AgentComposerView: %ld image attachment import(s) failed [%@]", count, category)
    }

    func composerFocusDidChange(_ textView: ComposerTextView, focused: Bool) {
        isEditorFocused = focused
        if focused { ComposerDictationController.prewarm(vocabulary: { [weak self] in self?.dictationVocabulary() ?? [] }) }
        defer { onEditorFocusChange?(focused) }
        // Leaving the editor keeps what was said, the same as ↩.
        if !focused { dictation.finish() }
        applyTokens()
        if focused {
            prepareCompletionSource()
            refreshCompletionSuggestions()
        } else {
            completionController.dismiss()
        }
    }

    /// T5b — ↑ on an empty draft edits the last queued item, as Codex does;
    /// with nothing editable queued, ↑ stays prompt history.
    func composerRequestedEditLastQueued(_ textView: ComposerTextView) -> Bool {
        guard !hasDraftContent, onTakeQueuedMessageForEditing != nil,
              let last = queuedMessageRail.lastEditableItemID else { return false }
        editQueuedMessage(last)
        return true
    }

    func composerHasSendableAttachments(_ textView: ComposerTextView) -> Bool {
        !importedAttachments.isEmpty || !importedFileReferences.isEmpty || !importedAgentReferences.isEmpty || !importedBoardReferences.isEmpty || draft.taskContext != nil
    }

    func composerRequestedSend(_ textView: ComposerTextView) {
        composerRequestedSend(textView, modifier: .plain)
    }

    func composerRequestedSend(_ textView: ComposerTextView, modifier: AgentComposerSubmitModifier) {
        // Never auto-send (DI-01): while a session is live, Send finishes it and
        // the user sends what they see with a second press.
        if dictation.isActive {
            dictation.finish()
            return
        }
        // Send reads the native editor, whose TextKit change notification can
        // still be pending. Synchronize before capturing the revision: painting
        // the echo can reenter through a selection notification, and that must
        // not make the text being submitted look like an edit made after Send.
        if textView.string != draft.text { publishDraftChange() }
        let submittedRevision = draft.revision
        qaSendRequestCount += 1
        let prompt = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty || !importedAttachments.isEmpty || !importedFileReferences.isEmpty || !importedAgentReferences.isEmpty || !importedBoardReferences.isEmpty || draft.taskContext != nil else { return }
        if let snapshot = turnSnapshot, actionSink != nil, draftAgentID != nil {
            let resolver = AgentComposerIntentState(
                executionState: snapshot.executionState,
                capabilities: snapshot.capabilities
            )
            let intent: AgentComposerIntent?
            if draft.taskContext == nil, importedAttachments.isEmpty, importedFileReferences.isEmpty, importedAgentReferences.isEmpty, importedBoardReferences.isEmpty,
               let invocation = resolvedSelectedCommand(in: prompt)
                ?? typedArrayCompactInvocation(in: prompt) {
                // By descriptor ID, not by name. `/compact` is Array's own typed
                // operation, and matching on the string "compact" handed the
                // native compaction route to any command that happened to share
                // the name — including a project's own `.claude/commands/compact.md`.
                if invocation.descriptorID == "array:compact" {
                    let focus = invocation.arguments.joined(separator: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    intent = .compact(AgentCompactionRequest(
                        focus: focus.isEmpty ? nil : focus))
                } else {
                    // Submitted whatever the turn state is, and refused by the
                    // ACTION SINK when the agent is busy. This used to resolve to
                    // `nil` while working, and `guard let intent else { return }`
                    // below then swallowed the keystroke whole: no send, no queue,
                    // no refusal, no repaint — Enter did nothing at all and the
                    // user had no way to tell whether the command had run.
                    intent = .providerCommand(invocation)
                }
            } else if !importedAttachments.isEmpty || !importedFileReferences.isEmpty || !importedAgentReferences.isEmpty || !importedBoardReferences.isEmpty || draft.taskContext != nil {
                let attachedPrompt = AgentPrompt(
                    text: draft.taskContext?.promptText(additionalInstructions: prompt) ?? prompt,
                    imageAttachments: importedAttachments,
                    fileReferences: importedFileReferences,
                    agentReferences: importedAgentReferences, boardReferences: importedBoardReferences
                )
                switch snapshot.executionState {
                case .ready:
                    intent = .sendPrompt(attachedPrompt)
                case .working:
                    // Honest resolution, not a forced send: a mid-turn attachment
                    // must go through the same steer/queue gate as text alone, or
                    // be refused, rather than blindly retrying `.sendPrompt` while
                    // a turn is running (which the supervisor refuses as
                    // `.turnNotReady`, rolling back the optimistic bubble).
                    intent = resolver.workingDraftIntent(prompt: attachedPrompt, modifier: modifier)
                }
            } else {
                intent = snapshot.executionState == .working
                    ? resolver.workingDraftIntent(prompt: AgentPrompt(prompt), modifier: modifier)
                    : resolver.primaryIntent(draft: prompt)
            }
            guard let intent else { return }
            submitBoundIntent(
                intent,
                submittedPrompt: prompt,
                submittedRevision: submittedRevision
            )
        } else if let onSubmitIntent {
            pendingSubmittedPrompt = nil
            guard onSubmitIntent(BoardReferencePromptEnvelope.text(AgentReferencePromptEnvelope.text(prompt, references: importedAgentReferences), references: importedBoardReferences)) else { return }
            completeAcceptedSend(prompt, submittedRevision: submittedRevision)
        } else if let onSubmitPrompt {
            pendingSubmittedPrompt = prompt
            pendingSubmittedRevision = submittedRevision
            onSubmitPrompt(BoardReferencePromptEnvelope.text(AgentReferencePromptEnvelope.text(prompt, references: importedAgentReferences), references: importedBoardReferences))
        }
    }

    /// Lets an asynchronous/fire-and-forget owner acknowledge acceptance later.
    /// A click or rejected request must not call this method.
    func acceptCurrentSendIntent() {
        guard let prompt = pendingSubmittedPrompt else { return }
        completeAcceptedSend(prompt, submittedRevision: pendingSubmittedRevision)
    }

    /// One Send's text and draft revision, captured when the owner starts it.
    /// A later Send overwrites the composer's pending prompt; acknowledging
    /// this one clears the composer only while it still holds this text.
    struct SendIntent: Equatable {
        let prompt: String
        let revision: UInt64?
    }
    var pendingSendIntent: SendIntent? {
        pendingSubmittedPrompt.map { SendIntent(prompt: $0, revision: pendingSubmittedRevision) }
    }
    func acceptSendIntent(_ intent: SendIntent) {
        completeAcceptedSend(intent.prompt, submittedRevision: intent.revision)
    }

    func composerRequestedCompletionCommand(
        _ textView: ComposerTextView,
        command: ChoiceListCommand
    ) -> Bool {
        if command == .ascend {
            return ascendCompletionNavigation(in: textView)
        }
        if command == .deleteBackward {
            // Backspace climbs back out of a folder opened inside the checkout.
            // At the checkout root (or outside it) it deletes: it used to climb
            // to `/` first, so a fresh `@` took one press per parent folder.
            guard let root = completionContext?.checkoutRoot.standardizedFileURL,
                  let current = completionNavigationURL(checkoutRoot: root),
                  current.path.hasPrefix(root.path + "/") else { return false }
            return ascendCompletionNavigation(in: textView)
        }
        if command == .accept,
           let active = AgentCompletionQueryDetector.activeQuery(
               in: textView.string,
               selection: textView.selectedRange()
           ), active.trigger == "@", active.text.isEmpty,
              let root = completionContext?.checkoutRoot.standardizedFileURL,
              let current = completionNavigationURL(checkoutRoot: root),
              current.path != "/" {
            // Return can arrive during the same refresh gap as Backspace. The
            // synthetic `../` row is always first in a nested empty-query scope,
            // so accepting it while the replacement panel is still loading is
            // equivalent to selecting that row. A stale panel can still expose
            // the previous scope's focused directory for one event; its
            // breadcrumb cannot match the current navigation path.
            let expectedBreadcrumb = completionBreadcrumb(
                directory: current,
                checkoutRoot: root
            )
            let panelIsCurrent = completionController.isPresented
                && completionController.qaBreadcrumb == expectedBreadcrumb
            let focusedTitle = completionController.qaFocusedTitle
            if !panelIsCurrent || focusedTitle == "../" {
                return ascendCompletionNavigation(in: textView)
            }
        }
        return completionController.perform(command)
    }

    private func ascendCompletionNavigation(in textView: ComposerTextView) -> Bool {
        guard let active = AgentCompletionQueryDetector.activeQuery(
            in: textView.string,
            selection: textView.selectedRange()
        ), active.trigger == "@", active.text.isEmpty,
              let root = completionContext?.checkoutRoot.standardizedFileURL,
              let current = completionNavigationURL(checkoutRoot: root),
              current.path != "/" else { return false }
        let parent = current.deletingLastPathComponent().standardizedFileURL
        completionNavigationPath = completionNavigationPath(
            for: parent,
            checkoutRoot: root
        )
        refreshCompletionSuggestions()
        return true
    }

    private func completionNavigationURL(checkoutRoot: URL) -> URL? {
        guard let path = completionNavigationPath, !path.isEmpty else { return checkoutRoot }
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        }
        return checkoutRoot.appendingPathComponent(path, isDirectory: true).standardizedFileURL
    }

    private func completionNavigationPath(
        for directory: URL,
        checkoutRoot: URL
    ) -> String? {
        let directory = directory.standardizedFileURL
        if directory.path == checkoutRoot.path { return nil }
        if directory.path.hasPrefix(checkoutRoot.path + "/") {
            return String(directory.path.dropFirst(checkoutRoot.path.count + 1))
        }
        return directory.path
    }

    private func completionBreadcrumb(directory: URL, checkoutRoot: URL) -> String {
        if directory.path == checkoutRoot.path
            || directory.path.hasPrefix(checkoutRoot.path + "/") {
            let relative = directory.path == checkoutRoot.path
                ? ""
                : String(directory.path.dropFirst(checkoutRoot.path.count + 1))
            return ([checkoutRoot.lastPathComponent] + relative
                .split(separator: "/").map(String.init)).joined(separator: "  ›  ")
        }
        let homeComponents = checkoutRoot.pathComponents
        let directoryComponents = directory.pathComponents
        var commonCount = 0
        while commonCount < min(homeComponents.count, directoryComponents.count),
              homeComponents[commonCount] == directoryComponents[commonCount] {
            commonCount += 1
        }
        let ascents = Array(
            repeating: "..",
            count: max(0, homeComponents.count - commonCount)
        )
        let descendants = directoryComponents.dropFirst(commonCount)
            .filter { $0 != "/" }
        return ([checkoutRoot.lastPathComponent] + ascents + descendants).joined(separator: "  ›  ")
    }

    func composerRequestedDismissSuggestions(_ textView: ComposerTextView) {
        completionController.dismiss()
        onDismissSuggestions?()
    }

    private func refreshCompletionSuggestions() {
        guard isEditorFocused, window != nil else {
            completionController.dismiss()
            return
        }
        let activeQuery = AgentCompletionQueryDetector.activeQuery(
            in: textView.string,
            selection: textView.selectedRange()
        )
        if activeQuery?.trigger != "@" { completionNavigationPath = nil }
        completionController.update(
            text: textView.string,
            selection: textView.selectedRange(),
            source: TriggerRestrictedCompletionSource(
                base: completionSource,
                triggers: variant.completionTriggers
            ),
            context: completionContext,
            navigationPath: completionNavigationPath,
            anchor: completionAnchor(),
            relativeTo: textView
        ) { [weak self] completion, replacementRange in
            self?.acceptCompletion(completion, replacementRange: replacementRange)
        }
    }

    private func acceptCompletion(_ completion: AgentCompletion, replacementRange: NSRange) {
        switch completion.payload {
        case .insertText:
            assertionFailure("Text completions are applied by CompletionPopoverController")
        case let .file(reference):
            textView.insertCompletion("", replacementRange: replacementRange)
            addFileReferences([reference])
        case let .directory(target):
            guard let root = completionContext?.checkoutRoot.standardizedFileURL else { return }
            let directory = target.directoryURL.standardizedFileURL
            guard directory.isFileURL else { return }
            let nextNavigationPath = completionNavigationPath(
                for: directory,
                checkoutRoot: root
            )
            // TextKit reports replacement and selection changes synchronously.
            // Those callbacks refresh completion state, and can clear a newly
            // assigned navigation path while the query is between its old text
            // and the replacement `@`. Commit the target only after that native
            // replacement cycle completes.
            textView.insertCompletion("@", replacementRange: replacementRange)
            completionNavigationPath = nextNavigationPath
            DispatchQueue.main.async { [weak self] in self?.refreshCompletionSuggestions() }
        case .skill, .promptTemplate, .runtimeCommand, .command:
            if case let .command(invocation) = completion.payload {
                selectedDraftCommand = (invocation, completion.insertionText)
                let source = textView.string as NSString
                let nextLocation = NSMaxRange(replacementRange)
                let hasWhitespaceAfter = nextLocation < source.length
                    && UnicodeScalar(source.character(at: nextLocation)).map(
                        CharacterSet.whitespacesAndNewlines.contains) == true
                let insertion = completion.insertionText + (hasWhitespaceAfter ? "" : " ")
                textView.insertCompletion(insertion, replacementRange: replacementRange)
                return
            }
            guard onCompletionAction?(completion.payload) == true else { return }
            textView.insertCompletion("", replacementRange: replacementRange)
        }
    }

    /// Converts a selected command anywhere in the draft into the native leading
    /// form required by provider CLIs, preserving every other character as the
    /// command's context. For example `check auth with /review please` becomes
    /// `/review check auth with please` at the execution/transcript boundary.
    /// A `/compact` typed and submitted WITHOUT accepting its picker row (Return
    /// or Send before the row resolved). With no selected command this used to
    /// go out as the literal prompt "/compact": codex and pi hand a leading
    /// slash to the model, which wrote a prose summary and compacted nothing.
    ///
    /// Resolved to the `array:compact` baseline descriptor and nothing else —
    /// its invocation names are the tokens the picker itself mints for it. A
    /// provider or project command called `compact` is never offered under the
    /// bare name (`AgentCommandCompletionProvider` drops or prefixes it), so
    /// this is not a name match against a project's own `compact.md`. Only the
    /// leading token counts, as it does for every CLI's slash parser.
    private func typedArrayCompactInvocation(in prompt: String) -> AgentCommandInvocation? {
        guard let descriptor = AgentCommandCatalog.arrayCommands()
                .first(where: { $0.id == "array:compact" }) else { return nil }
        let parts = prompt.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        guard let head = parts.first,
              descriptor.invocationNames.contains(where: { "/\($0)" == head }) else { return nil }
        let focus = parts.count > 1
            ? String(parts[1]).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            : ""
        return AgentCommandInvocation(
            descriptorID: descriptor.id,
            name: descriptor.name,
            arguments: focus.isEmpty ? [] : [focus],
            harness: descriptor.harness,
            surface: descriptor.surface
        )
    }

    private func resolvedSelectedCommand(in prompt: String) -> AgentCommandInvocation? {
        guard let selectedDraftCommand else { return nil }
        let source = prompt as NSString
        let token = selectedDraftCommand.token as NSString
        let isWhitespace: (unichar) -> Bool = { unit in
            UnicodeScalar(unit).map(CharacterSet.whitespacesAndNewlines.contains) ?? false
        }
        var search = NSRange(location: 0, length: source.length)
        while search.length > 0 {
            let found = source.range(of: token as String, options: [], range: search)
            guard found.location != NSNotFound else { return nil }
            let beforeIsBoundary = found.location == 0
                || isWhitespace(source.character(at: found.location - 1))
            let after = NSMaxRange(found)
            let afterIsBoundary = after == source.length
                || isWhitespace(source.character(at: after))
            if beforeIsBoundary && afterIsBoundary {
                let mutable = NSMutableString(string: prompt)
                mutable.replaceCharacters(in: found, with: "")
                let context = (mutable as String)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(whereSeparator: { $0.isWhitespace })
                    .joined(separator: " ")
                let base = selectedDraftCommand.invocation
                return AgentCommandInvocation(
                    descriptorID: base.descriptorID,
                    name: base.name,
                    arguments: base.arguments + (context.isEmpty ? [] : [context]),
                    harness: base.harness,
                    surface: base.surface
                )
            }
            let next = NSMaxRange(found)
            guard next < source.length else { return nil }
            search = NSRange(location: next, length: source.length - next)
        }
        return nil
    }

    private func completionAnchor() -> NSRect {
        guard let window else { return .zero }
        let length = (textView.string as NSString).length
        // Anchor at the trigger character, not the caret: a menu pinned to the
        // caret slid sideways under the reader with every letter typed.
        let triggerLocation = AgentCompletionQueryDetector.activeQuery(
            in: textView.string, selection: textView.selectedRange()
        )?.replacementRange.location
        let location = min(max(triggerLocation ?? textView.selectedRange().location, 0), length)
        let screenRect = textView.firstRect(
            forCharacterRange: NSRange(location: location, length: 0),
            actualRange: nil
        )
        var localRect = textView.convert(window.convertFromScreen(screenRect), from: nil)
        localRect.size.width = max(localRect.width, 1)
        localRect.size.height = max(localRect.height, textView.font?.pointSize ?? 1)
        // Vertically the anchor is the whole composer: a menu opening above or
        // below it then clears the composer and its text, never covers it.
        let composerSpan = textView.convert(bounds, from: self)
        localRect.origin.y = composerSpan.minY
        localRect.size.height = composerSpan.height
        return localRect
    }

    private func publishDraftChange() {
        guard !isApplyingDraft, !isApplyingDictationEdit else { return }
        let textChanged = textView.string != draft.text
        draft = AgentComposerDraft(
            text: textView.string,
            selection: textView.selectedRange(),
            revision: textChanged ? draft.revision &+ 1 : draft.revision,
            imageAttachments: importedAttachments,
            fileReferences: importedFileReferences,
            agentReferences: importedAgentReferences, boardReferences: importedBoardReferences,
            taskContext: draft.taskContext
        )
        onDraftChange?(draft)
        if let draftStore, let draftAgentID {
            let persisted = ContinuumRevivedCore.AgentComposerDraft(
                text: draft.text,
                selection: draft.selection.location..<(draft.selection.location + draft.selection.length),
                updatedAt: Date(),
                imageAttachments: importedAttachments.map { AgentComposerDraftImageAttachment(metadata: $0.metadata) },
                fileReferences: persistedFileReferences(),
                agentReferences: importedAgentReferences, boardReferences: importedBoardReferences,
                taskContext: draft.taskContext
            )
            Task { await draftStore.save(persisted, for: draftAgentID) }
        }
    }

    /// Reference-only draft projection: the path IS the payload, so it persists
    /// directly (host-local draft store, never synced) — no managed-store id.
    private func persistedFileReferences() -> [AgentComposerDraftFileReference] {
        importedFileReferences.map {
            AgentComposerDraftFileReference(
                displayName: $0.displayName,
                contentType: $0.contentType,
                path: $0.fileURL.path
            )
        }
    }

    /// Rebuilds live file references from a persisted draft, dropping any whose
    /// file no longer exists or is unreadable (a reference is only useful if the
    /// agent can still Read it).
    private func resolvedFileReferences(
        from persisted: [AgentComposerDraftFileReference]
    ) -> [AgentPromptFileReference] {
        persisted.compactMap { stored in
            let url = URL(fileURLWithPath: stored.path)
            guard FileManager.default.isReadableFile(atPath: stored.path) else { return nil }
            return AgentPromptFileReference(
                displayName: stored.displayName,
                contentType: stored.contentType,
                fileURL: url
            )
        }
    }

    /// Completes the pre-handoff failure path for the exact lease that this
    /// composer acquired. Relinquishing first records the token-qualified
    /// authority required by the store's restore guard; no unqualified caller
    /// can consume another live composer's journal.
    private func restorePreHandoffSubmission(
        _ lease: AgentComposerSubmissionLease,
        store: AgentComposerDraftStore,
        agentID: AgentID,
        generation: UInt64
    ) async {
        await store.relinquishSubmission(for: agentID, ownership: lease)
        guard let restored = try? await store.restoreSubmission(for: agentID, ownership: lease) else {
            if isCurrentBinding(agentID: agentID, generation: generation) {
                clearPendingSubmission(lease)
            }
            return
        }
        guard isCurrentBinding(agentID: agentID, generation: generation) else { return }
        await applyPersistedDraft(
            restored,
            agentID: agentID,
            generation: generation
        )
        guard isCurrentBinding(agentID: agentID, generation: generation) else { return }
        clearPendingSubmission(lease)
    }

    private func submitBoundIntent(
        _ intent: AgentComposerIntent,
        submittedPrompt: String?,
        submittedRevision: UInt64
    ) {
        guard actionTask == nil, let actionSink, let agentID = draftAgentID else { return }
        // Before the echo: the bubble painted now is the text that is sent.
        let intent = intent.neutralizingTypedEnvelopes
        let generation = bindingGeneration
        let submittedTaskContext = draft.taskContext
        let isPromptSubmission: Bool
        if case .sendPrompt = intent { isPromptSubmission = true } else { isPromptSubmission = false }
        let previewPrompt: AgentPrompt?
        switch intent {
        case let .send(text): previewPrompt = AgentPrompt(text)
        case let .sendPrompt(prompt): previewPrompt = prompt
        // D2 — a force send runs now, so it is painted now like a send.
        case let .forceSend(prompt): previewPrompt = prompt
        case let .providerCommand(invocation): previewPrompt = AgentPrompt(invocation.nativeSlashText)
        case .compact: previewPrompt = nil
        default: previewPrompt = nil
        }
        let historyPresentation = previewPrompt == nil ? nil : initialHistoryPresentation
        if let previewPrompt, historyPresentation == nil { onSubmissionStarted?(previewPrompt) }
        actionTask = Task { @MainActor [weak self, weak actionSink] in
            var reportedResolution = false
            // Install this before any actor await. An exclusive-lease rejection,
            // cancellation, or bind change must never strand this composer latch.
            defer {
                if let self, self.isCurrentBinding(agentID: agentID, generation: generation) {
                    self.actionTask = nil
                    if previewPrompt != nil, !reportedResolution {
                        self.onSubmissionFinished?(false)
                    }
                }
            }
            if let historyPresentation { await historyPresentation.value }
            guard !Task.isCancelled, let self,
                  self.isCurrentBinding(agentID: agentID, generation: generation) else { return }
            if historyPresentation != nil, let previewPrompt { self.onSubmissionStarted?(previewPrompt) }
            let draftStore = self.draftStore
            var lease: AgentComposerSubmissionLease?
            if isPromptSubmission {
                do {
                    self.qaBeforeSubmissionLeaseAcquisition?()
                    guard let draftStore,
                          let acquired = try await draftStore.beginSubmissionLease(
                            for: agentID,
                            draft: self.currentPersistedDraft()
                          ) else { return }
                    lease = acquired
                    guard !Task.isCancelled,
                          self.isCurrentBinding(agentID: agentID, generation: generation) else {
                        await self.restorePreHandoffSubmission(
                            acquired,
                            store: draftStore,
                            agentID: agentID,
                            generation: generation
                        )
                        return
                    }
                    self.submissionLease = acquired
                    self.pendingSubmittedDraft = self.draft
                    self.pendingSubmittedDraftAgentID = agentID
                    self.pendingSubmittedLease = acquired
                    self.qaBeforeSubmissionSinkHandoff?()
                } catch {
                    return
                }
            }
            // After this point the sink owns the outcome and recovery must not
            // duplicate delivery or restore it speculatively.
            guard self.isCurrentBinding(agentID: agentID, generation: generation),
                  !Task.isCancelled,
                  let sink = actionSink else {
                if let lease, let draftStore {
                    await self.restorePreHandoffSubmission(
                        lease,
                        store: draftStore,
                        agentID: agentID,
                        generation: generation
                    )
                }
                return
            }
            // Clearing the pre-handoff lease marker is the ownership transition:
            // cancellation/rebind can no longer undo a handoff already in flight.
            self.submissionLease = nil
            let acceptance = await sink.accept(intent, for: agentID)
            if previewPrompt != nil {
                reportedResolution = true
                if case let .refused(reason) = acceptance { self.onSubmissionRefused?(reason) }
                self.onSubmissionFinished?(acceptance == .accepted)
            }
            guard acceptance == .accepted else {
                if let lease, let draftStore {
                    // The sink may have suspended after this task cleared
                    // submissionLease. Refusal still owns the exact durable
                    // journal; restore it independently of the old view
                    // generation, then let generation gate only UI application.
                    await self.restorePreHandoffSubmission(
                        lease,
                        store: draftStore,
                        agentID: agentID,
                        generation: generation
                    )
                }
                return
            }
            if let submittedTaskContext {
                self.onAcceptedBoardTask?(submittedTaskContext)
            }
            guard self.isCurrentBinding(agentID: agentID, generation: generation) else { return }
            if let submittedPrompt {
                // A queued or held message already owns its images (queued
                // ownership); it must not run the send-confirmation journal,
                // which would try to mark them sent and leave a confirming
                // journal that later overwrites a fresher draft.
                var holdsAttachments = false
                switch intent { case .queue, .steer: holdsAttachments = true; default: break }
                self.completeAcceptedSend(
                    submittedPrompt,
                    submittedRevision: submittedRevision,
                    retainRecoveryUntilStart: isPromptSubmission,
                    queuedForLater: holdsAttachments
                )
            }
            if case .providerCommand = intent { self.selectedDraftCommand = nil }
            if case .compact = intent { self.selectedDraftCommand = nil }
        }
    }

    private func completeAcceptedSend(
        _ prompt: String,
        submittedRevision: UInt64? = nil,
        retainRecoveryUntilStart: Bool = false,
        queuedForLater: Bool = false
    ) {
        textView.recordAcceptedPrompt(prompt)
        pendingSubmittedPrompt = nil
        if let submittedRevision {
            let currentPrompt = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard draft.revision == submittedRevision, currentPrompt == prompt else { return }
        }
        clearAcceptedDraft(retainRecoveryUntilStart: retainRecoveryUntilStart, queuedForLater: queuedForLater)
    }

    private func currentPersistedDraft() -> ContinuumRevivedCore.AgentComposerDraft {
        ContinuumRevivedCore.AgentComposerDraft(
            text: draft.text,
            selection: draft.selection.location..<(draft.selection.location + draft.selection.length),
            updatedAt: Date(),
            imageAttachments: importedAttachments.map { AgentComposerDraftImageAttachment(metadata: $0.metadata) },
            fileReferences: persistedFileReferences(),
            agentReferences: importedAgentReferences, boardReferences: importedBoardReferences,
            taskContext: draft.taskContext
        )
    }

    private func applyPersistedDraft(
        _ persisted: ContinuumRevivedCore.AgentComposerDraft,
        agentID: AgentID,
        generation: UInt64
    ) async {
        guard !Task.isCancelled, isCurrentBinding(agentID: agentID, generation: generation) else { return }
        // Recovery is keyed by the durable draft references, not by whichever
        // tile happened to own the rail. Resolve the persisted list in order and
        // never filter it against the current tile's transient array.
        var resolved: [AgentPromptImageAttachment] = []
        let boundAttachmentStore = attachmentStore
        for reference in persisted.imageAttachments {
            guard !Task.isCancelled, isCurrentBinding(agentID: agentID, generation: generation) else { return }
            var didResolve = false
            if let boundAttachmentStore {
                do {
                    if let stored = try await boundAttachmentStore.storedAttachment(for: reference.attachmentID) {
                        guard !Task.isCancelled, isCurrentBinding(agentID: agentID, generation: generation) else { return }
                        resolved.append(stored.promptAttachment)
                        didResolve = true
                    }
                } catch {
                    // Keep the durable reference in the draft store; a later
                    // rebind can retry local capability resolution.
                }
            }
            guard !Task.isCancelled, isCurrentBinding(agentID: agentID, generation: generation) else { return }
            if !didResolve,
               let existing = importedAttachments.first(where: { $0.metadata.id == reference.attachmentID }) {
                resolved.append(existing)
            }
        }
        guard !Task.isCancelled, isCurrentBinding(agentID: agentID, generation: generation) else { return }
        let resolvedFileReferences = resolvedFileReferences(from: persisted.fileReferences)
        importedAttachments = resolved
        importedFileReferences = resolvedFileReferences
        apply(AgentComposerDraft(
            text: persisted.text,
            selection: NSRange(location: persisted.selection.lowerBound, length: persisted.selection.count),
            revision: draft.revision &+ 1,
            imageAttachments: resolved,
            fileReferences: resolvedFileReferences,
            agentReferences: persisted.agentReferences, boardReferences: persisted.boardReferences,
            taskContext: persisted.taskContext
        ))
    }

    private func clearPendingSubmission(_ lease: AgentComposerSubmissionLease) {
        guard pendingSubmittedLease == lease else { return }
        pendingSubmittedLease = nil
        pendingSubmittedDraft = nil
        pendingSubmittedDraftAgentID = nil
    }

    /// Called by the tile only after an authoritative successful turn
    /// completion. Queue acceptance and `.turnStarted` deliberately leave the
    /// recovery journal intact so a later provider/runtime error can restore it.
    func confirmPromptSubmissionCompleted() {
        guard let draftStore,
              let agentID = draftAgentID,
              pendingSubmittedDraft != nil,
              pendingSubmittedDraftAgentID == agentID else { return }
        let generation = bindingGeneration
        pendingSubmittedDraft = nil
        Task { @MainActor [weak self] in
            guard let self, self.isCurrentBinding(agentID: agentID, generation: generation) else { return }
            do {
                let lease = self.pendingSubmittedLease
                let confirmed: Bool
                if let lease {
                    confirmed = try await draftStore.confirmSubmissionStarted(
                        for: agentID, ownership: lease
                    )
                } else {
                    confirmed = try await draftStore.confirmSubmissionStarted(for: agentID)
                }
                guard confirmed, self.isCurrentBinding(agentID: agentID, generation: generation) else { return }
                self.pendingSubmittedDraftAgentID = nil
                self.pendingSubmittedLease = nil
            } catch {
                guard self.isCurrentBinding(agentID: agentID, generation: generation) else { return }
                self.restorePromptSubmission(
                    using: draftStore,
                    agentID: agentID,
                    generation: generation
                )
            }
        }
    }

    /// Launch/start failures restore the exact durable draft and attachments.
    func restorePromptSubmission() {
        guard let draftStore, let agentID = draftAgentID else { return }
        restorePromptSubmission(using: draftStore, agentID: agentID, generation: bindingGeneration)
    }

    private func restorePromptSubmission(
        using draftStore: AgentComposerDraftStore,
        agentID: AgentID,
        generation: UInt64
    ) {
        Task { @MainActor [weak self] in
            guard let self, self.isCurrentBinding(agentID: agentID, generation: generation) else { return }
            if let restored = try? await draftStore.restoreSubmission(for: agentID) {
                guard self.isCurrentBinding(agentID: agentID, generation: generation) else { return }
                await self.applyPersistedDraft(
                    restored,
                    agentID: agentID,
                    generation: generation
                )
            }
            guard self.isCurrentBinding(agentID: agentID, generation: generation) else { return }
            self.pendingSubmittedDraft = nil
            self.pendingSubmittedDraftAgentID = nil
            self.pendingSubmittedLease = nil
        }
    }

    private func clearAcceptedDraft(retainRecoveryUntilStart: Bool = false, queuedForLater: Bool = false) {
        if !retainRecoveryUntilStart, let draftStore, let draftAgentID {
            if queuedForLater {
                acceptedDraftClearTask = Task { await draftStore.discardDraftAfterQueueing(for: draftAgentID) }
            } else {
                acceptedDraftClearTask = Task { await draftStore.resolveSendIntent(for: draftAgentID, accepted: true) }
            }
        }
        apply(.empty)
    }

    private func updateTaskContextRail() {
        let context = draft.taskContext
        taskContextButton.isHidden = context == nil
        taskContextHeight.constant = context == nil ? 0 : 44
        taskContextButton.title = context.map { "▣  " + $0.title + "  ·  Task context  ×" } ?? ""
        taskContextButton.toolTip = context.map { $0.body + "\n\nClick to remove task context. Your instructions stay here." }
        taskContextButton.setAccessibilityLabel(context.map { "Remove task context: " + $0.title } ?? "Task context")
        invalidateIntrinsicContentSize()
    }
    @objc private func removeTaskContext() {
        guard let context = draft.taskContext else { return }
        importedAttachments.removeAll { context.imageAttachmentIDs.contains($0.metadata.id) }
        draft.taskContext = nil; draft.revision &+= 1
        updateTaskContextRail(); updateAttachmentRail(); publishDraftChange()
    }
    /// Suspends the real image import completion in deterministic assignment checks.
    var qaAfterBoardTaskImageImport: (@MainActor () async -> Void)?
    var qaIsPreparingBoardTask: Bool { isPreparingTask }

    /// Import a frozen task snapshot without changing the user's independent draft.
    func prepareBoardTask(
        boardID: UUID,
        card: BoardCard,
        revision: UInt64,
        store: BoardAttachmentStore,
        focusComposer: Bool = true,
        confirmReplacement: Bool = true
    ) async throws {
        guard !isPreparingTask else { throw NSError(domain: "BoardTask", code: 5, userInfo: [NSLocalizedDescriptionKey: "A task is already being prepared."]) }
        isPreparingTask = true
        defer { isPreparingTask = false }
        await restoreTask?.value
        guard let agentID = draftAgentID, let attachmentStore else {
            throw NSError(domain: "BoardTask", code: 1, userInfo: [NSLocalizedDescriptionKey: "This agent's composer is not ready."])
        }
        guard pendingSubmittedLease == nil, actionTask == nil else {
            throw NSError(domain: "BoardTask", code: 2, userInfo: [NSLocalizedDescriptionKey: "Wait for the current prompt submission to finish."])
        }
        if confirmReplacement, let previous = draft.taskContext, previous.cardID != card.id || previous.boardID != boardID {
            let alert = NSAlert(); alert.messageText = "Replace the attached task?"
            alert.informativeText = "The composer already contains “" + previous.title + "”. Your own instructions and images will stay."
            alert.addButton(withTitle: "Replace task"); alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else {
                throw NSError(domain: "BoardTask", code: 3, userInfo: [NSLocalizedDescriptionKey: "Task preparation cancelled."])
            }
        }
        if let previous = draft.taskContext {
            importedAttachments.removeAll { previous.imageAttachmentIDs.contains($0.metadata.id) }
        }
        draft.taskContext = BoardTaskContext(
            boardID: boardID,
            card: card,
            revision: revision,
            imageAttachmentIDs: []
        )
        draft.revision &+= 1
        updateTaskContextRail()
        updateAttachmentRail()
        publishDraftChange()
        let generation = bindingGeneration
        var copied: [AgentPromptImageAttachment] = []
        for image in card.attachments {
            let data = try await store.read(boardID: boardID, attachmentID: image.id)
            let validation = try AgentComposerImageValidation(validatedContentType: image.contentType, pixelWidth: image.pixelWidth, pixelHeight: image.pixelHeight, byteCount: UInt64(data.count))
            let stored = try await attachmentStore.importValidatedPastedImage(data, displayName: image.filename, validation: validation, forDraftOf: agentID)
            copied.append(stored.promptAttachment)
        }
        if !card.attachments.isEmpty { await qaAfterBoardTaskImageImport?() }
        guard isCurrentBinding(agentID: agentID, generation: generation), pendingSubmittedLease == nil, actionTask == nil else {
            throw NSError(domain: "BoardTask", code: 4, userInfo: [NSLocalizedDescriptionKey: "The composer changed while importing. Try preparing again."])
        }
        importedAttachments.append(contentsOf: copied)
        draft.taskContext = BoardTaskContext(boardID: boardID, card: card, revision: revision, imageAttachmentIDs: copied.map { $0.metadata.id })
        draft.revision &+= 1
        updateTaskContextRail(); updateAttachmentRail(); publishDraftChange()
        if let draftStore { await draftStore.save(currentPersistedDraft(), for: agentID); try await draftStore.flushReportingFailure(agentID: agentID) }
        if focusComposer { window?.makeFirstResponder(textView) }
    }

    /// Assignment owns the task chip. Moving or clearing a card must remove only
    /// that task's context while preserving the agent's own text and attachments.
    func clearBoardTask(boardID: UUID, cardID: UUID) async {
        await restoreTask?.value
        guard let context = draft.taskContext,
              context.boardID == boardID, context.cardID == cardID else { return }
        importedAttachments.removeAll { context.imageAttachmentIDs.contains($0.metadata.id) }
        draft.taskContext = nil
        draft.revision &+= 1
        updateTaskContextRail()
        updateAttachmentRail()
        publishDraftChange()
        if let draftStore, let agentID = draftAgentID {
            await draftStore.save(currentPersistedDraft(), for: agentID)
            try? await draftStore.flushReportingFailure(agentID: agentID)
        }
    }

    private func updateAttachmentRail() {
        attachmentRail.setItems(importedAttachments.map { ComposerImageAttachmentRailItem(attachment: $0) })
        attachmentRailHeightConstraint.constant = importedAttachments.isEmpty ? 0 : ComposerImageAttachmentRailView.railHeight(zoom: pageZoom)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    /// The choices the last settled turn offered, from
    /// `AgentReplyOptionDetector`. The owner recomputes this per document
    /// version; the composer decides whether to SHOW them, because only it knows
    /// whether the user has already started writing.
    /// Set by the tile: pressing "Compact now" / "Dismiss" on the offer.
    var onCompactContext: (() -> Void)?
    var onDismissCompactOffer: (() -> Void)?
    private var compactOfferShown = false

    /// Mode Ask me, past the size: a quick offer above the editor. It shows
    /// beside any typed draft too (it never writes into it) and never takes focus.
    func setContextCompactionOffer(_ offered: Bool) {
        guard offered != compactOfferShown else { return }
        compactOfferShown = offered
        updateReplyOptionRail()
    }

    func setReplyOptions(_ options: [AgentReplyOption]) {
        guard replyOptions != options else { return }
        replyOptions = options
        updateReplyOptionRail()
    }

    private func updateReplyOptionRail() {
        // An offer is for a reply not yet started. Once there is a draft — typed,
        // restored, or a chip already taken — the chips would be competing with
        // the user's own words, and pressing one would replace them.
        let visible = draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? replyOptions : []
        replyOptionRail.setOptions(visible)
        replyOptionRail.setNotice(compactOfferShown)
        replyOptionRail.setStall(shownStall)
        replyOptionRailHeightConstraint.constant =
            visible.isEmpty && !compactOfferShown && shownStall == nil ? 0 : ComposerReplyOptionRailView.railHeight(zoom: pageZoom)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    /// Writes the choice into the editor as one undo unit, through the same
    /// primitive a completion uses — so the text arrives exactly as typed text
    /// does: the observer fires, the draft is journaled, and the send path sees
    /// nothing special. Deliberately does NOT send: the user presses send, and a
    /// wrongly-detected chip costs them a word to delete, not a turn.
    /// A lead's offered answer to its own `needsYou`, chosen on the plan drawer.
    /// Same rule as a reply chip: it lands in the editor, and the user sends it.
    func acceptDecisionAnswer(_ answer: String) { acceptReplyOption(answer) }

    /// Correct on an ask: starts the message, keeping what is already typed.
    func beginCorrection(_ prefix: String) {
        textView.insertCompletion(prefix, replacementRange: NSRange(location: 0, length: 0))
        textView.window?.makeFirstResponder(textView)
    }

    private func acceptReplyOption(_ option: String) {
        let fullRange = NSRange(location: 0, length: (textView.string as NSString).length)
        textView.insertCompletion(option, replacementRange: fullRange)
        textView.window?.makeFirstResponder(textView)
    }

    func addAgentReferenceAfterRestore(_ reference: AgentPromptReference, expectedAgentID: AgentID) async -> Bool {
        let generation = bindingGeneration
        await restoreTask?.value
        guard !Task.isCancelled, isCurrentBinding(agentID: expectedAgentID, generation: generation) else { return false }
        return addAgentReference(reference)
    }

    func addBoardReferenceAfterRestore(_ reference: BoardPromptReference, expectedAgentID: AgentID) async -> Bool {
        let generation = bindingGeneration
        await restoreTask?.value
        guard !Task.isCancelled, isCurrentBinding(agentID: expectedAgentID, generation: generation) else { return false }
        if importedBoardReferences.contains(where: { $0.boardID == reference.boardID && $0.projectID == reference.projectID }) { return true }
        guard importedBoardReferences.count < 16 else {
            showTransientHint("A draft can reference up to 16 boards.")
            return false
        }
        importedBoardReferences.append(reference)
        draft.revision &+= 1
        updateAgentReferenceRail()
        publishDraftChange()
        editorContentsChanged()
        return true
    }

    func qaRemoveBoardReference(at index: Int) { agentReferenceRail.qaRemoveBoard(at: index) }

    func qaAwaitDraftRestore() async { await restoreTask?.value }
    func qaAwaitAcceptedDraftClear() async { await acceptedDraftClearTask?.value }

    /// Called by the tile's private reference-drop route. This only edits a
    /// draft; agent identity never enters the canvas move/layout lifecycle.
    @discardableResult
    func addAgentReference(_ reference: AgentPromptReference) -> Bool {
        guard reference.agentID != draftAgentID else { return false }
        if importedAgentReferences.contains(where: { $0.agentID == reference.agentID }) { return true }
        guard importedAgentReferences.count < 16 else {
            showTransientHint("A draft can reference up to 16 agents.")
            return false
        }
        importedAgentReferences.append(reference)
        draft.revision &+= 1
        updateAgentReferenceRail()
        publishDraftChange()
        editorContentsChanged()
        return true
    }

    private func updateAgentReferenceRail() {
        agentReferenceRail.setAgentReferences(importedAgentReferences)
        agentReferenceRail.setBoardReferences(importedBoardReferences)
        agentReferenceRailHeightConstraint.constant = importedAgentReferences.isEmpty && importedBoardReferences.isEmpty ? 0 : ComposerFileReferenceRailView.railHeight(zoom: pageZoom)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    var qaAgentReferences: [AgentPromptReference] { importedAgentReferences }
    func qaRemoveAgentReference(at index: Int) { agentReferenceRail.qaRemoveAgent(at: index) }

    private func updateFileReferenceRail() {
        fileReferenceRail.setReferences(importedFileReferences)
        fileReferenceRailHeightConstraint.constant = importedFileReferences.isEmpty ? 0 : ComposerFileReferenceRailView.railHeight(zoom: pageZoom)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private func addFileReferences(_ references: [AgentPromptFileReference]) {
        var existingPaths = Set(importedFileReferences.map(\.fileURL.path))
        for reference in references where !existingPaths.contains(reference.fileURL.path) {
            existingPaths.insert(reference.fileURL.path)
            importedFileReferences.append(reference)
        }
        updateFileReferenceRail()
        publishDraftChange()
        editorContentsChanged()
    }

    private func removeFileReference(_ reference: AgentPromptFileReference) {
        importedFileReferences.removeAll { $0.fileURL.path == reference.fileURL.path }
        updateFileReferenceRail()
        publishDraftChange()
    }

    private func removeAttachment(_ attachment: AgentPromptImageAttachment) {
        importedAttachments.removeAll { $0.metadata.id == attachment.metadata.id }
        updateAttachmentRail()
        publishDraftChange()
        if let attachmentStore {
            let owner = draftAgentID
            if owner != nil { Task { try? await attachmentStore.cleanupUnreferencedDraftAttachments(
                retaining: Set(importedAttachments.map { $0.metadata.id }), graceInterval: 60,
                ownedBy: owner
            ) } }
        }
    }

    private func updatePlaceholder() {
        placeholderLabel.isHidden = !textView.string.isEmpty
    }

    /// Why this composer cannot send from here (a shared agent another Mac
    /// runs, seen by someone who may not prompt it). The editor takes no text
    /// and the placeholder says why, behind a lock. nil restores the editor.
    var readOnlyReason: String? {
        didSet {
            guard readOnlyReason != oldValue else { return }
            textView.isEditable = readOnlyReason == nil
            textView.isSelectable = readOnlyReason == nil
            if readOnlyReason != nil, !textView.string.isEmpty { textView.string = "" }
            placeholderLabel.lineBreakMode = readOnlyReason == nil ? .byTruncatingTail : .byWordWrapping
            placeholderLabel.maximumNumberOfLines = readOnlyReason == nil ? 1 : 2
            applyReadOnlyPlaceholder()
            updatePlaceholder()
            setAccessibilityValue(readOnlyReason)
        }
    }
    var qaPlaceholderText: String { placeholderLabel.stringValue }

    private func applyReadOnlyPlaceholder() {
        guard let readOnlyReason else {
            placeholderLabel.stringValue = variant.placeholder
            return
        }
        let theme = effectiveTokenTheme
        let font = NSFont.token(.body, zoom: pageZoom)
        let colour = TextToken.textSecondary.color.nsColor(for: theme)
        let text = NSMutableAttributedString()
        if let lock = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: font.pointSize * 0.85, weight: .medium)
                .applying(.init(paletteColors: [colour]))) {
            let attachment = NSTextAttachment()
            attachment.image = lock
            attachment.bounds = NSRect(x: 0, y: font.descender / 2, width: lock.size.width, height: lock.size.height)
            text.append(NSAttributedString(attachment: attachment))
            text.append(NSAttributedString(string: "\u{2002}"))
        }
        text.append(NSAttributedString(string: readOnlyReason))
        text.addAttributes([.font: font, .foregroundColor: colour], range: NSRange(location: 0, length: text.length))
        placeholderLabel.attributedStringValue = text
    }

    private func editorContentsChanged() {
        let lag = resizeLag
        let before = heightController.measurement?.visibleEditorHeight
        settleHeight()
        invalidateIntrinsicContentSize()
        needsLayout = true
        layoutSubtreeIfNeeded()
        if let before, let after = heightController.measurement?.visibleEditorHeight {
            easeHeight(lag: lag + after - before)
        }
    }

    private func updateEditorGeometry() {
        let viewport = scrollView.contentSize
        guard viewport.width > 0, viewport.height > 0 else { return }
        let previousHeight = heightController.measurement?.visibleEditorHeight
        measuredEditorWidth = viewport.width
        qaMeasurementCount += 1
        let measurement = heightController.update(
            textView: textView, scrollView: scrollView, width: viewport.width,
            zoom: pageZoom
        )
        if let previousHeight, abs(previousHeight - measurement.visibleEditorHeight) > 0.5 {
            invalidateIntrinsicContentSize()
        }
    }

    // Deterministic AppKit probes; not a tile integration seam.
    var qaReplyOptionChipTitles: [String] { replyOptionRail.qaChipTitles }
    var qaCompactOfferShown: Bool { replyOptionRail.qaNoticeShown }
    @discardableResult
    func qaPressCompactOffer(_ title: String) -> Bool { replyOptionRail.qaPressNotice(title) }
    var qaStallNotice: [String] { replyOptionRail.qaStallNotice }
    func qaPressStallNotice(_ title: String) -> Bool { replyOptionRail.qaPressStall(title) }
    var qaReplyOptionChipsAcceptFocus: Bool { replyOptionRail.qaChipsAcceptFocus }
    var qaReplyOptionChipAccessibilityLabels: [String] { replyOptionRail.qaChipAccessibilityLabels }
    private(set) var qaMeasurementCount = 0
    var qaResizeLag: CGFloat { resizeLag }
    var qaDraftText: String { draft.text }
    /// Real editor paths, so a check drives the same delegate callbacks a user does.
    func qaMoveCaretForChecks(to location: Int) { textView.setSelectedRange(NSRange(location: location, length: 0)) }
    func qaTypeForChecks(_ text: String) { textView.insertText(text, replacementRange: textView.selectedRange()) }
    var qaQueueRail: ComposerQueuedMessageRailView { queuedMessageRail }
    var qaKeyHint: String? { keyHintLabel.isHidden ? nil : keyHintLabel.stringValue }
    var qaDictationProvisionalRange: NSRange? { dictation.qaProvisionalRange }
    /// Sends that got past the dictation gate.
    private(set) var qaSendRequestCount = 0
    @discardableResult
    func qaPressReplyOptionChip(titled title: String) -> Bool {
        replyOptionRail.qaPressChip(titled: title)
    }
    var qaFileReferenceCount: Int { importedFileReferences.count }
    var qaFileReferenceRailNames: [String] { fileReferenceRail.qaDisplayNames }
    var qaFileReferenceRailAccessibilityLabels: [String] { fileReferenceRail.qaAccessibilityLabels }
    var qaHasSendableAttachments: Bool { composerHasSendableAttachments(textView) }
    var qaImageAttachmentCount: Int { importedAttachments.count }
    var qaImageAttachmentContentTypes: [String?] { importedAttachments.map(\.metadata.contentType) }
    var qaImageImportFailureCount: Int { imageImportFailureCount }
    var qaImageImportFailureCategories: [String] { imageImportFailureCategories }

    /// Drives the exact method a completion accept — whether from a click, an
    /// arrow-navigated Enter, or typeahead — funnels through, so a check can
    /// exercise the real acceptance path without a live popover window.
    func qaAcceptCompletionForChecks(_ completion: AgentCompletion, replacementRange: NSRange) {
        acceptCompletion(completion, replacementRange: replacementRange)
    }

    func qaImportFileReferences(from pasteboard: NSPasteboard) {
        importFileReferences(ComposerFileReferencePasteboardDecoder.decodedReferences(from: pasteboard))
    }

    /// Test-only attachment injection that skips the pasteboard decode path —
    /// used to drive the mid-turn attachment intent witness without a real drag
    /// or paste.
    func qaAddFileReferenceForChecks(_ reference: AgentPromptFileReference) {
        addFileReferences([reference])
    }

    /// `--composer-bottom-render`: show these images in the rail without an
    /// attachment store, as an imported draft would.
    func qaShowImageAttachmentsForCapture(_ attachments: [AgentPromptImageAttachment]) {
        importedAttachments = attachments
        updateAttachmentRail()
    }

    func qaRemoveFileReference(at index: Int) {
        guard importedFileReferences.indices.contains(index) else { return }
        removeFileReference(importedFileReferences[index])
    }

    /// Check seam: the same managed-store import and rail update a paste performs.
    @discardableResult
    func qaImportImageForChecks(_ data: Data, name: String) async throws -> AgentImageAttachmentID {
        guard let attachmentStore, let agentID = draftAgentID else {
            throw NSError(domain: "AgentComposer", code: 1)
        }
        let validation = try AgentComposerImageValidation(validatedContentType: "image/png", byteCount: UInt64(data.count))
        let stored = try await attachmentStore.importValidatedPastedImage(
            data, displayName: name, validation: validation, forDraftOf: agentID)
        importedAttachments.append(stored.promptAttachment)
        updateAttachmentRail()
        publishDraftChange()
        return stored.manifest.id
    }

    func qaRemoveImageAttachment(at index: Int) {
        guard importedAttachments.indices.contains(index) else { return }
        removeAttachment(importedAttachments[index])
    }

    var qaFileReferences: [AgentPromptFileReference] { importedFileReferences }

    func qaResolveFileReferences(
        from persisted: [AgentComposerDraftFileReference]
    ) -> [AgentPromptFileReference] {
        resolvedFileReferences(from: persisted)
    }

    var qaPlaceholderVisible: Bool { !placeholderLabel.isHidden }
    var qaPlaceholderColor: NSColor? { placeholderLabel.textColor }
    var qaHeightMeasurement: ComposerHeightController.Measurement? { heightController.measurement }
    var qaCompletionIsPresented: Bool { completionController.isPresented }
    var qaCompletionSelfDismissal: String? { completionController.qaLastSelfDismissal }
    var qaCompletionTitles: [String] { completionController.qaTitles }
    var qaCompletionDetails: [String?] { completionController.qaDetails }
    var qaCompletionFocusedTitle: String? { completionController.qaFocusedTitle }
    var qaCompletionPanelFrame: NSRect? { completionController.qaPanelFrame }
    var qaCompletionBreadcrumb: String? { completionController.qaBreadcrumb }
    var qaCompletionFooter: String? { completionController.qaFooter }
    var qaCompletionFocusedRowIsVisible: Bool { completionController.qaFocusedRowIsVisible }
    var qaCompletionRequestStartCount: Int { completionController.qaRequestStartCount }
    var qaCompletionContext: AgentCompletionContext? { completionContext }
    /// The source the editor queries, so a check can await the index the
    /// editor's own focus warmed.
    var qaCompletionSource: any AgentCompletionSuggestionSource { completionSource }
    /// The context the editor last asked its completion source to prepare.
    private(set) var qaPreparedCompletionContext: AgentCompletionContext?

    var qaCompletionController: CompletionPopoverController { completionController }

    func qaBindCompletionSource(_ source: any AgentCompletionSuggestionSource) {
        bindCompletionSource(source)
    }

    func qaBindCompletionContext(_ context: AgentCompletionContext?) {
        bindCompletionContext(context)
    }

    private func bindCompletionSource(_ source: any AgentCompletionSuggestionSource) {
        completionController.dismiss()
        completionSource = source
        prepareCompletionSource()
        refreshCompletionSuggestions()
    }

    /// The tile rebinds on every runtime event, so a rebind must cost nothing
    /// when nothing changed: it used to close an open `@` menu and restart its
    /// query each time, which kept the menu shut while an agent was working.
    func bindCompletionContext(_ context: AgentCompletionContext?) {
        guard context != completionContext else { return }
        let sameScope = context.map { new in
            completionContext.map { Self.sameCompletionScope($0, new) } ?? false
        } ?? false
        completionContext = context
        if sameScope {
            // Only command rows read what changed (compaction availability); an
            // open file menu, and the folder it is in, stay as they are.
            let trigger = AgentCompletionQueryDetector.activeQuery(
                in: textView.string, selection: textView.selectedRange())?.trigger
            if trigger != "@" { refreshCompletionSuggestions() }
            return
        }
        completionController.dismiss()
        completionNavigationPath = nil
        prepareCompletionSource()
        refreshCompletionSuggestions()
    }

    private static func sameCompletionScope(_ a: AgentCompletionContext, _ b: AgentCompletionContext) -> Bool {
        a.agentID == b.agentID && a.backend == b.backend && a.checkoutRoot == b.checkoutRoot
            && a.gitRoot == b.gitRoot && a.arrayProjectRoot == b.arrayProjectRoot && a.trustState == b.trustState
    }

    /// Warms the file index while the user is still reaching for `@`.
    private func prepareCompletionSource() {
        guard isEditorFocused, let context = completionContext else { return }
        let source = completionSource
        qaPreparedCompletionContext = context
        Task { await source.prepare(for: context) }
    }
}

// MARK: - Dictation (DI-01)

extension AgentComposerView: ComposerDictationHost {
    var dictationState: DictationState { dictation.state }

    /// The mic button and ⇧⌘D. Takes the keyboard first, so the session's
    /// anchor is the caret the user can see.
    func toggleDictation() {
        if !dictation.isActive, window?.firstResponder !== textView {
            window?.makeFirstResponder(textView)
        }
        dictation.toggle()
    }

    /// Tile close, park, settings turned off.
    func cancelDictation() {
        dictation.cancel()
    }

    /// Keys a live session owns: Esc discards, ↩ finishes, ⇧⌘D toggles. Marked
    /// text keeps every key, as it does for send.
    func composerHandleDictationKey(_ textView: ComposerTextView, event: NSEvent) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        if event.keyCode == 2, modifiers == [.shift, .command] {
            guard ComposerDictationController.isOffered else { return false }
            toggleDictation()
            return true
        }
        guard dictation.isActive else { return false }
        switch event.keyCode {
        case 53:
            dictation.cancel()
            return true
        case 36, 76 where modifiers != [.shift]:
            dictation.finish()
            return true
        default:
            return false
        }
    }

    @objc fileprivate func undoManagerWillChange(_ notification: Notification) {
        guard let manager = notification.object as? UndoManager, manager === textView.undoManager else { return }
        dictation.undoWillRun()
    }

    // MARK: ComposerDictationHost

    var dictationTextView: ComposerTextView { textView }

    func performDictationEdit(_ edit: () -> Void) {
        let wasApplying = isApplyingDictationEdit
        isApplyingDictationEdit = true
        defer { isApplyingDictationEdit = wasApplying }
        edit()
    }

    func dictationStateDidChange(_ state: DictationState) {
        updateKeyHint()
        onDictationStateChange?(state)
    }

    func dictationLevelDidChange(_ level: Float) {
        onDictationLevel?(level)
    }

    func dictationVocabulary() -> [String] {
        var terms = onDictationVocabulary?() ?? []
        if let root = completionContext?.checkoutRoot {
            terms.append(root.lastPathComponent)
            terms += DictationFileTermCache.shared.terms(forRoot: root)
        }
        return terms
    }

    func dictationPreparationDidChange(downloadingModel: Bool) {
        guard dictation.state == .preparing else { return }
        onDictationPreparation?(downloadingModel)
    }

    func dictationSessionDidEnd(_ outcome: DictationOutcome) {
        // The one write: what is on screen now, settled or withdrawn.
        publishDraftChange()
        updatePlaceholder()
        updateKeyHint()
        if case .failed(let failure) = outcome {
            showTransientHint(failure.composerMessage)
        }
        onDictationStateChange?(dictation.state)
    }
}
