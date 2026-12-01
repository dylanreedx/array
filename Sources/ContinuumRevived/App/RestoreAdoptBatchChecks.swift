import AppKit
import ContinuumRevivedCore
import Foundation

/// Restore repairs old records as it adopts them. Each record is written once,
/// however many repairs it needed, and every repair reaches disk.
@MainActor
enum RestoreAdoptBatchChecks {
    struct Failure: Error { let message: String }

    static func run() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("restore-adopt-batch-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let checkout = root.appendingPathComponent("checkout")
        try fm.createDirectory(at: checkout, withIntermediateDirectories: true)
        let store = AgentStore(applicationSupportDirectory: root.appendingPathComponent("support"))
        try fm.createDirectory(at: store.layout.agentsDirectory, withIntermediateDirectories: true)
        let count = 300
        let date = Date()
        var ids: [AgentID] = []
        for i in 0..<count {
            let id = AgentID(rawValue: UUID())
            ids.append(id)
            // Two repairs each: a blank legacy name, and a compaction the quit interrupted.
            // The last few also lost their checkout: repaired, written, not adopted.
            var record = AgentRecord(id: id, displayName: "", harness: .claudeCode, model: "fixture", thinking: "none",
                cwd: i < count - 5 ? checkout.path : root.appendingPathComponent("gone").path,
                projectId: UUID(), createdAt: date, lastActivityAt: date)
            // Already migrated otherwise: the later one-time character and mode writes are not adopt's.
            record.automaticCharacterIndex = i
            record.mode = AgentManagedModeConfig.mode(harness: .claudeCode, parent: nil,
                enabled: AgentManagedModeConfig.enabled(defaults: .standard))
            record.inFlightCompaction = AgentCompactionJournal(operationID: UUID(), boundaryID: UUID().uuidString,
                phase: .running, startedAt: date, errorMessage: nil)
            try JSONCodec.makeEncoder().encode(record).write(to: store.layout.agentFile(id: id))
        }
        let supervisor = AgentSupervisor(store: store, makeRunner: { _ in ScriptedAgentRunner(script: []) },
            warn: { _ in }, nameTitlerCommand: { _ in nil })
        defer { supervisor.stopAll() }
        let before = store.recordWritesForQA
        let start = ContinuousClock.now
        let report = supervisor.restore()
        let elapsed = ContinuousClock.now - start
        let writes = store.recordWritesForQA - before
        var unrepaired = 0
        for id in ids {
            let saved = try store.load(id: id)
            if saved?.displayName.isEmpty != false || saved?.inFlightCompaction?.phase != .indeterminate { unrepaired += 1 }
        }
        print("METRIC restore adopt records=\(count) writes=\(writes) budget=\(count) unrepaired=\(unrepaired) restore=\(elapsed) (informational)")
        var failures: [String] = []
        if report.restored.count != count - 5 || report.stale.count != 5 { failures.append("restored \(report.restored.count), stale \(report.stale.count)") }
        if unrepaired != 0 { failures.append("\(unrepaired) repairs did not reach disk") }
        if writes > count { failures.append("restore wrote record files \(writes) times for \(count) repaired records") }
        guard failures.isEmpty else { throw Failure(message: failures.joined(separator: "; ")) }
        print("MATRIX-NOTE: --restore-adopt-batch-check passed: \(count) records needing two repairs each, \(writes) writes, every repair on disk.")
    }
}
