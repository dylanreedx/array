import ContinuumRevivedCore
import Foundation

/// `agent.open_tile` / `agent.close_tile`: the wire contract a lead depends on.
/// The behaviour is witnessed through the production API by the app's
/// `--workspace-api-helper-tile-check`; this is the pure half.
func runWorkspaceAPIHelperTileContractChecks() {
    expect(WorkspaceAPIOp(rawValue: "agent.open_tile") == .agentOpenTile
           && WorkspaceAPIOp(rawValue: "agent.close_tile") == .agentCloseTile,
           "helper tiles: both operations keep their wire names")

    // Same grant model as canvas.apply: approval gated, outside the session preset.
    for op in [WorkspaceAPIOp.agentOpenTile, .agentCloseTile] {
        expect(WorkspaceAPIOp.approvalGatedOperations.contains(op) && !WorkspaceAPIOp.sessionPresetOperations.contains(op),
               "helper tiles: \(op.rawValue) is approval gated and outside the session preset")
    }
    let principal = AgentID(rawValue: UUID())
    let own = CheckoutHandle.derive(canonicalRoot: "/tmp/helper-tile-own")
    let preset = WorkspaceToolGrant.phase1Preset(agentId: principal, checkout: own, generation: 0)
    for op in [WorkspaceAPIOp.agentOpenTile, .agentCloseTile] {
        if case .allowed = WorkspaceToolGrantEvaluator.evaluate(
            agentId: principal, op: op, checkout: own, requested: .preserveAll, grants: [preset], currentGeneration: 0) {
            expect(false, "helper tiles: the session preset alone never allows \(op.rawValue)")
        } else {
            expect(true, "helper tiles: the session preset alone never allows \(op.rawValue)")
        }
    }

    // Requests: the default preserves everything; the short `presentation` key decodes.
    let agent = AgentID(rawValue: UUID())
    let decoder = JSONDecoder(), encoder = JSONEncoder()
    let plain = try! decoder.decode(AgentTileOpenRequest.self, from: Data(#"{"agentId":"\#(agent.rawValue.uuidString)"}"#.utf8))
    expect(plain.agentId == agent && plain.presentationPolicy == .preserveAll && !plain.presentationPolicy.requestsAnyChange,
           "helper tiles: an open with no presentation moves nothing")
    let asked = try! decoder.decode(AgentTileOpenRequest.self,
        from: Data(#"{"agentId":"\#(agent.rawValue.uuidString)","presentation":{"camera":"revealResult"}}"#.utf8))
    expect(asked.presentationPolicy.camera == .revealResult && asked.presentationPolicy.requestsAnyChange,
           "helper tiles: the short presentation key asks for a camera reveal")
    expect(try! decoder.decode(AgentTileOpenRequest.self, from: encoder.encode(asked)) == asked,
           "helper tiles: the open request round-trips")
    let close = AgentTileCloseRequest(agentId: agent)
    expect(try! decoder.decode(AgentTileCloseRequest.self, from: encoder.encode(close)) == close,
           "helper tiles: the close request round-trips")

    // Results: a repeat call can tell nothing changed; a close names the agent still running.
    let tile = UUID(), zone = UUID()
    let opened = AgentTileOpenResult(
        operationId: "op-1", agentId: agent, tileId: tile, created: false, actualZoneId: zone,
        actualWorldRect: CanvasWorldRect(x: 3608, y: 458, width: 640, height: 640), agentRunning: true,
        revision: WorkspaceRevision(epoch: "e", structure: 4))
    expect(try! decoder.decode(AgentTileOpenResult.self, from: encoder.encode(opened)) == opened && !opened.created,
           "helper tiles: the open result round-trips and reports created=false for a repeat")
    let closed = AgentTileCloseResult(
        operationId: "op-2", agentId: agent, tileId: nil, closed: false, agentRunning: true,
        revision: WorkspaceRevision(epoch: "e", structure: 5))
    expect(try! decoder.decode(AgentTileCloseResult.self, from: encoder.encode(closed)) == closed && closed.agentRunning,
           "helper tiles: the close result round-trips; a close with no tile says closed=false")

    // The refusal reasons a lead can branch on are the message prefixes.
    expect(HelperTileUserActivity.allCases.count == 7
           && HelperTileUserActivity.allCases.allSatisfy { $0.message.hasPrefix($0.rawValue + ":") }
           && Set(HelperTileUserActivity.allCases.map(\.rawValue)).count == 7,
           "helper tiles: every refusal reason is distinct and leads its message")

    // Published to both transports, with the argument a caller needs.
    for (name, op) in [("array_open_agent_tile", WorkspaceAPIOp.agentOpenTile), ("array_close_agent_tile", .agentCloseTile)] {
        let tool = WorkspaceMCPToolCatalog.tool(named: name)
        expect(tool != nil, "helper tiles: \(name) is in the shared tool catalogue")
        expect(tool?.operation == op, "helper tiles: \(name) maps to \(op.rawValue)")
    }
    print("WorkspaceAPIHelperTileContractChecks passed")
}
