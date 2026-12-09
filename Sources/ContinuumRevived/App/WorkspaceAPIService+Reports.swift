import ContinuumRevivedCore
import Foundation

extension WorkspaceAPIService {
    /// `.plans/102` P2a, `agent.report`: the caller files a report on its own
    /// work. Self-only by construction (the request names no agent), so another
    /// agent's token can only ever file on that other agent. Record only: never
    /// presents, navigates or touches a runner.
    func fileReport(agentId: AgentID, ownHandle: CheckoutHandle, payload: [String: Any]) -> Reply {
        guard case .allowed = WorkspaceToolGrantEvaluator.evaluate(
            agentId: agentId, op: .agentReport, checkout: ownHandle, requested: .preserveAll,
            grants: grants[agentId] ?? [], currentGeneration: revocationGeneration(for: agentId)) else {
            return .error(WorkspaceAPIError(code: .permissionDenied, message: "This agent may not file a report."))
        }
        switch AgentReport.validated(payload: payload) {
        case .failure(let error):
            return .error(error)
        case .success(let report):
            guard supervisor.fileReport(report, for: agentId), let object = Self.jsonObject(AgentReportResult(recorded: true)) else {
                return .error(WorkspaceAPIError(code: .unsupported, message: "The report could not be recorded."))
            }
            postReportOnAssignedCards(agentId)
            return .result(object)
        }
    }

    /// `.plans/102` P2a, `agent.status`: the caller declares what it is doing.
    /// Stored as DECLARED, beside (never merged into) the observed status.
    func declareStatus(agentId: AgentID, ownHandle: CheckoutHandle, payload: [String: Any]) -> Reply {
        guard case .allowed = WorkspaceToolGrantEvaluator.evaluate(
            agentId: agentId, op: .agentStatus, checkout: ownHandle, requested: .preserveAll,
            grants: grants[agentId] ?? [], currentGeneration: revocationGeneration(for: agentId)) else {
            return .error(WorkspaceAPIError(code: .permissionDenied, message: "This agent may not post a status."))
        }
        // `.plans/119` S2: what the lead understood a request to be.
        let statement: AgentSupervisor.LeadAskStatement?
        switch AgentSupervisor.leadAskStatement(payload["ask"]) {
        case .failure(let error): return .error(error)
        case .success(let value): statement = value
        }
        // `.plans/119` S4: the ask a question is about.
        var about: UUID?
        if let raw = payload["askId"] {
            guard let id = (raw as? String).flatMap(UUID.init(uuidString:)), supervisor.isOpenLeadAsk(id, of: agentId) else {
                return .error(WorkspaceAPIError(code: .invalidRequest, message: "askId must name an open ask of yours, from openAsks. Nothing was recorded."))
            }
            about = id
        }
        switch AgentDeclaredStatus.validated(payload: payload, at: Date()) {
        case .failure(let error):
            return .error(error)
        case .success(var status):
            if let plan = status.plan {
                switch supervisor.resolveLeadPlan(plan, for: agentId) {
                case .failure(let error): return .error(error)
                case .success(let resolved): status.plan = resolved
                }
            }
            var askId: UUID?
            if let statement {
                switch supervisor.stateLeadAsk(statement, for: agentId) {
                case .failure(let error): return .error(error)
                case .success(let id): askId = id
                }
            }
            guard supervisor.declareStatus(status, for: agentId),
                  let recorded = supervisor.records[agentId]?.declaredStatus, var object = Self.jsonObject(recorded) else {
                return .error(WorkspaceAPIError(code: .unsupported, message: "The status could not be recorded."))
            }
            // A merge without a question settles none: the joined ask keeps its own.
            if recorded.needsYou != nil || about != nil || statement?.mergeInto == nil {
                supervisor.noteLeadDecision(recorded, askId: about ?? askId, for: agentId)
            }
            if let askId { object["askId"] = AnyHashableJSON(any: askId.uuidString) }
            if statement != nil || status.plan != nil || supervisor.hasLeadDecisions(agentId), supervisor.effectiveMode(for: agentId) == .managed, supervisor.records[agentId]?.parentAgentID == nil {
                object["openAsks"] = AnyHashableJSON(any: supervisor.openLeadAskSummary(for: agentId))
            }
            if status.plan != nil, statement == nil {
                object["note"] = AnyHashableJSON(any: "plan is being retired: the user sees your asks instead. State what you understood each request to be with ask {understood, doing, doneWhen}.")
            }
            return .result(object)
        }
    }

    /// `.plans/102`: managed lead decisions, then the opt-in report policy.
    /// Free agents with short reports off retain the empty P1 reply.
    func hookReply(for record: AgentRecord, payload: [String: Any]) -> [String: Any] {
        var reply: [String: Any] = [:]
        if let output = supervisor.managedHookReply(for: record, payload: payload) {
            reply[WorkspaceAgentHook.hookOutputKey] = output
        } else if shortReportsEnabled(),
                  let output = WorkspaceAgentHook.reportPushBack(payload: payload, callerHasParent: record.parentAgentID != nil) {
            if record.harness != .codex || supervisor.claimCodexHookPushBack(for: record.id, payload: payload) {
                reply[WorkspaceAgentHook.hookOutputKey] = output
            }
        }
        // An opted-in hook needs proof the host still owns this launch's policy.
        // A restarted host cannot acknowledge an orphaned running process.
        if let policy = supervisor.chooserHookPolicy(for: record) { reply["chooserPolicy"] = policy }
        return reply
    }

    /// `operation.get`'s child result. Off, exactly the courier plus any
    /// filed `report`. On, a filed report takes the final text's place, so the
    /// parent reads the short form; the full text stays on the child's tile.
    func childResultForParent(_ file: SpawnResultFile) -> OperationChildResult {
        var result = OperationChildResult(file)
        if result.report != nil, shortReportsEnabled() {
            result.finalText = nil
            result.finalTextTruncated = nil
        }
        return result
    }
}
