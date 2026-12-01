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
        // One Codex agent whose newest reading sits 7 MiB from the end of a 9 MiB rollout:
        // the boot read cannot find it in its main-thread window, so a full scan finds it
        // afterwards, off the main thread.
        let deepRolloutBytes = 9 * 1_048_576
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
            record.workspaceToolsEnabled = true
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
        let deepID = AgentID(rawValue: UUID())
        let deepThread = UUID().uuidString.lowercased()
        do {
            var record = AgentRecord(id: deepID, displayName: "Deep rollout", harness: .codex, model: "fixture", thinking: "none",
                cwd: checkouts[0], projectId: UUID(), createdAt: date, lastActivityAt: date)
            record.codexThreadId = deepThread
            record.workspaceToolsEnabled = true
            var data = Data("{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(deepThread)\"}}\n".utf8)
            let filler = Data(String(repeating: "{\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"content\":\"" + String(repeating: "y", count: 900) + "\"}}\n", count: 1).utf8)
            func pad(_ n: Int) { for _ in 0..<(n / filler.count) { data.append(filler) } }
            pad(2 * 1_048_576)
            data.append(Data("{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"last_token_usage\":{\"total_tokens\":7777},\"model_context_window\":200000}}}\n".utf8))
            pad(deepRolloutBytes - data.count)
            try data.write(to: rollouts.appendingPathComponent("rollout-2026-11-01T00-00-00-\(deepThread).jsonl"))
            try JSONCodec.makeEncoder().encode(record).write(to: store.layout.agentFile(id: deepID))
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
        // Finished helpers, idle for a month, that the archive pass may archive: one per
        // checkout whose lead owes them nothing, and one whose result is still owed.
        let longAgo = date.addingTimeInterval(-30 * 86_400)
        func idleHelper(of lead: AgentID, cwd: String, name: String) throws -> AgentID {
            let id = AgentID(rawValue: UUID())
            var record = AgentRecord(id: id, displayName: name, harness: .claudeCode, model: "fixture", thinking: "none",
                cwd: cwd, projectId: UUID(), createdAt: longAgo, lastActivityAt: longAgo)
            record.parentAgentID = lead
            try JSONCodec.makeEncoder().encode(record).write(to: store.layout.agentFile(id: id))
            return id
        }
        let archivable = try (0..<checkouts.count).map { try idleHelper(of: ids[$0], cwd: checkouts[$0], name: "Idle helper \($0)") }
        let owedHelper = try idleHelper(of: owedLead, cwd: owedCwd, name: "Helper with a result owed")
        let owed = SpawnResultFile.Delivery(helper: owedHelper.rawValue, turn: "owed", recipient: owedLead.rawValue,
            wakeID: UUID(), text: "Helper owed", now: date.addingTimeInterval(-60))
        try SpawnResultFile.saveDelivery(owed, parentCwd: owedCwd)

        let supervisor = AgentSupervisor(store: store, makeRunner: { _ in ScriptedAgentRunner(script: []) },
            warn: { _ in }, nameTitlerCommand: { _ in nil },
            submissionRecoveryStore: AgentComposerDraftStore(applicationSupportDirectory: support))
        supervisor.codexRestoreHomeForQA = home
        supervisor.helperCompletionEnabled = { _ in true }
        let suite = "array.boot-read-budget.\(UUID().uuidString)"
        guard let archiveDefaults = UserDefaults(suiteName: suite) else { throw Failure(message: "could not create a defaults suite") }
        archiveDefaults.set(true, forKey: AgentRecordArchiveConfig.enabledKey)
        supervisor.recordArchiveDefaults = archiveDefaults
        supervisor.recordArchiveNow = { date }
        defer { supervisor.stopAll(); archiveDefaults.removePersistentDomain(forName: suite) }
        let app = AppDelegate()
        app.agentSupervisor = supervisor
        let listingsBefore = SpawnResultFile.deliveryListingsForQA
        let bytesBefore = CodexRolloutTelemetry.tailBytesReadForQA
        let mainBytesBefore = CodexRolloutTelemetry.mainThreadTailBytesReadForQA
        let canvas = CanvasState(viewport: .init(x: 0, y: 0, zoom: 1), tiles: [], groups: [], lastActiveTileId: nil)
        let start = ContinuousClock.now
        try app.mountWorkspaceSceneAtBoot(canvasView: CanvasNSView(canvasState: canvas), spawner: nil,
            projectStore: nil, canvasState: canvas, installsGlobalEventMonitors: false)
        let mounted = ContinuousClock.now - start

        var delivered = false
        for _ in 0..<6_000 {
            let row = try SpawnResultFile.delivery(parentCwd: owedCwd, helper: owed.helper, turn: owed.turn, recipient: owed.recipient)
            if row?.phase == .delivered { delivered = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        // The flush's closing journal read and the archive pass follow the commit.
        try await Task.sleep(for: .milliseconds(500))
        await supervisor.recordArchivePassForQA?.value
        await supervisor.deepRolloutScanForQA?.value
        let listings = SpawnResultFile.deliveryListingsForQA - listingsBefore
        let bytes = CodexRolloutTelemetry.tailBytesReadForQA - bytesBefore
        let mainBytes = CodexRolloutTelemetry.mainThreadTailBytesReadForQA - mainBytesBefore
        // Recovery, the read after commit and the archive pass: once per journal each.
        let listingBudget = checkouts.count * 3
        // 64 KB per Codex agent on the main thread, plus up to 1 MiB for the one whose
        // reading is deep; a full scan of that one (8 MiB, no byte read twice) runs off it.
        let mainByteBudget = codexAgents * 64 * 1_024 + Int(AgentSupervisor.restoreRolloutMainBytes)
        let byteBudget = mainByteBudget + 8 * 1_048_576
        print("METRIC boot reads agents=\(agents) journalListings=\(listings) budget=\(listingBudget) rolloutBytes=\(bytes) budget=\(byteBudget) mainThreadRolloutBytes=\(mainBytes) budget=\(mainByteBudget) mount=\(mounted) (informational)")
        var failures: [String] = []
        if !delivered { failures.append("the helper result owed at launch was never durably delivered (row not in phase delivered)") }
        for (i, id) in (ids.prefix(codexAgents) + [deepID]).enumerated() {
            guard let record = supervisor.records[id] else { failures.append("agent \(i) was not adopted at boot"); continue }
            let expected = i == codexAgents ? 7_777 : 1_000 + i
            if record.lastContextWindow?.usedTokens != expected {
                failures.append("agent \(i) restored reading \(record.lastContextWindow?.usedTokens.map(String.init) ?? "none"), expected \(expected)")
            }
        }
        for id in ids + [owedHelper] where supervisor.records[id] == nil { failures.append("agent \(id.rawValue) was not adopted at boot") }
        for id in archivable where fm.fileExists(atPath: store.layout.agentFile(id: id).path) {
            failures.append("an idle helper with nothing owed was not archived: the archive pass did not run its journal check")
        }
        if !fm.fileExists(atPath: store.layout.agentFile(id: owedHelper).path) {
            failures.append("a helper whose result is still owed was archived")
        }
        if listings > listingBudget { failures.append("launch listed helper journals \(listings) times, budget \(listingBudget)") }
        if mainBytes > mainByteBudget { failures.append("launch read \(mainBytes) rollout bytes on the main thread, budget \(mainByteBudget)") }
        if bytes > byteBudget { failures.append("launch read \(bytes) rollout bytes, budget \(byteBudget)") }
        try expect(failures.isEmpty, failures.joined(separator: "; "))
        print("MATRIX-NOTE: --boot-read-budget-check passed: \(agents) agents, owed result delivered, \(archivable.count) idle helpers archived, \(listings) journal listings (<=\(listingBudget)), \(mainBytes) main-thread rollout bytes (<=\(mainByteBudget)), \(bytes) in all (<=\(byteBudget)).")
    }
}
