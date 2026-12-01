import AppKit
import ContinuumRevivedCore
import Foundation

// `agent.open_tile` / `agent.close_tile` (`WorkspaceAPIContracts+HelperTiles.swift`):
// a lead keeps its helpers' tiles on the canvas, and takes them off again,
// without ever touching the helpers.
//
// OPEN reuses the delegation attachment (`attachTile`): the same
// `makeProjectTilePlacement` → `installProjectTile` route with ONE target zone —
// the lead's — for framing, the sibling set the placement dodges, z-order and
// installation (AGENTS.md hazard 9, `.plans/47`). No arming, no camera, no
// focus, no selection unless `presentation` asks.
//
// CLOSE reuses the sidebar's own "fold back" (`AgentSupervisor.foldBack`): the
// tile leaves the layer, the saved canvas and the session store; the agent
// record, its runner, its session, its transcript and its sidebar row are not
// touched, and no layout settle moves a neighbour. A tile the user is using is
// refused.
extension WorkspaceAPIService {

    static let notYourHelperMessage = "This agent may open and close tiles only for helpers it created, or their helpers. That agent is not one of them."

    private struct TileGrant {
        let policy: WorkspacePresentationPolicy
        let approvalRequestId: String?
    }

    /// The grant step shared by both operations: the same model as
    /// `canvas.apply` — nothing is asked under Agent permissions Free inside the
    /// caller's project, the first use asks under Ask first, and a once-grant is
    /// spent by the request it authorized.
    private func authorizeTileOperation(
        _ op: WorkspaceAPIOp, agentId: AgentID, record: AgentRecord, ownHandle: CheckoutHandle,
        target: AgentRecord, requested: WorkspacePresentationPolicy, requestId: String
    ) -> Result<TileGrant, WorkspaceAPIError> {
        func verdict() -> WorkspaceToolGrantEvaluator.Verdict {
            WorkspaceToolGrantEvaluator.evaluate(
                agentId: agentId, op: op, checkout: ownHandle, requested: requested,
                grants: grants[agentId] ?? [], currentGeneration: revocationGeneration(for: agentId))
        }
        var approvalRequestId: String?
        var current = verdict()
        if case .allowed = current {} else {
            let promptId = UUID().uuidString
            approvalRequestId = promptId
            let decision = decideScope(ScopeApprovalPrompt(
                requestId: promptId, agentId: agentId, agentDisplayName: record.displayName,
                checkout: ownHandle, checkoutDisplayName: knownCheckouts()[ownHandle]?.displayName ?? record.displayName,
                op: op, relativePath: nil),
                withinCallerProject: Self.sameProject(record, target.projectId))
            guard supervisor.records[agentId]?.workspaceToolsEnabled == true else {
                return .failure(WorkspaceAPIError(code: .permissionDenied, message: "Workspace tools were disabled for this agent.", approvalRequestId: promptId))
            }
            switch decision {
            case .deny:
                let verb = op == .agentOpenTile ? "open" : "close"
                return .failure(WorkspaceAPIError(code: .scopeApprovalRequired, message: "The user has not allowed this agent to \(verb) its helpers' tiles. Nothing was changed.", approvalRequestId: promptId))
            case .allowOnce:
                mint(WorkspaceToolGrant(
                    agentId: agentId, checkoutHandles: [ownHandle], operations: [op],
                    presentationCeiling: WorkspaceToolGrant.phase1Ceiling, issuer: .userApprovalOnce(requestId: promptId),
                    revocationGeneration: revocationGeneration(for: agentId), singleUse: true))
            case .allowForSession, .allowForProjectSession, .allowByPolicy:
                mint(WorkspaceToolGrant(
                    agentId: agentId, checkoutHandles: [ownHandle], operations: [op],
                    presentationCeiling: WorkspaceToolGrant.phase1Ceiling, issuer: Self.sessionIssuer(decision, requestId: promptId),
                    revocationGeneration: revocationGeneration(for: agentId)))
            }
            current = verdict()
        }
        guard case let .allowed(_, policy) = current else {
            return .failure(WorkspaceAPIError(code: .permissionDenied, message: "This agent may not open or close helper tiles.", approvalRequestId: approvalRequestId))
        }
        consumeSingleUseTileGrant(agentId: agentId, checkout: ownHandle, op: op)
        return .success(TileGrant(policy: policy, approvalRequestId: approvalRequestId))
    }

