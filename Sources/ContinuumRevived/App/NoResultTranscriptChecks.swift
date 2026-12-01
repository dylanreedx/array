import ContinuumRevivedAgentContent
import ContinuumRevivedCore
import Foundation

/// A CLI that exits without a result, twice, must not stop the agent's
/// transcript from saving (`--agent-no-result-transcript-check`).
///
/// When a runner returns before reporting a result, the supervisor closes
/// the turn with an error row.
/// That turn's id used to be fixed per agent, so the second such exit wrote an
/// error row whose id already existed; the archive refused it and every later
/// write for that agent, silently. Drives the production send path twice with
/// an empty runner, then once with a real reply, and reads the archive on disk.
@MainActor
enum NoResultTranscriptChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    private final class Script: @unchecked Sendable { var events: [AgentRuntimeEvent] = [] }

    static func run() async throws -> String {
        guard ProcessInfo.processInfo.environment["CONTINUUM_APP_SUPPORT"] != nil,
              Bundle.main.bundleIdentifier != AppChannel.prodBundleIdentifier else {
            throw Failure(description: "no-result transcript check requires isolated CONTINUUM_APP_SUPPORT and a dev binary")
        }
        func pump(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
        func spin(_ seconds: TimeInterval, until done: () -> Bool) async {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline, !done() { await pump(10) }
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("no-result-transcript-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let transcriptsDir = root.appendingPathComponent("transcripts", isDirectory: true)
        AgentModelCatalog.shared.resetForQA(snapshot: .init(
            harness: .claudeCode, readiness: .ready, models: ["fixture/no-result"],
            displayNames: ["fixture/no-result": "No-result fixture"], contextWindows: ["fixture/no-result": 200_000]))
        let script = Script()
        var warnings: [String] = []
        let supervisor = AgentSupervisor(
            store: AgentStore(applicationSupportDirectory: root.appendingPathComponent("agents", isDirectory: true)),
            makeRunner: { _ in ScriptedAgentRunner(script: script.events) },
            warn: { warnings.append($0) },
            nameTitlerCommand: { _ in nil },
            claudeSessionTitle: { _, _ in nil },
            submissionRecoveryStore: AgentComposerDraftStore(applicationSupportDirectory: root),
            transcriptStore: AgentTranscriptStore(root: transcriptsDir))
        defer { supervisor.stopAll() }
        let id = supervisor.spawn(role: nil, prompt: nil, cwd: root, harness: .claudeCode,
                                  model: "fixture/no-result", thinking: "low")
        let thread = AgentSupervisor.threadId(for: id)

        func send(_ text: String) async throws {
            var sent = false
            await spin(5) { sent = supervisor.send(AgentPrompt(text), to: id); return sent }
            guard sent else { throw Failure(description: "the send of \"\(text)\" was refused") }
            await spin(5) { !supervisor.isRunning(id) }
            guard !supervisor.isRunning(id) else {
                throw Failure(description: "the turn for \"\(text)\" did not finish")
            }
            await pump(100)
        }
        // Two runs that report nothing at all.
        script.events = []
        try await send("First try.")
        try await send("Second try.")
        // Then a real turn.
        let turnId = "turn-\(UUID().uuidString)"
        let reply = "Back after two empty exits."
        script.events = [
            .turnStarted(threadId: thread, turnId: turnId),
            .contentDelta(threadId: thread, turnId: turnId, streamKind: .assistant, delta: reply),
            .turnCompleted(threadId: thread, turnId: turnId, outcome: .completed, errorMessage: nil),
        ]
        try await send("Third try.")
        await supervisor.qaSaveTranscript(for: id)

        let archive = AgentTranscriptStore(root: transcriptsDir)
        var saved: AgentDocument?
        func savedText() -> String {
            (saved?.entries ?? []).map { AgentTranscriptCopyController.plainText(for: $0.blocks) }.joined(separator: "\n")
        }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            saved = try? await archive.load(agentID: id, sessionID: AgentTranscriptStore.canonicalSessionID(for: id))
            if savedText().contains(reply) { break }
            await pump(50)
        }
        var failures: [String] = []
        if supervisor.qaTranscriptPersistenceIsBlocked(id) {
            failures.append("transcript saving is blocked after two runs that reported nothing")
        }
        for expected in ["First try.", "Second try.", "Third try.", reply] where !savedText().contains(expected) {
            failures.append("the saved transcript lacks \"\(expected)\"")
        }
        let errorRows = (saved?.entries ?? []).flatMap(\.blocks).filter {
            if case .error = $0.payload { return true } else { return false }
        }.count
        if errorRows != 2 { failures.append("expected the two no-result error rows saved, got \(errorRows)") }
        guard failures.isEmpty else {
            throw Failure(description: failures.joined(separator: "\n  - ")
                + "\n  saved: \(savedText().replacingOccurrences(of: "\n", with: " | "))\n  warnings: \(warnings)")
        }
        return "two empty exits then a real turn: all three prompts, the reply and both error rows are saved"
    }
}
