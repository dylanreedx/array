import CryptoKit
import Foundation

// CX-01 Phase 0 (`.plans/59-parallel-product-investigations/canvas-awareness-api-design.md`).
//
// The FROZEN v1 surface of the host-owned workspace API, and only the part the
// first slice needs: bounded self context and "open or reveal the document we
// are discussing in a tile". Pure value contracts — Codable, Sendable, no
// AppKit, no host paths on the wire. The App target owns the service that
// fulfils them (`WorkspaceAPIService`); provider adapters (the pi extension
// bridge) own transport encoding and nothing else.
//
// Deliberately absent from v1, per §17 Phase 0: an occurrence registry, a
// durable operation framework, `canvas.query` pagination/cursors, board and
// browser references, and the §14.4 codes those need (`ambiguous_target`,
// `busy`, `revision_conflict`, `stale_target`, `cursor_expired`,
// `durability_failed`). `partial` is a RESULT field here, not an error, because
// a document that opened while its relationship save failed is a success with
// a repairable step, not a failure (§9.2).

public enum WorkspaceAPISchema {
    public static let v1 = "array.workspace.v1"
}

public enum WorkspaceAPIOp: String, Codable, Sendable, CaseIterable {
    case workspaceContext = "workspace.context"
    case artifactOpen = "artifact.open"
    // CX-01 Phase 2a (`WorkspaceAPIContracts+Agents.swift`): read-only agent
    // discovery and bounded inspection. Appended, never reordered.
    case agentFind = "agent.find"
    case agentInspect = "agent.inspect"
    // Phase 4 (`WorkspaceAPIContracts+Canvas.swift`): validated geometry.
    case canvasQuery = "canvas.query"
    case canvasApply = "canvas.apply"
    // CX-01 Phase 2b (§10): visible delegation with safe retry. Contracts in
    // `WorkspaceAPIContracts+Delegation.swift`.
    case agentDelegate = "agent.delegate"
    case agentReveal = "agent.reveal"
    case operationGet = "operation.get"
    // CX-01 Phase 2c (§10): one text message into a child the caller created.
    // Contracts in `WorkspaceAPIContracts+Delegation.swift`. Appended last.
    case agentMessage = "agent.message"
    // KB-01: project board documents. Appended so the frozen wire order of all
    // existing operations remains stable.
    case boardQuery = "board.query"
    case boardApply = "board.apply"
    case agentUpdate = "agent.update"
    case deviceList = "device.list"
    case deviceOpen = "device.open"
    case deviceObserve = "device.observe"
    case deviceAct = "device.act"
    case deviceClose = "device.close"
    case deviceBuildRun = "device.build_run"
    case browserOpen = "browser.open"
    case browserNavigate = "browser.navigate"
    case browserSnapshot = "browser.snapshot"
    case browserClick = "browser.click"
    case browserType = "browser.type"
    case browserPressKey = "browser.press_key"
    case browserScroll = "browser.scroll"
    case browserWaitFor = "browser.wait_for"
    case browserScreenshot = "browser.take_screenshot"
    case browserEvaluate = "browser.evaluate"
    case browserConsole = "browser.console"
    // `WorkspaceAPIContracts+Notify.swift`: the caller's own task alert.
    case agentNotify = "agent.notify"
    // `.plans/102` P2a (`WorkspaceAPIContracts+Reports.swift`): what an agent
    // says about its own work. Self-only. Appended last.
    case agentReport = "agent.report"
    case agentStatus = "agent.status"
    // KB-01 board lifecycle (`WorkspaceAPIContracts+Board.swift`): create,
    // rename or delete a whole board. Appended last.
    case boardManage = "board.manage"
    case agentSchedule = "agent.schedule"
    case browserSelect = "browser.select"
    // `WorkspaceAPIContracts+Standards.swift`: the caller's own checkout's
    // written standards. Self-checkout read only. Appended last.
    case standardsRead = "standards.read"
    // Experimental Claude Managed task choice; opt-in tool surface. Appended last.
    case agentPlan = "agent.plan"
    // A lead stops its own helpers (descendants only). Appended last.
    case agentStop = "agent.stop"
    // A lead opens or closes the tile of one of its own descendants without
    // touching the agent (`WorkspaceAPIContracts+HelperTiles.swift`). Appended last.
    case agentOpenTile = "agent.open_tile"
    case agentCloseTile = "agent.close_tile"
}

