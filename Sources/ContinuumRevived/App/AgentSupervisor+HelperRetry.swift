import ContinuumRevivedCore

extension AgentSupervisor {
    /// Why `retryOf` may not name `childId`. A replaced helper names the one
    /// to retry instead.
    func retryRefusal(_ childId: AgentID, from parentId: AgentID) -> String {
        if records[childId]?.parentAgentID == parentId, let new = records[childId]?.supersededBy {
            let name = records[new]?.humanDisplayName ?? "its replacement"
            return "retryOf names a helper already replaced by \(name) (\(new.rawValue.uuidString)). Retry that one instead."
        }
        return "retryOf must name your failed, stopped or errored child, with no active turn."
    }

    /// Current activity wins over an older terminal failure. Native mirrored
    /// children cannot be independently retried through the managed spawn path.
    func mayRetry(_ childId: AgentID, from parentId: AgentID) -> Bool {
        guard let child = records[childId], child.parentAgentID == parentId,
              child.capabilities != .observedReadOnly, child.supersededBy == nil,
              !isRunning(childId) else { return false }
        // Stop closes presence synchronously; some CLIs never emit a closing
        // turn event after being killed. Prefer that current fact to an older
        // successful/failed turn, falling back to the durable event on restore.
        if let phase = turnPresence(for: childId)?.phase {
            switch phase {
            case .failed, .settled(.stoppedByUser), .settled(.interrupted), .settled(.processLost): return true
            case .idle: break
            default: return false
            }
        }
        guard let terminal = child.latestTerminalEvent else { return false }
        switch terminal.outcome {
        case .failed, .interrupted, .cancelled, .runtimeError: return true
        case .succeeded: return false
        }
    }
}