    /// Mirror of `consumeSingleUseApplyGrant` for these ops.
    private func consumeSingleUseTileGrant(agentId: AgentID, checkout: CheckoutHandle, op: WorkspaceAPIOp) {
        guard var live = grants[agentId] else { return }
        let durable = live.contains { !$0.singleUse && $0.checkoutHandles.contains(checkout) && $0.operations.contains(op) && $0.revocationGeneration == revocationGeneration(for: agentId) }
        guard !durable, let index = live.firstIndex(where: { $0.singleUse && $0.checkoutHandles.contains(checkout) && $0.operations.contains(op) }) else { return }
        live.remove(at: index)
        grants[agentId] = live
    }

    /// The caller's own descendant, or nil. One refusal serves "not yours" and
    /// "does not exist", so a refusal discloses no identity (§14.4).
    private func descendantTarget(_ id: AgentID, of caller: AgentID) -> AgentRecord? {
        guard Self.isDescendant(id, of: caller, in: supervisor.records) else { return nil }
        return supervisor.records[id].map(resolvedRecord)
    }

    // MARK: - agent.open_tile

    func openAgentTile(
        agentId: AgentID, record: AgentRecord, ownHandle: CheckoutHandle, requestId: String,
        payload: [String: Any], runtime: WorkspaceRuntime, canvas: CanvasNSView
    ) -> Reply {
        let request: AgentTileOpenRequest
        do {
            let data = try JSONSerialization.data(withJSONObject: payload)
            request = try JSONDecoder().decode(AgentTileOpenRequest.self, from: data)
        } catch {
            return .error(WorkspaceAPIError(code: .invalidRequest, message: "The open_tile request could not be decoded: \(error.localizedDescription)"))
        }
        let generationAtDispatch = runtime.interactionGeneration
        // Scope BEFORE the grant: nobody is prompted about a target that was
        // never openable.
        guard let target = descendantTarget(request.agentId, of: agentId) else {
            return .error(WorkspaceAPIError(code: .permissionDenied, message: Self.notYourHelperMessage))
        }
        let grant: TileGrant
        switch authorizeTileOperation(.agentOpenTile, agentId: agentId, record: record, ownHandle: ownHandle,
                                      target: target, requested: request.presentationPolicy, requestId: requestId) {
        case let .success(value): grant = value
        case let .failure(error): return .error(error)
        }

        var tileId: UUID
        var zoneId: UUID?
        var created = false
        if let bound = target.tileId, canvas.zoneId(containing: bound) != nil {
            // Idempotent: the agent already has a tile on this canvas.
            tileId = bound
            zoneId = canvas.zoneId(containing: bound)
        } else {
            // A binding this canvas cannot find is either a tile in a zone that
            // is not installed right now (never duplicated), or a binding to
            // nothing (replaced by the new tile).
            if let bound = target.tileId, let root = target.projectRoot.map({ URL(fileURLWithPath: $0, isDirectory: true) }),
               let persisted = try? ProjectStore(projectRoot: root).tryLoadCanvas(),
               persisted.tiles.contains(where: { $0.id == bound }) {
                return .error(WorkspaceAPIError(code: .unsupported, message: "zone_unhydrated: that agent's tile is not installed in this workspace right now; nothing was changed.", approvalRequestId: grant.approvalRequestId))
            }
            guard supervisor.records[agentId]?.workspaceToolsEnabled == true else {
                return .error(WorkspaceAPIError(code: .permissionDenied, message: "Access was revoked before the tile was opened.", approvalRequestId: grant.approvalRequestId))
            }
            switch attachTile(for: target.id, parent: record, placement: nil, runtime: runtime, canvas: canvas) {
            case let .attached(newTile, newZone):
                tileId = newTile
                zoneId = newZone
                created = true
            case let .failed(message):
                return .error(WorkspaceAPIError(code: .unsupported, message: "\(message) Nothing was created.", approvalRequestId: grant.approvalRequestId))
            }
        }

        var presentation: ArtifactOpenResult.Presentation = .deferred
        var effects = WorkspacePresentationEffects.allPreserved
        if grant.policy.requestsAnyChange {
            guard supervisor.records[agentId]?.workspaceToolsEnabled == true else {
                return .error(WorkspaceAPIError(code: .permissionDenied, message: "Access was revoked before the presentation.", approvalRequestId: grant.approvalRequestId))
            }
            (presentation, effects) = present(
                tileId: tileId, policy: grant.policy, generationAtDispatch: generationAtDispatch, runtime: runtime, canvas: canvas)
        }
        let result = AgentTileOpenResult(
            operationId: requestId, agentId: target.id, tileId: tileId, created: created, actualZoneId: zoneId,
            actualWorldRect: canvas.navigationTileSnapshot(for: tileId).map { CanvasWorldRect($0.worldFrame) },
            agentRunning: supervisor.isRunning(target.id), presentation: presentation, presentationEffects: effects,
            revision: WorkspaceRevision(epoch: epoch, structure: runtime.structuralRevision))
        remember(agentId: agentId, WorkspaceRecentOperation(
            requestId: requestId, op: .agentOpenTile, outcome: created ? "created" : "existing", tileId: tileId))
        guard let object = Self.jsonObject(result) else {
            return .error(WorkspaceAPIError(code: .unsupported, message: "Result could not be encoded."))
        }
        return .result(object)
    }

