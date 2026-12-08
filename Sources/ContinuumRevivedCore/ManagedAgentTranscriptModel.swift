import ContinuumRevivedAgentContent
import ContinuumRevivedAgentUI
import Foundation

public enum ManagedTranscriptCardKind: String, Codable, Equatable, Sendable {
    case message
    /// What YOU sent. Previously user prompts were faked as assistant content
    /// deltas, so they rendered in a card titled "assistant".
    case userMessage
    case toolCall
    case plan
    case diff
    case error
}

public struct ManagedTranscriptCard: Codable, Equatable, Sendable {
    public var id: String
    public var kind: ManagedTranscriptCardKind
    public var title: String
    public var body: String
    public var itemKind: ItemKind?
    public var status: ItemStatus?

    public init(
        id: String,
        kind: ManagedTranscriptCardKind,
        title: String,
        body: String = "",
        itemKind: ItemKind? = nil,
        status: ItemStatus? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.body = body
        self.itemKind = itemKind
        self.status = status
    }
}

// Ticket: docs/38-tickets/91-agent-tile-ux/P0.5-compatibility-pipeline-harness.md
//
// The migration seam, and nothing more than a seam.
//
// Two transcript projections exist during the 91 program: the card model below,
// and the semantic document P1.x builds in `ContinuumRevivedAgentContent`. Both
// consume the SAME `AgentRuntimeEvent` stream plus the same locally-authored
// echoes (a user prompt and a notice are not provider events — see
// `appendUserPrompt`). So the compatibility harness that replays a fixture must
// be able to drive either one without knowing which it holds; that is this
// protocol's whole job. It deliberately declares no document, block, patch or
// parser type: P0.5 gates the floor, it does not build the new model.
public protocol AgentTranscriptProjecting {
    init(threadId: String)
    mutating func ingest(_ event: AgentRuntimeEvent)
    mutating func appendUserPrompt(_ text: String)
    mutating func appendNotice(id: String, title: String, text: String)
    var currentStatus: AgentStatus { get }
    var activeToolCount: Int { get }
    /// The ordered, view-free description the compatibility floor is stated in.
    var compatibilityRows: [AgentTranscriptCompatibilityRow] { get }
}

/// One row of a transcript projection, reduced to what the migration floor is
/// allowed to depend on: order, identity, visible body, and completion status.
///
/// `kind` is a string key rather than `ManagedTranscriptCardKind` because the
/// document projection's block vocabulary is a different and larger one. The
/// floor pins the keys today's pipeline produces; it does not require the new
/// model to adopt this enum. Temporary by construction — it retires with the
/// compatibility-removal ticket.
public struct AgentTranscriptCompatibilityRow: Equatable, Sendable {
    public var id: String
    public var kind: String
    public var body: String
    public var status: ItemStatus?

    public init(id: String, kind: String, body: String, status: ItemStatus? = nil) {
        self.id = id
        self.kind = kind
        self.body = body
        self.status = status
    }
}

