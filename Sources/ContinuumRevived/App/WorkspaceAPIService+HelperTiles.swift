import AppKit
import ContinuumRevivedCore
import Foundation

// `agent.open_tile` / `agent.close_tile` (`WorkspaceAPIContracts+HelperTiles.swift`):
// a lead keeps its helpers' tiles on the canvas, and takes them off again,
// without ever touching the helpers.
//
// OPEN reuses the delegation attachment (`attachTile`): the same
// `makeProjectTilePlacement` → `installProjectTile` route with ONE target zone —
// the lead's, and only the lead's — for framing, the sibling set the placement
// dodges, z-order and installation (AGENTS.md hazard 9, `.plans/47`). No arming,
// no camera, no focus, no selection unless `presentation` asks.
//
// CLOSE reuses the sidebar's own "fold back" (`AgentSupervisor.foldBack`): the
// tile leaves the layer, the saved canvas and the session store; the agent
// record, its runner, its session, its transcript and its sidebar row are not
// touched, and no layout settle moves a neighbour. A tile the user is using is
// refused.
//
// Cancellation is honoured the way `canvas.apply` honours it: a caller that went
// away before the effect gets nothing — in particular no grant, even when the
// user answers the prompt after the cancel — and one that went away after it is
// told what happened, with nothing presented.
extension WorkspaceAPIService {

    static let notYourHelperMessage = "This agent may open and close tiles only for helpers it created, or their helpers. That agent is not one of them."

    private struct TileGrant {
        let policy: WorkspacePresentationPolicy
        let approvalRequestId: String?
    }

    private enum TileAuthorization {
        case granted(TileGrant)
        case refused(Reply)
    }

