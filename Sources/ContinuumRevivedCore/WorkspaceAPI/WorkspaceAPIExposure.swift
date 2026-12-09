import Foundation

/// An explicit API decision for every persisted agent/tile/zone/board field. The
/// census comes from the models' actual Codable keys, including tile metadata;
/// adding a key forces a decision even for runtime state and legacy wire keys.
public enum WorkspaceAPIExposure {
    public enum Decision: Equatable, Sendable {
        case `internal`
        case notExposed(String)
        case exposed(WorkspaceAPIOp)
    }

    public static var fields: Set<String> {
        Set(AgentRecord.CodingKeys.allCases.map { "agent.\($0.rawValue)" }
            + AgentDelegationContext.CodingKeys.allCases.map { "agent.delegationContext.\($0.rawValue)" }
            + Tile.CodingKeys.allCases.map { "tile.\($0.rawValue)" }
            + TileMetadata.CodingKeys.allCases.map { "tile.metadata.\($0.rawValue)" }
            + ZonePlacement.CodingKeys.allCases.map { "zone.\($0.rawValue)" }
            + Board.CodingKeys.allCases.map { "board.\($0.rawValue)" }
            + BoardCard.CodingKeys.allCases.filter { $0 == .comments || $0 == .assignees }.map { "boardCard.\($0.rawValue)" }
            + BoardComment.CodingKeys.allCases.map { "boardComment.\($0.rawValue)" }
            + BrowserActionResult.CodingKeys.allCases.map { "browserActionResult.\($0.rawValue)" })
    }