    // MARK: - agent.close_tile

    func closeAgentTile(
        agentId: AgentID, record: AgentRecord, ownHandle: CheckoutHandle, requestId: String,
        payload: [String: Any], runtime: WorkspaceRuntime, canvas: CanvasNSView
    ) -> Reply {
        let request: AgentTileCloseRequest
        do {
            let data = try JSONSerialization.data(withJSONObject: payload)
            request = try JSONDecoder().decode(AgentTileCloseRequest.self, from: data)
        } catch {
            return .error(WorkspaceAPIError(code: .invalidRequest, message: "The close_tile request could not be decoded: \(error.localizedDescription)"))
        }
        guard let target = descendantTarget(request.agentId, of: agentId) else {
            return .error(WorkspaceAPIError(code: .permissionDenied, message: Self.notYourHelperMessage))
        }
        let grant: TileGrant
        switch authorizeTileOperation(.agentCloseTile, agentId: agentId, record: record, ownHandle: ownHandle,
                                      target: target, requested: .preserveAll, requestId: requestId) {
        case let .success(value): grant = value
        case let .failure(error): return .error(error)
        }
        func revision() -> WorkspaceRevision { WorkspaceRevision(epoch: epoch, structure: runtime.structuralRevision) }
        func reply(tileId: UUID?, closed: Bool) -> Reply {
            let result = AgentTileCloseResult(
                operationId: requestId, agentId: target.id, tileId: tileId, closed: closed,
                agentRunning: supervisor.isRunning(target.id), revision: revision())
            remember(agentId: agentId, WorkspaceRecentOperation(
                requestId: requestId, op: .agentCloseTile, outcome: closed ? "closed" : "alreadyClosed", tileId: tileId))
            guard let object = Self.jsonObject(result) else {
                return .error(WorkspaceAPIError(code: .unsupported, message: "Result could not be encoded."))
            }
            return .result(object)
        }
        guard let tileId = target.tileId else { return reply(tileId: nil, closed: false) }
        guard canvas.tileRecord(for: tileId) != nil, canvas.zoneId(containing: tileId) != nil else {
            // Not on this canvas right now (another workspace, an unhydrated
            // zone): editing a canvas nobody has mounted is not this operation's.
            return .error(WorkspaceAPIError(code: .unsupported, message: "zone_unhydrated: that agent's tile is not installed in this workspace right now; nothing was changed.", approvalRequestId: grant.approvalRequestId))
        }
        guard canvas.tileRecord(for: tileId)?.kind == .managedAgent else {
            return .error(WorkspaceAPIError(code: .unsupported, message: "not_an_agent_tile: that agent's tile is not a managed-agent tile; nothing was changed.", approvalRequestId: grant.approvalRequestId))
        }
        if let activity = helperTileUserActivity(tileId, target.id) {
            return .error(WorkspaceAPIError(code: .targetConflict, message: activity.message, approvalRequestId: grant.approvalRequestId))
        }
        guard supervisor.records[agentId]?.workspaceToolsEnabled == true else {
            return .error(WorkspaceAPIError(code: .permissionDenied, message: "Access was revoked before the tile was closed.", approvalRequestId: grant.approvalRequestId))
        }
        do {
            try supervisor.foldBack(target.id)
        } catch {
            return .error(WorkspaceAPIError(code: .durabilityFailed, message: "The tile could not be closed: \(error.localizedDescription) The agent was not touched.", approvalRequestId: grant.approvalRequestId))
        }
        guard canvas.tileRecord(for: tileId) == nil, supervisor.records[target.id]?.tileId == nil else {
            return .error(WorkspaceAPIError(code: .outcomeUnknown, message: "The tile is still bound after the close. Check agent.find before retrying.", approvalRequestId: grant.approvalRequestId))
        }
        return reply(tileId: tileId, closed: true)
    }
}
