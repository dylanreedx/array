import Foundation

// A lead keeps its helpers' tiles on the canvas: it opens a tile for a helper
// that has none (`agent.open_tile`) and puts one back in the inbox
// (`agent.close_tile`). Both are about one agent's TILE, never the agent: opening
// starts nothing and closing stops, archives and deletes nothing. The agent, its
// session, its transcript and its sidebar row are the same before and after.
//
// Reach is the caller's own DESCENDANTS only (children, their children, ...),
// the scope `agent.stop` has. Anything else is `permission_denied` with a
// message that names nothing about the target.
//
// Both are in `WorkspaceAPIOp.approvalGatedOperations`, like `canvas.apply`: under
// Agent permissions Free the first use inside the project needs no prompt, under
// Ask first it goes through the trusted approval UI once.
//
// Pure DTOs only; the host pipeline is `WorkspaceAPIService+HelperTiles.swift`.

// MARK: - agent.open_tile

public struct AgentTileOpenRequest: Codable, Equatable, Sendable {
    public var agentId: AgentID
    /// What the open may change beyond adding the tile. Defaults to preserving
    /// everything: no camera move, no focus, no selection, no armed zone.
    public var presentationPolicy: WorkspacePresentationPolicy

    public init(agentId: AgentID, presentationPolicy: WorkspacePresentationPolicy = .preserveAll) {
        self.agentId = agentId
        self.presentationPolicy = presentationPolicy
    }

    private enum CodingKeys: String, CodingKey { case agentId, presentationPolicy, presentation }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        agentId = try c.decode(AgentID.self, forKey: .agentId)
        presentationPolicy = try WorkspacePresentationPolicy.decodeCanonicalOrShort(
            from: c, canonical: .presentationPolicy, short: .presentation)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(agentId, forKey: .agentId)
        try c.encode(presentationPolicy, forKey: .presentationPolicy)
    }
}

public struct AgentTileOpenResult: Codable, Equatable, Sendable {
    public var schema: String = WorkspaceAPISchema.v1
    public var operationId: String
    public var agentId: AgentID
    public var tileId: UUID
    /// False when the agent already had a tile on this canvas: that tile is
    /// returned and nothing was created, so a repeat call is always safe.
    public var created: Bool
    public var actualZoneId: UUID?
    /// WORLD coordinates.
    public var actualWorldRect: CanvasWorldRect?
    /// Whether the agent's runner is running. The open never changes it.
    public var agentRunning: Bool
    public var presentation: ArtifactOpenResult.Presentation
    public var presentationEffects: WorkspacePresentationEffects
    public var revision: WorkspaceRevision

    public init(
        operationId: String, agentId: AgentID, tileId: UUID, created: Bool, actualZoneId: UUID?,
        actualWorldRect: CanvasWorldRect?, agentRunning: Bool,
        presentation: ArtifactOpenResult.Presentation = .deferred,
        presentationEffects: WorkspacePresentationEffects = .allPreserved, revision: WorkspaceRevision
    ) {
        self.operationId = operationId
        self.agentId = agentId
        self.tileId = tileId
        self.created = created
        self.actualZoneId = actualZoneId
        self.actualWorldRect = actualWorldRect
        self.agentRunning = agentRunning
        self.presentation = presentation
        self.presentationEffects = presentationEffects
        self.revision = revision
    }
}

// MARK: - agent.close_tile

public struct AgentTileCloseRequest: Codable, Equatable, Sendable {
    public var agentId: AgentID

    public init(agentId: AgentID) { self.agentId = agentId }
}

public struct AgentTileCloseResult: Codable, Equatable, Sendable {
    public var schema: String = WorkspaceAPISchema.v1
    public var operationId: String
    public var agentId: AgentID
    /// The tile that was closed; nil when the agent had none.
    public var tileId: UUID?
    /// False when the agent already had no tile: nothing changed, so a repeat
    /// call is always safe.
    public var closed: Bool
    /// Whether the agent's runner is still running. A close never stops it.
    public var agentRunning: Bool
    public var revision: WorkspaceRevision

    public init(
        operationId: String, agentId: AgentID, tileId: UUID?, closed: Bool, agentRunning: Bool,
        revision: WorkspaceRevision
    ) {
        self.operationId = operationId
        self.agentId = agentId
        self.tileId = tileId
        self.closed = closed
        self.agentRunning = agentRunning
        self.revision = revision
    }
}

/// Why `agent.close_tile` leaves a tile alone. The reasons are the
/// `target_conflict` messages' prefixes, so a lead can branch on them.
public enum HelperTileUserActivity: String, Sendable, CaseIterable {
    /// A pointer drag, resize or pan is in flight.
    case gestureActive = "gesture_active"
    /// The tile is open in Focus Mode (its scope is modal, so it is not "focused"
    /// as far as the keyboard goes, but the person is reading it).
    case focusMode = "focus_mode"
    /// The tile has keyboard focus, or is the focused agent.
    case focused
    /// The tile is selected.
    case selected
    /// The pointer is on the tile.
    case hovered
    /// The composer holds words nobody has sent.
    case typedInto = "typed_into"
    /// The user read it (it had focus, was visited or was open in Focus Mode)
    /// or typed in it within `recentWindow`, whatever they are looking at now.
    case recentlyUsed = "recently_used"

    /// How long a look or a keystroke keeps a tile the user's.
    public static let recentWindow: TimeInterval = 120

    public var message: String {
        "\(rawValue): the user is using this tile right now. Nothing was closed; try again later."
    }
}
