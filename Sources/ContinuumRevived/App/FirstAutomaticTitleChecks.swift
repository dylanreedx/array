import ContinuumRevivedAgentContent
import ContinuumRevivedCore
import Foundation

/// The first background title can finish after the agent has started its
/// first turn. It still names the agent quietly.
@MainActor
enum FirstAutomaticTitleChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    private final class Runners: @unchecked Sendable {
        var events: [AgentRuntimeEvent] = []
        var made: [ScriptedAgentRunner] = []
    }

    static func run() async throws -> String {
        guard ProcessInfo.processInfo.environment["CONTINUUM_APP_SUPPORT"] != nil,
              Bundle.main.bundleIdentifier != AppChannel.prodBundleIdentifier else {
            throw Failure(description: "first-title check requires isolated CONTINUUM_APP_SUPPORT and a dev binary")
        }
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("first-title-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let executable = root.appendingPathComponent("title-stub")
        let gate = root.appendingPathComponent("turn-started")
        let response = root.appendingPathComponent("title.json")
        let initialTitle = "Repair parser fixtures"
        let explicitTitle = "Review parser fixtures"
        func writeTitle(_ title: String) throws {
            try JSONSerialization.data(withJSONObject: ["name": title]).write(to: response, options: .atomic)
        }
        try writeTitle(initialTitle)
        try """
        #!/bin/sh
        gate=$1
        response=$2
        shift 2
        /bin/cat >/dev/null
        while [ ! -f "$gate" ]; do /bin/sleep 0.02; done
        while [ "$#" -gt 1 ]; do
            if [ "$1" = "-o" ]; then
                /bin/cat "$response" >"$2"
                exit $?
            fi
            shift
        done
        exit 2
        """.write(to: executable, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let model = "fixture/first-automatic-title"
        AgentModelCatalog.shared.resetForQA(snapshot: .init(
            harness: .codex, readiness: .ready, models: [model], displayNames: [model: "Title fixture"],
            contextWindows: [model: 200_000]))
        let runners = Runners()
        let command = PiAgentRunner.ResolvedCommand(executable: executable.path, prefixArgs: [gate.path, response.path])
        let store = AgentStore(applicationSupportDirectory: root.appendingPathComponent("agents", isDirectory: true))
        let supervisor = AgentSupervisor(
            store: store,
            makeRunner: { _ in
                let runner = ScriptedAgentRunner(script: runners.events)
                runners.made.append(runner)
                return runner
            },
            nameTitlerCommand: { $0 == .codex ? command : nil },
            nameGenerationTimeout: 20,
            submissionRecoveryStore: AgentComposerDraftStore(applicationSupportDirectory: root),
            transcriptStore: AgentTranscriptStore(root: root.appendingPathComponent("transcripts", isDirectory: true)))
        defer { supervisor.stopAll() }
        let id = supervisor.spawn(role: nil, prompt: nil, cwd: root, harness: .codex, model: model, thinking: "low")
        let thread = AgentSupervisor.threadId(for: id)

        func awaitCondition(_ description: String, until done: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(8)
            while !done() {
                guard Date() < deadline else { throw Failure(description: description) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        func send(_ text: String, turn: String) async throws {
            runners.events = [
                .turnStarted(threadId: thread, turnId: turn),
                .contentDelta(threadId: thread, turnId: turn, streamKind: .assistant, delta: "Working on the parser."),
                .turnCompleted(threadId: thread, turnId: turn, outcome: .completed, errorMessage: nil),
            ]
            try await awaitCondition("the prompt was refused") { supervisor.send(AgentPrompt(text), to: id) }
        }
        func dividerText() -> [String] {
            (supervisor.transcriptDocument(for: id)?.entries ?? []).flatMap(\.blocks).compactMap {
                if case let .sessionBoundary(boundary) = $0.payload { return boundary.text }
                return nil
            }
        }

        try await send("Start with the parser.", turn: "initial")
        try await awaitCondition("the first turn did not start with a titler in flight") {
            supervisor.records[id]?.latestTurnAt != nil && supervisor.qaActiveNameGenerationCount == 1
        }
        guard supervisor.records[id]?.displayNameSource != .generated else {
            throw Failure(description: "the titler landed before the turn-start barrier was opened")
        }
        try Data().write(to: gate)
        try await awaitCondition("the real titler subprocess did not land the first title") {
            supervisor.records[id]?.displayName == initialTitle && supervisor.qaActiveNameGenerationCount == 0
        }
        guard try store.load(id: id)?.displayName == initialTitle else {
            throw Failure(description: "the initial generated title was not persisted")
        }

        var failures: [String] = []
        if dividerText().contains("Renamed to “\(initialTitle)” by Array") {
            failures.append("the late first title added a rename divider")
        }
        if supervisor.records[id]?.pendingTitleNotice != nil {
            failures.append("the late first title left pending rename context")
        }
        let secondPrompt = "Continue reviewing the parser."
        try await send(secondPrompt, turn: "second")
        try await awaitCondition("the second prompt did not reach its runner") {
            runners.made.last?.agentPrompts.count == 1
        }
        if runners.made.last?.agentPrompts.map(CodexCLIBackend.promptArgument) != [secondPrompt] {
            failures.append("the second prompt carried the first automatic title")
        }
        guard failures.isEmpty else { throw Failure(description: failures.joined(separator: "; ")) }

        try writeTitle(explicitTitle)
        guard supervisor.requestGeneratedName(agentID: id) else {
            throw Failure(description: "the explicit regenerate request was refused")
        }
        try await awaitCondition("the explicit regenerated title did not land") {
            supervisor.records[id]?.displayName == explicitTitle && supervisor.qaActiveNameGenerationCount == 0
        }
        guard dividerText().contains("Renamed to “\(explicitTitle)” by Array"),
              supervisor.records[id]?.pendingTitleNotice?.to == explicitTitle else {
            throw Failure(description: "an explicit regeneration lost its divider or next-turn context")
        }
        return "first title landed after turn start without a divider or prompt context; explicit regeneration still announces"
    }
}