public struct ManagedAgentTranscriptModel: Equatable, Sendable {
    public var threadId: String { semanticProjection.threadId }
    public var document: AgentDocument { semanticProjection.document }
    public var cards: [ManagedTranscriptCard] {
        ManagedTranscriptCardProjection.project(
            document,
            itemKindsByItemID: legacyItemKindsByItemID,
            itemStatusesByItemID: legacyItemStatusesByItemID,
            currentItemEntries: semanticProjection.currentItemEntryIDs,
            rawMarkupSourcesByEntryID: semanticProjection.compatibilityMarkupSourcesByEntryID
        )
    }
    public var currentStatus: AgentStatus { semanticProjection.currentStatus }
    /// See `AgentTranscriptProjection.TouchedNodes`. Forwarded so a renderer can
    /// take the reducer's own answer instead of rediscovering it by walking the
    /// whole document on every streaming chunk.
    public mutating func drainTouchedNodes() -> AgentTranscriptProjection.TouchedNodes {
        semanticProjection.drainTouchedNodes()
    }
    public var events: [AgentRuntimeEvent] { semanticProjection.events }
    /// The raw markup source of the LAST assistant entry — what a spawned
    /// child's terminal `SpawnResultFile` carries back to the parent's model as
    /// `finalText`. Source text rather than a re-serialization of blocks, so
    /// the parent's model reads exactly what the child's model wrote; nil when
    /// the child produced no assistant message at all.
    public var finalAssistantText: String? {
        guard let entry = document.entries.last(where: { $0.role == .assistant }) else { return nil }
        return semanticProjection.compatibilityMarkupSourcesByEntryID[entry.id]
    }
    public var activeToolCount: Int { semanticProjection.activeToolCount }
    /// A rejected reducer mutation means the projection may no longer be a
    /// faithful continuation of the document it resumed from.
    public var rejectedMutationCount: Int { semanticProjection.rejectedMutationCount }
    public var streamingMarkupParseCount: Int { semanticProjection.streamingMarkupParseCount }
    /// See `AgentTranscriptProjection.streamingParsesPerSecond`. Takes effect at the
    /// next stream; `rebound(to:)` restores the view rate.
    public var streamingParsesPerSecond: Double {
        get { semanticProjection.streamingParsesPerSecond }
        set { semanticProjection.streamingParsesPerSecond = newValue }
    }
    /// Forwarded deferral flag for archival projections that only parse on flush/close.
    public var defersStreamingMarkupUntilFlush: Bool {
        get { semanticProjection.defersStreamingMarkupUntilFlush }
        set { semanticProjection.defersStreamingMarkupUntilFlush = newValue }
    }
    public mutating func setStreamingParseRate(_ rate: Double) { semanticProjection.setStreamingParseRate(rate) }
    public var nextStreamingMarkupParseDeadline: TimeInterval? { semanticProjection.nextStreamingMarkupParseDeadline }

    /// A complete value snapshot for a newly-created view of this agent. This is
    /// intentionally not reconstruction from `events`: both event rings are bounded,
    /// while the semantic document and open streaming buffer are the durable truth.
    public func rebound(to threadId: String) -> ManagedAgentTranscriptModel {
        var copy = self
        copy.semanticProjection = semanticProjection.rebound(to: threadId)
        // The copy feeds a view, which parses at the view rate whatever the source did.
        copy.semanticProjection.streamingParsesPerSecond = AgentTranscriptProjection(threadId: threadId).streamingParsesPerSecond
        return copy
    }

    /// The semantic projection is the only mutable transcript owner. Legacy
    /// cards are rebuilt on read from its document; there is no second array to
    /// update, reconcile, or accidentally leave stale.
    private var semanticProjection: AgentTranscriptProjection
    /// Temporary compatibility metadata for a distinction the P1 semantic
    /// tool-call payload does not encode. This is not a second transcript:
    /// identity, order, title, body, and lifecycle remain document-derived.
    private var legacyItemKindsByItemID: [String: ItemKind] = [:]
    /// Diff and error payloads cannot represent completion status in the P1
    /// semantic schema. Retain that temporary legacy display metadata beside
    /// item kind while the card renderer remains live; transcript content and
    /// lifecycle are still owned exclusively by the document.
    private var legacyItemStatusesByItemID: [String: ItemStatus] = [:]
    private var hasSeenTurnStart = false

    public init(threadId: String) {
        semanticProjection = AgentTranscriptProjection(threadId: threadId)
    }

    /// Offline performance fixture only: old semantic history is preserved, but
    /// live transport state and the old stream's parser buffer are unavailable.
    public init(qaRestoring document: AgentDocument, threadId: String) {
        semanticProjection = AgentTranscriptProjection(qaRestoring: document, threadId: threadId)
    }

