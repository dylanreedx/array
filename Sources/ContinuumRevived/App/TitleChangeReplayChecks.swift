import AppKit
import ContinuumRevivedAgentContent
import ContinuumRevivedCore
import Foundation

/// The serialized turn, including its references, comes back through the
/// provider's history reader into a newly built tile.
@MainActor
enum TitleChangeReplayChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    private final class RunnerCapture: @unchecked Sendable {
        var runners: [ScriptedAgentRunner] = []
    }

    static func run() async throws -> String {
        guard ProcessInfo.processInfo.environment["CONTINUUM_APP_SUPPORT"] != nil,
              Bundle.main.bundleIdentifier != AppChannel.prodBundleIdentifier else {
            throw Failure(description: "title replay check requires isolated CONTINUUM_APP_SUPPORT and a dev binary")
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("title-replay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = "fixture/title-replay"
        for harness in [AgentHarness.claudeCode, .codex] {
            AgentModelCatalog.shared.resetForQA(snapshot: .init(
                harness: harness, readiness: .ready, models: [model],
                displayNames: [model: "Title replay fixture"], contextWindows: [model: 200_000]))
        }
        let capture = RunnerCapture()
        let supervisor = AgentSupervisor(
            store: AgentStore(applicationSupportDirectory: root),
            makeRunner: { _ in
                let turn = UUID().uuidString
                let runner = ScriptedAgentRunner(script: [
                    .turnStarted(threadId: "fixture-thread", turnId: turn),
                    .turnCompleted(threadId: "fixture-thread", turnId: turn, outcome: .completed, errorMessage: nil),
                ])
                capture.runners.append(runner)
                return runner
            },
            warn: { _ in },
            nameTitlerCommand: { _ in nil },
            claudeSessionTitle: { _, _ in nil },
            submissionRecoveryStore: AgentComposerDraftStore(applicationSupportDirectory: root))
        defer { supervisor.stopAll() }

        func send(_ prompt: AgentPrompt, harness: AgentHarness) async throws -> AgentPrompt {
            let id = supervisor.spawn(role: nil, prompt: nil, cwd: root, harness: harness,
                                      model: model, thinking: "low")
            let priorRunners = capture.runners.count
            guard supervisor.rename(agentID: id, to: "Release reviewer"),
                  supervisor.send(prompt, to: id), capture.runners.count == priorRunners + 1,
                  let runner = capture.runners.last else {
                throw Failure(description: "could not rename and send to \(harness)")
            }
            let deadline = ContinuousClock.now + .seconds(5)
            while runner.agentPrompts.isEmpty, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard let sent = runner.agentPrompts.first else {
                throw Failure(description: "\(harness) did not receive the serialized prompt")
            }
            return sent
        }

        let file = root.appendingPathComponent("Review notes.txt")
        try Data("Fixture notes".utf8).write(to: file)
        let helper = UUID()
        let referencePrompt = AgentPrompt(
            text: "Review the changes.",
            fileReferences: [.init(displayName: file.lastPathComponent, contentType: "public.plain-text", fileURL: file)],
            agentReferences: [.init(agentID: AgentID(rawValue: helper), displayName: "Helper")],
            boardReferences: [.init(projectID: UUID(), boardID: UUID(), displayName: "Release board")])
        let claudePrompt = try await send(referencePrompt, harness: .claudeCode)
        var codexPrompt = try await send(referencePrompt, harness: .codex)
        // Codex emits images as additional @path lines in the same argument.
        // Construct the already-admitted attachment at the serializer seam.
        let image = root.appendingPathComponent("Canvas capture.png")
        codexPrompt.imageAttachments = [
            .init(metadata: .init(id: AgentImageAttachmentID(rawValue: "title-replay-image")!,
                                  displayName: image.lastPathComponent), fileURL: image),
        ]

        let helperText = "I updated the release notes."
        let helperPrompt = try await send(AgentPrompt(AgentMessageEnvelope.wrap(
            helperText, senderID: helper, senderName: "Helper")), harness: .claudeCode)
        let timestamp = "2026-11-30T10:00:00.000Z"
        let receivedAt = ISO8601DateFormatter().date(from: "2026-11-30T10:00:00Z")!
        let thread = "title-replay"

        func json(_ object: [String: Any]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        }

        func claudeHistory(_ prompt: AgentPrompt) throws -> RehydratedTranscript {
            let line = try ClaudeAgentRunner.userMessageLine(prompt)
            guard var user = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
                throw Failure(description: "Claude stdin user message was invalid")
            }
            user["timestamp"] = timestamp
            return ClaudeSessionTranscriptReader.parse(lines: [
                try json(user),
                try json(["type": "assistant", "timestamp": timestamp,
                          "message": ["content": [["type": "text", "text": "Done."]]]]),
            ], threadId: thread)
        }

        func render(_ history: RehydratedTranscript) -> AgentDocument {
            let tile = ManagedAgentTileNSView(tile: Tile(
                id: UUID(), kind: .managedAgent, title: "Release reviewer",
                frame: TileFrame(x: 0, y: 0, width: 560, height: 640), zPosition: .fromLegacyRank(1),
                runtimeRef: nil, metadata: TileMetadata(launchProfileId: "managed")))
            tile.renderRehydratedPreviousSession(history)
            return tile.qaDocumentForChecks
        }

        let claude = try claudeHistory(claudePrompt)
        let codex = CodexSessionTranscriptReader.parse(lines: [
            try json(["type": "event_msg", "timestamp": timestamp,
                      "payload": ["type": "user_message", "message": CodexCLIBackend.promptArgument(codexPrompt)]]),
            try json(["type": "event_msg", "timestamp": timestamp,
                      "payload": ["type": "agent_message", "message": "Done."]]),
        ], threadId: thread)
        let divider = "Renamed to “Release reviewer” by you"
        var failures: [String] = []
        func verify(_ condition: Bool, _ message: String) {
            if !condition { failures.append(message) }
        }
        let close = "</\(AgentMessageEnvelope.titleChangeTag)>"
        verify(claudePrompt.text == referencePrompt.text && codexPrompt.text == referencePrompt.text
               && ClaudeAgentRunner.userMessageText(claudePrompt).hasSuffix(close)
               && CodexCLIBackend.promptArgument(codexPrompt).hasSuffix(close),
               "the providers should place the notice after references and leave the prompt's prose intact")
        func verifyTitle(in document: AgentDocument, label: String) {
            let rows = document.entries.flatMap(\.blocks).compactMap { block -> String? in
                if case let .sessionBoundary(payload) = block.payload { return payload.text }
                return nil
            }
            let prompts = document.entries.filter { $0.role == .user }
                .map { AgentTranscriptCopyController.plainText(for: $0.blocks) }
            verify(rows.filter { $0 == divider }.count == 1
                   && !prompts.contains { $0.contains("<\(AgentMessageEnvelope.titleChangeTag)>") },
                   "\(label) replay should replace the wire marker with one rename divider")
        }
        for (label, history) in [("Claude", claude), ("Codex", codex)] {
            let document = render(history)
            verifyTitle(in: document, label: label)
            let userText = document.entries.filter { $0.role == .user }
                .map { AgentTranscriptCopyController.plainText(for: $0.blocks) }.joined(separator: "\n")
            verify(userText.contains("Review the changes.") && userText.contains("Referenced agents: @Helper")
                   && userText.contains("Referenced boards: @Release board")
                   && userText.contains(file.lastPathComponent), "\(label) replay lost a prompt reference")
            if label == "Codex" {
                verify(userText.contains(image.lastPathComponent), "Codex replay lost the image path")
            }
        }
        // Older logs put the line inside the prompt, ahead of the serialized
        // reference envelopes and paths.
        var legacyPrompt = referencePrompt
        legacyPrompt.text += "\n\n" + AgentMessageEnvelope.titleChangeLine(.init(
            from: "Review draft", to: "Release reviewer", by: "renamed by the user"))
        verifyTitle(in: render(try claudeHistory(legacyPrompt)), label: "Legacy Claude")

        let delivery = AgentHelperFiles.Delivery(lead: UUID(), helper: helper, at: receivedAt, files: [
            .init(path: file.path, action: "add", addedLines: 1, madeBy: helper),
        ])
        let helperHistory = AgentHelperFiles.inject(try claudeHistory(helperPrompt), deliveries: [delivery])
        let helperDocument = render(helperHistory)
        verifyTitle(in: helperDocument, label: "Helper result")
        verify(helperDocument.entries.flatMap(\.blocks).contains {
            if case let .agentMessage(message) = $0.payload {
                return message.senderAgentID == helper && message.text == helperText
            }
            return false
        }, "helper replay lost sender attribution")
        verify(helperDocument.entries.contains { entry in
            if case let .providerItem(_, itemID) = entry.provenance {
                return itemID == AgentHelperFiles.itemID(delivery)
                    && entry.blocks.contains { if case .diff = $0.payload { return true }; return false }
            }
            return false
        }, "helper replay lost the file-change row")

        let literalMarker = AgentMessageEnvelope.titleChangeLine(.init(
            from: "Draft title", to: "Example title", by: "renamed by the user"))
        let literal = "Here is an example.\n\n\(literalMarker)\n\nKeep the example text."
        let literalDocument = render(try claudeHistory(AgentPrompt(literal)))
        verify(literalDocument.entries.filter { $0.role == .user }
            .contains { AgentTranscriptCopyController.plainText(for: $0.blocks) == literal },
            "replay changed a title-marker example followed by user prose")

        guard failures.isEmpty else { throw Failure(description: failures.joined(separator: "\n")) }
        return "Claude and Codex restore the divider, prompt references, and helper file changes"
    }
}
