import ContinuumRevivedAgentContent
import ContinuumRevivedAgentUI
import Foundation

/// Provider-neutral adapter from runtime events to the semantic transcript.
///
/// Runtime facts stop here: AgentContent never imports Core, and this projector
/// never infers requests, capabilities, or work from prose or tool names.
public struct AgentTranscriptProjection: Sendable {
    public private(set) var threadId: String
    public private(set) var reducer: AgentDocumentReducer
    public private(set) var currentStatus: AgentStatus = .configuring
    public private(set) var events: [AgentRuntimeEvent] = []
    public private(set) var rejectedMutationCount = 0
    /// Production-facing deterministic oracle for streamed Markdown parser work.
    /// Source deltas are still appended losslessly; this count advances only when
    /// the accumulated source is reparsed for presentation.
    public private(set) var streamingMarkupParseCount = 0
    /// How often an open stream's whole Markdown source is re-parsed. A view of
    /// the transcript needs 30; a reader that only persists or previews it does not.
    public var streamingParsesPerSecond: Double = 30
    /// Defer open-stream Markdown parsing until explicit flush or stream close.
    /// Background archival projections enable this so token streaming never
    /// double-parses Markdown on the main actor.
    public var defersStreamingMarkupUntilFlush = false
    /// Parse only the open tail of a streamed reply (`parseIncremental`). Off gives
    /// the original whole-reply parse, which the witness compares against.
    public var incrementalOpenStreamParse = true
    /// QA: UTF-8 bytes the last open-stream parse handed to the Markdown parser.
    public private(set) var streamingLastParsedBytes = 0
    /// Reuse the parse another projection of the same thread just did for identical
    /// inputs (see `StreamingParseMemo`). Off parses every time, as before.
    public var sharesStreamParse = true
    /// QA: parses answered from the shared memo instead of the Markdown parser.
    public private(set) var streamingParseMemoHits = 0
    /// Counts source materializations for reasoning-chunk separation, separately
    /// from parsing. Assistant deltas must keep this at zero even when a long
    /// answer is waiting for the next coalesced parse.
    public private(set) var streamingSeparatorSourceReadCount = 0
    /// Counts full walks of the event window to derive status. A streamed chunk
    /// carries no status, so it must not add one.
    public private(set) var statusDerivationCount = 0

    private struct OpenStream: Equatable, Sendable {
        var turnID: String
        var kind: ContentStreamKind
        var entryID: AgentNodeID
        var buffer: StreamingMarkupBuffer
        var scheduler: StreamingMarkupParseScheduler
        var parseCache = AgentStreamingParseCache()
    }

    private static let eventWindow = 400
    private var openStream: OpenStream?

    /// An insertion that arrived while a reply was streaming.
    ///
    /// Placed at the next block boundary — when the open text run closes, or
    /// after the turn completes — never inside the run. Inserting it at once
    /// closed the run, so the rest of the reply streamed into a second entry
    /// below the card: one reply cut in half mid-word.
    private enum HeldInsertion: Sendable {
        case prompt(id: AgentNodeID, prompt: AgentPrompt, receivedAt: Date?)
        case notice(id: AgentNodeID, title: String, body: String)
        case boundary(id: AgentNodeID, text: String, symbolName: String?)

        var id: AgentNodeID {
            switch self {
            case let .prompt(id, _, _), let .notice(id, _, _), let .boundary(id, _, _): return id
            }
        }
    }
    private var heldInsertions: [HeldInsertion] = []
    private var runCountsByTurn: [String: Int] = [:]
    private var itemEntries: [String: AgentNodeID] = [:]
    private var itemBlocks: [String: AgentNodeID] = [:]
    private var statusableItems = Set<String>()
    private var activeItemIDs = Set<String>()
    private var completedStatuses: [String: ItemStatus] = [:]
    private var compatibilityIDs: [AgentNodeID: String] = [:]
    private var rawMarkupSourcesByEntryID: [AgentNodeID: String] = [:]
    private var requestEntries: [String: AgentNodeID] = [:]
    private var requestBlocks: [String: AgentNodeID] = [:]
    private var referencedAgentIDs = Set<UUID>()
    private var turnEntryStart: Int?
    private var turnSubmittedAt: Date?
    private var turnHasStarted = false
    private var localSequence = 0
    private var runtimeErrorSequence = 0
    /// The runtime error this turn already rendered. A runner that throws
    /// delivers `.runtimeError` and then a closing `.turnCompleted(.failed)`
    /// carrying the same words; that is one failure and gets one row.
    private var renderedRuntimeErrorMessage: String?
    private let markupParser = MarkdownAgentMarkupParser()
    private let monotonicNow: @Sendable () -> TimeInterval
    private let wallClockNow: @Sendable () -> Date?

    public init(threadId: String) {
        self.init(
            threadId: threadId,
            monotonicNow: { AgentTranscriptClock.monotonic() },
            wallClockNow: { AgentTranscriptClock.entryDate() }
        )
    }

    /// `wallClockNow` defaults to `{ nil }`, not to `Date()`.
    ///
    /// This init is the seam checks use, and an entry timestamp is the one piece
    /// of document state that cannot be reproduced across runs. Leaving it unset
    /// here keeps every injected-clock witness comparing byte-identical
    /// documents; the production init above opts in explicitly.
    public init(
        threadId: String,
        monotonicNow: @escaping @Sendable () -> TimeInterval,
        wallClockNow: @escaping @Sendable () -> Date? = { nil }
    ) {
        self.threadId = threadId
        self.reducer = AgentDocumentReducer(createdAtProvider: wallClockNow)
        self.monotonicNow = monotonicNow
        self.wallClockNow = wallClockNow
    }

    /// Offline performance checks seed historical semantic state from a copied
    /// archive. The archive has no runtime event ring, item mappings, or open
    /// streaming buffer; checks must start a new turn after restoring it.
    public init(qaRestoring document: AgentDocument, threadId: String) {
        self.threadId = threadId
        self.reducer = AgentDocumentReducer(document: document)
        self.monotonicNow = { AgentTranscriptClock.monotonic() }
        self.wallClockNow = { AgentTranscriptClock.entryDate() }
    }

    /// Resumes a settled transcript from its saved document, so a supervisor that
    /// released an idle agent's copy can pick it back up. Only a settled one: no
    /// open stream or item survives a save. The local sequences start past every
    /// entry the document holds, so an id minted from them cannot repeat one.
    /// `finalAssistantSource` is the last reply's raw Markdown, which the document
    /// does not keep.
    public init(threadId: String, resuming document: AgentDocument, status: AgentStatus, finalAssistantSource: String?) {
        self.init(threadId: threadId)
        reducer = AgentDocumentReducer(document: document, createdAtProvider: wallClockNow,
                                       frozenEntryPrefixCount: document.entries.count)
        currentStatus = status
        localSequence = document.entries.count
        runtimeErrorSequence = document.entries.count
        // Recover the per-turn sequence from actual saved run IDs. Long command
        // streams can contain thousands of runs; do not rediscover them by
        // repeatedly probing from one after every restart.
        var turnPrefixes: [String: String] = [:]
        for entry in document.entries {
            guard case let .providerItem(provider, turnID?) = entry.provenance, provider == "runtime" else { continue }
            guard entry.id.rawValue.hasPrefix("turn:") else { continue }
            let parts = entry.id.rawValue.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 4, parts[0] == "turn", ["assistant", "reasoning", "output"].contains(String(parts[2])),
                  let run = Int(parts[3]), run > 0 else { continue }
            let prefix: String
            if let cached = turnPrefixes[turnID] { prefix = cached }
            else {
                prefix = makeID(scope: "turn", providerID: turnID).rawValue
                turnPrefixes[turnID] = prefix
            }
            guard entry.id.rawValue == "\(prefix):\(parts[2]):\(run)" else { continue }
            runCountsByTurn[turnID] = max(runCountsByTurn[turnID] ?? 0, run)
        }
        if let finalAssistantSource, let entry = document.entries.last(where: { $0.role == .assistant }) {
            rawMarkupSourcesByEntryID[entry.id] = finalAssistantSource
        }
    }