    /// `wallClockNow` defaults to a REAL clock, unlike the projection's
    /// injected-clock init.
    ///
    /// `.plans/45` — the tile called that init and inherited its `{ nil }`
    /// default, so every entry in a LIVE transcript had no `createdAt`: no
    /// "Thought for Ns", and the hover-revealed send time never appeared on
    /// anything the user had actually done. Checks that need byte-identical
    /// documents keep passing `{ nil }` explicitly.
    public init(
        threadId: String,
        monotonicNow: @escaping @Sendable () -> TimeInterval,
        wallClockNow: @escaping @Sendable () -> Date? = { AgentTranscriptClock.entryDate() }
    ) {
        semanticProjection = AgentTranscriptProjection(
            threadId: threadId, monotonicNow: monotonicNow, wallClockNow: wallClockNow)
    }

    /// A settled transcript resumed from its saved document (see
    /// `AgentTranscriptProjection.init(threadId:resuming:status:finalAssistantSource:)`).
    public init(threadId: String, resuming document: AgentDocument, status: AgentStatus, finalAssistantSource: String?) {
        semanticProjection = AgentTranscriptProjection(
            threadId: threadId, resuming: document, status: status, finalAssistantSource: finalAssistantSource)
        hasSeenTurnStart = true
    }

    public mutating func ingest(_ event: AgentRuntimeEvent) {
        let rejectedBefore = semanticProjection.rejectedMutationCount
        let wasTracked: Bool
        if case let .itemStarted(_, itemID, _, _) = event {
            wasTracked = semanticProjection.tracksCurrentItem(itemID)
        } else { wasTracked = false }
        if case .turnStarted(let tid, _) = event, tid == threadId {
            hasSeenTurnStart = true
        }
        // The legacy bootstrap path emitted adjacent assistant deltas with
        // synthetic, differing turn IDs before the first real turnStarted.
        // Normalize only that historical prefix so it remains one semantic
        // entry/card; real provider turns retain their provider identity.
        if !hasSeenTurnStart,
           case .contentDelta(let tid, _, let streamKind, let delta) = event,
           tid == threadId {
            semanticProjection.ingest(.contentDelta(
                threadId: tid,
                turnId: "compatibility-bootstrap",
                streamKind: streamKind,
                delta: delta
            ))
        } else {
            semanticProjection.ingest(event)
        }
        // Legacy card metadata is keyed by provider item ID. Apply it only
        // after this launch has accepted that item; a reused frozen ID must
        // not change the kind or status of a historical card.
        switch event {
        case .itemStarted(let tid, let itemID, let kind, _)
            where tid == threadId && !wasTracked && semanticProjection.rejectedMutationCount == rejectedBefore
                && semanticProjection.tracksCurrentItem(itemID):
            legacyItemKindsByItemID[itemID] = kind
            legacyItemStatusesByItemID[itemID] = .inProgress
        case .itemCompleted(let tid, let itemID, let kind, let status)
            where tid == threadId && semanticProjection.rejectedMutationCount == rejectedBefore
                && semanticProjection.tracksCurrentItem(itemID):
            legacyItemKindsByItemID[itemID] = kind
            legacyItemStatusesByItemID[itemID] = status
        default:
            break
        }
    }

    public mutating func appendUserPrompt(_ text: String) {
        semanticProjection.appendUserPrompt(text)
    }

    /// Echoes one accepted semantic prompt, including images, through the same
    /// projection used by provider history. The caller owns idempotence; this
    /// overload keeps local prompt/image blocks together rather than exposing
    /// transport paths to the transcript model.
    public mutating func appendUserPrompt(id: AgentNodeID, prompt: AgentPrompt) {
        do { _ = try semanticProjection.appendUserPrompt(id: id, prompt: prompt) }
        catch { /* fail closed; provider events remain authoritative */ }
    }