    // No fallback classification: a new field must be considered deliberately.
    public static let decisions: [String: Decision] = [
        "browserActionResult.actionId": .internal,
        "browserActionResult.retrySessionId": .internal,
        "browserActionResult.state": .internal,
        "browserActionResult.effects": .internal,
        "browserActionResult.retry": .internal,
        "browserActionResult.freshSnapshotRequired": .internal,
        "browserActionResult.deliveredCharacters": .internal,
        "agent.schemaVersion": .internal,
        "agent.id": .internal,
        "agent.displayName": .exposed(.agentUpdate),
        "agent.displayNameSource": .internal,
        "agent.namingRequest": .internal,
        "agent.helperNaming": .internal, // Local task evidence and provider hints, owned by the host.
        "agent.role": .notExposed("Changing an existing agent's role is not an API update."),
        "agent.harness": .notExposed("Changing an existing harness requires the native settings flow."),
        "agent.mode": .notExposed("App-wide Settings policy owns the next-turn target; helpers and Pi remain free."),
        "agent.model": .notExposed("Existing-agent provider settings are native UI only."),
        "agent.thinking": .exposed(.agentDelegate),
        "agent.cwd": .notExposed("Changing an existing agent's home is native UI only."),
        "agent.projectRoot": .internal,
        "agent.checkoutRoot": .internal,
        "agent.homeRelativePath": .notExposed("Changing an existing agent's home is native UI only."),
        "agent.lastObservedWhere": .internal,
        "agent.worktreeId": .internal,
        "agent.worktreeBranch": .internal,
        "agent.projectId": .internal,
        "agent.parentAgentID": .internal,
        "agent.capabilities": .internal,
        "agent.sourceItemId": .internal,
        "agent.spawnResultHandle": .internal,
        "agent.delegationContext": .internal, // Original brief, the lead's contract (both set once by agent.delegate, never edited), retry lineage and checkout baseline; host-owned.
        // These are creation/retry provenance and launch state, never mutable
        // properties granted by agent.update. Audit each real nested wire key.
        "agent.delegationContext.brief": .internal,
        "agent.delegationContext.baseHead": .internal,
        "agent.delegationContext.retryOf": .internal,
        "agent.delegationContext.createdWorktree": .internal,
        "agent.delegationContext.returnedCheckoutTip": .internal,
        "agent.delegationContext.checkoutNotice": .internal,
        "agent.delegationContext.contract": .internal,
        "agent.delegationContext.chooserWriteRequest": .internal,
        "agent.delegationContext.chooserWriteInProgress": .internal,
        "agent.delegationContext.contextDietRequested": .internal,
        "agent.workspaceToolsEnabled": .notExposed("Only the user may grant workspace-tool access."),
        "agent.identityColor": .exposed(.agentUpdate),
        "agent.automaticCharacterIndex": .internal,
        "agent.pendingTitleNotice": .internal,
        "agent.characterName": .exposed(.agentUpdate),
        "agent.parentRelativeOrdinal": .internal,
        "agent.supersededBy": .internal,
        "agent.nextChildOrdinal": .internal,
        "agent.createdAtReferenceInterval": .internal,
        "agent.lastActivityAtReferenceInterval": .internal,
        "agent.latestPromptAtReferenceInterval": .internal,
        "agent.latestTurnAtReferenceInterval": .internal,
        "agent.failedAtReferenceInterval": .internal,
        "agent.runCompletedAtReferenceInterval": .internal,
        "agent.latestTerminalEvent": .internal,
        "agent.acknowledgedTerminalSequence": .internal,
        "agent.lastVisitedAtReferenceInterval": .internal,
        "agent.tileId": .exposed(.agentOpenTile), // agent.close_tile clears it again; both only for the caller's own descendants.
        "agent.pinned": .notExposed("Helper tile pin is controlled by the internal sidebar lifecycle API."),
        "agent.helperTileOpenedAtReferenceInterval": .internal,
        "agent.lastContextWindow": .internal,
        "agent.contextEpoch": .internal,
        "agent.inFlightCompaction": .internal,
        "agent.codexThreadId": .internal,
        "agent.providerSessionId": .internal,
        "agent.resolvedModelId": .internal,
        "agent.providerContextWindows": .internal,
        "agent.pendingSessionForkFrom": .internal,
        "agent.externalSession": .internal,
        "agent.settledOverride": .notExposed("Settling agents is a user-owned lifecycle action."),
        "agent.settledAtReferenceInterval": .internal,
        "agent.snoozedUntilReferenceInterval": .notExposed("Snoozing agents is native UI only."),
        "agent.archivedAtReferenceInterval": .notExposed("Archiving agents is native UI only."),
        "agent.snoozedAtReferenceInterval": .internal,
        "agent.closeRequestedAtReferenceInterval": .internal,
        "agent.lastReport": .internal, // Written by the agent about itself (agent.report); not user-editable.
        "agent.managedBriefedSessions": .internal,
        "agent.leadPlanCollapsed": .internal, // Host UI disclosure preference.
        "agent.declaredStatus": .internal, // Written by the agent about itself (agent.status); not user-editable.

        "tile.id": .internal,
        "tile.kind": .internal,
        "tile.title": .notExposed("Renaming existing tiles is native UI only; a board tile's title follows its board's (board.title)."),
        "tile.frame": .exposed(.canvasApply),
        "tile.zPosition": .notExposed("Direct stacking edits are native UI only."),
        "tile.zIndex": .internal, // Legacy decode-only rank.
        "tile.zoneId": .exposed(.canvasApply), // Membership may follow a move.
        "tile.runtimeRef": .internal,
        "tile.bare": .notExposed("Set by dragging a tile out of every zone; canvas.apply moves tiles within zones."),
        "tile.metadata": .internal, // Its fields are audited individually below.
        "tile.metadata.launchProfileId": .notExposed("Retargeting an existing terminal is native UI only."),
        "tile.metadata.projectRelativeCwd": .notExposed("Retargeting an existing terminal is native UI only."),
        "tile.metadata.url": .exposed(.browserNavigate),
        "tile.metadata.noteId": .internal,
        "tile.metadata.filePath": .internal,
        "tile.metadata.documentLocation": .internal,
        "tile.metadata.browserOwnerAgentId": .internal,
        "tile.metadata.browserControlPaused": .internal,
        "tile.metadata.browserProfileId": .notExposed("Browser-profile selection is native UI only."),
        "tile.metadata.iosPreviewAutomationOwnership": .internal,
        "tile.metadata.iosPreviewDeviceID": .notExposed("Selection changes remain native UI; device.open fixes the device when creating an owned tile."),
        "tile.metadata.linearTeamKey": .notExposed("Ticket-queue configuration is native UI only."),
        "tile.metadata.linearTeamId": .internal,
        "tile.metadata.linearQuery": .notExposed("Ticket-queue configuration is native UI only."),
        "tile.metadata.reviewId": .internal,
        "tile.metadata.diffSource": .notExposed("Diff configuration is native UI only."),
        "tile.metadata.baseBranch": .notExposed("Diff configuration is native UI only."),
        "tile.metadata.branch": .notExposed("Diff configuration is native UI only."),
        "tile.metadata.filesystemProjectId": .internal,
        "tile.metadata.filesystemCheckoutRootPath": .internal,
        "tile.metadata.filesystemHomeRelativePath": .notExposed("Changing an existing tile's home is native UI only."),
        "tile.metadata.filesystemWherePath": .internal,
        "tile.metadata.worktreeId": .internal,
        "tile.metadata.agentSoundOverrides": .notExposed("Per-agent sound preferences are native UI only."),
        "tile.metadata.agentTerminalFace": .notExposed("Switching an agent tile's face is native UI only."),
        "tile.metadata.markdownDocumentMode": .notExposed("Editor-mode selection is native UI only."),
        "tile.metadata.boardViewState": .notExposed("Board library presentation stays user-owned."),
        "tile.metadata.fileEditorViewState": .notExposed("Editor presentation and cursor state stay user-owned."),
        "tile.metadata.boardId": .internal,
        "tile.metadata.sharedAgent": .internal, // Written when a share link is opened; the owner's Mac owns the agent.
        "tile.metadata.sharedPortal": .internal, // Written when a portal link is opened; the owner's Mac owns every tile in it.
        "tile.metadata.sharedTile": .internal, // Written when a share link is opened; the owner's Mac owns the tile.

        "zone.zoneId": .internal,
        "zone.projectId": .notExposed("Changing a zone's project is native UI only."),
        "zone.homeRelativePath": .notExposed("Changing a zone's home is native UI only."),
        "zone.origin": .notExposed("The API moves tiles, not zones."),
        "zone.size": .notExposed("The API resizes tiles, not zones."),
        "zone.color": .notExposed("Zone colour is deferred beyond the agent-colour release."),
        "zone.collapsed": .notExposed("Zone collapse is native UI only."),
        "zone.hydrationPolicy": .notExposed("Zone residency preferences are native UI only."),
        "zone.autoLayoutMode": .notExposed("Zone layout preferences are native UI only."),
        "zone.name": .notExposed("Zone renaming is native UI only."),
        "zone.navKey": .notExposed("Navigation-key assignment is native UI only."),
        "zone.zPosition": .notExposed("Zone stacking is native UI only."),
        "zone.sharedAreaId": .internal, // Host-owned anchor of a shared area's zone.

        "board.schemaVersion": .internal,
        "board.id": .internal, // Minted by board.manage create; never caller-chosen.
        "board.title": .exposed(.boardManage), // create and rename.
        "board.revision": .internal, // Concurrency token, bumped only by BoardEngine.
        "board.columns": .notExposed("Column structure stays user-managed; board.manage create uses the default columns."),
        "board.cards": .exposed(.boardApply),
        "boardCard.assignees": .exposed(.boardApply),
        "boardCard.comments": .exposed(.boardApply),
        "boardComment.id": .internal,
        "boardComment.authorID": .internal,
        "boardComment.authorName": .internal,
        "boardComment.createdAt": .internal,
        "boardComment.authorColour": .internal,
        "boardComment.authorCharacter": .internal,
        "boardComment.body": .exposed(.boardApply),
    ]

    public static func violations(
        fields: Set<String> = Self.fields,
        decisions: [String: Decision] = Self.decisions,
        exposedOperations: Set<WorkspaceAPIOp> = WorkspaceMCPToolCatalog.exposedOperations
    ) -> [String] {
        var failures = fields.subtracting(decisions.keys).sorted().map { "Unclassified field: \($0)" }
        failures += Set(decisions.keys).subtracting(fields).sorted().map { "Stale API decision: \($0)" }
        for (field, decision) in decisions.sorted(by: { $0.key < $1.key }) {
            switch decision {
            case .internal: break
            case let .notExposed(reason):
                if reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    failures.append("Missing notExposed reason: \(field)")
                }
            case let .exposed(operation):
                if !exposedOperations.contains(operation) {
                    failures.append("No published tool for \(field): \(operation.rawValue)")
                }
            }
        }
        return failures
    }
}
