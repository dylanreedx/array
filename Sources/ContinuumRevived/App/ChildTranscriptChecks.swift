import ContinuumRevivedAgentContent
import ContinuumRevivedAgentUI
import ContinuumRevivedCore
import Foundation

/// Restoring the same orphaned Pi child twice must leave both interruptions
/// in its archive (`--agent-child-transcript-check`).
@MainActor
enum ChildTranscriptChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    static func run() async throws -> String {
        guard ProcessInfo.processInfo.environment["CONTINUUM_APP_SUPPORT"] != nil,
              Bundle.main.bundleIdentifier != AppChannel.prodBundleIdentifier else {
            throw Failure(description: "child transcript check requires isolated CONTINUUM_APP_SUPPORT and a dev binary")
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("child-transcript-\(UUID().uuidString)", isDirectory: true)
        let project = root.appendingPathComponent("project", isDirectory: true)
        let runID = "orphaned-pi-child"
        let runDirectory = project.appendingPathComponent(".pi/agent-runs/\(runID)", isDirectory: true)
        try FileManager.default.createDirectory(at: runDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let runJSON = runDirectory.appendingPathComponent("run.json")
        try #"{"id":"\#(runID)","status":"running"}"#
            .write(to: runJSON, atomically: true, encoding: .utf8)

        let store = AgentStore(applicationSupportDirectory: root)
        let archive = AgentTranscriptStore(root: root.appendingPathComponent("transcripts", isDirectory: true))
        let parent = AgentID(rawValue: UUID())
        let child = AgentID(rawValue: UUID())
        let createdAt = Date()
        let model = "openai-codex/gpt-5.6-sol"
        try store.upsert(AgentRecord(
            id: parent, displayName: "Fixture parent", harness: .pi, model: model, thinking: "low",
            cwd: project.path, createdAt: createdAt, lastActivityAt: createdAt))
        try store.upsert(AgentRecord(
            id: child, displayName: "Fixture child", harness: .pi, model: model, thinking: "low",
            cwd: project.path, parentAgentID: parent, capabilities: .observedReadOnly,
            createdAt: createdAt, lastActivityAt: createdAt, providerSessionId: runID))

        let sessionID = AgentTranscriptStore.canonicalSessionID(for: child)
        let message = "This delegated run ended with the previous session (running)."
        func restore(expecting outcome: AgentTerminalOutcome = .interrupted, markRead: Bool = false)
        async throws -> (rows: [AgentNodeID], sequence: UInt64, unread: Bool) {
            var warnings: [String] = []
            let supervisor = AgentSupervisor(
                store: store,
                makeRunner: { _ in ScriptedAgentRunner(script: []) },
                warn: { warnings.append($0) },
                nameTitlerCommand: { _ in nil },
                transcriptStore: archive)
            defer { supervisor.stopAll() }

            let restored = supervisor.restore()
            guard restored.restored.contains(child),
                  let terminal = supervisor.records[child]?.latestTerminalEvent, terminal.outcome == outcome else {
                throw Failure(description: "restore did not mark the Pi child \(outcome.rawValue)")
            }
            // Reconciliation can be entered again during the same app session.
            // The current session's guard must suppress an extra completion.
            supervisor.reconcileObservedRunsAfterRestore()
            if markRead { supervisor.markVisited(agentID: child) }
            await supervisor.qaWaitForTranscriptPersistence(for: child)
            guard !supervisor.qaTranscriptPersistenceIsBlocked(child) else {
                throw Failure(description: "child transcript saving was blocked after restoring the orphaned run: \(warnings)")
            }

            guard let document = try await archive.load(agentID: child, sessionID: sessionID) else {
                throw Failure(description: "child transcript archive is missing")
            }
            let rows = document.entries.filter { entry in
                entry.blocks.contains { block in
                    guard case .error(let error) = block.payload else { return false }
                    return error.message == message
                }
            }.map(\.id)
            return (rows, terminal.sequence, supervisor.records[child]?.isUnread ?? true)
        }

        let first = try await restore(markRead: true)
        guard first.rows.count == 1, !first.unread else {
            throw Failure(description: "first restore should save one interruption that a visit marks read: \(first)")
        }
        // run.json is unchanged. A fresh app session reconciles the same record
        // again, loading the existing archive before appending its interruption.
        let second = try await restore()
        guard second.rows.count == 2, second.rows.first == first.rows.first, Set(second.rows).count == 2,
              second.sequence > first.sequence, second.unread else {
            throw Failure(description: "second restore should retain the original interruption and add one unread interruption: \(second)")
        }

        // A successful reconciliation has no error row. Repeating that success
        // must keep its identity, or a visit would be undone at the next launch.
        try #"{"id":"\#(runID)","status":"done"}"#.write(to: runJSON, atomically: true, encoding: .utf8)
        let completed = try await restore(expecting: .succeeded, markRead: true)
        let repeatedCompletion = try await restore(expecting: .succeeded)
        guard completed.rows == second.rows, repeatedCompletion.rows == second.rows,
              completed.sequence > second.sequence, repeatedCompletion.sequence == completed.sequence,
              !completed.unread, !repeatedCompletion.unread else {
            throw Failure(description: "the same successful restore should keep its acknowledged terminal identity: \(completed), \(repeatedCompletion)")
        }
        return "repeat restoration saved two distinct Pi interruption rows and renewed the unread state; an acknowledged success stayed read"
    }
}
