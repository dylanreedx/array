import ContinuumRevivedAgentContent
import Darwin
import Foundation

/// One host-local image attachment retained by an unfinished composer draft.
/// The id is opaque and resolves only through `AgentComposerAttachmentStore`;
/// no local path or provider-specific payload is persisted here.
public struct AgentComposerDraftImageAttachment: Codable, Equatable, Sendable {
    public var metadata: AgentImageAttachmentMetadata

    public init(metadata: AgentImageAttachmentMetadata) {
        self.metadata = metadata
    }

    public var attachmentID: AgentImageAttachmentID { metadata.id }
}

/// One referenced file retained by an unfinished composer draft. Unlike an
/// image attachment (an opaque id resolved through the managed store), a
/// reference carries no bytes and no store identity — its path IS the payload.
/// Persisting the path here is host-local only: composer drafts live outside
/// `AgentRecord` and every sync model, so no path ever reaches CloudKit.
public struct AgentComposerDraftFileReference: Codable, Equatable, Sendable {
    public var displayName: String
    public var contentType: String
    public var path: String

    public init(displayName: String, contentType: String, path: String) {
        self.displayName = displayName
        self.contentType = contentType
        self.path = path
    }
}

/// Host-local composer state. Prompt text deliberately lives outside
/// `AgentRecord` and every sync model.
public struct AgentComposerDraft: Codable, Equatable, Sendable {
    public var text: String
    public var selection: Range<Int>
    public var updatedAt: Date
    public var imageAttachments: [AgentComposerDraftImageAttachment]
    public var taskContext: BoardTaskContext?
    public var fileReferences: [AgentComposerDraftFileReference]
    public var agentReferences: [AgentPromptReference]
    public var boardReferences: [BoardPromptReference]

    public init(
        text: String,
        selection: Range<Int>,
        updatedAt: Date,
        imageAttachments: [AgentComposerDraftImageAttachment] = [],
        fileReferences: [AgentComposerDraftFileReference] = [],
        agentReferences: [AgentPromptReference] = [], boardReferences: [BoardPromptReference] = [],
        taskContext: BoardTaskContext? = nil
    ) {
        self.text = text
        self.selection = selection
        self.updatedAt = updatedAt
        self.imageAttachments = imageAttachments
        self.fileReferences = fileReferences
        self.agentReferences = AgentPromptReference.unique(agentReferences)
        self.boardReferences = BoardPromptReference.unique(boardReferences)
        self.taskContext = taskContext
    }

    private enum CodingKeys: String, CodingKey {
        case text, selection, updatedAt, imageAttachments, fileReferences, agentReferences, boardReferences, taskContext
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        taskContext = try values.decodeIfPresent(BoardTaskContext.self, forKey: .taskContext)
        text = try values.decode(String.self, forKey: .text)
        selection = try values.decode(Range<Int>.self, forKey: .selection)
        updatedAt = try values.decode(Date.self, forKey: .updatedAt)
        imageAttachments = try values.decodeIfPresent([AgentComposerDraftImageAttachment].self, forKey: .imageAttachments) ?? []
        fileReferences = try values.decodeIfPresent([AgentComposerDraftFileReference].self, forKey: .fileReferences) ?? []
        agentReferences = try values.decodeIfPresent([AgentPromptReference].self, forKey: .agentReferences) ?? []
        boardReferences = try values.decodeIfPresent([BoardPromptReference].self, forKey: .boardReferences) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(taskContext, forKey: .taskContext)
        if !agentReferences.isEmpty { try values.encode(agentReferences, forKey: .agentReferences) }
        if !boardReferences.isEmpty { try values.encode(boardReferences, forKey: .boardReferences) }
        try values.encode(text, forKey: .text)
        try values.encode(selection, forKey: .selection)
        try values.encode(updatedAt, forKey: .updatedAt)
        if !imageAttachments.isEmpty {
            try values.encode(imageAttachments, forKey: .imageAttachments)
        }
        if !fileReferences.isEmpty {
            try values.encode(fileReferences, forKey: .fileReferences)
        }
    }
}

public struct AgentComposerDraftStoreLayout: Sendable {
    public let applicationSupportDirectory: URL

    public init(applicationSupportDirectory: URL) {
        self.applicationSupportDirectory = applicationSupportDirectory
    }

    public var draftsDirectory: URL {
        applicationSupportDirectory.appendingPathComponent("agent-composer-drafts", isDirectory: true)
    }

    public var backupsDirectory: URL {
        draftsDirectory.appendingPathComponent("backups", isDirectory: true)
    }

    public var submissionRecoveryDirectory: URL {
        draftsDirectory.appendingPathComponent("submission-recovery", isDirectory: true)
    }

    /// B4: Array-owned follow-up queue for a turn already in flight. Kept
    /// alongside submission recovery rather than inside it — a queued message
    /// has not been submitted at all, it is waiting for `turnCompleted`.
    public var queuedMessagesDirectory: URL {
        draftsDirectory.appendingPathComponent("queued-messages", isDirectory: true)
    }

    public func draftFile(for agentID: AgentID) -> URL {
        draftsDirectory.appendingPathComponent("\(agentID.rawValue.uuidString).json", isDirectory: false)
    }

    public func submissionRecoveryFile(for agentID: AgentID) -> URL {
        submissionRecoveryDirectory.appendingPathComponent("\(agentID.rawValue.uuidString).json", isDirectory: false)
    }

    public func queuedMessagesFile(for agentID: AgentID) -> URL {
        queuedMessagesDirectory.appendingPathComponent("\(agentID.rawValue.uuidString).json", isDirectory: false)
    }
}