    public var document: AgentDocument { reducer.document }
    public var activeToolCount: Int { activeItemIDs.count }
    public var compatibilityMarkupSourcesByEntryID: [AgentNodeID: String] {
        guard let openStream else { return rawMarkupSourcesByEntryID }
        var sources = rawMarkupSourcesByEntryID
        sources[openStream.entryID] = openStream.buffer.source
        return sources
    }
    /// Deterministic oracle: only closed entries are retained here. The one open
    /// stream source is projected on demand by `compatibilityMarkupSourcesByEntryID`.
    public var finalizedCompatibilityMarkupSourceCount: Int { rawMarkupSourcesByEntryID.count }

    /// Return the same semantic projection routed through a different host thread.
    ///
    /// A managed-agent tile is a disposable view of an agent-owned transcript. When
    /// a workspace switch rebuilds that view, replaying the supervisor's bounded raw
    /// event window truncates long turns. Copying the complete projection preserves
    /// the document as well as an open stream's lossless Markdown buffer; only the
    /// routing identity changes so future tile-bound events continue that stream.
    public func rebound(to threadId: String) -> AgentTranscriptProjection {
        var copy = self
        copy.threadId = threadId
        copy.events = events.map { $0.withThreadId(threadId) }
        copy.statusNeedsDerivation = true
        copy.defersStreamingMarkupUntilFlush = false
        return copy
    }

    /// Monotonic deadline for the delayed parse needed when a provider sends a
    /// delta inside the coalescing window and then pauses. Nil means no streamed
    /// Markdown parse is pending.
    public var nextStreamingMarkupParseDeadline: TimeInterval? {
        guard !defersStreamingMarkupUntilFlush, let openStream else { return nil }
        return openStream.scheduler.nextReadyTime(now: monotonicNow())
    }

    /// Production timer seam: applies the pending parse only when the injected
    /// monotonic clock has reached the scheduler deadline.
    @discardableResult
    public mutating func flushPendingStreamingMarkupIfDue() -> Bool {
        let mutations = scheduledMarkupMutationsForOpenStream()
        guard !mutations.isEmpty else { return false }
        apply(mutations)
        return true
    }

    /// Boundary seam for a live view that is about to detach/reset. It parses the
    /// latest lossless source without finishing the provider-owned open entry.
    @discardableResult
    public mutating func flushPendingStreamingMarkup() -> Bool {
        guard openStream?.scheduler.flush() == true else { return false }
        let mutations = parsedMarkupMutationsForOpenStream()
        apply(mutations)
        return true
    }

    /// Produces the small semantic writes for one event. Calling this method is
    /// stateful because stream boundaries and provider item completion span
    /// events; callers should apply the returned mutations in order.
    public mutating func mutations(for event: AgentRuntimeEvent) -> [AgentDocumentMutation] {
        switch event {
        case .sessionStateChanged(let state) where state == .ready || state == .stopped || state == .error:
            return closeStreamingRun()

        case .turnStarted(let tid, _) where tid == threadId:
            if turnEntryStart == nil {
                turnEntryStart = document.entries.count
                turnSubmittedAt = wallClockNow()
            }
            turnHasStarted = true
            renderedRuntimeErrorMessage = nil
            return closeStreamingRun()

        case .contentDelta(let tid, let turnID, let kind, let delta) where tid == threadId:
            if turnEntryStart != nil { turnHasStarted = true }
            switch kind {
            case .assistant, .reasoning:
                return markupMutations(turnID: turnID, kind: kind, delta: delta)
            case .commandOutput:
                var result = closeStreamingRun()
                guard let entryID = nextUnfrozenRunID(turnID: turnID, kind: "output") else { return result }
                let blockID = childID(of: entryID, key: "command-output")
                compatibilityIDs[entryID] = "output-\(document.entries.count + result.beginEntryCount + 1)"
                result += [
                    .beginEntry(id: entryID, role: .system, provenance: .providerItem(provider: "runtime", itemID: turnID)),
                    .upsertStructured(entryID: entryID, block: AgentBlock(
                        id: blockID,
                        kind: .commandOutput,
                        payload: .commandOutput(.init(text: delta, status: .inProgress))
                    )),
                    .finishEntry(id: entryID)
                ]
                return result
            }

        case .itemStarted(let tid, let itemID, let kind, let title) where tid == threadId:
            if turnEntryStart != nil, !Self.isCompactionKind(kind) { turnHasStarted = true }
            var result = closeStreamingRun()
            guard itemEntries[itemID] == nil else { return result }
            let entryID = makeID(scope: "item", providerID: itemID)
            let blockID = childID(of: entryID, key: "content")
            itemEntries[itemID] = entryID
            itemBlocks[itemID] = blockID
            let block = structuredBlock(id: blockID, kind: kind, title: title)
            compatibilityIDs[entryID] = itemID
            // Match the compatibility model's activity semantics: every
            // structured item except an error is active until completion.
            if kind != .error { activeItemIDs.insert(itemID) }
            // Diff/error/compaction payloads do not carry lifecycle state in
            // AgentContent; every other mapped payload does and receives
            // completeBlock. A compaction is already resolved the instant it
            // is reported, so it never needs a status transition.
            if kind != .fileChange && kind != .error && !Self.isCompactionKind(kind) { statusableItems.insert(itemID) }
            result += [
                .beginEntry(id: entryID, role: role(for: kind), provenance: .providerItem(provider: "runtime", itemID: itemID)),
                .upsertStructured(entryID: entryID, block: block)
            ]
            return result

        case .itemCompleted(let tid, let itemID, _, let status) where tid == threadId:
            activeItemIDs.remove(itemID)
            guard let entryID = itemEntries[itemID] else { return [] }
            completedStatuses[itemID] = status
            var result: [AgentDocumentMutation] = []
            if statusableItems.contains(itemID), let blockID = itemBlocks[itemID] {
                result.append(.completeBlock(id: blockID, status: semanticStatus(status)))
            }
            result.append(.finishEntry(id: entryID))
            return result

        case let .childAgentSpawned(tid, childAgentID, parentAgentID, displayName, sourceItemID, provider, spawnedAt) where tid == threadId:
            guard referencedAgentIDs.insert(childAgentID).inserted else { return [] }
            var result = closeStreamingRun()
            let entryID = makeID(scope: "agent-reference", providerID: childAgentID.uuidString)
            let blockID = childID(of: entryID, key: "content")
            result += [
                .beginEntry(
                    id: entryID,
                    role: .system,
                    provenance: .providerItem(provider: provider, itemID: sourceItemID)
                ),
                .upsertStructured(entryID: entryID, block: AgentBlock(
                    id: blockID,
                    kind: .agentReference,
                    payload: .agentReference(.init(
                        agentID: childAgentID,
                        parentAgentID: parentAgentID,
                        displayNameAtSpawn: displayName,
                        spawnedAt: spawnedAt,
                        sourceItemID: sourceItemID,
                        provider: provider
                    ))
                )),
                .finishEntry(id: entryID)
            ]
            return result

        case .turnCompleted(let tid, let turnID, let outcome, let errorMessage) where tid == threadId:
            var result = closeStreamingRun(releasingHeld: false)
            // `.plans/45` S5 (C3) — the sweep. This handler used to DISCARD the
            // outcome, so any item still active when the turn ended kept
            // "In progress" forever — Dylan's stale-indicator complaint,
            // probe-verified to be this and not a missing provider frame. Every
            // still-active item resolves with the turn: completed turns
            // complete it, anything else reads as interrupted.
            let sweptStatus: AgentItemStatus = outcome == .completed ? .completed : .interrupted
            for itemID in activeItemIDs.sorted() {
                guard let entryID = itemEntries[itemID] else { continue }
                if statusableItems.contains(itemID), let blockID = itemBlocks[itemID] {
                    result.append(.completeBlock(id: blockID, status: sweptStatus))
                }
                result.append(.finishEntry(id: entryID))
            }
            activeItemIDs.removeAll()
            if let errorMessage, !errorMessage.isEmpty, errorMessage != renderedRuntimeErrorMessage {
                result += errorMutations(message: errorMessage, provenanceID: turnID, suffix: "turn-error")
            }
            // Item closure is not request completion. Preserve the terminal
            // instant even when all items/streaming entries are already closed.
            let newlyCreated = result.compactMap { mutation -> AgentNodeID? in
                if case let .beginEntry(id, _, _) = mutation { return id }
                return nil
            }.last
            if let entryID = newlyCreated ?? (turnEntryStart.map { document.entries.count > $0 } == true ? document.entries.last?.id : nil) {
                result.append(.completeTurn(entryID: entryID, startedAt: turnSubmittedAt))
            }
            turnEntryStart = nil
            turnSubmittedAt = nil
            turnHasStarted = false
            renderedRuntimeErrorMessage = nil
            // After the turn's footer, so it stays on the reply it timed.
            result += releaseHeldInsertions()
            return result

        case .runtimeError(let tid, let message) where tid == nil || tid == threadId:
            var result = closeStreamingRun()
            runtimeErrorSequence += 1
            renderedRuntimeErrorMessage = message
            result += errorMutations(message: message, provenanceID: tid, suffix: "runtime-error:\(runtimeErrorSequence)")
            return result

        // P5.4: explicit provider-enforced requests are semantic transcript
        // blocks owned here, never a parallel projection inside a tile. Prompt
        // and choices come only from the compiled event/decision vocabulary; a
        // request resolves only on a real resolution event.
        case .requestOpened(let tid, let requestID, let kind) where tid == threadId:
            return openRequestMutations(
                requestID: requestID,
                blockKind: .approval,
                payloadKind: AgentBlockPayload.approval,
                prompt: kind.compiledRequestPrompt,
                choices: ApprovalDecision.compiledChoices
            )

        case .userInputRequested(let tid, let requestID, let questions) where tid == threadId:
            let prompt = questions.map(\.prompt).filter { !$0.isEmpty }.joined(separator: " ")
            return openRequestMutations(
                requestID: requestID,
                blockKind: .question,
                payloadKind: AgentBlockPayload.question,
                prompt: prompt.isEmpty ? "Provider requested input" : prompt,
                choices: []
            )

        case .requestResolved(let tid, let requestID, let decision) where tid == threadId:
            guard let entryID = requestEntries[requestID], let blockID = requestBlocks[requestID] else { return [] }
            let declined = decision == ApprovalDecision.decline.rawValue
                || decision == ApprovalDecision.cancel.rawValue
            return [
                .completeBlock(id: blockID, status: declined ? .cancelled : .completed),
                .finishEntry(id: entryID)
            ]

        case .userInputResolved(let tid, let requestID) where tid == threadId:
            guard let entryID = requestEntries[requestID], let blockID = requestBlocks[requestID] else { return [] }
            return [
                .completeBlock(id: blockID, status: .completed),
                .finishEntry(id: entryID)
            ]

        default:
            return []
        }
    }

