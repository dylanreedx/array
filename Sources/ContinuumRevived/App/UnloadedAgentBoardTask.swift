import ContinuumRevivedCore
import Foundation

/// A board hand-off to an agent whose tile view is not on the canvas (its zone
/// is below the live tier, or its tile is still a loading placeholder).
///
/// The task chip is only a view of a durable fact: the agent's saved composer
/// draft. The tile reads that draft when it attaches, so writing it directly is
/// the whole hand-off. Looking up a live view and giving up, as the post-commit
/// sync used to, left a stale chip ready to send after an unassign and no chip
/// at all after an assign.
enum UnloadedAgentBoardTask {
    /// The same result `AgentComposerView.prepareBoardTask` leaves in the draft:
    /// the card snapshot, task-owned images copied into the agent's attachment
    /// store, and the user's own text and images untouched. Never sends.
    static func stage(
        boardID: UUID,
        card: BoardCard,
        revision: UInt64,
        agentID: AgentID,
        boardAttachments: BoardAttachmentStore,
        composerAttachments: AgentComposerAttachmentStore,
        drafts: AgentComposerDraftStore
    ) async throws {
        var copied: [AgentComposerDraftImageAttachment] = []
        for image in card.attachments {
            let data = try await boardAttachments.read(boardID: boardID, attachmentID: image.id)
            let validation = try AgentComposerImageValidation(
                validatedContentType: image.contentType, pixelWidth: image.pixelWidth,
                pixelHeight: image.pixelHeight, byteCount: UInt64(data.count))
            let stored = try await composerAttachments.importValidatedPastedImage(
                data, displayName: image.filename, validation: validation, forDraftOf: agentID)
            copied.append(stored.draftAttachment)
        }
        var draft = await drafts.load(for: agentID)
            ?? ContinuumRevivedCore.AgentComposerDraft(text: "", selection: 0..<0, updatedAt: Date())
        if let previous = draft.taskContext {
            draft.imageAttachments.removeAll { previous.imageAttachmentIDs.contains($0.attachmentID) }
        }
        draft.imageAttachments.append(contentsOf: copied)
        draft.taskContext = BoardTaskContext(
            boardID: boardID, card: card, revision: revision,
            imageAttachmentIDs: copied.map(\.attachmentID))
        draft.updatedAt = Date()
        await drafts.save(draft, for: agentID)
        try await drafts.flushReportingFailure(agentID: agentID)
    }

    /// Removes only this card's context and the images it owns.
    static func clear(boardID: UUID, cardID: UUID, agentID: AgentID, drafts: AgentComposerDraftStore) async {
        guard var draft = await drafts.load(for: agentID),
              let context = draft.taskContext,
              context.boardID == boardID, context.cardID == cardID else { return }
        draft.imageAttachments.removeAll { context.imageAttachmentIDs.contains($0.attachmentID) }
        draft.taskContext = nil
        draft.updatedAt = Date()
        await drafts.save(draft, for: agentID)
        try? await drafts.flushReportingFailure(agentID: agentID)
    }
}