    /// A provider log contains the context Array added when it sent the
    /// prompt. Recover its rename divider before replaying the original text.
    public mutating func appendRehydratedUserPrompt(_ text: String, id: AgentNodeID? = nil) {
        let titleChange = AgentMessageEnvelope.restoredTitleChange(in: text)
        if let titleChange {
            let rowID = "restored-title-change-\(id?.rawValue ?? UUID().uuidString)"
            appendSessionBoundary(id: rowID, text: titleChange.row, symbolName: "pencil", holdWhileStreaming: true)
        }
        let promptText = titleChange?.prompt ?? text
        if let id {
            appendUserPrompt(id: id, prompt: AgentPrompt(promptText))
        } else {
            appendUserPrompt(promptText)
        }
    }

    /// Canonical persistence must observe a failed prompt mutation rather than
    /// silently saving a document that omitted the accepted prompt.
    public mutating func appendUserPromptChecked(id: AgentNodeID, prompt: AgentPrompt) throws {
        _ = try semanticProjection.appendUserPrompt(id: id, prompt: prompt)
    }

    public mutating func appendNotice(id: String, title: String, text: String) {
        semanticProjection.appendNotice(id: id, title: title, text: text)
    }

    public mutating func appendBrowserScreenshot(id: String, metadata: AgentImageAttachmentMetadata) throws {
        guard let nodeID = AgentNodeID(rawValue: id) else { throw AgentComposerAttachmentStoreError.storageReadFailed("invalid transcript identifier") }
        _ = try semanticProjection.appendBrowserScreenshot(id: nodeID, metadata: metadata)
    }

    /// "In Terminal · 2 turns" (`.plans/79`): what follows was taken outside
    /// this tile.
    public mutating func appendSessionBoundary(id: String, text: String, symbolName: String?, holdWhileStreaming: Bool = false) {
        semanticProjection.appendSessionBoundary(id: id, text: text, symbolName: symbolName, holdWhileStreaming: holdWhileStreaming)
    }

    /// Removes an optimistic prompt the supervisor refused; see
    /// `AgentTranscriptProjection.withdrawLocalPrompt`.
    public mutating func withdrawLocalPrompt(id: AgentNodeID) {
        do { _ = try semanticProjection.withdrawLocalPrompt(id: id) }
        catch { /* fail closed: an unsent bubble is still followed by its notice */ }
    }

    /// TR-06 — forwards the LOCAL delivery state of a response to an open
    /// request. The projection owns the document; this is a pass-through for the
    /// same reason `appendNotice` is one, and it returns the projection's own
    /// answer so a caller can tell a real write from a refused no-op.
    @discardableResult
    public mutating func markRequestResponseState(
        requestID: String,
        _ state: AgentRequestResponseState
    ) -> Bool {
        semanticProjection.markRequestResponseState(requestID: requestID, state)
    }

    @discardableResult
    public mutating func flushPendingStreamingMarkupIfDue() -> Bool {
        semanticProjection.flushPendingStreamingMarkupIfDue()
    }

    @discardableResult
    public mutating func flushPendingStreamingMarkup() -> Bool {
        semanticProjection.flushPendingStreamingMarkup()
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.threadId == rhs.threadId
            && lhs.document == rhs.document
            && lhs.currentStatus == rhs.currentStatus
            && lhs.events == rhs.events
            && lhs.activeToolCount == rhs.activeToolCount
            && lhs.semanticProjection.compatibilityMarkupSourcesByEntryID == rhs.semanticProjection.compatibilityMarkupSourcesByEntryID
            && lhs.cards == rhs.cards
            && lhs.compatibilityRows == rhs.compatibilityRows
            && lhs.legacyItemKindsByItemID == rhs.legacyItemKindsByItemID
            && lhs.legacyItemStatusesByItemID == rhs.legacyItemStatusesByItemID
            && lhs.hasSeenTurnStart == rhs.hasSeenTurnStart
    }
}

extension ManagedAgentTranscriptModel: AgentTranscriptProjecting {
    public var compatibilityRows: [AgentTranscriptCompatibilityRow] {
        cards.map {
            AgentTranscriptCompatibilityRow(
                id: $0.id,
                kind: $0.kind.rawValue,
                body: $0.body,
                status: $0.status
            )
        }
    }
}