// MARK: - Identity

/// Opaque, host-issued handle for one concrete checkout (a project root or an
/// agent's worktree). Derived deterministically from the CANONICAL root path
/// (`standardizedFileURL.resolvingSymlinksInPath`) so it is stable across
/// launches and matches `AgentRecord.checkoutRoot` / `ProjectEntry.rootPath`,
/// yet never carries the path itself. Resolvable only through the host's known
/// checkout table; a moved checkout mints a new handle (§7.2: stale handle →
/// re-resolve).
public struct CheckoutHandle: RawRepresentable, Codable, Hashable, Sendable, Comparable, CustomStringConvertible {
    public static let prefix = "ck_"
    public let rawValue: String

    public init?(rawValue: String) {
        guard rawValue.hasPrefix(Self.prefix) else { return nil }
        let hex = rawValue.dropFirst(Self.prefix.count)
        guard hex.count == 16, hex.allSatisfy({ $0.isHexDigit }) else { return nil }
        self.rawValue = rawValue
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let handle = CheckoutHandle(rawValue: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not a checkout handle"))
        }
        self = handle
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static func derive(canonicalRoot: String) -> CheckoutHandle {
        let digest = SHA256.hash(data: Data(canonicalRoot.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return CheckoutHandle(rawValue: prefix + hex)!
    }

    /// The canonical spelling every derivation must use, so a root authored
    /// with a trailing slash, `/var` vs `/private/var`, or `~` maps to one handle.
    public static func canonicalRoot(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath().path
    }

    public static func < (lhs: CheckoutHandle, rhs: CheckoutHandle) -> Bool { lhs.rawValue < rhs.rawValue }
    public var description: String { rawValue }
}

/// The only artifact identity Phase 1 issues: a checkout handle plus the
/// checkout-relative path. Wire form is one string, `ck_<hex>:<relativePath>`,
/// so a model can quote it back verbatim.
public struct ArtifactHandle: Codable, Hashable, Sendable, CustomStringConvertible {
    public var checkoutHandle: CheckoutHandle
    public var relativePath: String

    public init(checkoutHandle: CheckoutHandle, relativePath: String) {
        self.checkoutHandle = checkoutHandle
        self.relativePath = relativePath
    }

    public init?(rawValue: String) {
        guard let colon = rawValue.firstIndex(of: ":") else { return nil }
        guard let handle = CheckoutHandle(rawValue: String(rawValue[..<colon])) else { return nil }
        let path = String(rawValue[rawValue.index(after: colon)...])
        guard !path.isEmpty else { return nil }
        self.init(checkoutHandle: handle, relativePath: path)
    }

    public var rawValue: String { "\(checkoutHandle.rawValue):\(relativePath)" }
    public var description: String { rawValue }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let handle = ArtifactHandle(rawValue: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not an artifact handle"))
        }
        self = handle
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// MARK: - Presentation policy (§16)

/// Five dimensions, evaluated BEFORE any owner call with navigation side
/// effects. The requested policy is intersected with the caller's grant; it is
/// never its own permission.
public struct WorkspacePresentationPolicy: Codable, Equatable, Sendable {
    public enum Workspace: String, Codable, Sendable { case preserve, allowSwitchToResolvedTarget }
    public enum ArmedZone: String, Codable, Sendable { case preserve, setResolvedTarget }
    public enum Selection: String, Codable, Sendable { case preserve, selectResult }
    public enum Camera: String, Codable, Sendable { case preserve, revealResult }
    public enum KeyboardFocus: String, Codable, Sendable { case preserve, enterResult }

    public var workspace: Workspace
    public var armedZone: ArmedZone
    public var selection: Selection
    public var camera: Camera
    public var keyboardFocus: KeyboardFocus
    /// Host-captured interaction generation the caller observed. When set, a
    /// newer user interaction defers every non-preserving dimension.
    public var expectedInteractionGeneration: UInt64?

    public init(
        workspace: Workspace = .preserve,
        armedZone: ArmedZone = .preserve,
        selection: Selection = .preserve,
        camera: Camera = .preserve,
        keyboardFocus: KeyboardFocus = .preserve,
        expectedInteractionGeneration: UInt64? = nil
    ) {
        self.workspace = workspace
        self.armedZone = armedZone
        self.selection = selection
        self.camera = camera
        self.keyboardFocus = keyboardFocus
        self.expectedInteractionGeneration = expectedInteractionGeneration
    }

    /// Background operations: nothing moves.
    public static let preserveAll = WorkspacePresentationPolicy()
    /// Agent opens preserve presentation unless the caller explicitly requests a reveal.
    public static let defaultExplicitOpen = WorkspacePresentationPolicy()

    /// Dimension-wise intersection: a dimension the ceiling does not permit
    /// collapses to `.preserve`.
    public func intersected(with ceiling: WorkspacePresentationPolicy) -> WorkspacePresentationPolicy {
        WorkspacePresentationPolicy(
            workspace: ceiling.workspace == .preserve ? .preserve : workspace,
            armedZone: ceiling.armedZone == .preserve ? .preserve : armedZone,
            selection: ceiling.selection == .preserve ? .preserve : selection,
            camera: ceiling.camera == .preserve ? .preserve : camera,
            keyboardFocus: ceiling.keyboardFocus == .preserve ? .preserve : keyboardFocus,
            expectedInteractionGeneration: expectedInteractionGeneration
        )
    }

    public var requestsAnyChange: Bool {
        workspace != .preserve || armedZone != .preserve || selection != .preserve
            || camera != .preserve || keyboardFocus != .preserve
    }
}

public enum WorkspacePresentationEffect: String, Codable, Sendable {
    case preserved, changed, deferred, unavailable
}

public struct WorkspacePresentationEffects: Codable, Equatable, Sendable {
    public var workspace: WorkspacePresentationEffect
    public var armedZone: WorkspacePresentationEffect
    public var selection: WorkspacePresentationEffect
    public var camera: WorkspacePresentationEffect
    public var keyboardFocus: WorkspacePresentationEffect

    public init(
        workspace: WorkspacePresentationEffect = .preserved,
        armedZone: WorkspacePresentationEffect = .preserved,
        selection: WorkspacePresentationEffect = .preserved,
        camera: WorkspacePresentationEffect = .preserved,
        keyboardFocus: WorkspacePresentationEffect = .preserved
    ) {
        self.workspace = workspace
        self.armedZone = armedZone
        self.selection = selection
        self.camera = camera
        self.keyboardFocus = keyboardFocus
    }

    public static let allPreserved = WorkspacePresentationEffects()
}

// MARK: - Freshness and coverage

public struct WorkspaceRevision: Codable, Equatable, Sendable {
    /// Distinguishes host instances; a handle minted under another epoch must be
    /// re-resolved rather than trusted.
    public var epoch: String
    /// Bumps on committed structural change (zones, tiles, links). Camera motion
    /// alone never bumps it (§7.2).
    public var structure: UInt64

    public init(epoch: String, structure: UInt64) {
        self.epoch = epoch
        self.structure = structure
    }
}

/// Hydration coverage is separate from visibility and permission. An empty page
/// never proves an unhydrated zone is empty (§6.2).
public struct WorkspaceCoverage: Codable, Equatable, Sendable {
    public var complete: Bool
    public var installedZoneIds: [UUID]
    public var unhydratedZoneIds: [UUID]

    public init(installedZoneIds: [UUID], unhydratedZoneIds: [UUID]) {
        self.installedZoneIds = installedZoneIds
        self.unhydratedZoneIds = unhydratedZoneIds
        self.complete = unhydratedZoneIds.isEmpty
    }
}

// MARK: - workspace.context

/// One remembered outcome of a caller's recent request, so a cancelled or timed
/// out invocation can still learn the identity a committed effect produced.
public struct WorkspaceRecentOperation: Codable, Equatable, Sendable {
    public var requestId: String
    public var op: WorkspaceAPIOp
    /// `ok`, `error:<code>`, `cancelledBeforeEffect`, `committedAfterCancel`.
    public var outcome: String
    public var tileId: UUID?

    public init(requestId: String, op: WorkspaceAPIOp, outcome: String, tileId: UUID? = nil) {
        self.requestId = requestId
        self.op = op
        self.outcome = outcome
        self.tileId = tileId
    }
}

/// The tiny automatic context (§7.1): self identity, Home/checkout handle,
/// workspace/zone, revision, coverage and the operations this grant allows.
/// Targets ~256 tokens; the host enforces a byte ceiling.
public struct WorkspaceContextResponse: Codable, Equatable, Sendable {
    public var schema: String = WorkspaceAPISchema.v1
    public var agentId: AgentID
    /// The caller's own title and where it came from, so it can follow the
    /// rename rule: a `user` name only yields to a requested rename.
    public var displayName: String?
    public var nameSource: AgentNameSource?
    public var checkoutHandle: CheckoutHandle?
    public var projectId: UUID?
    public var workspaceId: UUID
    public var zoneId: UUID?
    public var tileId: UUID?
    public var revision: WorkspaceRevision
    public var interactionGeneration: UInt64
    public var coverage: WorkspaceCoverage
    /// Operations this caller can invoke now: allowed by a live grant AND
    /// reachable through a tool it actually has.
    public var capabilities: [WorkspaceAPIOp]
    /// Operations it has a tool for that first ask the user in Array. Absent
    /// from `capabilities`, which is a promise, but not impossible either —
    /// read as "impossible", a model never tries to delegate at all.
    public var approvalRequired: [WorkspaceAPIOp]
    public var recentOperations: [WorkspaceRecentOperation]
    public var observedAt: Date
    /// Present only when `docs/standards` appeared or vanished after this
    /// agent's process started: its tool list is fixed at launch.
    public var toolListNote: String?

    public init(
        agentId: AgentID,
        checkoutHandle: CheckoutHandle?,
        projectId: UUID?,
        workspaceId: UUID,
        zoneId: UUID?,
        tileId: UUID?,
        revision: WorkspaceRevision,
        interactionGeneration: UInt64,
        coverage: WorkspaceCoverage,
        capabilities: [WorkspaceAPIOp],
        approvalRequired: [WorkspaceAPIOp] = [],
        recentOperations: [WorkspaceRecentOperation],
        observedAt: Date,
        displayName: String? = nil,
        nameSource: AgentNameSource? = nil
    ) {
        self.agentId = agentId
        self.displayName = displayName
        self.nameSource = nameSource
        self.checkoutHandle = checkoutHandle
        self.projectId = projectId
        self.workspaceId = workspaceId
        self.zoneId = zoneId
        self.tileId = tileId
        self.revision = revision
        self.interactionGeneration = interactionGeneration
        self.coverage = coverage
        self.capabilities = capabilities
        self.approvalRequired = approvalRequired
        self.recentOperations = recentOperations
        self.observedAt = observedAt
    }

    /// The encoded ceiling the host enforces — roughly 300 tokens.
    ///
    /// It grew from 1024 as the API grew: `capabilities` is authorization truth
    /// and must be complete, so each preset op spends fixed bytes, and the
    /// ceiling otherwise sheds `recentOperations` — the only way a caller
    /// cancelled after a committed effect learns the identity it produced.
    public static let encodedByteCeiling = 4096
}

// MARK: - artifact.open

public struct ArtifactOpenRequest: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable { case openOrReveal, revealOnly }

    public struct TextLocation: Codable, Equatable, Sendable {
        public var line: Int
        public var column: Int?
        public init(line: Int, column: Int? = nil) { self.line = line; self.column = column }
    }

    public struct Placement: Codable, Equatable, Sendable {
        public var targetZoneId: UUID?
        public var nearTileId: UUID?
        public init(targetZoneId: UUID? = nil, nearTileId: UUID? = nil) {
            self.targetZoneId = targetZoneId
            self.nearTileId = nearTileId
        }
    }

    /// Explicit user-named checkout. Constrains resolution FIRST (§9.1 step 2).
    public var checkoutHandle: CheckoutHandle?
    /// Checkout-relative path; required unless `artifactHandle` supplies it.
    public var relativePath: String?
    /// A handle Array issued earlier. Must agree with any explicit checkout.
    public var artifactHandle: ArtifactHandle?
    public var mode: Mode
    public var location: TextLocation?
    public var placement: Placement?
    public var presentationPolicy: WorkspacePresentationPolicy
    /// Same key + same payload returns the prior result; same key + different
    /// payload is `idempotency_conflict`. Defaults to the transport request id.
    public var idempotencyKey: String?

    public init(
        checkoutHandle: CheckoutHandle? = nil,
        relativePath: String? = nil,
        artifactHandle: ArtifactHandle? = nil,
        mode: Mode = .openOrReveal,
        location: TextLocation? = nil,
        placement: Placement? = nil,
        presentationPolicy: WorkspacePresentationPolicy = .defaultExplicitOpen,
        idempotencyKey: String? = nil
    ) {
        self.checkoutHandle = checkoutHandle
        self.relativePath = relativePath
        self.artifactHandle = artifactHandle
        self.mode = mode
        self.location = location
        self.placement = placement
        self.presentationPolicy = presentationPolicy
        self.idempotencyKey = idempotencyKey
    }

    private enum CodingKeys: String, CodingKey {
        case checkoutHandle, relativePath, artifactHandle, mode, location, placement, presentationPolicy, presentation, idempotencyKey, line
    }

    /// Tolerant of the model-facing shape: `presentation` (short field names, any
    /// subset) and a bare `line` are accepted alongside the canonical fields.
    /// Unknown keys are ignored by construction, so a forged `authorized` or
    /// `approvalRequestId` in a payload is inert (§14.1).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        checkoutHandle = try c.decodeIfPresent(CheckoutHandle.self, forKey: .checkoutHandle)
        relativePath = try c.decodeIfPresent(String.self, forKey: .relativePath)
        artifactHandle = try c.decodeIfPresent(ArtifactHandle.self, forKey: .artifactHandle)
        mode = try c.decodeIfPresent(Mode.self, forKey: .mode) ?? .openOrReveal
        if let location = try c.decodeIfPresent(TextLocation.self, forKey: .location) {
            self.location = location
        } else if let line = try c.decodeIfPresent(Int.self, forKey: .line) {
            self.location = TextLocation(line: line)
        } else {
            self.location = nil
        }
        placement = try c.decodeIfPresent(Placement.self, forKey: .placement)
        if let policy = try c.decodeIfPresent(WorkspacePresentationPolicy.self, forKey: .presentationPolicy) {
            presentationPolicy = policy
        } else if let short = try c.decodeIfPresent(ShortPresentation.self, forKey: .presentation) {
            presentationPolicy = short.policy
        } else {
            presentationPolicy = .defaultExplicitOpen
        }
        idempotencyKey = try c.decodeIfPresent(String.self, forKey: .idempotencyKey)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(checkoutHandle, forKey: .checkoutHandle)
        try c.encodeIfPresent(relativePath, forKey: .relativePath)
        try c.encodeIfPresent(artifactHandle, forKey: .artifactHandle)
        try c.encode(mode, forKey: .mode)
        try c.encodeIfPresent(location, forKey: .location)
        try c.encodeIfPresent(placement, forKey: .placement)
        try c.encode(presentationPolicy, forKey: .presentationPolicy)
        try c.encodeIfPresent(idempotencyKey, forKey: .idempotencyKey)
    }

    /// The model-facing subset shape: every field optional, absent means the
    /// explicit-open default for that dimension.
    private struct ShortPresentation: Decodable {
        var camera: WorkspacePresentationPolicy.Camera?
        var keyboardFocus: WorkspacePresentationPolicy.KeyboardFocus?
        var selection: WorkspacePresentationPolicy.Selection?
        var workspace: WorkspacePresentationPolicy.Workspace?
        var armedZone: WorkspacePresentationPolicy.ArmedZone?
        var expectedInteractionGeneration: UInt64?

        var policy: WorkspacePresentationPolicy {
            let base = WorkspacePresentationPolicy.defaultExplicitOpen
            return WorkspacePresentationPolicy(
                workspace: workspace ?? base.workspace,
                armedZone: armedZone ?? base.armedZone,
                selection: selection ?? base.selection,
                camera: camera ?? base.camera,
                keyboardFocus: keyboardFocus ?? base.keyboardFocus,
                expectedInteractionGeneration: expectedInteractionGeneration)
        }
    }
}

public struct ArtifactOpenResult: Codable, Equatable, Sendable {
    public enum Document: String, Codable, Sendable { case opened, existing, failed }
    public enum PlacementOutcome: String, Codable, Sendable { case created, existing, deferred, failed }
    public enum Relationship: String, Codable, Sendable { case persisted, unnecessary, failed }
    public enum Durability: String, Codable, Sendable { case committed, pending, failed }
    public enum Presentation: String, Codable, Sendable { case highlighted, navigated, deferred, unavailable }
    public enum Draft: String, Codable, Sendable { case preserved, notApplicable, unknown }

    public var schema: String = WorkspaceAPISchema.v1
    public var operationId: String
    public var artifactHandle: ArtifactHandle
    public var checkoutHandle: CheckoutHandle
    public var projectId: UUID?
    /// The actual tile identity. The existing tile UUID is the occurrence identity
    /// Phase 1 supports; duplicate appearances are refused, never guessed.
    public var tileId: UUID?
    public var document: Document
    public var placement: PlacementOutcome
    public var relationship: Relationship
    public var durability: Durability
    public var presentation: Presentation
    public var presentationEffects: WorkspacePresentationEffects
    public var actualWorldRect: CanvasWorldRect?
    public var actualZoneId: UUID?
    public var draft: Draft
    /// Any step failed after another committed. Retry only the failed step.
    public var partial: Bool
    public var failureMessage: String?
    /// One plain sentence for the agent to relay when the tile is NOT on screen:
    /// where it is and why the camera did not follow. Nil when it was revealed.
    public var presentationHint: String?

    public init(
        operationId: String,
        artifactHandle: ArtifactHandle,
        checkoutHandle: CheckoutHandle,
        projectId: UUID?,
        tileId: UUID?,
        document: Document,
        placement: PlacementOutcome,
        relationship: Relationship,
        durability: Durability,
        presentation: Presentation,
        presentationEffects: WorkspacePresentationEffects,
        actualWorldRect: CanvasWorldRect?,
        actualZoneId: UUID?,
        draft: Draft,
        partial: Bool,
        failureMessage: String? = nil
    ) {
        self.operationId = operationId
        self.artifactHandle = artifactHandle
        self.checkoutHandle = checkoutHandle
        self.projectId = projectId
        self.tileId = tileId
        self.document = document
        self.placement = placement
        self.relationship = relationship
        self.durability = durability
        self.presentation = presentation
        self.presentationEffects = presentationEffects
        self.actualWorldRect = actualWorldRect
        self.actualZoneId = actualZoneId
        self.draft = draft
        self.partial = partial
        self.failureMessage = failureMessage
    }
}

// MARK: - Errors (§14.4, Phase 1 subset)

public struct WorkspaceAPIError: Error, Codable, Equatable, Sendable, CustomStringConvertible {
    public enum Code: String, Codable, Sendable, Error {
        case invalidRequest = "invalid_request"
        case targetConflict = "target_conflict"
        case scopeApprovalRequired = "scope_approval_required"
        case presentationRequired = "presentation_required"
        case notFound = "not_found"
        case unsupported
        case permissionDenied = "permission_denied"
        case idempotencyConflict = "idempotency_conflict"
        case outcomeUnknown = "outcome_unknown"
        /// `expectedRevision` no longer matches the host's `{epoch, structure}`;
        /// nothing was applied. Re-query before another write (§14.4).
        case revisionConflict = "revision_conflict"
        /// A `canvas.query` cursor minted under an older structural revision;
        /// restart the scoped query (§14.4).
        case cursorExpired = "cursor_expired"
        /// A user gesture currently owns the same board object.
        case busy
        /// The tile's browser runtime was evicted or terminated; explicit reload is required.
        case browserNotLive = "browser_not_live"
        /// The owner rejected or rolled back the write because it could not be
        /// made durable. The result was never published as committed state.
        case durabilityFailed = "durability_failed"
    }

    public var code: Code
    /// Bounded, human explanation. Never an absolute path; never an identity the
    /// caller is not permitted to know.
    public var message: String
    /// Host-minted id of the approval prompt that was shown (or denied).
    public var approvalRequestId: String?
    /// For `presentation_required`: the dimensions the only available route
    /// would have to change.
    public var requiredEffects: WorkspacePresentationEffects?
    public var action: BrowserActionResult?

    public init(code: Code, message: String, approvalRequestId: String? = nil, requiredEffects: WorkspacePresentationEffects? = nil, action: BrowserActionResult? = nil) {
        self.code = code
        self.message = message
        self.approvalRequestId = approvalRequestId
        self.requiredEffects = requiredEffects
        self.action = action
    }

    public var description: String { "\(code.rawValue): \(message)" }
}

// MARK: - Grants (§14.1)

/// One host-maintained grant. Grants are minted ONLY by the host — from the
/// persisted per-agent policy or from a trusted approval UI event — never from
/// anything a model supplies.
public struct WorkspaceToolGrant: Codable, Equatable, Sendable {
    public enum Issuer: Codable, Equatable, Sendable {
        case sessionPolicy
        case userApprovalOnce(requestId: String)
        case userApprovalSession(requestId: String)
        /// Explicit sharing with other agents in the same caller project.
        case userApprovalProjectSession(requestId: String)
        /// Approved without a prompt because Agent permissions is `free` and
        /// the request stayed inside the caller's project. Dropped as soon as
        /// the setting is anything else.
        case permissionPolicy(requestId: String)
    }

    public var grantId: UUID
    public var agentId: AgentID
    public var checkoutHandles: Set<CheckoutHandle>
    public var operations: Set<WorkspaceAPIOp>
    /// The most this grant lets presentation do; requests are intersected with it.
    public var presentationCeiling: WorkspacePresentationPolicy
    public var issuer: Issuer
    /// The host's revocation generation when issued; a grant from an older
    /// generation is dead.
    public var revocationGeneration: UInt64
    public var singleUse: Bool
    /// Phase 2a: the agents whose evidence `agent.inspect` may return under this
    /// grant. The preset names the caller itself; anything else is minted only
    /// by the trusted approval UI (§14.1: no other-agent transcripts by default).
    public var inspectableAgentIds: Set<AgentID>

    public init(
        grantId: UUID = UUID(),
        agentId: AgentID,
        checkoutHandles: Set<CheckoutHandle>,
        operations: Set<WorkspaceAPIOp>,
        presentationCeiling: WorkspacePresentationPolicy,
        issuer: Issuer,
        revocationGeneration: UInt64,
        singleUse: Bool = false,
        inspectableAgentIds: Set<AgentID> = []
    ) {
        self.grantId = grantId
        self.agentId = agentId
        self.checkoutHandles = checkoutHandles
        self.operations = operations
        self.presentationCeiling = presentationCeiling
        self.issuer = issuer
        self.revocationGeneration = revocationGeneration
        self.singleUse = singleUse
        self.inspectableAgentIds = inspectableAgentIds
    }

    /// The session preset: the read ops, `artifact.open`, `agent.reveal` and
    /// `operation.get` within the agent's own concrete checkout; presentation
    /// may reveal the camera and nothing else. `agent.inspect` covers SELF only.
    /// `canvas.apply` and `agent.delegate` are NOT in it — the first of each
    /// goes through the trusted approval prompt. The set is listed explicitly in
    /// `WorkspaceAPIOp.sessionPresetOperations`, so a future op is never granted
    /// merely by growing the enum.
    public static let phase1Ceiling = WorkspacePresentationPolicy(camera: .revealResult)

    public static func phase1Preset(agentId: AgentID, checkout: CheckoutHandle, generation: UInt64) -> WorkspaceToolGrant {
        WorkspaceToolGrant(
            agentId: agentId,
            checkoutHandles: [checkout],
            operations: WorkspaceAPIOp.sessionPresetOperations,
            presentationCeiling: phase1Ceiling,
            issuer: .sessionPolicy,
            revocationGeneration: generation,
            inspectableAgentIds: [agentId])
    }
}

public enum WorkspaceToolGrantEvaluator {
    public enum Verdict: Equatable, Sendable {
        case allowed(grantId: UUID, effectivePolicy: WorkspacePresentationPolicy)
        case scopeApprovalRequired(missing: CheckoutHandle)
        case denied
    }

    /// Mechanical check: a live grant (current generation) for this agent that
    /// names the operation and the checkout. Among several, the widest ceiling
    /// wins so a session approval is not shadowed by a single-use one.
    public static func evaluate(
        agentId: AgentID,
        op: WorkspaceAPIOp,
        checkout: CheckoutHandle,
        requested: WorkspacePresentationPolicy,
        grants: [WorkspaceToolGrant],
        currentGeneration: UInt64
    ) -> Verdict {
        let live = grants.filter { $0.agentId == agentId && $0.revocationGeneration == currentGeneration }
        guard !live.isEmpty else { return .denied }
        let matching = live.filter { $0.operations.contains(op) && $0.checkoutHandles.contains(checkout) }
        if let grant = matching.max(by: { ceilingRank($0.presentationCeiling) < ceilingRank($1.presentationCeiling) }) {
            return .allowed(grantId: grant.grantId, effectivePolicy: requested.intersected(with: grant.presentationCeiling))
        }
        if live.contains(where: { $0.operations.contains(op) }) {
            return .scopeApprovalRequired(missing: checkout)
        }
        return .denied
    }

    private static func ceilingRank(_ policy: WorkspacePresentationPolicy) -> Int {
        (policy.workspace == .preserve ? 0 : 1) + (policy.armedZone == .preserve ? 0 : 1)
            + (policy.selection == .preserve ? 0 : 1) + (policy.camera == .preserve ? 0 : 1)
            + (policy.keyboardFocus == .preserve ? 0 : 1)
    }
}

/// Settings ▸ Agents ▸ Agent permissions: how much an agent with Workspace
/// Tools may do without asking.
///
/// `free` (the default) approves, without a prompt, every gated operation
/// that stays inside the caller's own project: delegating, messaging any agent
/// there, inspecting it, opening its files, arranging its canvas. Anything
/// that reaches another project still goes to the trusted prompt. `askFirst`
/// is the CX-01 behaviour: the first use of each gated operation asks. `off`
/// creates new agents without Workspace Tools; one the user turns on by hand
/// asks first.
///
/// What no value changes: the model never mints a grant, identity is the
/// supervisor's binding, the per-agent switch revokes at once, and canvas
/// writes and messages never leave the caller's project.
public enum WorkspaceToolsPermission: String, CaseIterable, Sendable {
    case free
    case askFirst = "ask"
    case off

    public var title: String {
        switch self {
        case .free: return "Free within a project"
        case .askFirst: return "Ask first"
        case .off: return "Off"
        }
    }
}

/// Settings ▸ Agents: the agent-permissions choice, and whether NEW agents are
/// created with workspace tools enabled. Existing records keep their own flag
/// (`AgentRecord.workspaceToolsEnabled`); nothing migrates silently (§14.1).
public enum WorkspaceToolsConfig {
    public static let permissionKey = "continuum.agents.workspaceTools.permission"
    public static let defaultPermission: WorkspaceToolsPermission = .free

    public static func permission(defaults: UserDefaults = .standard) -> WorkspaceToolsPermission {
        defaults.string(forKey: permissionKey).flatMap(WorkspaceToolsPermission.init(rawValue:)) ?? defaultPermission
    }

    public static func enabledForNewAgents(_ permission: WorkspaceToolsPermission) -> Bool {
        permission != .off
    }
}