/// One message held by Array while a turn is in flight, waiting for
/// `turnCompleted` rather than being written into the harness's own queue.
///
/// B4: neither claude nor pi exposes a cancel-the-queue verb — claude reports
/// `still_queued` with no cancel, and pi's rpc surface has `abort`,
/// `abort_bash`, `abort_retry` and no `cancel_follow_up`. Write-ahead into the
/// CLI's own queue would make "cancel what I queued" unimplementable on every
/// harness Array ships, so the harness never holds more than one pending
/// message; Array holds the rest here, and cancelling one is an ordinary
/// delete of a record Array itself owns.
public struct AgentComposerQueuedMessage: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var text: String
    public var imageAttachments: [AgentComposerDraftImageAttachment]
    public var fileReferences: [AgentComposerDraftFileReference]
    public var agentReferences: [AgentPromptReference]
    public var boardReferences: [BoardPromptReference]
    public var queuedAt: Date
    /// T5 — a HELD steer rather than a queued follow-up. Held steers sit at the
    /// front of the queue, oldest first, until the running turn reaches a tool
    /// boundary and the supervisor hands them to the provider; a turn that ends
    /// first runs them next, ahead of every follow-up, by ordinary draining.
    public var isSteer: Bool
    /// Host custody remains in this same durable queue while the provider is
    /// deciding application. A fresh store exposes an unfinished handoff as
    /// uncertain held work; it must never auto-replay it after relaunch.
    public var steerInFlight: Bool = false
    public var steerUncertain: Bool = false
    public var helperCompletion: Bool = false
    /// A helper's progress or late-output note: never a turn of its own. It
    /// rides along with the next helper delivery or joins a running turn.
    public var helperNote: Bool = false
    public var agentMessageHops: Int?
    public var agentMessageContext: AgentMessageQueueContext?
    /// Set when the queue could not deliver this message (an image it holds is
    /// gone). It stays queued with its text so the person can Edit or retry.
    public var deliveryFailure: String?
    /// Set while the drain or Send Now is delivering this message: it stays in
    /// the durable queue, hidden, until the provider starts the turn. One id
    /// per attempt, also written into that attempt's transcript prompt, so a
    /// launch can tell whether an unfinished send got that far.
    public var sendingAttempt: UUID?

    public init(
        id: UUID = UUID(),
        text: String,
        imageAttachments: [AgentComposerDraftImageAttachment] = [],
        fileReferences: [AgentComposerDraftFileReference] = [],
        agentReferences: [AgentPromptReference] = [], boardReferences: [BoardPromptReference] = [],
        queuedAt: Date,
        isSteer: Bool = false,
        agentMessageHops: Int? = nil,
        agentMessageContext: AgentMessageQueueContext? = nil
    ) {
        self.id = id
        self.text = text
        self.imageAttachments = imageAttachments
        self.fileReferences = fileReferences
        self.agentReferences = AgentPromptReference.unique(agentReferences)
        self.boardReferences = BoardPromptReference.unique(boardReferences)
        self.queuedAt = queuedAt
        self.isSteer = isSteer
        self.agentMessageHops = agentMessageHops
        self.agentMessageContext = agentMessageContext
    }

    private enum CodingKeys: String, CodingKey {
        case id, text, imageAttachments, fileReferences, agentReferences, boardReferences, queuedAt, isSteer, agentMessageHops, agentMessageContext, deliveryFailure, sendingAttempt, steerInFlight, steerUncertain, helperCompletion, helperNote
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        text = try values.decode(String.self, forKey: .text)
        imageAttachments = try values.decode([AgentComposerDraftImageAttachment].self, forKey: .imageAttachments)
        fileReferences = try values.decode([AgentComposerDraftFileReference].self, forKey: .fileReferences)
        agentReferences = try values.decodeIfPresent([AgentPromptReference].self, forKey: .agentReferences) ?? []
        boardReferences = try values.decodeIfPresent([BoardPromptReference].self, forKey: .boardReferences) ?? []
        queuedAt = try values.decode(Date.self, forKey: .queuedAt)
        agentMessageHops = try values.decodeIfPresent(Int.self, forKey: .agentMessageHops)
        agentMessageContext = try values.decodeIfPresent(AgentMessageQueueContext.self, forKey: .agentMessageContext)
        isSteer = try values.decodeIfPresent(Bool.self, forKey: .isSteer) ?? false
        steerInFlight = try values.decodeIfPresent(Bool.self, forKey: .steerInFlight) ?? false
        steerUncertain = try values.decodeIfPresent(Bool.self, forKey: .steerUncertain) ?? false
        helperCompletion = try values.decodeIfPresent(Bool.self, forKey: .helperCompletion) ?? false
        helperNote = try values.decodeIfPresent(Bool.self, forKey: .helperNote) ?? false
        deliveryFailure = try values.decodeIfPresent(String.self, forKey: .deliveryFailure)
        sendingAttempt = try values.decodeIfPresent(UUID.self, forKey: .sendingAttempt)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        if !agentReferences.isEmpty { try values.encode(agentReferences, forKey: .agentReferences) }
        if !boardReferences.isEmpty { try values.encode(boardReferences, forKey: .boardReferences) }
        try values.encode(text, forKey: .text)
        try values.encode(imageAttachments, forKey: .imageAttachments)
        try values.encode(fileReferences, forKey: .fileReferences)
        try values.encode(queuedAt, forKey: .queuedAt)
        try values.encodeIfPresent(agentMessageHops, forKey: .agentMessageHops)
        try values.encodeIfPresent(agentMessageContext, forKey: .agentMessageContext)
        if isSteer { try values.encode(isSteer, forKey: .isSteer) }
        if steerInFlight { try values.encode(true, forKey: .steerInFlight) }
        if steerUncertain { try values.encode(true, forKey: .steerUncertain) }
        if helperCompletion { try values.encode(true, forKey: .helperCompletion) }
        if helperNote { try values.encode(true, forKey: .helperNote) }
        try values.encodeIfPresent(deliveryFailure, forKey: .deliveryFailure)
        try values.encodeIfPresent(sendingAttempt, forKey: .sendingAttempt)
    }
}

public struct AgentComposerQueuedCompaction: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var operationID: UUID
    public var focus: String?
    public var queuedAt: Date

    public init(
        id: UUID = UUID(),
        operationID: UUID = UUID(),
        focus: String? = nil,
        queuedAt: Date
    ) {
        self.id = id
        self.operationID = operationID
        self.focus = focus
        self.queuedAt = queuedAt
    }
}

public enum AgentComposerQueuedWorkItem: Codable, Equatable, Sendable, Identifiable {
    case prompt(AgentComposerQueuedMessage)
    case compaction(AgentComposerQueuedCompaction)

    public var id: UUID {
        switch self {
        case .prompt(let value): value.id
        case .compaction(let value): value.id
        }
    }

    private enum CodingKeys: String, CodingKey { case type, prompt, compaction }
    private enum Kind: String, Codable { case prompt, compaction }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .type) {
        case .prompt: self = .prompt(try container.decode(AgentComposerQueuedMessage.self, forKey: .prompt))
        case .compaction: self = .compaction(try container.decode(AgentComposerQueuedCompaction.self, forKey: .compaction))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .prompt(let value):
            try container.encode(Kind.prompt, forKey: .type)
            try container.encode(value, forKey: .prompt)
        case .compaction(let value):
            try container.encode(Kind.compaction, forKey: .type)
            try container.encode(value, forKey: .compaction)
        }
    }
}

public enum AgentComposerSubmissionState: String, Codable, Sendable {
    case pending
    case confirming
    case confirmed
}

/// Read-only lifecycle information for a submission recovery journal. The
/// `active` bit is process-local: it distinguishes a journal still owned by a
/// live submission from one left behind by a failed/relaunched submission.
public enum AgentComposerSubmissionRecoveryState: Equatable, Sendable {
    case absent
    case pending(active: Bool)
    case confirming(active: Bool)
    case confirmed
}

public enum AgentComposerDraftStoreError: Error, Equatable, CustomStringConvertible {
    case storageReadFailed(String)

    /// Recovery diagnostics are deliberately bounded and path-free. The detail
    /// is retained only as an opaque local category, never as a filesystem URL.
    public var description: String {
        switch self {
        case .storageReadFailed:
            return "composer recovery storage read failed"
        }
    }
}

public struct AgentComposerSubmissionLease: Equatable, Sendable {
    public let agentID: AgentID
    fileprivate let token: UUID

    fileprivate init(agentID: AgentID, token: UUID) {
        self.agentID = agentID
        self.token = token
    }
}

public struct AgentComposerSubmissionSnapshot: Codable, Equatable, Sendable {
    public var draft: AgentComposerDraft
    public var submittedAt: Date
    public var state: AgentComposerSubmissionState
    fileprivate var leaseToken: UUID?

    public init(
        draft: AgentComposerDraft,
        submittedAt: Date,
        state: AgentComposerSubmissionState = .pending
    ) {
        self.draft = draft
        self.submittedAt = submittedAt
        self.state = state
        self.leaseToken = nil
    }