    private mutating func openRequestMutations(
        requestID: String,
        blockKind: AgentBlockKind,
        payloadKind: (AgentRequestPayload) -> AgentBlockPayload,
        prompt: String,
        choices: [String]
    ) -> [AgentDocumentMutation] {
        var result = closeStreamingRun()
        guard requestEntries[requestID] == nil else { return result }
        let entryID = makeID(scope: "request", providerID: requestID)
        let blockID = childID(of: entryID, key: "request")
        requestEntries[requestID] = entryID
        requestBlocks[requestID] = blockID
        compatibilityIDs[entryID] = requestID
        result += [
            .beginEntry(id: entryID, role: .system, provenance: .providerItem(provider: "runtime", itemID: requestID)),
            .upsertStructured(entryID: entryID, block: AgentBlock(
                id: blockID,
                kind: blockKind,
                payload: payloadKind(AgentRequestPayload(
                    requestID: requestID,
                    prompt: [.text(prompt)],
                    status: .inProgress,
                    choices: choices
                ))
            ))
        ]
        return result
    }

    /// Finds the transcript entry that carries one explicit provider request, so
    /// a needs-attention affordance can reveal the real block instead of an
    /// orphan label. Nil means the request never reached this projection.
    public func requestEntryID(for requestID: String) -> AgentNodeID? {
        requestEntries[requestID]
    }

    /// TR-06 — records what ARRAY did with a user's press on an open request.
    ///
    /// This is the second input channel to the request block, alongside provider
    /// events, and it is deliberately narrow: it writes `responseState` and
    /// nothing else. It cannot change `status`, so no local action can make a
    /// request look resolved — only `requestResolved`/`userInputResolved` does
    /// that, and it still arrives through `ingest` like every other provider fact.
    ///
    /// Refuses on a request this projection never opened, and on one the provider
    /// has already resolved: a late press against a settled request is a stale
    /// callback, and repainting it "submitting" would reopen, on screen, a
    /// question that is closed.
    ///
    /// Returns false when nothing was written, so a caller can tell a real
    /// dispatch from a no-op instead of assuming.
    @discardableResult
    public mutating func markRequestResponseState(
        requestID: String,
        _ state: AgentRequestResponseState
    ) -> Bool {
        guard let entryID = requestEntries[requestID],
              let blockID = requestBlocks[requestID],
              let block = document.entries
                  .first(where: { $0.id == entryID })?
                  .blocks.first(where: { $0.id == blockID })
        else { return false }

        let payload: AgentRequestPayload
        let rewrap: (AgentRequestPayload) -> AgentBlockPayload
        switch block.payload {
        case .approval(let existing):
            payload = existing
            rewrap = AgentBlockPayload.approval
        case .question(let existing):
            payload = existing
            rewrap = AgentBlockPayload.question
        default:
            return false
        }
        // Provider truth first: a resolved request takes no further local state.
        guard [.pending, .inProgress].contains(payload.status) else { return false }
        guard payload.responseState != state else { return false }

        var next = payload
        next.responseState = state
        apply([.upsertStructured(entryID: entryID, block: AgentBlock(
            id: block.id,
            kind: block.kind,
            payload: rewrap(next),
            children: block.children
        ))])
        return true
    }