    /// The grant step shared by both operations: the same model as
    /// `canvas.apply` — nothing is asked under Agent permissions Free inside the
    /// caller's project, the first use asks under Ask first, and a once-grant is
    /// spent by the request it authorized.
    private func authorizeTileOperation(
        _ op: WorkspaceAPIOp, agentId: AgentID, record: AgentRecord, ownHandle: CheckoutHandle,
        target: AgentRecord, requested: WorkspacePresentationPolicy, requestId: String,
        isCancelled: () -> Bool
    ) -> TileAuthorization {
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
            // The prompt blocks on the person. A caller that went away meanwhile
            // must not get a grant out of an answer it never waited for.
            if isCancelled() {
                remember(agentId: agentId, WorkspaceRecentOperation(requestId: requestId, op: op, outcome: "cancelledBeforeEffect", tileId: target.tileId))
                return .refused(.cancelled(result: nil))
            }
            guard supervisor.records[agentId]?.workspaceToolsEnabled == true else {
                return .refused(.error(WorkspaceAPIError(code: .permissionDenied, message: "Workspace tools were disabled for this agent.", approvalRequestId: promptId)))
            }
            switch decision {
            case .deny:
                let verb = op == .agentOpenTile ? "open" : "close"
                return .refused(.error(WorkspaceAPIError(code: .scopeApprovalRequired, message: "The user has not allowed this agent to \(verb) its helpers' tiles. Nothing was changed.", approvalRequestId: promptId)))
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
            return .refused(.error(WorkspaceAPIError(code: .permissionDenied, message: "This agent may not open or close helper tiles.", approvalRequestId: approvalRequestId)))
        }
        consumeSingleUseTileGrant(agentId: agentId, checkout: ownHandle, op: op)
        return .granted(TileGrant(policy: policy, approvalRequestId: approvalRequestId))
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

    /// Whether the project's saved canvas holds this tile: a binding to a tile
    /// that is not mounted is either a tile in a zone that is not loaded right
    /// now (its saved canvas still holds it) or a binding to nothing.
    private func persistedCanvasHolds(_ tileId: UUID, of target: AgentRecord) -> Bool {
        guard let root = target.projectRoot.map({ URL(fileURLWithPath: $0, isDirectory: true) }),
              let persisted = try? ProjectStore(projectRoot: root).tryLoadCanvas() else { return false }
        return persisted.tiles.contains(where: { $0.id == tileId })
    }

    // MARK: - agent.open_tile

    func openAgentTile(
        agentId: AgentID, record: AgentRecord, ownHandle: CheckoutHandle, requestId: String,
        payload: [String: Any], runtime: WorkspaceRuntime, canvas: CanvasNSView,
        isCancelled: () -> Bool = { false }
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
                                      target: target, requested: request.presentationPolicy, requestId: requestId,
                                      isCancelled: isCancelled) {
        case let .granted(value): grant = value
        case let .refused(reply): return reply
        }
        func fail(_ code: WorkspaceAPIError.Code, _ message: String) -> Reply {
            .error(WorkspaceAPIError(code: code, message: message, approvalRequestId: grant.approvalRequestId))
        }

        var tileId: UUID
        var zoneId: UUID?
        var created = false
        // "On this canvas" is the tile's record, not a zone: a helper the person
        // dragged out of every zone lives in the project's bare layer and has no
        // zone at all, but it is mounted and it is the helper's tile.
        if let bound = target.tileId, canvas.tileRecord(for: bound) != nil {
            // Idempotent: the agent already has a tile on this canvas.
            tileId = bound
            zoneId = canvas.zoneId(containing: bound)
        } else {
            // A binding this canvas cannot find is either a tile in a zone that
            // is not installed right now (never duplicated), or a binding to
            // nothing (replaced by the new tile).
            if let bound = target.tileId, persistedCanvasHolds(bound, of: target) {
                return fail(.unsupported, "zone_unhydrated: that agent's tile is not installed in this workspace right now; nothing was changed.")
            }
            guard supervisor.records[agentId]?.workspaceToolsEnabled == true else {
                return fail(.permissionDenied, "Access was revoked before the tile was opened.")
            }
            // Adding a tile settles the zone, and a settle commits the geometry
            // transaction that is open: the person's drag or resize would be
            // committed (or dropped) under their hand. Never touch layout while
            // a gesture is live.
            func gestureRefusal() -> Reply? {
                canvas.isGeometryGestureActive
                    ? fail(.targetConflict, "gesture_active: the user is moving or resizing on the canvas. Nothing was opened; try again in a moment.")
                    : nil
            }
            if let refusal = gestureRefusal() { return refusal }
            // A lead keeps a few helper tiles on the canvas, not all of them: the
            // lead closes one to open another, because no rule will close it for
            // the lead.
            let open = supervisor.records.values.filter {
                supervisor.isLeadOpenedTile($0.id) && Self.isDescendant($0.id, of: agentId, in: supervisor.records)
            }.count
            if open >= AgentSupervisor.helperTileCap {
                return fail(.targetConflict, "helper_tile_limit: \(open) tiles opened with this tool are already on the canvas among your helpers and theirs (the limit is \(AgentSupervisor.helperTileCap)). Close one with array_close_agent_tile first.")
            }
            _beforeCommitHook?()
            if isCancelled() {
                remember(agentId: agentId, WorkspaceRecentOperation(requestId: requestId, op: .agentOpenTile, outcome: "cancelledBeforeEffect", tileId: nil))
                return .cancelled(result: nil)
            }
            guard supervisor.records[agentId]?.workspaceToolsEnabled == true else {
                return fail(.permissionDenied, "Access was revoked before the tile was opened.")
            }
            if let refusal = gestureRefusal() { return refusal }
            switch attachTile(for: target.id, parent: record, placement: nil, requireLeadZone: true, runtime: runtime, canvas: canvas) {
            case let .attached(newTile, newZone):
                tileId = newTile
                zoneId = newZone
                created = true
                supervisor.noteLeadOpenedTile(target.id, tile: newTile)
            case let .failed(message):
                if message.hasPrefix("durability_failed") { return fail(.durabilityFailed, message) }
                return fail(.unsupported, "\(message) Nothing was created.")
            }
        }

        func result(_ presentation: ArtifactOpenResult.Presentation, _ effects: WorkspacePresentationEffects) -> AgentTileOpenResult {
            AgentTileOpenResult(
                operationId: requestId, agentId: target.id, tileId: tileId, created: created, actualZoneId: zoneId,
                actualWorldRect: canvas.navigationTileSnapshot(for: tileId).map { CanvasWorldRect($0.worldFrame) },
                agentRunning: supervisor.isRunning(target.id), presentation: presentation, presentationEffects: effects,
                revision: WorkspaceRevision(epoch: epoch, structure: runtime.structuralRevision))
        }
        remember(agentId: agentId, WorkspaceRecentOperation(
            requestId: requestId, op: .agentOpenTile, outcome: created ? "created" : "existing", tileId: tileId))
        // Cancellation after the effect: report what happened, present nothing.
        if isCancelled() {
            return .cancelled(result: Self.jsonObject(result(.deferred, .allPreserved)))
        }
        var presentation: ArtifactOpenResult.Presentation = .deferred
        var effects = WorkspacePresentationEffects.allPreserved
        if grant.policy.requestsAnyChange {
            _beforePresentationHook?()
            guard supervisor.records[agentId]?.workspaceToolsEnabled == true else {
                return fail(.permissionDenied, "Access was revoked before the presentation.")
            }
            (presentation, effects) = present(
                tileId: tileId, policy: grant.policy, generationAtDispatch: generationAtDispatch, runtime: runtime, canvas: canvas)
        }
        guard let object = Self.jsonObject(result(presentation, effects)) else {
            return .error(WorkspaceAPIError(code: .unsupported, message: "Result could not be encoded."))
        }
        return .result(object)
    }