    fileprivate init(
        draft: AgentComposerDraft,
        submittedAt: Date,
        state: AgentComposerSubmissionState = .pending,
        leaseToken: UUID
    ) {
        self.draft = draft
        self.submittedAt = submittedAt
        self.state = state
        self.leaseToken = leaseToken
    }

    private enum CodingKeys: String, CodingKey {
        case draft, submittedAt, state, leaseToken
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        draft = try values.decode(AgentComposerDraft.self, forKey: .draft)
        submittedAt = try values.decode(Date.self, forKey: .submittedAt)
        state = try values.decodeIfPresent(AgentComposerSubmissionState.self, forKey: .state) ?? .pending
        leaseToken = try values.decodeIfPresent(UUID.self, forKey: .leaseToken)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(draft, forKey: .draft)
        try values.encode(submittedAt, forKey: .submittedAt)
        try values.encode(state, forKey: .state)
        try values.encodeIfPresent(leaseToken, forKey: .leaseToken)
    }
}

/// Debounced, per-agent local persistence for sensitive unfinished prompts.
///
/// The actor keeps the newest edit in memory immediately and performs at most
/// one AtomicWriter write per agent per debounce window. `flush` is exposed for
/// orderly shutdown and deterministic checks; normal editing must use `save`.
public actor AgentComposerDraftStore {
    nonisolated public let layout: AgentComposerDraftStoreLayout

    private let writer: AtomicWriter
    private let debounceNanoseconds: UInt64
    /// Zero in production. Checks may inject a bounded delay to force a
    /// rebind between recovery I/O and its main-actor apply.
    private let submissionRecoveryDelayNanoseconds: UInt64
    private let attachmentStore: AgentComposerAttachmentStore?
    private let clock: any Clock
    private let warn: @Sendable (String) -> Void
    private let writeSubmissionSnapshotFile: @Sendable (AgentComposerSubmissionSnapshot, URL) throws -> Void
    private let removeItem: @Sendable (URL) throws -> Void
    private var pending: [AgentID: AgentComposerDraft] = [:]
    private var scheduledWrites: [AgentID: Task<Void, Never>] = [:]
    /// Highest edit timestamp accepted for each agent. UI callbacks enqueue
    /// independent tasks, so actor arrival order is not edit order.
    private var newestSeen: [AgentID: Date] = [:]
    /// Prevents an already-enqueued UI save task from resurrecting a draft after
    /// its later accepted-send task reaches the actor first.
    private var clearedThrough: [AgentID: Date] = [:]
    /// A journal is not recoverable merely because it is present. This
    /// process-local marker remains set while the runner may still complete;
    /// a relaunch has no live submission and therefore treats the journal as
    /// recoverable.
    private var activeSubmissionAgents: Set<AgentID> = []
    /// A lease token prevents a stale cancelled task from relinquishing a
    /// newer submission for the same agent after a rapid rebind.
    private var submissionOwnership: [AgentID: UUID] = [:]
    /// A released pre-sink lease remains reserved until its exact owner either
    /// restores or confirms it. This closes the gap between relinquish and the
    /// follow-up recovery call: an unowned subscriber cannot consume the journal.
    private var relinquishedSubmissionOwnership: [AgentID: UUID] = [:]
    /// B4: in-memory cache of each agent's durable follow-up queue, loaded
    /// lazily from `queuedMessagesFile`. Absent for an agent that has never
    /// queued anything.
    private var queues: [AgentID: [AgentComposerQueuedWorkItem]] = [:]

    public init(
        applicationSupportDirectory: URL? = nil,
        debounceInterval: TimeInterval = 0.5,
        attachmentStore: AgentComposerAttachmentStore? = nil,
        submissionRecoveryDelayNanoseconds: UInt64 = 0,
        clock: any Clock = SystemClock(),
        warn: @escaping @Sendable (String) -> Void = { fputs($0 + "\n", stderr) },
        submissionSnapshotWriter: (@Sendable (AgentComposerSubmissionSnapshot, URL) throws -> Void)? = nil,
        removeItem: (@Sendable (URL) throws -> Void)? = nil
    ) {
        let root = applicationSupportDirectory
            ?? AgentStore.resolveApplicationSupportDirectory(smokeTest: false)
            ?? RegistryStore.defaultApplicationSupportDirectory()
        let layout = AgentComposerDraftStoreLayout(applicationSupportDirectory: root)
        self.layout = layout
        // Do not supply a backup directory at all. AtomicWriter creates a backup
        // before pruning, so retention zero alone can still leave prompt text if
        // pruning fails. Temp-file + fsync + rename durability does not need backups.
        self.writer = AtomicWriter(backupsDirectory: nil, retainedBackups: 0)
        self.debounceNanoseconds = UInt64(max(0, debounceInterval) * 1_000_000_000)
        self.submissionRecoveryDelayNanoseconds = submissionRecoveryDelayNanoseconds
        self.attachmentStore = attachmentStore
        self.clock = clock
        self.warn = warn
        self.writeSubmissionSnapshotFile = submissionSnapshotWriter ?? { snapshot, file in
            try AtomicWriter(backupsDirectory: nil, retainedBackups: 0).write(snapshot, to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        self.removeItem = removeItem ?? { try FileManager.default.removeItem(at: $0) }
    }

    public func save(_ draft: AgentComposerDraft, for agentID: AgentID) {
        // Once a submission lease owns the agent, edits from another live
        // composer are not a second draft: they are stale input racing the
        // accepted handoff. Keep them out of the shared ordinary-draft slot;
        // the lease journal remains the sole recoverable source.
        guard submissionOwnership[agentID] == nil,
              relinquishedSubmissionOwnership[agentID] == nil else { return }
        if let clearedAt = clearedThrough[agentID], draft.updatedAt <= clearedAt {
            return
        }
        if let newest = newestSeen[agentID], draft.updatedAt < newest {
            return
        }
        newestSeen[agentID] = draft.updatedAt
        pending[agentID] = draft
        scheduledWrites[agentID]?.cancel()
        let delay = debounceNanoseconds
        scheduledWrites[agentID] = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard !Task.isCancelled else { return }
            await self?.flush(agentID: agentID)
        }
    }

    /// Load, change and save one agent's draft as a single actor step. Callers
    /// that hand work to an agent with no mounted composer use this instead of a
    /// separate `load` then `save`: every `await` between those two lets a
    /// mounted composer's own save land in the gap, and a stale copy saved over
    /// it would erase what the user typed. The stamp is always newer than any
    /// edit already accepted, so the merge is never dropped as out of date.
    public func mergeDraft(
        for agentID: AgentID,
        transform: @Sendable (inout AgentComposerDraft) -> Void
    ) throws {
        var draft = load(for: agentID)
            ?? AgentComposerDraft(text: "", selection: 0..<0, updatedAt: Date())
        transform(&draft)
        draft.updatedAt = max(Date(), (newestSeen[agentID] ?? .distantPast).addingTimeInterval(0.001))
        save(draft, for: agentID)
        try flushReportingFailure(agentID: agentID)
    }

    /// Returns the newest in-memory edit when a debounce is outstanding.
    /// Missing or malformed files fail closed to no draft and never touch agent records.
    public func load(for agentID: AgentID) -> AgentComposerDraft? {
        if let draft = pending[agentID] { return draft }
        let url = layout.draftFile(for: agentID)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let draft: AgentComposerDraft = try writer.read(at: url)
            guard Self.hasValidSelection(draft) else {
                warn("AgentComposerDraftStore.load: invalid draft selection")
                return nil
            }
            if newestSeen[agentID].map({ draft.updatedAt > $0 }) ?? true {
                newestSeen[agentID] = draft.updatedAt
            }
            return draft
        } catch {
            warn("AgentComposerDraftStore.load: unreadable draft")
            return nil
        }
    }

    public func flush(agentID: AgentID) {
        scheduledWrites[agentID]?.cancel()
        scheduledWrites[agentID] = nil
        guard let draft = pending.removeValue(forKey: agentID) else { return }
        do {
            try persistDraft(draft, for: agentID)
        } catch {
            // Keep the newest value available for a later explicit flush instead of
            // losing it merely because this disk write failed.
            pending[agentID] = draft
            warn("AgentComposerDraftStore.save: could not persist draft for agent \(agentID.rawValue)")
        }
    }

    /// Explicit preparation must report disk errors instead of closing its source editor.
    public func flushReportingFailure(agentID: AgentID) throws {
        scheduledWrites[agentID]?.cancel()
        scheduledWrites[agentID] = nil
        guard let draft = pending[agentID] else { return }
        try persistDraft(draft, for: agentID)
        pending[agentID] = nil
    }

    public func flushAll() {
        for agentID in Array(pending.keys) {
            flush(agentID: agentID)
        }
    }

    public func clear(for agentID: AgentID) {
        clearVisibleDraft(for: agentID, clearThrough: max(clock.now(), newestSeen[agentID] ?? .distantPast))
    }

    /// Explicit submission lifecycle, replacing the old "accepted means delete"
    /// model for prompt-capable callers. This persists a recoverable snapshot
    /// before clearing visible composer state, so a pre-start/provider refusal can
    /// restore the exact draft instead of losing local attachment references.
    @discardableResult
    public func beginSubmissionLease(
        for agentID: AgentID,
        draft explicitDraft: AgentComposerDraft? = nil,
        submittedAt: Date? = nil
    ) async throws -> AgentComposerSubmissionLease? {
        // The journal and its in-memory owner form one admission boundary. Do
        // not replace either half when another live composer already owns it,
        // and do not overwrite a stale journal: recovery must explicitly settle
        // that record before a new composer may acquire the agent.
        let existingSnapshot = try loadSubmissionSnapshot(for: agentID)
        guard existingSnapshot == nil else { return nil }
        // Another live store may have authoritatively settled the journal. If
        // the durable record is gone, discard only this actor's stale marker;
        // never use an in-memory token to justify overwriting a journal.
        submissionOwnership[agentID] = nil
        relinquishedSubmissionOwnership[agentID] = nil
        activeSubmissionAgents.remove(agentID)
        guard let draft = explicitDraft ?? pending[agentID] ?? load(for: agentID) else { return nil }
        let stamp = submittedAt ?? clock.now()
        let lease = AgentComposerSubmissionLease(agentID: agentID, token: UUID())
        try persistSubmissionSnapshot(
            AgentComposerSubmissionSnapshot(draft: draft, submittedAt: stamp, leaseToken: lease.token),
            for: agentID
        )
        clearVisibleDraft(for: agentID, clearThrough: max(stamp, draft.updatedAt))
        activeSubmissionAgents.insert(agentID)
        submissionOwnership[agentID] = lease.token
        return lease
    }

    @discardableResult
    public func beginSubmission(for agentID: AgentID, draft explicitDraft: AgentComposerDraft? = nil, submittedAt: Date? = nil) async throws -> Bool {
        try await beginSubmissionLease(for: agentID, draft: explicitDraft, submittedAt: submittedAt) != nil
    }

    /// Relinquishes only the exact pre-handoff lease. A stale task cannot
    /// deactivate a newer submission for the same agent after a rebind.
    public func relinquishSubmission(for agentID: AgentID, ownership lease: AgentComposerSubmissionLease) {
        guard lease.agentID == agentID, submissionOwnership[agentID] == lease.token else { return }
        submissionOwnership[agentID] = nil
        relinquishedSubmissionOwnership[agentID] = lease.token
        activeSubmissionAgents.remove(agentID)
    }

    /// Reads the journal lifecycle without restoring, transferring, or removing
    /// anything. A live pending/confirming journal must remain untouched while
    /// its runner can still emit authoritative completion.
    public func submissionRecoveryState(for agentID: AgentID) throws -> AgentComposerSubmissionRecoveryState {
        guard let snapshot = try loadSubmissionSnapshot(for: agentID) else { return .absent }
        let active = activeSubmissionAgents.contains(agentID)
        switch snapshot.state {
        case .pending: return .pending(active: active)
        case .confirming: return .confirming(active: active)
        case .confirmed: return .confirmed
        }
    }

    /// True when a submission journal exists. Callers use this to avoid falling
    /// back to an ordinary (cleared) draft when recovery itself is temporarily
    /// blocked by local storage validation.
    public func hasSubmissionRecovery(for agentID: AgentID) -> Bool {
        FileManager.default.fileExists(atPath: layout.submissionRecoveryFile(for: agentID).path)
    }

    /// Restores the durable recoverable snapshot after a pre-start/provider
    /// rejection. The snapshot is removed only after the visible draft has been
    /// durably restored.
    @discardableResult
    public func restoreSubmission(for agentID: AgentID) async throws -> AgentComposerDraft? {
        // A live owner, including the post-handoff window, remains authoritative.
        // Relaunch recovery has no in-memory owner and may proceed; a pre-sink
        // owner must use the lease-qualified overload below.
        guard submissionOwnership[agentID] == nil,
              relinquishedSubmissionOwnership[agentID] == nil else { return nil }
        return try await restoreSubmissionAuthorized(for: agentID, ownership: nil)
    }

    /// Restores only the exact lease that relinquished before sink handoff.
    /// A stale composer cannot consume a newer journal, even if the agent id is
    /// unchanged after a rapid rebind.
    @discardableResult
    public func restoreSubmission(
        for agentID: AgentID,
        ownership lease: AgentComposerSubmissionLease
    ) async throws -> AgentComposerDraft? {
        guard lease.agentID == agentID else { return nil }
        guard submissionOwnership[agentID] == lease.token
                || relinquishedSubmissionOwnership[agentID] == lease.token else { return nil }
        return try await restoreSubmissionAuthorized(for: agentID, ownership: lease)
    }

    private func restoreSubmissionAuthorized(
        for agentID: AgentID,
        ownership lease: AgentComposerSubmissionLease?
    ) async throws -> AgentComposerDraft? {
        guard let snapshot = try loadSubmissionSnapshot(for: agentID) else { return nil }
        if let lease {
            guard snapshot.leaseToken == lease.token else { return nil }
        } else {
            guard submissionOwnership[agentID] == nil,
                  relinquishedSubmissionOwnership[agentID] == nil else { return nil }
        }
        // This is an explicit failure/recovery operation. Once it starts, the
        // journal is no longer protected as an active live submission.
        activeSubmissionAgents.remove(agentID)
        submissionOwnership[agentID] = nil
        relinquishedSubmissionOwnership[agentID] = nil
        if submissionRecoveryDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: submissionRecoveryDelayNanoseconds)
        }
        switch snapshot.state {
        case .pending:
            break
        case .confirming:
            // Ownership recovery precedes any prompt validation. A confirming
            // record is still the durable source of the draft references; only a
            // durable all-sent fact makes it safe to discard them.
            if let attachmentStore {
                try await attachmentStore.recoverPendingOwnershipTransfers()
                var manifests: [AgentComposerAttachmentManifest?] = []
                for reference in snapshot.draft.imageAttachments {
                    manifests.append(try await attachmentStore.manifest(for: reference.attachmentID))
                }
                if !manifests.isEmpty && manifests.allSatisfy({ $0?.ownership.state == .sent }) {
                    try removeSubmissionSnapshot(for: agentID)
                    return nil
                }
            }
        case .confirmed:
            try removeSubmissionSnapshot(for: agentID)
            return nil
        }
        clearedThrough[agentID] = nil
        newestSeen[agentID] = snapshot.draft.updatedAt
        pending[agentID] = snapshot.draft
        try persistDraft(snapshot.draft, for: agentID)
        try removeSubmissionSnapshot(for: agentID)
        return snapshot.draft
    }

    /// Confirms provider/turn start. Attachment ownership is transferred only
    /// after the recoverable snapshot has been retained; if transfer fails, the
    /// snapshot remains available for restore and the visible draft stays cleared.
    @discardableResult
    public func confirmSubmissionStarted(for agentID: AgentID, sentAt: Date? = nil) async throws -> Bool {
        // A caller without the exact lease is never allowed to consume a live
        // journal. The supervisor uses the explicit authoritative handoff seam.
        return false
    }

    /// Confirms the exact live lease. Composer-owned completion uses this form;
    /// the supervisor uses the separate authoritative-handoff method below.
    @discardableResult
    public func confirmSubmissionStarted(
        for agentID: AgentID,
        ownership lease: AgentComposerSubmissionLease,
        sentAt: Date? = nil
    ) async throws -> Bool {
        guard lease.agentID == agentID, submissionOwnership[agentID] == lease.token else { return false }
        return try await confirmSubmissionStartedAuthorized(for: agentID, ownership: lease, sentAt: sentAt)
    }

    private func confirmSubmissionStartedAuthorized(
        for agentID: AgentID,
        ownership lease: AgentComposerSubmissionLease?,
        sentAt: Date?
    ) async throws -> Bool {
        guard var snapshot = try loadSubmissionSnapshot(for: agentID) else { return false }
        if let lease {
            guard snapshot.leaseToken == lease.token,
                  submissionOwnership[agentID] == lease.token else { return false }
        } else {
            guard submissionOwnership[agentID] != nil else { return false }
        }
        let stamp = sentAt ?? clock.now()
        // Completion may be delivered by the supervisor after the composer has
        // detached. Keep the journal active until this authoritative operation
        // either succeeds or fails into an explicitly recoverable record.
        activeSubmissionAgents.insert(agentID)
        defer {
            activeSubmissionAgents.remove(agentID)
            submissionOwnership[agentID] = nil
            relinquishedSubmissionOwnership[agentID] = nil
        }
        if snapshot.state == .confirmed {
            try removeSubmissionSnapshot(for: agentID)
            clearVisibleDraft(for: agentID, clearThrough: max(stamp, snapshot.draft.updatedAt))
            return true
        }
        if snapshot.state == .pending {
            snapshot.state = .confirming
            try persistSubmissionSnapshot(snapshot, for: agentID)
        }
        if let attachmentStore, !snapshot.draft.imageAttachments.isEmpty {
            do {
                try await attachmentStore.transferDraftAttachmentsToSent(
                    for: agentID,
                    draftAttachments: snapshot.draft.imageAttachments,
                    sentAt: stamp
                )
            } catch {
                guard try await attachmentsAreAlreadySent(
                    snapshot.draft.imageAttachments,
                    for: agentID,
                    in: attachmentStore
                ) else {
                    throw error
                }
            }
        }
        snapshot.state = .confirmed
        try persistSubmissionSnapshot(snapshot, for: agentID)
        try removeSubmissionSnapshot(for: agentID)
        clearVisibleDraft(for: agentID, clearThrough: max(stamp, snapshot.draft.updatedAt))
        return true
    }

    /// Authoritative runtime failure recovery. The supervisor calls this after a
    /// sink-owned handoff fails; ordinary composers must use the lease-qualified
    /// restore operation and cannot consume a live owner's journal.
    @discardableResult
    public func recoverSubmissionAfterAuthoritativeFailure(for agentID: AgentID) async throws -> AgentComposerDraft? {
        if let token = submissionOwnership[agentID] {
            let lease = AgentComposerSubmissionLease(agentID: agentID, token: token)
            return try await restoreSubmissionAuthorized(for: agentID, ownership: lease)
        }
        return try await restoreSubmission(for: agentID)
    }

    /// Completion after the supervisor has observed the accepted sink handoff.
    /// The store resolves the current token internally; an arbitrary composer
    /// still cannot call the ordinary lease API without its exact token.
    @discardableResult
    public func confirmSubmissionAfterAuthoritativeHandoff(
        for agentID: AgentID,
        sentAt: Date? = nil
    ) async throws -> Bool {
        guard let token = submissionOwnership[agentID] else { return false }
        return try await confirmSubmissionStartedAuthorized(
            for: agentID,
            ownership: AgentComposerSubmissionLease(agentID: agentID, token: token),
            sentAt: sentAt
        )
    }

    /// Compatibility shim for existing text-only UI. New prompt-capable callers
    /// must use begin/restore/confirm above so pre-start failures can recover.
    public func resolveSendIntent(for agentID: AgentID, accepted: Bool, sentAt: Date? = nil) async {
        guard accepted else { return }
        do {
            guard let lease = try await beginSubmissionLease(for: agentID, submittedAt: sentAt ?? clock.now()) else { return }
            _ = try await confirmSubmissionStarted(for: agentID, ownership: lease, sentAt: sentAt)
        } catch {
            warn("AgentComposerDraftStore.resolveSendIntent: preserving recoverable submission for agent \(agentID.rawValue)")
        }
    }

    /// The composer queued (or held) its draft: the message owns its images now,
    /// so the visible draft is only dropped. No submission journal is begun and
    /// no attachment ownership moves; a journal here would later restore the
    /// OLD draft over a fresher one.
    public func discardDraftAfterQueueing(for agentID: AgentID) {
        clearVisibleDraft(for: agentID, clearThrough: clock.now())
    }

    // MARK: - B4 follow-up queue

    /// Appends a message to the agent's durable queue. The caller (the
    /// supervisor) is the one that decides `canQueue`; this store only holds
    /// what it is given and never inspects turn state.
    @discardableResult
    public func enqueueMessage(
        id: UUID = UUID(),
        text: String,
        imageAttachments: [AgentComposerDraftImageAttachment] = [],
        fileReferences: [AgentComposerDraftFileReference] = [],
        agentReferences: [AgentPromptReference] = [], boardReferences: [BoardPromptReference] = [],
        for agentID: AgentID,
        queuedAt: Date? = nil
    ) -> AgentComposerQueuedMessage {
        let message = AgentComposerQueuedMessage(
            id: id,
            text: text,
            imageAttachments: imageAttachments,
            fileReferences: fileReferences,
            agentReferences: agentReferences, boardReferences: boardReferences,
            queuedAt: queuedAt ?? clock.now()
        )
        var current = loadQueue(for: agentID)
        // A person's follow-up is never queued behind helper results.
        current.insert(.prompt(message), at: Self.firstHelperIndex(current) ?? current.count)
        persistQueue(current, for: agentID)
        return message
    }

    /// A host outbox already owns admission. Mirror its stable item without
    /// duplicating it; failure leaves the outbox available for recovery.
    public func enqueueAgentMessage(_ message: AgentComposerQueuedMessage, for agentID: AgentID) throws {
        var current = loadQueue(for: agentID)
        if current.contains(where: { $0.id == message.id }) { return }
        current.append(.prompt(message))
        try FileManager.default.createDirectory(at: layout.queuedMessagesDirectory,
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try writer.write(current, to: layout.queuedMessagesFile(for: agentID))
        queues[agentID] = current
    }

    /// The scheduler's outbox retries a stable id after restart. A successful
    /// return means the existing queue is durable; a write failure stays retryable.
    public func enqueueScheduledMessage(id: UUID, text: String, for agentID: AgentID, asHelperSteer: Bool = false) throws {
        var current = loadQueue(for: agentID)
        if current.contains(where: { $0.id == id }) { return }
        var message = AgentComposerQueuedMessage(id: id, text: text, queuedAt: clock.now(), isSteer: asHelperSteer)
        message.helperCompletion = asHelperSteer
        // Helper results queue last, in the order they were admitted, so user
        // input is always ahead of them and they drain together.
        current.append(.prompt(message))
        try FileManager.default.createDirectory(at: layout.queuedMessagesDirectory,
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: layout.queuedMessagesDirectory.path)
        let file = layout.queuedMessagesFile(for: agentID)
        try writer.write(current, to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        queues[agentID] = current
    }

    /// One durable transaction: compaction precedes the exact failed prompt,
    /// before later follow-ups. An app exit can never replay the prompt alone.
    public func enqueueContextRecovery(
        text: String, imageAttachments: [AgentComposerDraftImageAttachment],
        fileReferences: [AgentComposerDraftFileReference], agentReferences: [AgentPromptReference] = [], boardReferences: [BoardPromptReference] = [], for agentID: AgentID
    ) {
        let compaction = AgentComposerQueuedCompaction(operationID: UUID(), focus: nil, queuedAt: clock.now())
        let prompt = AgentComposerQueuedMessage(text: text, imageAttachments: imageAttachments,
            fileReferences: fileReferences, agentReferences: agentReferences, boardReferences: boardReferences, queuedAt: clock.now())
        var current = loadQueue(for: agentID)
        let boundary: AgentComposerQueuedWorkItem
        if let index = current.firstIndex(where: { if case .compaction = $0 { return true }; return false }) {
            // Preserve a native compaction already queued at the threshold,
            // including any user focus; retry must follow that boundary once.
            boundary = current.remove(at: index)
        } else { boundary = .compaction(compaction) }
        current.insert(contentsOf: [boundary, .prompt(prompt)], at: 0)
        persistQueue(current, for: agentID)
    }

    /// Read-only, in submission order. Never mutates the queue.
    public func queuedMessages(for agentID: AgentID) -> [AgentComposerQueuedMessage] {
        loadQueue(for: agentID).compactMap {
            guard case .prompt(let message) = $0, !message.steerInFlight, message.sendingAttempt == nil else { return nil }
            return message
        }
    }

    public func queuedWorkItems(for agentID: AgentID) -> [AgentComposerQueuedWorkItem] {
        loadQueue(for: agentID).filter { if case .prompt(let m) = $0 { return !m.steerInFlight && m.sendingAttempt == nil }; return true }
    }

    public func hasUncertainSteers(for agentID: AgentID) -> Bool {
        loadQueue(for: agentID).contains { if case .prompt(let m) = $0 { return m.steerUncertain }; return false }
    }

    /// A user's held steer that `beginSteerHandoff(for:)` would take now: the
    /// same predicate, so a caller giving user steers priority never waits on
    /// one the handoff will not hand over (an uncertain or in-flight steer).
    public func hasTakeableUserSteer(for agentID: AgentID) -> Bool {
        let current = loadQueue(for: agentID)
        return current.prefix(Self.leadingSteerCount(current)).contains { item in
            guard case .prompt(let m) = item else { return false }
            return m.isSteer && !m.helperCompletion && !m.steerInFlight && !m.steerUncertain
                && m.sendingAttempt == nil && m.deliveryFailure == nil
        }
    }

    /// The full queue file is the write-ahead handoff journal. Never remove a
    /// prompt on transport acceptance; application or explicit recovery owns it.
    public func beginSteerHandoff(for agentID: AgentID, only: UUID? = nil,
                                  excluding: Set<UUID> = []) throws -> [AgentComposerQueuedMessage] {
        var current = loadQueue(for: agentID)
        var result: [AgentComposerQueuedMessage] = []
        for index in current.indices {
            // Beyond the leading steers only helper items (results and notes,
            // always at the tail) may join a running turn.
            if only == nil && index >= Self.leadingSteerCount(current) && !Self.isHelperItem(current[index]) { continue }
            guard case .prompt(var m) = current[index], m.isSteer || only == m.id,
                  !m.steerInFlight, (!m.steerUncertain || only != nil), !excluding.contains(m.id),
                  m.sendingAttempt == nil, (m.deliveryFailure == nil || only != nil),
                  only == nil || only == m.id else { continue }
            m.steerInFlight = true
            current[index] = .prompt(m)
            result.append(m)
        }
        if !result.isEmpty { try writeQueueDurably(current, for: agentID) }
        return result
    }

    public func finishSteerHandoff(_ id: UUID, applied: Bool, uncertain: Bool = false, for agentID: AgentID) throws {
        var current = loadQueue(for: agentID)
        guard let index = current.firstIndex(where: { $0.id == id }), case .prompt(var m) = current[index] else { return }
        if applied { current.remove(at: index) }
        else {
            m.steerInFlight = false; m.steerUncertain = uncertain; m.isSteer = true
            current[index] = .prompt(m)
        }
        try writeQueueDurably(current, for: agentID)
    }

    private func writeQueueDurably(_ items: [AgentComposerQueuedWorkItem], for agentID: AgentID) throws {
        try FileManager.default.createDirectory(at: layout.queuedMessagesDirectory,
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try writer.write(items, to: layout.queuedMessagesFile(for: agentID))
        queues[agentID] = items
    }

    public func nextWorkItem(for agentID: AgentID) -> AgentComposerQueuedWorkItem? {
        loadQueue(for: agentID).first { !Self.isSending($0) }
    }

    private static func isSending(_ item: AgentComposerQueuedWorkItem) -> Bool {
        if case .prompt(let message) = item { return message.sendingAttempt != nil }
        return false
    }

    /// Marks one queued prompt as being delivered, durably, without removing
    /// it. nil when it is gone, already sending, or the write failed.
    public func beginSend(id: UUID, attempt: UUID, for agentID: AgentID) -> AgentComposerQueuedMessage? {
        var current = loadQueue(for: agentID)
        guard let index = current.firstIndex(where: { $0.id == id }),
              case .prompt(var message) = current[index], message.sendingAttempt == nil else { return nil }
        message.sendingAttempt = attempt
        current[index] = .prompt(message)
        do { try writeQueueDurably(current, for: agentID) } catch { return nil }
        return message
    }

    /// The provider took that attempt: only now does the message leave the queue.
    public func completeSend(id: UUID, attempt: UUID, for agentID: AgentID) {
        var current = loadQueue(for: agentID)
        let before = current.count
        current.removeAll { if case .prompt(let m) = $0 { return m.id == id && m.sendingAttempt == attempt }; return false }
        if current.count != before { persistQueue(current, for: agentID) }
    }

    /// Every queued prompt, including those in a handoff or being delivered.
    public func allQueuedPrompts(for agentID: AgentID) -> [AgentComposerQueuedMessage] {
        loadQueue(for: agentID).compactMap { if case .prompt(let m) = $0 { return m }; return nil }
    }

    /// A held steer that could not be prepared stays queued, marked.
    public func markDeliveryFailure(id: UUID, _ failure: String, for agentID: AgentID) {
        var current = loadQueue(for: agentID)
        guard let index = current.firstIndex(where: { $0.id == id }), case .prompt(var m) = current[index] else { return }
        m.deliveryFailure = failure
        current[index] = .prompt(m)
        persistQueue(current, for: agentID)
    }

    @discardableResult
    public func enqueueCompaction(
        id: UUID = UUID(),
        focus: String?,
        operationID: UUID = UUID(),
        for agentID: AgentID,
        queuedAt: Date? = nil
    ) -> AgentComposerQueuedCompaction {
        let item = AgentComposerQueuedCompaction(
            id: id,
            operationID: operationID,
            focus: focus,
            queuedAt: queuedAt ?? clock.now())
        var current = loadQueue(for: agentID)
        current.insert(.compaction(item), at: Self.firstHelperIndex(current) ?? current.count)
        persistQueue(current, for: agentID)
        return item
    }

    @discardableResult
    public func dequeueNextWorkItem(for agentID: AgentID) -> AgentComposerQueuedWorkItem? {
        var current = loadQueue(for: agentID)
        guard !current.isEmpty else { return nil }
        let next = current.removeFirst()
        persistQueue(current, for: agentID)
        return next
    }

    /// Removes only the item the caller previously journaled. If another queue
    /// mutation won the actor hop, leave the queue untouched instead of
    /// accidentally consuming work that has no matching recovery record.
    public func dequeueNextWorkItem(
        ifID expectedID: UUID,
        for agentID: AgentID
    ) -> AgentComposerQueuedWorkItem? {
        var current = loadQueue(for: agentID)
        guard let index = current.firstIndex(where: { !Self.isSending($0) }), current[index].id == expectedID else { return nil }
        let next = current.remove(at: index)
        do { try writeQueueDurably(current, for: agentID) }
        catch { return nil }
        return next
    }

    public func requeueWorkItemAtFront(_ item: AgentComposerQueuedWorkItem, for agentID: AgentID) {
        var current = loadQueue(for: agentID)
        // An item still marked as sending is the same item coming back.
        current.removeAll { $0.id == item.id }
        var returned = item
        if case .prompt(var message) = item { message.sendingAttempt = nil; returned = .prompt(message) }
        current.insert(returned, at: 0)
        persistQueue(current, for: agentID)
    }

    /// Pops the oldest queued message so the caller can hand it to a runner.
    /// The message is removed from durable storage immediately — if the send
    /// then fails, the caller must explicitly `requeueMessageAtFront`.
    @discardableResult
    public func dequeueNextQueuedMessage(for agentID: AgentID) -> AgentComposerQueuedMessage? {
        var current = loadQueue(for: agentID)
        guard !current.isEmpty else { return nil }
        guard case .prompt(let next) = current.first else { return nil }
        current.removeFirst()
        persistQueue(current, for: agentID)
        return next
    }

    /// Restores a message dequeued but never actually sent (e.g. the agent
    /// became busy again in the same beat) so it is not silently dropped.
    public func requeueMessageAtFront(_ message: AgentComposerQueuedMessage, for agentID: AgentID) {
        var current = loadQueue(for: agentID)
        current.insert(.prompt(message), at: 0)
        persistQueue(current, for: agentID)
    }

    /// Direct manipulation of one visible chip — deleting a single queued
    /// message never touches the turn in flight.
    @discardableResult
    public func removeQueuedMessage(id: UUID, for agentID: AgentID) -> Bool {
        var current = loadQueue(for: agentID)
        let before = current.count
        current.removeAll { $0.id == id }
        guard current.count != before else { return false }
        persistQueue(current, for: agentID)
        return true
    }

    // MARK: - T5 held steers and queue editing

    /// Holds a steer behind any steers already held and ahead of every
    /// follow-up, so held steers keep their own order and always drain first.
    @discardableResult
    public func enqueueSteer(
        id: UUID = UUID(),
        text: String,
        imageAttachments: [AgentComposerDraftImageAttachment] = [],
        fileReferences: [AgentComposerDraftFileReference] = [],
        agentReferences: [AgentPromptReference] = [], boardReferences: [BoardPromptReference] = [],
        for agentID: AgentID,
        queuedAt: Date? = nil
    ) -> AgentComposerQueuedMessage {
        let message = AgentComposerQueuedMessage(
            id: id,
            text: text,
            imageAttachments: imageAttachments,
            fileReferences: fileReferences,
            agentReferences: agentReferences, boardReferences: boardReferences,
            queuedAt: queuedAt ?? clock.now(),
            isSteer: true
        )
        var current = loadQueue(for: agentID)
        let firstHelper = current.firstIndex { if case .prompt(let m) = $0 { return m.helperCompletion }; return false }
        current.insert(.prompt(message), at: min(firstHelper ?? current.count, Self.leadingSteerCount(current)))
        persistQueue(current, for: agentID)
        return message
    }

    /// Removes and returns every held steer, oldest first — the hand-over to
    /// the provider, after which they are no longer Array's to edit.
    public func takeHeldSteers(for agentID: AgentID) -> [AgentComposerQueuedMessage] {
        var current = loadQueue(for: agentID)
        let count = Self.leadingSteerCount(current)
        guard count > 0 else { return [] }
        let taken = current.prefix(count).compactMap { item -> AgentComposerQueuedMessage? in
            guard case .prompt(let message) = item else { return nil }
            return message
        }
        current.removeFirst(count)
        persistQueue(current, for: agentID)
        return taken
    }

    /// Puts steers the provider never took back in front of the steers still
    /// held, in their original order.
    public func requeueHeldSteersAtFront(_ messages: [AgentComposerQueuedMessage], for agentID: AgentID) {
        guard !messages.isEmpty else { return }
        var current = loadQueue(for: agentID)
        var held = current.compactMap { item -> AgentComposerQueuedMessage? in
            guard case .prompt(let message) = item, message.isSteer else { return nil }
            return message
        }
        current.removeAll { if case .prompt(let message) = $0 { return message.isSteer }; return false }
        let returnedIDs = Set(messages.map(\.id))
        held.removeAll { returnedIDs.contains($0.id) }
        held += messages.map { var steer = $0; steer.isSteer = true; steer.steerInFlight = false; return steer }
        held.sort { $0.queuedAt < $1.queuedAt }
        current.insert(contentsOf: held.map { .prompt($0) }, at: 0)
        persistQueue(current, for: agentID)
    }

    /// Removes and returns one item, for edit (back into the composer) or
    /// send-now. nil when it is already gone.
    public func takeQueuedWorkItem(id: UUID, for agentID: AgentID) -> AgentComposerQueuedWorkItem? {
        var current = loadQueue(for: agentID)
        guard let index = current.firstIndex(where: { $0.id == id && !Self.isSending($0) }) else { return nil }
        let item = current.remove(at: index)
        persistQueue(current, for: agentID)
        return item
    }

    /// Moves one follow-up to `index` among the follow-ups. Held steers are a
    /// separate section and keep their place at the front.
    @discardableResult
    public func moveQueuedWorkItem(id: UUID, toFollowUpIndex index: Int, for agentID: AgentID) -> Bool {
        var current = loadQueue(for: agentID)
        // The caller counts only visible follow-ups.
        let sending = current.filter(Self.isSending)
        current.removeAll(where: Self.isSending)
        let steers = Self.leadingSteerCount(current)
        guard let from = current.firstIndex(where: { $0.id == id }), from >= steers else { return false }
        let item = current.remove(at: from)
        let target = steers + min(max(index, 0), current.count - steers)
        current.insert(item, at: target)
        persistQueue(sending + current, for: agentID)
        return true
    }

    private static func isHelperItem(_ item: AgentComposerQueuedWorkItem) -> Bool {
        if case .prompt(let message) = item { return message.helperCompletion }
        return false
    }

    private static func firstHelperIndex(_ items: [AgentComposerQueuedWorkItem]) -> Int? {
        items.firstIndex(where: isHelperItem)
    }

    /// One durable note per id: replaced in place while it waits, appended
    /// after every other item otherwise. Returns false, writing nothing, when
    /// that id is already in a handoff's custody.
    @discardableResult
    public func upsertHelperNote(id: UUID, text: String, for agentID: AgentID) throws -> Bool {
        var current = loadQueue(for: agentID)
        var note = AgentComposerQueuedMessage(id: id, text: text, queuedAt: clock.now(), isSteer: true)
        note.helperCompletion = true; note.helperNote = true
        if let index = current.firstIndex(where: { $0.id == id }) {
            guard case .prompt(let existing) = current[index], !existing.steerInFlight else { return false }
            current[index] = .prompt(note)
        } else { current.append(.prompt(note)) }
        try writeQueueDurably(current, for: agentID)
        return true
    }

    private static func leadingSteerCount(_ items: [AgentComposerQueuedWorkItem]) -> Int {
        items.prefix { item in
            if case .prompt(let message) = item { return message.isSteer }
            return false
        }.count
    }

    /// "Clear queued" — every chip at once, still without touching the turn
    /// in flight.
    public func clearQueue(for agentID: AgentID) {
        persistQueue([], for: agentID)
    }

    private func loadQueue(for agentID: AgentID) -> [AgentComposerQueuedWorkItem] {
        if let cached = queues[agentID] { return cached }
        let file = layout.queuedMessagesFile(for: agentID)
        guard FileManager.default.fileExists(atPath: file.path) else {
            queues[agentID] = []
            return []
        }
        do {
            let loaded: [AgentComposerQueuedWorkItem]
            do {
                loaded = try writer.read(at: file)
            } catch {
                let legacy: [AgentComposerQueuedMessage] = try writer.read(at: file)
                loaded = legacy.map(AgentComposerQueuedWorkItem.prompt)
            }
            let recovered = loaded.map { item -> AgentComposerQueuedWorkItem in
                guard case .prompt(var m) = item, m.steerInFlight else { return item }
                m.steerInFlight = false; m.steerUncertain = true; m.isSteer = true
                return .prompt(m)
            }
            queues[agentID] = recovered
            return recovered
        } catch {
            warn("AgentComposerDraftStore.loadQueue: unreadable queue for agent \(agentID.rawValue)")
            queues[agentID] = []
            return []
        }
    }

    private func persistQueue(_ messages: [AgentComposerQueuedWorkItem], for agentID: AgentID) {
        queues[agentID] = messages
        let file = layout.queuedMessagesFile(for: agentID)
        do {
            if messages.isEmpty {
                if FileManager.default.fileExists(atPath: file.path) {
                    try removeItem(file)
                }
                return
            }
            try FileManager.default.createDirectory(
                at: layout.queuedMessagesDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: layout.queuedMessagesDirectory.path
            )
            try writer.write(messages, to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            warn("AgentComposerDraftStore.persistQueue: could not persist queue for agent \(agentID.rawValue)")
        }
    }

    private func clearVisibleDraft(for agentID: AgentID, clearThrough: Date) {
        clearedThrough[agentID] = clearThrough
        scheduledWrites.removeValue(forKey: agentID)?.cancel()
        pending.removeValue(forKey: agentID)
        let url = layout.draftFile(for: agentID)
        if FileManager.default.fileExists(atPath: url.path) {
            do { try removeItem(url) }
            catch { warn("AgentComposerDraftStore.clear: could not remove draft") }
        }
    }

    private func persistDraft(_ draft: AgentComposerDraft, for agentID: AgentID) throws {
        try FileManager.default.createDirectory(
            at: layout.draftsDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: layout.draftsDirectory.path
        )
        try writer.write(draft, to: layout.draftFile(for: agentID))
        try Self.restrictPermissions(at: layout.draftsDirectory, file: layout.draftFile(for: agentID))
    }

    private func persistSubmissionSnapshot(_ snapshot: AgentComposerSubmissionSnapshot, for agentID: AgentID) throws {
        try FileManager.default.createDirectory(
            at: layout.submissionRecoveryDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: layout.submissionRecoveryDirectory.path
        )
        let file = layout.submissionRecoveryFile(for: agentID)
        try writeSubmissionSnapshotFile(snapshot, file)
    }

    private func loadSubmissionSnapshot(for agentID: AgentID) throws -> AgentComposerSubmissionSnapshot? {
        let file = layout.submissionRecoveryFile(for: agentID)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        do {
            return try writer.read(at: file)
        } catch {
            // AtomicWriter's noValidBackup(path:) and decoder context are local
            // storage details; recovery callers receive only this opaque category.
            throw AgentComposerDraftStoreError.storageReadFailed("submission recovery unavailable")
        }
    }

    private func attachmentsAreAlreadySent(
        _ attachments: [AgentComposerDraftImageAttachment],
        for agentID: AgentID,
        in attachmentStore: AgentComposerAttachmentStore
    ) async throws -> Bool {
        for attachment in attachments {
            guard let manifest = try await attachmentStore.manifest(for: attachment.attachmentID),
                  manifest.ownership.state == .sent,
                  manifest.ownership.agentID == agentID else {
                return false
            }
        }
        return true
    }

    private func removeSubmissionSnapshot(for agentID: AgentID) throws {
        let file = layout.submissionRecoveryFile(for: agentID)
        if FileManager.default.fileExists(atPath: file.path) {
            try removeItem(file)
            try Self.fsyncDirectory(file.deletingLastPathComponent())
        }
    }

    private static func hasValidSelection(_ draft: AgentComposerDraft) -> Bool {
        let utf16Count = (draft.text as NSString).length
        return draft.selection.lowerBound >= 0
            && draft.selection.upperBound >= draft.selection.lowerBound
            && draft.selection.upperBound <= utf16Count
    }

    private static func restrictPermissions(at directory: URL, file: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private static func fsyncDirectory(_ directory: URL) throws {
        let fd = open(directory.path, O_RDONLY)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if fsync(fd) != 0 {
            let err = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        if close(fd) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