    /// What the reducer has touched since a consumer last drained it.
    ///
    /// A renderer coalescing many mutations into one presentation needs to know
    /// which nodes moved, and it has exactly two ways to find out: ask the
    /// reducer, which computed it, or walk the whole document and diff it. The
    /// transcript did the second — `applyCoalesced` full-flattened on every
    /// streaming chunk, which is O(history) per token and measured 93ms per delta
    /// at 10,000 rows. This is the first.
    public struct TouchedNodes: Equatable, Sendable {
        public var ids: Set<AgentNodeID> = []
        /// The reducer's categories, retained across all mutations until drain.
        /// A node may occur in more than one category across different steps.
        public private(set) var inserted: Set<AgentNodeID> = []
        public private(set) var updated: Set<AgentNodeID> = []
        public private(set) var removed: Set<AgentNodeID> = []
        public private(set) var moved: Set<AgentNodeID> = []
        /// Anything that inserted, removed or reordered a node. Callers that
        /// consume only `ids` must use a full walk for structural changes;
        /// `surfacePatch` retains the categories for consumers that can verify
        /// a narrower update.
        public var isStructural: Bool = false

        mutating func formUnion(_ patch: AgentDocumentPatch) {
            inserted.formUnion(patch.inserted)
            updated.formUnion(patch.updated)
            removed.formUnion(patch.removed)
            moved.formUnion(patch.moved)
            ids.formUnion(patch.updated)
            ids.formUnion(patch.inserted)
            ids.formUnion(patch.moved)
            ids.formUnion(patch.removed)
            if !patch.inserted.isEmpty || !patch.removed.isEmpty || !patch.moved.isEmpty {
                isStructural = true
            }
        }

        /// Translate the accumulated reducer steps to the surface's own single
        /// version edge. Insert-then-update remains an insert; update-then-remove
        /// remains a removal. A node both inserted and removed may have existed
        /// on either side (remove/reinsert), so only a full rebuild is safe.
        public func surfacePatch(fromVersion: UInt64) throws -> AgentDocumentPatch? {
            guard inserted.isDisjoint(with: removed) else { return nil }
            let structuralIDs = inserted.union(removed).union(moved)
            guard !isStructural || !structuralIDs.isEmpty else { return nil }
            let netMoved = moved.subtracting(inserted).subtracting(removed)
            let netUpdated = updated.subtracting(inserted).subtracting(removed)
            guard fromVersion < UInt64.max else {
                return try AgentDocumentPatch.empty(fromVersion: fromVersion)
            }
            return try AgentDocumentPatch(
                fromVersion: fromVersion, toVersion: fromVersion + 1,
                inserted: Array(inserted), updated: Array(netUpdated),
                removed: Array(removed), moved: Array(netMoved))
        }
    }

    private var touched = TouchedNodes()

    /// True until the window has been derived once, and after a rebind.
    private var statusNeedsDerivation = true

    /// The event kinds `deriveStatusSignals` reads; every other kind leaves it unchanged.
    private static func feedsStatusSignals(_ event: AgentRuntimeEvent) -> Bool {
        switch event {
        case .sessionStateChanged, .turnStarted, .turnCompleted, .requestOpened, .requestResolved,
             .userInputRequested, .userInputResolved:
            return true
        default:
            return false
        }
    }

    /// Hands over everything touched since the last call and starts a new
    /// accumulation. Draining is destructive on purpose: two consumers cannot
    /// both be told "you have not seen this yet".
    public mutating func drainTouchedNodes() -> TouchedNodes {
        defer { touched = TouchedNodes() }
        return touched
    }

    public mutating func ingest(_ event: AgentRuntimeEvent) {
        events.append(event)
        var changesStatus = statusNeedsDerivation || Self.feedsStatusSignals(event)
        if events.count > Self.eventWindow {
            let overflow = events.count - Self.eventWindow
            changesStatus = changesStatus || events.prefix(overflow).contains(where: Self.feedsStatusSignals)
            events.removeFirst(overflow)
        }
        // `deriveStatusSignals` walks the whole window and reads only the event
        // kinds below. A streamed chunk is none of them, so re-walking 400 events
        // per chunk recomputed the same status (5% of the main thread at 24
        // streaming agents). Recompute when a status event arrives or leaves.
        if changesStatus {
            statusNeedsDerivation = false
            statusDerivationCount += 1
            currentStatus = deriveAgentStatus(
                signals: deriveStatusSignals(from: events, threadId: threadId, engineStatus: .idle)
            )
        }
        for mutation in mutations(for: event) {
            do { record(try reducer.apply(mutation)) }
            catch {
                rejectedMutationCount += 1
                // `mutations(for:)` has already prepared the stream or item
                // state. A duplicate begin against frozen history must not
                // leave that state pointing at the old entry for this or the
                // next event.
                if case let AgentDocumentMutationError.duplicateBegin(entryID) = error,
                   reducer.isFrozenNode(entryID) {
                    if openStream?.entryID == entryID { openStream = nil }
                    compatibilityIDs.removeValue(forKey: entryID)
                    if case let .itemStarted(_, itemID, _, _) = event, itemEntries[itemID] == entryID {
                        itemEntries[itemID] = nil
                        itemBlocks[itemID] = nil
                        activeItemIDs.remove(itemID)
                        statusableItems.remove(itemID)
                    }
                    for requestID in requestEntries.compactMap({ $0.value == entryID ? $0.key : nil }) {
                        requestEntries[requestID] = nil
                        requestBlocks[requestID] = nil
                    }
                    return
                }
                if case AgentDocumentMutationError.frozenEntry = error { return }
            }
        }
    }

    /// Adds a locally submitted prompt without forging a provider event.
    ///
    /// The caller owns `id` (normally from its submission record), so retries
    /// are idempotent and inserting unrelated transcript entries cannot change
    /// prompt identity. A local entry is assembled from several reducer
    /// mutations; each returned patch is therefore one real version step and
    /// must be applied in order by an incremental consumer.
    @discardableResult
    public mutating func appendUserPrompt(
        id: AgentNodeID,
        prompt: AgentPrompt
    ) throws -> [AgentDocumentPatch] {
        guard !document.entries.contains(where: { $0.id == id }), !isHeld(id) else { return [] }

        // Another agent's words, or a host's note about its sessions, arrive by
        // the same route as a prompt. Recognised here for the same reason as a
        // board task below: the live send and every provider's rehydration
        // meet at this seam, so both draw the same card.
        let inbound = AgentMessageEnvelope.classify(prompt.text)
        if case let .hostNote(note) = inbound {
            return try appendNotice(id: id, title: "Side sessions", body: note)
        }
        // Another agent's message never lands inside a reply that is still
        // streaming: it waits for the next block boundary (see `HeldInsertion`).
        if openStream != nil, inbound.isAgentMessage {
            heldInsertions.append(.prompt(id: id, prompt: prompt, receivedAt: wallClockNow()))
            return []
        }
        var patches = try applyReturningPatches(closeStreamingRun())
        // A consumed steer stays inside its runtime turn. A previous local
        // command with no provider turn must not contribute idle time instead.
        if !turnHasStarted || turnEntryStart == nil {
            turnEntryStart = document.entries.count
            turnSubmittedAt = wallClockNow()
        }
        patches += try applyReturningPatches(promptMutations(id: id, prompt: prompt, inbound: inbound, receivedAt: nil))
        return patches
    }

