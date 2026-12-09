import ContinuumRevivedCore
import Foundation

extension WorkspaceAPIService {
    /// `agent.stop`: a lead stops helpers it created. Live 2026-11-20: "pause all
    /// agents rn" got "open the helper in the inbox and press Stop", because the
    /// only tool that reached a helper, `agent.message`, queues behind its turn.
    ///
    /// This is the teardown stop (`AgentSupervisor.stop`): the helper's process
    /// ends before this returns. Every message a lead, peer or person queued for
    /// it, and a usage pause's continuation, is withdrawn, so nothing they sent
    /// starts it later (`stopHelperWork`); results from its own helpers are still
    /// delivered. A held helper is reported stopped, with what held it, never
    /// "alreadyIdle". A later message to the helper starts it
    /// again. Scope is the caller's own DESCENDANTS (children, their children,
    /// ...), nothing else; a target out of that scope is refused with a
    /// message that names nothing about other agents.
    func stopHelpers(agentId: AgentID, payload: [String: Any], isCancelled: () -> Bool) -> Reply {
        guard !isCancelled() else { return .error(WorkspaceAPIError(code: .unsupported, message: "Stop request cancelled.")) }
        let wantsAll = (payload["all"] as? Bool) == true
        let rawTarget = (payload["agentId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard wantsAll != (rawTarget?.isEmpty == false) else {
            return .error(WorkspaceAPIError(code: .invalidRequest, message: "Pass agentId for one helper, or all=true for every helper you created, not both and not neither."))
        }
        func isDescendant(_ id: AgentID) -> Bool {
            var seen: Set<AgentID> = []
            var cursor = supervisor.records[id]?.parentAgentID
            while let parent = cursor, seen.insert(parent).inserted {
                if parent == agentId { return true }
                cursor = supervisor.records[parent]?.parentAgentID
            }
            return false
        }
        var targets: [AgentID]
        if wantsAll {
            targets = supervisor.records.keys.filter { isDescendant($0) }
        } else {
            guard let rawTarget, let uuid = UUID(uuidString: rawTarget), isDescendant(AgentID(rawValue: uuid)) else {
                return .error(WorkspaceAPIError(code: .permissionDenied, message: "This agent may stop only helpers it created. That agent is not one of them."))
            }
            targets = [AgentID(rawValue: uuid)]
        }
        targets.sort { $0.rawValue.uuidString < $1.rawValue.uuidString }
        var stopped: [[String: Any]] = [], idle: [[String: Any]] = [], stillQueued: [[String: Any]] = []
        for id in targets {
            var entry: [String: Any] = ["agentId": id.rawValue.uuidString, "name": supervisor.records[id]?.humanDisplayName ?? ""]
            // A held helper is not idle: its waiting messages would start a turn later.
            let hold = supervisor.isRunning(id) ? nil : supervisor.queueHold(for: id)
            let done = supervisor.stopHelperWork(id)
            if done.withdrawn > 0 { entry["withdrawnMessages"] = done.withdrawn }
            if done.wasRunning || done.withdrawn > 0 || done.endedUsagePause {
                if let hold { entry["was"] = hold.message }
                if done.endedUsagePause { entry["usagePauseEnded"] = true }
                stopped.append(entry)
            } else {
                idle.append(entry)
            }
            if done.resultsLeft > 0 {
                var left = entry
                left["queued"] = done.resultsLeft
                left["note"] = "\(done.resultsLeft) result(s) from its own helpers stay queued and are still delivered to it; that starts a turn to read them."
                stillQueued.append(left)
            }
        }
        var result: [String: AnyHashableJSON] = [
            "stopped": AnyHashableJSON(any: stopped),
            "alreadyIdle": AnyHashableJSON(any: idle),
        ]
        if !stillQueued.isEmpty { result["stillQueued"] = AnyHashableJSON(any: stillQueued) }
        return .result(result)
    }
}
