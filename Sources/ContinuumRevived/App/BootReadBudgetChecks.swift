import AppKit
import ContinuumRevivedCore

/// What a launch may read, counted at the production boot mount.
///
/// Two reads grew with the store until a launch took most of a minute: every
/// agent listed its checkout's whole helper-result journal on the main thread,
/// and every Codex agent read up to 8 MB of its rollout to find the reading on
/// the last line. The budgets are per journal and per agent, not per second.
/// RED with `CONTINUUM_LEGACY_DELIVERY_SCAN=1` or
/// `CONTINUUM_LEGACY_ROLLOUT_SCAN=1`, GREEN without.
@MainActor
enum BootReadBudgetChecks {
    struct Failure: Error { let message: String }
    static func expect(_ value: Bool, _ message: String) throws {
        if !value { throw Failure(message: message) }
    }

    static func run() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("boot-read-budget-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let support = root.appendingPathComponent("support")
        let home = root.appendingPathComponent("codex")
        let rollouts = home.appendingPathComponent("sessions/2026/11")
        try fm.createDirectory(at: rollouts, withIntermediateDirectories: true)
        let store = AgentStore(applicationSupportDirectory: support)
        try fm.createDirectory(at: store.layout.agentsDirectory, withIntermediateDirectories: true)
        let checkouts = try (0..<3).map { i -> String in
            let url = root.appendingPathComponent("checkout-\(i)")
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            return url.path
        }

        let agents = 240
        let codexAgents = 120
        let rolloutBytes = 1_048_576
        let date = Date()
        let filler = "{\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"content\":\"" + String(repeating: "x", count: 900) + "\"}}\n"
        let body = Data(String(repeating: filler, count: rolloutBytes / filler.utf8.count).utf8)
        var ids: [AgentID] = []
        for i in 0..<agents {
            let id = AgentID(rawValue: UUID())
            ids.append(id)
            let codex = i < codexAgents
            var record = AgentRecord(id: id, displayName: "Fixture \(i)", harness: codex ? .codex : .claudeCode,
                model: "fixture", thinking: "none", cwd: checkouts[i % checkouts.count],
                projectId: UUID(), createdAt: date, lastActivityAt: date)
            if codex {
                let thread = UUID().uuidString.lowercased()
                record.codexThreadId = thread
                var data = Data("{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(thread)\"}}\n".utf8)
                data.append(body)
                data.append(Data("{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"last_token_usage\":{\"total_tokens\":\(1_000 + i)},\"model_context_window\":200000}}}\n".utf8))
                try data.write(to: rollouts.appendingPathComponent("rollout-2026-11-01T00-00-00-\(thread).jsonl"))
            }
            try JSONCodec.makeEncoder().encode(record).write(to: store.layout.agentFile(id: id))
        }
        // A delivered history for every agent, and one result still owed.
        for (i, lead) in ids.enumerated() {
            for turn in 0..<2 {
                var row = SpawnResultFile.Delivery(helper: UUID(), turn: "turn-\(turn)", recipient: lead.rawValue,
                    wakeID: UUID(), text: "Helper finished", now: date)
                row.phase = .delivered
                try SpawnResultFile.saveDelivery(row, parentCwd: checkouts[i % checkouts.count])
            }
        }
        let owedLead = ids[agents - 1]
        let owedCwd = checkouts[(agents - 1) % checkouts.count]
        let owed = SpawnResultFile.Delivery(helper: ids[agents - 2].rawValue, turn: "owed", recipient: owedLead.rawValue,
            wakeID: UUID(), text: "Helper owed", now: date.addingTimeInterval(-60))
        try SpawnResultFile.saveDelivery(owed, parentCwd: owedCwd)

        let supervisor = AgentSupervisor(store: store, makeRunner: { _ in ScriptedAgentRunner(script: []) },
            warn: { _ in }, nameTitlerCommand: { _ in nil },
            submissionRecoveryStore: AgentComposerDraftStore(applicationSupportDirectory: support))
        supervisor.codexRestoreHomeForQA = home
        supervisor.helperCompletionEnabled = { _ in true }
        defer { supervisor.stopAll() }
        let app = AppDelegate()
        app.agentSupervisor = supervisor
        let listingsBefore = SpawnResultFile.deliveryListingsForQA
        let bytesBefore = CodexRolloutTelemetry.tailBytesReadForQA
        let canvas = CanvasState(viewport: .init(x: 0, y: 0, zoom: 1), tiles: [], groups: [], lastActiveTileId: nil)
        let start = ContinuousClock.now
        try app.mountWorkspaceSceneAtBoot(canvasView: CanvasNSView(canvasState: canvas), spawner: nil,
            projectStore: nil, canvasState: canvas, installsGlobalEventMonitors: false)
        let mounted = ContinuousClock.now - start

        var delivered = false
        for _ in 0..<6_000 {
            let row = try SpawnResultFile.delivery(parentCwd: owedCwd, helper: owed.helper, turn: owed.turn, recipient: owed.recipient)
            if let phase = row?.phase, phase != .available { delivered = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        // The flush's closing journal read and the archive pass follow the commit.
        try await Task.sleep(for: .milliseconds(500))
        await supervisor.recordArchivePassForQA?.value
        let listings = SpawnResultFile.deliveryListingsForQA - listingsBefore
        let bytes = CodexRolloutTelemetry.tailBytesReadForQA - bytesBefore
        // Recovery, the read after commit and the archive pass: once per journal each.
        let listingBudget = checkouts.count * 3
        let byteBudget = codexAgents * 64 * 1_024
        print("METRIC boot reads agents=\(agents) journalListings=\(listings) budget=\(listingBudget) rolloutBytes=\(bytes) budget=\(byteBudget) mount=\(mounted) (informational)")
        try expect(delivered, "the helper result still owed at launch must be picked up by recovery")
        for (i, id) in ids.prefix(codexAgents).enumerated() {
            try expect(supervisor.records[id].map { $0.lastContextWindow?.usedTokens == 1_000 + i } ?? true,
                       "agent \(i) must restore the newest rollout reading")
        }
        var failures: [String] = []
        if listings > listingBudget { failures.append("launch listed helper journals \(listings) times, budget \(listingBudget)") }
        if bytes > byteBudget { failures.append("launch read \(bytes) rollout bytes, budget \(byteBudget)") }
        try expect(failures.isEmpty, failures.joined(separator: "; "))
        print("MATRIX-NOTE: --boot-read-budget-check passed: \(agents) agents, \(listings) journal listings (<=\(listingBudget)), \(bytes) rollout bytes (<=\(byteBudget)).")
    }
}