    // MARK: - agent.close_tile

    func closeAgentTile(
        agentId: AgentID, record: AgentRecord, ownHandle: CheckoutHandle, requestId: String,
        payload: [String: Any], runtime: WorkspaceRuntime, canvas: CanvasNSView,
        isCancelled: () -> Bool = { false }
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
                                      target: target, requested: .preserveAll, requestId: requestId,
                                      isCancelled: isCancelled) {
        case let .granted(value): grant = value
        case let .refused(reply): return reply
        }
        func fail(_ code: WorkspaceAPIError.Code, _ message: String) -> Reply {
            .error(WorkspaceAPIError(code: code, message: message, approvalRequestId: grant.approvalRequestId))
        }
        func resultObject(tileId: UUID?, closed: Bool) -> [String: AnyHashableJSON]? {
            Self.jsonObject(AgentTileCloseResult(
                operationId: requestId, agentId: target.id, tileId: tileId, closed: closed,
                agentRunning: supervisor.isRunning(target.id),
                revision: WorkspaceRevision(epoch: epoch, structure: runtime.structuralRevision)))
        }
        func reply(tileId: UUID?, closed: Bool) -> Reply {
            remember(agentId: agentId, WorkspaceRecentOperation(
                requestId: requestId, op: .agentCloseTile, outcome: closed ? "closed" : "alreadyClosed", tileId: tileId))
            guard let object = resultObject(tileId: tileId, closed: closed) else {
                return .error(WorkspaceAPIError(code: .unsupported, message: "Result could not be encoded."))
            }
            // A cancel after the effect reports the committed result.
            return isCancelled() && closed ? .cancelled(result: object) : .result(object)
        }
        guard let tileId = target.tileId else { return reply(tileId: nil, closed: false) }
        if let view = canvas.tileRecord(for: tileId) {
            guard view.kind == .managedAgent else {
                return fail(.unsupported, "not_an_agent_tile: that agent's tile is not a managed-agent tile; nothing was changed.")
            }
            if let activity = helperTileUserActivity(tileId, target.id) {
                return fail(.targetConflict, activity.message)
            }
        } else if persistedCanvasHolds(tileId, of: target) {
            // Saved, but not mounted (another workspace, a zone that is not
            // loaded): editing a canvas nobody has mounted is not this operation's.
            return fail(.unsupported, "zone_unhydrated: that agent's tile is not installed in this workspace right now; nothing was changed.")
        }
        // Otherwise the record names a tile that is on no canvas and in no saved
        // canvas: the leftover of a close that removed the tile and then could not
        // save the agent's unbinding. Closing it finishes that close, so a retry
        // after a durability failure succeeds instead of being refused forever.
        guard supervisor.records[agentId]?.workspaceToolsEnabled == true else {
            return fail(.permissionDenied, "Access was revoked before the tile was closed.")
        }
        _beforeCommitHook?()
        if isCancelled() {
            remember(agentId: agentId, WorkspaceRecentOperation(requestId: requestId, op: .agentCloseTile, outcome: "cancelledBeforeEffect", tileId: tileId))
            return .cancelled(result: nil)
        }
        do {
            try supervisor.foldBack(target.id)
        } catch {
            return fail(.durabilityFailed, "The tile could not be closed: \(error.localizedDescription) The agent was not touched; closing it again finishes the job.")
        }
        guard canvas.tileRecord(for: tileId) == nil, supervisor.records[target.id]?.tileId == nil else {
            return fail(.outcomeUnknown, "The tile is still bound after the close. Check agent.find before retrying.")
        }
        return reply(tileId: tileId, closed: true)
    }
}