    /// The writes for one prompt entry. Reads no document state, so a held
    /// insertion can be built inside `closeStreamingRun` before the stream's own
    /// closing writes are applied.
    private mutating func promptMutations(
        id: AgentNodeID,
        prompt: AgentPrompt,
        inbound: AgentMessageEnvelope.Inbound,
        receivedAt: Date?
    ) -> [AgentDocumentMutation] {
        compatibilityIDs[id] = id.rawValue
        var mutations: [AgentDocumentMutation] = [
            .beginEntry(id: id, role: .user, provenance: .localPrompt(promptID: id.rawValue))
        ]
        // A board task the user sent: the agent got the whole envelope, the turn
        // shows what the user did — the task, then their own words. Recognised
        // here, the one seam the live send and every provider's rehydration
        // share, so a relaunched transcript reads the same as the live one.
        let boardEnvelope = BoardReferencePromptEnvelope.parse(prompt.text)
        let boardReferences = BoardPromptReference.unique(prompt.boardReferences + (boardEnvelope?.references ?? []))
        let referenceEnvelope = AgentReferencePromptEnvelope.parse(boardEnvelope?.text ?? prompt.text)
        let references = AgentPromptReference.unique(prompt.agentReferences + (referenceEnvelope?.references ?? []))
        var proseText = referenceEnvelope?.text ?? boardEnvelope?.text ?? prompt.text
        let messages: [AgentMessagePayload]
        switch inbound {
        case .agentMessage(let message): messages = [message]
        case .agentMessages(let batch): messages = batch
        default: messages = []
        }
        if !messages.isEmpty {
            for (index, var message) in messages.enumerated() {
                if let receivedAt { message.receivedAt = receivedAt }
                mutations.append(.upsertStructured(entryID: id, block: AgentBlock(
                    id: childID(of: id, key: index == 0 ? "agent-message" : "agent-message-\(index)"),
                    kind: .agentMessage,
                    payload: .agentMessage(message)
                )))
            }
            proseText = ""
        } else if let task = BoardTaskPromptEnvelope.parse(proseText) {
            mutations.append(.upsertStructured(entryID: id, block: AgentBlock(
                id: childID(of: id, key: "task"),
                kind: .taskReference,
                payload: .taskReference(task.transcriptReference)
            )))
            proseText = task.additionalInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !references.isEmpty {
            let labels = references.map { "@\($0.displayName)" }.joined(separator: ", ")
            mutations.append(.upsertStructured(entryID: id, block: AgentBlock(
                id: childID(of: id, key: "agent-mentions"), kind: .paragraph,
                payload: .paragraph([.text("Referenced agents: " + labels)]))))
        }
        if !boardReferences.isEmpty {
            let labels = boardReferences.map { "@\($0.displayName)" }.joined(separator: ", ")
            mutations.append(.upsertStructured(entryID: id, block: AgentBlock(
                id: childID(of: id, key: "board-mentions"), kind: .paragraph,
                payload: .paragraph([.text("Referenced boards: " + labels)]))))
        }
        let hasStructuredBlocks = mutations.count > 1
        // Attachment blocks precede prose so the sent turn preserves the
        // composer's attachment-above-editor hierarchy. Only path-free metadata
        // enters the semantic document; local URLs remain transport capabilities.
        if !prompt.fileReferences.isEmpty {
            let blockID = childID(of: id, key: "file-references")
            mutations.append(.upsertStructured(entryID: id, block: AgentBlock(
                id: blockID,
                kind: .fileReferences,
                payload: .fileReferences(.init(files: prompt.fileReferences.map(\.transcriptMetadata)))
            )))
        }
        if !prompt.imageAttachments.isEmpty {
            let blockID = childID(of: id, key: "images")
            mutations.append(.upsertStructured(entryID: id, block: AgentBlock(
                id: blockID,
                kind: .imageGallery,
                payload: .imageGallery(.init(images: prompt.imageAttachments.map(\.imagePayload)))
            )))
        }
        if !proseText.isEmpty || (!hasStructuredBlocks && prompt.imageAttachments.isEmpty && prompt.fileReferences.isEmpty) {
            let blockID = childID(of: id, key: "prompt")
            mutations.append(.upsertStructured(entryID: id, block: AgentBlock(
                id: blockID, kind: .paragraph, payload: .paragraph([.text(proseText)])
            )))
        }
        mutations.append(.finishEntry(id: id))
        return mutations
    }

    public mutating func appendUserPrompt(
        id: AgentNodeID,
        text: String
    ) throws -> [AgentDocumentPatch] {
        try appendUserPrompt(id: id, prompt: AgentPrompt(text))
    }

    /// Takes back a locally echoed prompt that was never sent (the supervisor
    /// refused it). Only a `.localPrompt` entry can be withdrawn; provider
    /// history is never edited here.
    @discardableResult
    public mutating func withdrawLocalPrompt(id: AgentNodeID) throws -> [AgentDocumentPatch] {
        if isHeld(id) {
            heldInsertions.removeAll { $0.id == id }
            return []
        }
        guard let entry = document.entries.first(where: { $0.id == id }),
              case .localPrompt = entry.provenance else { return [] }
        if let start = turnEntryStart, document.entries.indices.contains(start), document.entries[start].id == id {
            turnEntryStart = nil
            turnSubmittedAt = nil
        }
        compatibilityIDs[id] = nil
        return try applyReturningPatches([.removeEntry(id: id)])
    }

    /// Adds an idempotent Continuum-authored notice. The heading child keeps
    /// the title semantic while the notice payload remains the compatibility
    /// body projected by the temporary card path.
    @discardableResult
    public mutating func appendNotice(
        id: AgentNodeID,
        title: String,
        body: String
    ) throws -> [AgentDocumentPatch] {
        guard !document.entries.contains(where: { $0.id == id }), !isHeld(id) else { return [] }
        if openStream != nil {
            heldInsertions.append(.notice(id: id, title: title, body: body))
            return []
        }
        var patches = try applyReturningPatches(closeStreamingRun())
        patches += try applyReturningPatches(noticeMutations(id: id, title: title, body: body))
        return patches
    }

    private mutating func noticeMutations(id: AgentNodeID, title: String, body: String) -> [AgentDocumentMutation] {
        compatibilityIDs[id] = id.rawValue
        let blockID = childID(of: id, key: "notice")
        let titleID = childID(of: blockID, key: "title")
        return [
            .beginEntry(id: id, role: .system, provenance: .localNotice(reason: id.rawValue)),
            .upsertStructured(entryID: id, block: AgentBlock(
                id: blockID,
                kind: .notice,
                payload: .notice(.init(message: [.text(body)])),
                children: [AgentBlock(
                    id: titleID,
                    kind: .heading,
                    payload: .heading(level: 3, content: [.text(title)])
                )]
            )),
            .finishEntry(id: id)
        ]
    }

    @discardableResult
    public mutating func appendBrowserScreenshot(id: AgentNodeID, metadata: AgentImageAttachmentMetadata) throws -> [AgentDocumentPatch] {
        guard !document.entries.contains(where: { $0.id == id }) else { return [] }
        var patches = try applyReturningPatches(closeStreamingRun())
        compatibilityIDs[id] = id.rawValue
        patches += try applyReturningPatches([
            .beginEntry(id: id, role: .system, provenance: .localNotice(reason: id.rawValue)),
            .upsertStructured(entryID: id, block: AgentBlock(
                id: childID(of: id, key: "image"), kind: .image,
                payload: .image(AgentImagePayload(attachment: metadata, caption: [.text("Browser screenshot")]))
            )),
            .finishEntry(id: id)
        ])
        return patches
    }

    /// Adds an idempotent session boundary (`.plans/79`): the turns that follow
    /// were taken outside this tile — its Terminal face, or the shell the
    /// session was opened from.
    ///
    /// `holdWhileStreaming` places it like a notice: at the next block
    /// boundary of a reply that is still streaming, never inside it. A rename
    /// row uses it; a boundary in front of replayed turns must not wait.
    @discardableResult
    public mutating func appendSessionBoundary(
        id: AgentNodeID,
        text: String,
        symbolName: String?,
        holdWhileStreaming: Bool = false
    ) throws -> [AgentDocumentPatch] {
        guard !document.entries.contains(where: { $0.id == id }), !isHeld(id) else { return [] }
        if holdWhileStreaming, openStream != nil {
            heldInsertions.append(.boundary(id: id, text: text, symbolName: symbolName))
            return []
        }
        var patches = try applyReturningPatches(closeStreamingRun())
        patches += try applyReturningPatches(boundaryMutations(id: id, text: text, symbolName: symbolName))
        return patches
    }

    private mutating func boundaryMutations(id: AgentNodeID, text: String, symbolName: String?) -> [AgentDocumentMutation] {
        compatibilityIDs[id] = id.rawValue
        return [
            .beginEntry(id: id, role: .system, provenance: .localNotice(reason: id.rawValue)),
            .upsertStructured(entryID: id, block: AgentBlock(
                id: childID(of: id, key: "boundary"),
                kind: .sessionBoundary,
                payload: .sessionBoundary(.init(text: text, symbolName: symbolName))
            )),
            .finishEntry(id: id)
        ]
    }

    // Compatibility APIs remain until the card projection is removed.
    public mutating func appendUserPrompt(_ text: String) {
        localSequence += 1
        let entryID = makeID(scope: "local-prompt", providerID: String(localSequence))
        let compatibilityID = "user-\(document.entries.count + 1)"
        do {
            _ = try appendUserPrompt(id: entryID, text: text)
            compatibilityIDs[entryID] = compatibilityID
        } catch {
            rejectedMutationCount += 1
        }
    }

    public mutating func appendNotice(id: String, title: String, text: String) {
        let entryID = makeID(scope: "notice", providerID: id)
        do {
            _ = try appendNotice(id: entryID, title: title, body: text)
            compatibilityIDs[entryID] = id
        } catch {
            rejectedMutationCount += 1
        }
    }

    public mutating func appendSessionBoundary(id: String, text: String, symbolName: String?, holdWhileStreaming: Bool = false) {
        let entryID = makeID(scope: "session-boundary", providerID: id)
        do {
            _ = try appendSessionBoundary(id: entryID, text: text, symbolName: symbolName, holdWhileStreaming: holdWhileStreaming)
            compatibilityIDs[entryID] = id
        } catch {
            rejectedMutationCount += 1
        }
    }

    /// "" unless joining these two would fuse markup.
    ///
    /// Only a WHOLE, well-formed reasoning chunk earns a separator — one that
    /// both opens and closes its own emphasis ("**Clarifying the date**"), or a
    /// heading line. A token stream must never gain one: an assistant stream
    /// legitimately sends a bare `**` to CLOSE a run it opened 5,000 deltas
    /// earlier, and separating there would corrupt the source. The projection
    /// checks stream exactly that case, and caught the first version of this.
    static func separatorBeforeDelta(
        _ delta: String,
        tail: String,
        kind: ContentStreamKind
    ) -> String {
        guard kind == .reasoning, let last = tail.last, !last.isNewline else { return "" }
        let trimmed = delta.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 4 else { return "" }
        let isWholeEmphasis = (trimmed.hasPrefix("**") && trimmed.hasSuffix("**"))
            || (trimmed.hasPrefix("__") && trimmed.hasSuffix("__"))
        let isHeading = trimmed.hasPrefix("#")
        return isWholeEmphasis || isHeading ? "\n\n" : ""
    }

    private mutating func markupMutations(
        turnID: String,
        kind: ContentStreamKind,
        delta: String
    ) -> [AgentDocumentMutation] {
        if openStream?.turnID == turnID, openStream?.kind == kind {
            // `.plans/45` — providers that emit a WHOLE reasoning item per
            // frame (codex, and pi through its codex provider) hand us
            // "**Planning sports updates**" and then "**Clarifying the date**"
            // with no separator, so the buffer joined them into
            // "...Aug 21****Clarifying...": four literal asterisks and one
            // run-together line. A block boundary between two emphasis runs is
            // the honest reading of two separate thoughts.
            // Arguments are eager: the helper's own kind guard cannot prevent
            // buffer.source from joining the entire answer on an assistant token.
            if kind == .reasoning {
                streamingSeparatorSourceReadCount += 1
                openStream!.buffer.append(
                    Self.separatorBeforeDelta(delta, tail: openStream!.buffer.source, kind: kind))
            }
            openStream!.buffer.append(delta)
            openStream!.scheduler.requestParse()
            return scheduledMarkupMutationsForOpenStream()
        }
        var result = closeStreamingRun()
        // A resumed archive can hold an unfinished earlier run with the same
        // provider turn ID. Keep that frozen entry and apply this very delta
        // to a fresh run, rather than dropping it or editing prior history.
        guard let entryID = nextUnfrozenRunID(turnID: turnID, kind: kind.rawValue) else { return result }
        compatibilityIDs[entryID] = "\(kind == .assistant ? "assistant" : "reasoning")-\(document.entries.count + result.beginEntryCount + 1)"
        var buffer = StreamingMarkupBuffer()
        buffer.append(delta)
        openStream = OpenStream(
            turnID: turnID,
            kind: kind,
            entryID: entryID,
            buffer: buffer,
            scheduler: StreamingMarkupParseScheduler(maximumParsesPerSecond: streamingParsesPerSecond)
        )
        openStream!.scheduler.requestParse()
        result += [
            .beginEntry(
                id: entryID,
                role: kind == .assistant ? .assistant : .reasoning,
                provenance: .providerItem(provider: "runtime", itemID: turnID)
            )
        ]
        result += scheduledMarkupMutationsForOpenStream()
        return result
    }

    /// Re-paces the parse of the open stream and of every later one.
    public mutating func setStreamingParseRate(_ rate: Double) {
        guard rate != streamingParsesPerSecond else { return }
        streamingParsesPerSecond = rate
        openStream?.scheduler.setMaximumParsesPerSecond(rate)
    }

    private mutating func scheduledMarkupMutationsForOpenStream() -> [AgentDocumentMutation] {
        guard !defersStreamingMarkupUntilFlush else { return [] }
        let now = monotonicNow()
        guard openStream?.scheduler.shouldParse(now: now) == true else { return [] }
        return parsedMarkupMutationsForOpenStream()
    }

    private mutating func parsedMarkupMutationsForOpenStream() -> [AgentDocumentMutation] {
        guard let stream = openStream else { return [] }
        streamingMarkupParseCount += 1
        let previous = document.entries.first(where: { $0.id == stream.entryID })?.blocks ?? []
        let source = stream.buffer.source
        let parse: AgentMarkupParse
        if incrementalOpenStreamParse {
            if sharesStreamParse,
               let hit = StreamingParseMemo.shared.lookup(thread: threadId, entryID: stream.entryID,
                                                          source: source, previous: previous) {
                openStream!.parseCache = hit.cache
                parse = AgentMarkupParse(blocks: hit.blocks)
                streamingParseMemoHits += 1
                streamingLastParsedBytes = 0
            } else {
                parse = markupParser.parseIncremental(source, entryID: stream.entryID, previous: previous,
                                                      cache: &openStream!.parseCache)
                streamingLastParsedBytes = openStream!.parseCache.lastParsedBytes
                if sharesStreamParse {
                    StreamingParseMemo.shared.store(thread: threadId, entryID: stream.entryID, source: source,
                                                    previous: previous, blocks: parse.blocks,
                                                    cache: openStream!.parseCache)
                }
            }
        } else {
            parse = markupParser.parse(source, entryID: stream.entryID, previous: previous)
            streamingLastParsedBytes = source.utf8.count
        }
        return [.replaceMarkup(entryID: stream.entryID, blocks: parse.blocks)]
    }

    private mutating func archiveRawMarkupSourceForOpenStream() {
        guard let stream = openStream, rawMarkupSourcesByEntryID[stream.entryID] == nil else { return }
        rawMarkupSourcesByEntryID[stream.entryID] = stream.buffer.source
    }

    /// Closes the open run, then places what was held for its boundary.
    /// `releasingHeld: false` leaves that to the caller (turn completion places
    /// held insertions after the turn's own closing writes).
    private mutating func closeStreamingRun(releasingHeld: Bool = true) -> [AgentDocumentMutation] {
        guard openStream != nil else { return [] }
        var result: [AgentDocumentMutation] = []
        if openStream?.scheduler.flush() == true {
            result += parsedMarkupMutationsForOpenStream()
        }
        archiveRawMarkupSourceForOpenStream()
        let entryID = openStream!.entryID
        StreamingParseMemo.shared.discard(thread: threadId)
        openStream = nil
        result.append(.finishEntry(id: entryID))
        if releasingHeld { result += releaseHeldInsertions() }
        return result
    }

    private func isHeld(_ id: AgentNodeID) -> Bool {
        heldInsertions.contains { $0.id == id }
    }

    private mutating func releaseHeldInsertions() -> [AgentDocumentMutation] {
        guard !heldInsertions.isEmpty else { return [] }
        let held = heldInsertions
        heldInsertions = []
        return held.flatMap { insertion -> [AgentDocumentMutation] in
            switch insertion {
            case let .prompt(id, prompt, receivedAt):
                return promptMutations(id: id, prompt: prompt,
                                       inbound: AgentMessageEnvelope.classify(prompt.text), receivedAt: receivedAt)
            case let .notice(id, title, body):
                return noticeMutations(id: id, title: title, body: body)
            case let .boundary(id, text, symbolName):
                return boundaryMutations(id: id, text: text, symbolName: symbolName)
            }
        }
    }

    private mutating func nextRun(in turnID: String) -> Int? {
        let previous = runCountsByTurn[turnID] ?? 0
        guard previous < .max else { return nil }
        let next = previous + 1
        runCountsByTurn[turnID] = next
        return next
    }

    private mutating func nextUnfrozenRunID(turnID: String, kind: String) -> AgentNodeID? {
        // Bound adversarial or corrupted histories; exhaustion is a visible
        // mutation rejection instead of an overflow or an unbounded loop.
        for _ in 0...1_024 {
            guard let run = nextRun(in: turnID) else { rejectedMutationCount += 1; return nil }
            let id = makeID(scope: "turn", providerID: turnID, suffix: "\(kind):\(run)")
            if !reducer.isFrozenNode(id) { return id }
        }
        rejectedMutationCount += 1
        return nil
    }

    /// Whether an item belongs to this launch's accepted projection rather
    /// than a rejected collision with a frozen historical node.
    public func tracksCurrentItem(_ itemID: String) -> Bool {
        guard let entry = itemEntries[itemID] else { return false }
        return !reducer.isFrozenNode(entry)
    }

    public var currentItemEntryIDs: [String: AgentNodeID] { itemEntries }

    private func structuredBlock(id: AgentNodeID, kind: ItemKind, title: String?) -> AgentBlock {
        let label = title ?? kind.rawValue
        // B6.2 — a compaction boundary, carried by `ItemKind.compaction`.
        //
        // It shipped as `.unknown("compaction")` for a day, because an
        // exhaustive switch sat in a file that ticket could not edit. The wire
        // spelling was identical either way, so the named case is a pure
        // clarification — but the old shape made a real kind claim to be one
        // this build had never heard of, which is the opposite of what the
        // lenient decoder exists for.
        //
        // `isCompactionKind` stays because a transcript persisted during that
        // day decodes as `.unknown("compaction")` and must still be recognized.
        if Self.isCompactionKind(kind) {
            let payload = AgentCompactionPayload(decodingTitle: title)
                ?? AgentCompactionPayload(preTokens: nil, postTokens: nil, automaticCompaction: nil)
            return AgentBlock(id: id, kind: .compaction, payload: .compaction(payload))
        }
        switch kind {
        case .plan:
            return AgentBlock(id: id, kind: .plan, payload: .plan(.init(title: title, status: .inProgress)))
        case .fileChange:
            // Runtime `title` is the provider's explicit safe display label.
            // Keep compatibility text, but never derive file names/counts by
            // parsing it; richer provider events can populate those fields.
            return AgentBlock(
                id: id,
                kind: .diff,
                payload: .diff(.init(text: label, summary: title))
            )
        case .error:
            return AgentBlock(id: id, kind: .error, payload: .error(.init(message: label)))
        default:
            return AgentBlock(id: id, kind: .toolCall, payload: .toolCall(.init(
                name: label, summary: nil, arguments: nil, status: .inProgress
            )))
        }
    }

    fileprivate static func isCompactionKind(_ kind: ItemKind) -> Bool {
        if kind == .compaction { return true }
        // The spelling B6.2 shipped for one day, before `.compaction` became a
        // named case. A transcript persisted in that window decodes to this, and
        // dropping it would render those boundaries as an unknown item instead.
        if case .unknown("compaction") = kind { return true }
        return false
    }

    private func role(for kind: ItemKind) -> AgentEntryRole {
        switch kind {
        case .assistantMessage: return .assistant
        case .reasoning: return .reasoning
        default: return .system
        }
    }

    private mutating func errorMutations(message: String, provenanceID: String?, suffix: String) -> [AgentDocumentMutation] {
        let entryID = makeID(scope: "error", providerID: provenanceID ?? threadId, suffix: suffix)
        let blockID = childID(of: entryID, key: "error")
        compatibilityIDs[entryID] = "error-\(document.entries.count + 1)"
        return [
            .beginEntry(id: entryID, role: .system, provenance: .providerItem(provider: "runtime", itemID: provenanceID)),
            .upsertStructured(entryID: entryID, block: AgentBlock(
                id: blockID, kind: .error, payload: .error(.init(message: message))
            )),
            .finishEntry(id: entryID)
        ]
    }

    private func semanticStatus(_ status: ItemStatus) -> AgentItemStatus {
        switch status {
        case .inProgress: return .inProgress
        case .completed: return .completed
        case .failed: return .failed
        case .declined: return .cancelled
        }
    }

    private func makeID(scope: String, providerID: String, suffix: String? = nil) -> AgentNodeID {
        let encoded = Data(providerID.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let bounded = encoded.utf8.count <= 360 ? encoded : stableDigest(providerID)
        let raw = [scope, bounded, suffix].compactMap { $0 }.joined(separator: ":")
        return AgentNodeID(rawValue: raw)!
    }

    private func childID(of entryID: AgentNodeID, key: String) -> AgentNodeID {
        entryID.childID(stableKey: key) ?? AgentNodeID(rawValue: "child:\(stableDigest(entryID.rawValue + key))")!
    }

    private func stableDigest(_ value: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }

    private mutating func apply(_ mutations: [AgentDocumentMutation]) {
        for mutation in mutations {
            do { record(try reducer.apply(mutation)) }
            catch { rejectedMutationCount += 1 }
        }
    }

    private mutating func applyReturningPatches(
        _ mutations: [AgentDocumentMutation]
    ) throws -> [AgentDocumentPatch] {
        var patches: [AgentDocumentPatch] = []
        for mutation in mutations {
            patches.append(record(try reducer.apply(mutation)))
        }
        return patches
    }

    /// Accumulates one reducer patch into the touched set.
    ///
    /// The reducer already knows exactly which nodes each mutation moved; every
    /// consumer of this projection used to throw that away and rediscover it by
    /// walking the whole document. See `TouchedNodes`.
    @discardableResult
    private mutating func record(_ patch: AgentDocumentPatch) -> AgentDocumentPatch {
        touched.formUnion(patch)
        return patch
    }
}

extension AgentTranscriptProjection: AgentTranscriptProjecting {
    public var compatibilityRows: [AgentTranscriptCompatibilityRow] {
        // Request entries are v2 semantic blocks (P5.4). The compatibility card
        // stack has its own approval dock and user-input card UI for the same
        // events, so projecting them here would duplicate the request as an
        // empty legacy card and move blessed legacy baselines.
        let markupSources = compatibilityMarkupSourcesByEntryID
        return document.entries.filter { entry in
            switch entry.blocks.first?.kind {
            case .approval?, .question?: return false
            default: return true
            }
        }.map { entry in
            AgentTranscriptCompatibilityRow(
                id: compatibilityIDs[entry.id] ?? entry.id.rawValue,
                kind: compatibilityKind(entry),
                body: compatibilityBody(entry, markupSources: markupSources),
                status: compatibilityStatus(entry)
            )
        }
    }

    private func compatibilityKind(_ entry: AgentEntry) -> String {
        guard let block = entry.blocks.first else {
            return entry.role == .user ? ManagedTranscriptCardKind.userMessage.rawValue : ManagedTranscriptCardKind.message.rawValue
        }
        switch block.kind {
        case .toolCall, .commandOutput: return ManagedTranscriptCardKind.toolCall.rawValue
        case .plan: return ManagedTranscriptCardKind.plan.rawValue
        case .diff: return ManagedTranscriptCardKind.diff.rawValue
        case .error: return ManagedTranscriptCardKind.error.rawValue
        default: return entry.role == .user ? ManagedTranscriptCardKind.userMessage.rawValue : ManagedTranscriptCardKind.message.rawValue
        }
    }

    private func compatibilityBody(
        _ entry: AgentEntry,
        markupSources: [AgentNodeID: String]
    ) -> String {
        if let rawMarkup = markupSources[entry.id] { return rawMarkup }
        return entry.blocks.map { block in
            switch block.payload {
            case .paragraph(let inlines):
                return plainText(inlines)
            case .notice(let notice):
                return plainText(notice.message)
            case .commandOutput(let output): return output.text
            case .error(let error):
                if case .providerItem(_, let itemID?) = entry.provenance, itemEntries[itemID] == entry.id {
                    return ""
                }
                return error.message
            default: return ""
            }
        }.joined()
    }

    private func compatibilityStatus(_ entry: AgentEntry) -> ItemStatus? {
        guard case .providerItem(_, let itemID?) = entry.provenance else { return nil }
        if itemEntries[itemID] == entry.id {
            if let completed = completedStatuses[itemID] { return completed }
            return .inProgress
        }
        if entry.blocks.first?.kind == .commandOutput { return .inProgress }
        return nil
    }

    private func plainText(_ inlines: [AgentInline]) -> String {
        inlines.map { inline in
            switch inline {
            case .text(let text), .code(let text): return text
            case .emphasis(let children), .strong(let children): return plainText(children)
            case .link(_, _, let children): return plainText(children)
            case .softBreak: return " "
            case .hardBreak: return "\n"
            }
        }.joined()
    }
}

public extension ApprovalKind {
    /// One compiled prompt per request kind; never derived from prose. Shared by
    /// the transcript projection and the supervisor's turn facts so the revealed
    /// block and the needs-action state can never describe different requests.
    var compiledRequestPrompt: String {
        switch self {
        case .commandExecutionApproval: return "Allow the requested command?"
        case .applyPatchApproval: return "Allow the requested patch?"
        case .toolUserInput: return "The provider requested a decision"
        }
    }
}

public extension ApprovalDecision {
    /// The compiled decision vocabulary — the only choices a request surface may
    /// advertise. No transport-free path may resolve one locally.
    static let compiledChoices = [
        ApprovalDecision.accept.rawValue,
        ApprovalDecision.acceptForSession.rawValue,
        ApprovalDecision.decline.rawValue,
        ApprovalDecision.cancel.rawValue,
    ]

    /// What a button for this decision SAYS.
    ///
    /// The wire value stays the rawValue; this is display only. Without it the
    /// compiled vocabulary reached the user verbatim and a real approval offered
    /// a button labelled `acceptForSession` — the renderer's `safeSingleLine`
    /// sanitises newlines but does not translate. The fixture surfaces passed
    /// their own prose ("Approve", "Deny"), so nothing caught it.
    var displayTitle: String {
        switch self {
        case .accept: return "Allow"
        case .acceptForSession: return "Allow for session"
        case .decline: return "Decline"
        case .cancel: return "Cancel"
        }
    }

    /// The title for one advertised choice string.
    ///
    /// A choice Array does not recognise is passed through rather than replaced:
    /// a provider that one day advertises its own vocabulary must not have it
    /// silently relabelled, and an empty string still falls back to "Respond"
    /// rather than rendering a nameless button.
    static func displayTitle(forChoice choice: String) -> String {
        ApprovalDecision(rawValue: choice)?.displayTitle
            ?? safeSingleLineChoice(choice, fallback: "Respond")
    }

    private static func safeSingleLineChoice(_ value: String, fallback: String) -> String {
        let line = value.split(whereSeparator: { $0.isNewline }).first.map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return line.isEmpty ? fallback : line
    }
}

private extension Array where Element == AgentDocumentMutation {
    var beginEntryCount: Int {
        reduce(into: 0) { count, mutation in
            if case .beginEntry = mutation { count += 1 }
        }
    }
}

/// The production transcript's clocks (tool durations, entry stamps): the live
/// values. Only the macOS film build (`-DARRAY_FILM`) can redirect them: the film
/// renders frames slower than real time and substitutes its film clock, so a tool
/// that ran for three seconds of footage does not read "15s".
public enum AgentTranscriptClock {
    private static let replayClockKey = "Array.transcript.replayClock"

    /// Historical writes are synchronous and scoped to the current thread;
    /// another agent's live projection never observes a replay's clock.
    public static func withWallClock<T>(_ timestamp: Date?, _ body: () throws -> T) rethrows -> T {
        let dictionary = Thread.current.threadDictionary
        let prior = dictionary[replayClockKey]
        dictionary[replayClockKey] = timestamp.map { $0 as Any } ?? NSNull()
        defer {
            if let prior { dictionary[replayClockKey] = prior }
            else { dictionary.removeObject(forKey: replayClockKey) }
        }
        return try body()
    }

    public static func entryDate() -> Date? {
        if let replay = Thread.current.threadDictionary[replayClockKey] {
            return replay as? Date
        }
        return wall()
    }

    #if ARRAY_FILM
    nonisolated(unsafe) public static var monotonic: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    nonisolated(unsafe) public static var wall: @Sendable () -> Date = { Date() }
    #else
    @inline(__always) public static func monotonic() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
    @inline(__always) public static func wall() -> Date { Date() }
    #endif
}
