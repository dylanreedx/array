import AppKit
import ContinuumRevivedCore
import Foundation

/// The closing journal read of a launch is one snapshot, but each lead's release
/// awaits the queue. A helper deleted during one lead's await takes its journal
/// rows with it; the next lead must not run on a row that is gone.
@MainActor
enum HelperReleaseRevalidateChecks {
    struct Failure: Error { let message: String }

    static func run() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("helper-release-revalidate-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let support = root.appendingPathComponent("support")
        let checkout = root.appendingPathComponent("checkout")
        try fm.createDirectory(at: checkout, withIntermediateDirectories: true)
        let store = AgentStore(applicationSupportDirectory: support)
        try fm.createDirectory(at: store.layout.agentsDirectory, withIntermediateDirectories: true)
        let date = Date()
        var leads: [AgentID] = []
        var rows: [AgentID: SpawnResultFile.Delivery] = [:]
        for i in 0..<2 {
            let id = AgentID(rawValue: UUID())
            leads.append(id)
            var record = AgentRecord(id: id, displayName: "Lead \(i)", harness: .claudeCode, model: "fixture", thinking: "none",
                cwd: checkout.path, projectId: UUID(), createdAt: date, lastActivityAt: date)
            record.workspaceToolsEnabled = true
            try JSONCodec.makeEncoder().encode(record).write(to: store.layout.agentFile(id: id))
            var row = SpawnResultFile.Delivery(helper: UUID(), turn: "turn", recipient: id.rawValue,
                wakeID: UUID(), text: "Helper finished", now: date)
            row.phase = .delivered
            try SpawnResultFile.saveDelivery(row, parentCwd: checkout.path)
            rows[id] = row
        }
        let supervisor = AgentSupervisor(store: store, makeRunner: { _ in ScriptedAgentRunner(script: []) },
            warn: { _ in }, nameTitlerCommand: { _ in nil },
            submissionRecoveryStore: AgentComposerDraftStore(applicationSupportDirectory: support))
        supervisor.helperCompletionEnabled = { _ in true }
        defer { supervisor.stopAll() }
        // While one lead's release was awaited, the other lead's helper was deleted.
        var deleted: Set<AgentID> = []
        supervisor.qaAfterWakeRelease = { released in
            for other in leads where other != released && !deleted.contains(other) {
                deleted.insert(other)
                if let row = rows[other], let url = SpawnResultFile.deliveryURL(
                    parentCwd: checkout.path, helper: row.helper, turn: row.turn, recipient: row.recipient) {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
        let app = AppDelegate()
        app.agentSupervisor = supervisor
        let canvas = CanvasState(viewport: .init(x: 0, y: 0, zoom: 1), tiles: [], groups: [], lastActiveTileId: nil)
        try app.mountWorkspaceSceneAtBoot(canvasView: CanvasNSView(canvasState: canvas), spawner: nil,
            projectStore: nil, canvasState: canvas, installsGlobalEventMonitors: false)
        for _ in 0..<500 where supervisor.qaWakeReleaseLeads.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(500))
        let released = supervisor.qaWakeReleaseLeads
        print("METRIC helper release revalidate leads=\(leads.count) released=\(released.count) deleted=\(deleted.count)")
        guard !released.isEmpty else { throw Failure(message: "no lead's wakes were released at all: the scenario did not run") }
        guard released.count == 1 else {
            throw Failure(message: "\(released.count) leads were released although the second lead's journal row was deleted during the first's await")
        }
        print("MATRIX-NOTE: --helper-release-revalidate-check passed: a lead whose helper row was deleted while an earlier lead's release awaited was not released.")
    }
}
