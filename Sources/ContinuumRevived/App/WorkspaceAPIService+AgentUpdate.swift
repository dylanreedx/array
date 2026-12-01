import ContinuumRevivedAgentUI
import ContinuumRevivedCore
import Foundation

extension WorkspaceAPIService {
    /// Record mutation only: never opens, hydrates, navigates or touches a runner.
    /// Sets the identity colour, the display name, or both; the name follows the
    /// proactive/requested rule (`AgentRenameIntent`).
    func updateAgent(
        agentId: AgentID, record: AgentRecord, ownHandle: CheckoutHandle, requestId: String,
        payload: [String: Any], runtime: WorkspaceRuntime, canvas: CanvasNSView,
        isCancelled: () -> Bool
    ) -> Reply {
        let request: AgentUpdateRequest
        do {
            request = try JSONDecoder().decode(AgentUpdateRequest.self,
                from: JSONSerialization.data(withJSONObject: payload))
        } catch {
            return .error(WorkspaceAPIError(code: .invalidRequest, message: "agentId and at least one of identityColor (palette name or null), displayName with nameIntent (requested or proactive), or character (the name of an icon in the selected agent icon pack, or null) are required."))
        }
        // Plan 110: a character is named from the selected set, exactly as the set
        // spells it; the stored value is that spelling.
        var characterName = request.character
        if request.setsCharacter, let wanted = request.character {
            guard let theme = AgentCharacterController.shared.selectedTheme,
                  let index = AgentCharacterController.index(of: wanted, in: theme) else {
                let names = AgentCharacterController.shared.selectedTheme?.characters.map(\.name) ?? []
                return .error(WorkspaceAPIError(code: .invalidRequest, message: "character must name an icon in the selected agent icon pack, or be null. Allowed: \(names.joined(separator: ", "))."))
            }
            characterName = theme.characters[index].name
        }
        if request.setsIdentityColor, let color = request.identityColor, !ZoneColorConfig.palette.contains(color) {
            return .error(WorkspaceAPIError(code: .invalidRequest, message: "identityColor must be a palette name or null. Allowed: \(ZoneColorConfig.palette.joined(separator: ", "))."))
        }
        // The sidebar's and the tile's own rule (same sanitiser, same cap), so an
        // agent cannot store a name a person could not have typed.
        let label = request.displayName.flatMap(AgentSupervisor.sanitizedDisplayName)
        if request.displayName != nil, label == nil {
            return .error(WorkspaceAPIError(code: .invalidRequest, message: "displayName must contain visible text. Nothing was changed."))
        }
        let nameSource: AgentDisplayNameSource = request.nameIntent == .requested ? .requested : .agent
        let key = request.idempotencyKey ?? requestId
        var normalized = request
        normalized.idempotencyKey = nil
        guard let encoded = try? Self.encoder.encode(normalized) else {
            return .error(WorkspaceAPIError(code: .invalidRequest, message: "The update could not be encoded."))
        }
        let hash = String(decoding: encoded, as: UTF8.self)
        if let cached = agentUpdateIdempotency[agentId]?[key] {
            guard cached.payloadHash == hash else {
                return .error(WorkspaceAPIError(code: .idempotencyConflict, message: "This idempotencyKey was already used with a different request."))
            }
            return .result(Self.jsonObject(cached.result)!)
        }

        let isSelf = request.agentId == agentId
        // Resolve scope before an approval prompt or any target metadata can leak.
        func targetInScope() -> AgentRecord? {
            guard let target = supervisor.records[request.agentId].map(resolvedRecord) else { return nil }
            if isSelf { return target }
            // As in canvas.apply, legacy project stamps resolve through the
            // explicitly bound checkout, never the active project/controller.
            let knownProject = knownCheckouts()[ownHandle]?.projectId
            guard let ownProject = record.projectId ?? knownProject,
                  target.projectId == ownProject,
                  Self.ownCheckoutHandle(target) == ownHandle else { return nil }
            if let tile = target.tileId,
               canvas.installedZoneIds(containing: tile).contains(where: { canvas.projectId(forZone: $0) != ownProject }) {
                return nil
            }
            return target
        }
        guard let scopedTarget = targetInScope() else {
            return .error(WorkspaceAPIError(code: .permissionDenied, message: "This agent may not change that agent."))
        }
        // A name somebody chose only yields to a request. Checked before any
        // approval prompt, so the user is never asked to allow a refusal, and
        // again at commit in case a person renamed it meanwhile.
        func nameRefusal(_ target: AgentRecord) -> Reply? {
            guard let label else { return nil }
            if AgentName.isIdentifier(label, model: target.model, role: target.role, id: target.id.rawValue) {
                return .error(WorkspaceAPIError(code: .invalidRequest, message: "displayName must be a human title, not a model, role or agent id. Nothing was changed."))
            }
            if request.nameIntent == .proactive, target.displayNameSource.refusesProactiveRename {
                let who = target.displayNameSource == .manual ? "the user typed" : "was set on request"
                return .error(WorkspaceAPIError(code: .targetConflict, message: "This name \(who), so a proactive rename may not replace it. Rename only when the user (or the agent that asked) explicitly requests it, with nameIntent requested. Nothing was changed."))
            }
            if request.nameIntent == .proactive, let candidate = request.displayName,
               !supervisor.acceptsProactiveHelperTitle(candidate, for: target) {
                return .error(WorkspaceAPIError(code: .invalidRequest, message: "A helper title needs a brief-specific action and subject in two to five words."))
            }
            return nil
        }
        if let refusal = nameRefusal(scopedTarget) { return refusal }
        let generation = revocationGeneration(for: agentId)
        if !isSelf {
            // The exact canvas-write grant, not an inspect/delegate permission.
            let verdict = WorkspaceToolGrantEvaluator.evaluate(
                agentId: agentId, op: .canvasApply, checkout: ownHandle, requested: .preserveAll,
                grants: grants[agentId] ?? [], currentGeneration: generation)
            if case .allowed = verdict {} else {
                let promptId = UUID().uuidString
                // `targetInScope` proved the target is in this agent's own project.
                let decision = decideScope(ScopeApprovalPrompt(
                    requestId: promptId, agentId: agentId, agentDisplayName: record.displayName,
                    checkout: ownHandle, checkoutDisplayName: knownCheckouts()[ownHandle]?.displayName ?? record.displayName,
                    op: .canvasApply, relativePath: nil),
                    withinCallerProject: true)
                if isCancelled() { return cancelledAgentUpdate(agentId: agentId, requestId: requestId) }
                guard supervisor.records[agentId]?.workspaceToolsEnabled == true,
                      revocationGeneration(for: agentId) == generation else {
                    return .error(WorkspaceAPIError(code: .permissionDenied, message: "Workspace tools were revoked before approval completed."))
                }
                guard decision != .deny else {
                    return .error(WorkspaceAPIError(code: .scopeApprovalRequired, message: "The user has not allowed canvas writes. Nothing was applied.", approvalRequestId: promptId))
                }
                mint(WorkspaceToolGrant(
                    agentId: agentId, checkoutHandles: [ownHandle], operations: [.canvasApply],
                    presentationCeiling: .preserveAll,
                    issuer: decision == .allowOnce ? .userApprovalOnce(requestId: promptId) : Self.sessionIssuer(decision, requestId: promptId),
                    revocationGeneration: generation, singleUse: decision == .allowOnce))
            }
            consumeSingleUseApplyGrant(agentId: agentId, checkout: ownHandle)
        }

        _beforeCommitHook?()
        if isCancelled() { return cancelledAgentUpdate(agentId: agentId, requestId: requestId) }
        guard supervisor.records[agentId]?.workspaceToolsEnabled == true,
              revocationGeneration(for: agentId) == generation,
              let target = targetInScope() else {
            return .error(WorkspaceAPIError(code: .permissionDenied, message: "Access or target scope changed before the update."))
        }
        if let refusal = nameRefusal(target) { return refusal }
        var durability = AgentUpdateResult.Durability.unchanged
        if request.setsIdentityColor, target.identityColor != request.identityColor {
            guard supervisor.setIdentityColor(agentID: request.agentId, request.identityColor) else {
                remember(agentId: agentId, WorkspaceRecentOperation(requestId: requestId, op: .agentUpdate, outcome: "durabilityFailed"))
                return .error(WorkspaceAPIError(code: .outcomeUnknown, message: "durability_failed: the colour could not be saved. Re-query before retrying."))
            }
            durability = .committed
        }
        if request.setsCharacter, target.characterName != characterName {
            guard supervisor.setCharacterName(agentID: request.agentId, characterName) else {
                remember(agentId: agentId, WorkspaceRecentOperation(requestId: requestId, op: .agentUpdate, outcome: "durabilityFailed"))
                return .error(WorkspaceAPIError(code: .outcomeUnknown, message: "durability_failed: the icon could not be saved. Re-query before retrying."))
            }
            durability = .committed
        }
        if let label, target.displayName != label || target.displayNameSource != nameSource {
            guard supervisor.rename(agentID: request.agentId, to: label, source: nameSource, by: agentId) else {
                remember(agentId: agentId, WorkspaceRecentOperation(requestId: requestId, op: .agentUpdate, outcome: "durabilityFailed"))
                let colour = durability == .committed ? " The colour change was saved." : ""
                return .error(WorkspaceAPIError(code: .outcomeUnknown, message: "durability_failed: the name could not be saved.\(colour) Re-query before retrying."))
            }
            durability = .committed
        }
        let updated = supervisor.records[request.agentId] ?? target
        let result = AgentUpdateResult(
            operationId: requestId, agentId: request.agentId, identityColor: updated.identityColor,
            displayName: updated.humanDisplayName, nameSource: updated.displayNameSource.workspaceAPINameSource,
            character: updated.characterName,
            revision: WorkspaceRevision(epoch: epoch, structure: runtime.structuralRevision), durability: durability)
        remember(agentId: agentId, WorkspaceRecentOperation(requestId: requestId, op: .agentUpdate, outcome: durability.rawValue))
        agentUpdateIdempotency[agentId, default: [:]][key] = CachedAgentUpdate(payloadHash: hash, result: result)
        agentUpdateIdempotencyOrder[agentId, default: []].append(key)
        while (agentUpdateIdempotencyOrder[agentId]?.count ?? 0) > Self.idempotencyCapacity {
            let evicted = agentUpdateIdempotencyOrder[agentId]!.removeFirst()
            agentUpdateIdempotency[agentId]?[evicted] = nil
        }
        return .result(Self.jsonObject(result)!)
    }

    private func cancelledAgentUpdate(agentId: AgentID, requestId: String) -> Reply {
        remember(agentId: agentId, WorkspaceRecentOperation(requestId: requestId, op: .agentUpdate, outcome: "cancelledBeforeEffect"))
        return .cancelled(result: nil)
    }
}
