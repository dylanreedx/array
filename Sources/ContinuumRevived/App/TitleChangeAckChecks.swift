import AppKit
import ContinuumRevivedAgentContent
import ContinuumRevivedCore
import Foundation

/// Agents hear about their own title changes (`--agent-title-ack-check`).
///
/// Drives the production rename routes — the sidebar's `renameAgentFromInbox`
/// and the workspace API's `agent.update` through the boot-mounted dispatch —
/// and reads the real prompt each turn hands its runner. Asserts:
///
/// (a) the next turn carries the title-change line exactly once, collapsed to
///     the latest rename; a running turn is neither interrupted nor steered; a
///     rename the agent made itself sends nothing; Pi gets nothing.
/// (b) the rename row is in the transcript where the rename happened, and is
///     still there after the transcript is saved and reloaded by a fresh
///     supervisor into a fresh tile.
///
/// Every failure is collected, so a RED run lists all of them.
@MainActor
enum TitleChangeAckChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    private final class Runners: @unchecked Sendable {
        var made: [(harness: AgentHarness?, runner: ScriptedAgentRunner)] = []
        var hold = false
        var warnings: [String] = []
        var script: [AgentRuntimeEvent] = []
    }

    static func run() async throws -> String {
        guard ProcessInfo.processInfo.environment["CONTINUUM_APP_SUPPORT"] != nil,
              Bundle.main.bundleIdentifier != AppChannel.prodBundleIdentifier else {
            throw Failure(description: "title-ack check requires isolated CONTINUUM_APP_SUPPORT and a dev binary")
        }
        var failures: [String] = []
        var passed: [String] = []
        func check(_ ok: Bool, _ what: String) {
            if ok { passed.append(what) } else { failures.append(what) }
        }
        // Awaited, never a nested run loop: this runs as a main-queue job, and
        // GCD does not drain the main queue re-entrantly, so the supervisor's
        // `DispatchQueue.main.async` hops would never land.
        func pump(_ seconds: TimeInterval = 0.05) async { try? await Task.sleep(for: .milliseconds(Int(seconds * 1000))) }
        func spin(_ seconds: TimeInterval, until done: () -> Bool) async {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline, !done() { await pump(0.01) }
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("title-ack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let agentsDir = root.appendingPathComponent("agents", isDirectory: true)
        let transcriptsDir = root.appendingPathComponent("transcripts", isDirectory: true)
        let runners = Runners()
        func makeSupervisor() -> AgentSupervisor {
            AgentSupervisor(
                store: AgentStore(applicationSupportDirectory: agentsDir),
                makeRunner: { launch in
                    let runner = ScriptedAgentRunner(script: runners.script, holdUntilStopped: runners.hold)
                    runners.made.append((launch.record.harness, runner))
                    return runner
                },
                warn: { runners.warnings.append($0) },
                nameTitlerCommand: { _ in nil },
                claudeSessionTitle: { _, _ in nil },
                submissionRecoveryStore: AgentComposerDraftStore(applicationSupportDirectory: root),
                transcriptStore: AgentTranscriptStore(root: transcriptsDir))
        }
        for (harness, model) in [(AgentHarness.claudeCode, "fixture/title-claude"), (.codex, "fixture/title-codex"),
                                 (.pi, "openai-codex/gpt-5.6-sol")] {
            AgentModelCatalog.shared.resetForQA(snapshot: .init(
                harness: harness, readiness: .ready, models: [model],
                displayNames: [model: "Title fixture"], contextWindows: [model: 200_000]))
        }

        let supervisor = makeSupervisor()
        let f = try WorkspaceAPIChecks.makeFixture(configureDelegate: { $0.agentSupervisor = supervisor })
        defer { f.tearDown() }
        defer { supervisor.stopAll() }
        // The lead's Pi probe owns its next turn. Its helpers can finish
        // independently without waking it during the title checks.
        supervisor.helperCompletionEnabled = { _ in false }
        let lead = f.agentId
        supervisor.setWorkspaceToolsEnabled(agentID: lead, true)
        _ = supervisor.rename(agentID: lead, to: "Integration lead")
        f.api.approvalHandler = { _ in .allowForSession }
        let claude = supervisor.spawn(role: nil, prompt: nil, cwd: f.pbRoot, harness: .claudeCode,
                                      model: "fixture/title-claude", thinking: "low", projectId: f.projectPb,
                                      projectRoot: f.pbRoot, parentAgentID: lead)
        let codex = supervisor.spawn(role: nil, prompt: nil, cwd: f.pbRoot, harness: .codex,
                                     model: "fixture/title-codex", thinking: "low", projectId: f.projectPb,
                                     projectRoot: f.pbRoot, parentAgentID: lead)
        supervisor.setWorkspaceToolsEnabled(agentID: claude, true)

        var serial = 0
        func apiRename(_ target: AgentID, _ name: String, intent: String, caller: AgentID) -> Bool {
            serial += 1
            let reply = f.api.dispatch(agentId: caller, requestId: "title-ack-\(serial)", op: "agent.update",
                                       payload: ["agentId": target.rawValue.uuidString, "displayName": name, "nameIntent": intent])
            if case .result = reply { return true }
            failures.append("agent.update \(name) by \(caller == target ? "self" : "other") was refused: \(reply)")
            return false
        }
        func prompts(_ harness: AgentHarness) -> [String] {
            runners.made.filter { $0.harness == harness }.flatMap { entry in
                entry.runner.agentPrompts.map { prompt in
                    switch harness {
                    case .claudeCode: return ClaudeAgentRunner.userMessageText(prompt)
                    case .codex: return CodexCLIBackend.promptArgument(prompt)
                    case .gemini: return prompt.providerText
                    case .pi: return prompt.text
                    }
                }
            }
        }
        // A successful fixture turn emits the same lifecycle as a real reply.
        func turn(_ id: AgentID, _ text: String, reply: String = "Done.") async -> Bool {
            let thread = AgentSupervisor.threadId(for: id)
            let turnId = "turn-\(UUID().uuidString)"
            runners.script = [
                .turnStarted(threadId: thread, turnId: turnId),
                .contentDelta(threadId: thread, turnId: turnId, streamKind: .assistant, delta: reply),
                .turnCompleted(threadId: thread, turnId: turnId, outcome: .completed, errorMessage: nil),
            ]
            // The last turn's runner is released just after its turn ends; a
            // send before then is refused before it writes anything.
            var sent = false
            await spin(5) { sent = supervisor.send(AgentPrompt(text), to: id); return sent }
            guard sent else { return false }
            await spin(5) { !supervisor.isRunning(id) }
            await pump(0.1)
            return true
        }
        let tag = "<\(AgentMessageEnvelope.titleChangeTag)>"
        func lines(_ prompt: String?) -> Int { prompt.map { $0.components(separatedBy: tag).count - 1 } ?? -1 }
        let store = AgentStore(applicationSupportDirectory: agentsDir)

        // (a1) The agent renames itself: nothing is owed.
        check(await turn(claude, "Start the parser work.", reply: "Starting on the parser."), "claude first turn sent")
        check(apiRename(claude, "Parser tests", intent: "proactive", caller: claude), "self rename through agent.update")
        check(await turn(claude, "Carry on.", reply: "Carrying on."), "claude second turn sent")
        check(lines(prompts(.claudeCode).last) == 0,
              "a self rename sends no line, got: \(prompts(.claudeCode).last ?? "nil")")

        // (a2) The user (sidebar) then the lead (agent.update) rename it before
        //      its next turn: one line, the latest name, from the name it knew.
        let before = prompts(.claudeCode).count
        check(f.delegate.renameAgentFromInbox(claude.rawValue, to: "User's title"), "sidebar rename")
        check(apiRename(claude, "Ship the parser", intent: "requested", caller: lead), "lead rename through agent.update")
        let expected = AgentMessageEnvelope.titleChangeLine(AgentTitleNotice(
            from: "Parser tests", to: "Ship the parser", by: "renamed by your lead, “Integration lead”"))
        await pump(0.3)
        check(try store.load(id: claude)?.pendingTitleNotice != nil, "the owed line is saved on the record")
        check(prompts(.claudeCode).count == before && !supervisor.isRunning(claude), "a rename starts no turn")
        check(await turn(claude, "What next?", reply: "Noted the new title, “Ship the parser”. Next I wire the fixtures."), "claude third turn sent")
        let third = prompts(.claudeCode).last
        check(lines(third) == 1 && third?.hasSuffix(expected) == true && third?.hasPrefix("What next?") == true,
              "the next turn carries exactly one collapsed line after its text, got: \(third ?? "nil")")
        check(supervisor.records[claude]?.pendingTitleNotice == nil && (try? store.load(id: claude))?.pendingTitleNotice == nil,
              "the line is consumed")
        check(await turn(claude, "And then?", reply: "Then the docs."), "claude fourth turn sent")
        check(lines(prompts(.claudeCode).last) == 0, "the line is sent once, not again")

        // (a3) Renamed away and back before the next turn: nothing to say.
        check(f.delegate.renameAgentFromInbox(claude.rawValue, to: "Detour"), "detour rename")
        check(f.delegate.renameAgentFromInbox(claude.rawValue, to: "Ship the parser"), "rename back")
        check(supervisor.records[claude]?.pendingTitleNotice == nil, "a rename back to the known name owes nothing")

        // (a4) A running Codex turn is not interrupted, steered or restarted by
        //      a rename; the line waits for the next turn.
        runners.hold = true
        runners.script = []
        check(supervisor.send(AgentPrompt("Long task."), to: codex), "codex long turn sent")
        await spin(2) { supervisor.isRunning(codex) }
        let codexRunners = runners.made.filter { $0.harness == .codex }.count
        check(f.delegate.renameAgentFromInbox(codex.rawValue, to: "Codex renamed"), "rename during a running turn")
        await pump(0.5)
        check(supervisor.isRunning(codex) && runners.made.filter { $0.harness == .codex }.count == codexRunners
              && prompts(.codex) == ["Long task."],
              "the running turn is untouched: running=\(supervisor.isRunning(codex)) prompts=\(prompts(.codex))")
        supervisor.stop(codex)
        await spin(5) { !supervisor.isRunning(codex) }
        runners.hold = false
        check(await turn(codex, "Next."), "codex next turn sent")
        check(lines(prompts(.codex).last) == 1 && prompts(.codex).last?.contains("renamed by the user") == true,
              "codex's next turn carries the user's rename, got: \(prompts(.codex).last ?? "nil")")

        // (a5) Pi is skipped.
        check(f.delegate.renameAgentFromInbox(lead.rawValue, to: "Lead renamed"), "pi rename")
        check(supervisor.records[lead]?.pendingTitleNotice == nil, "pi owes no line")
        check(await turn(lead, "Pi turn."), "pi turn sent")
        check(prompts(.pi) == ["Pi turn."], "pi's turn carries only the submitted text, got: \(prompts(.pi))")

        // (b) The rows, live and after a reload.
        let rows = ["Renamed itself to “Parser tests”", "Renamed to “User's title” by you",
                    "Renamed to “Ship the parser” by Integration lead"]
        func boundaryTexts(_ document: AgentDocument?) -> [String] {
            (document?.entries ?? []).flatMap(\.blocks).compactMap {
                if case let .sessionBoundary(payload) = $0.payload { return payload.text }
                return nil
            }
        }
        func userTexts(_ document: AgentDocument?) -> [String] {
            (document?.entries ?? []).filter { $0.role == .user }.map { AgentTranscriptCopyController.plainText(for: $0.blocks) }
        }
        let example = "Explain this example.\n\n" + AgentMessageEnvelope.titleChangeLine(.init(
            from: "First label", to: "An example label", by: "renamed by the user"))
        let literalSent = await turn(codex, example)
        let codexDocument = supervisor.transcriptDocument(for: codex)
        check(literalSent && userTexts(codexDocument).contains(example)
              && !boundaryTexts(codexDocument).contains("Renamed to “An example label” by you"),
              "the live transcript preserves a typed title-change example as prompt text")
        let live = supervisor.transcriptDocument(for: claude)
        check(rows.allSatisfy(boundaryTexts(live).contains), "live transcript has the rename rows, got \(boundaryTexts(live))")
        if let live {
            // Where it happened: after the reply it followed, before the next prompt.
            let order = live.entries.map { entry -> String in
                if entry.role == .user { return "user:" + AgentTranscriptCopyController.plainText(for: entry.blocks) }
                for block in entry.blocks {
                    if case let .sessionBoundary(payload) = block.payload { return "row:" + payload.text }
                }
                return entry.role == .assistant ? "assistant" : "other"
            }
            let row = order.firstIndex(of: "row:Renamed to “Ship the parser” by Integration lead")
            let next = order.firstIndex(of: "user:What next?")
            let reply = order.firstIndex(of: "user:Carry on.")
            check(row != nil && next != nil && reply != nil && reply! < row! && row! < next!,
                  "the row sits where the rename happened: \(order)")
        }
        await supervisor.qaSaveTranscript(for: claude)

        func makeTile(_ id: AgentID, on owner: AgentSupervisor) -> (ManagedAgentTileNSView, NSWindow) {
            let tile = ManagedAgentTileNSView(tile: Tile(
                id: UUID(), kind: .managedAgent, title: "Ship the parser",
                frame: TileFrame(x: 0, y: 0, width: 560, height: 640),
                zPosition: .fromLegacyRank(1), runtimeRef: nil, metadata: TileMetadata(launchProfileId: "managed")))
            tile.frame = NSRect(x: 0, y: 0, width: 560, height: 640)
            let window = NSWindow(contentRect: tile.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = tile
            window.orderFrontOffscreenForChecks()
            tile.attach(agentID: id, supervisor: owner)
            return (tile, window)
        }

        // (b1) The saved transcript model: read back from the archive on disk.
        var archived: AgentDocument?
        let archive = AgentTranscriptStore(root: transcriptsDir)
        let archiveDeadline = Date().addingTimeInterval(10)
        while Date() < archiveDeadline {
            archived = try? await archive.load(agentID: claude, sessionID: AgentTranscriptStore.canonicalSessionID(for: claude))
            if rows.allSatisfy(boundaryTexts(archived).contains) { break }
            await pump(0.05)
        }
        check(rows.allSatisfy(boundaryTexts(archived).contains)
              && !userTexts(archived).contains { $0.contains(AgentMessageEnvelope.titleChangeTag) }
              && userTexts(archived).contains("What next?"),
              "the saved transcript holds the rows and no line, got rows \(boundaryTexts(archived)) prompts \(userTexts(archived)); blocked=\(supervisor.qaTranscriptPersistenceIsBlocked(claude)) warnings=\(runners.warnings.filter { !$0.contains("in flight") }.suffix(8))")
        let (tile, window) = makeTile(claude, on: supervisor)
        defer { window.orderOut(nil) }
        await spin(10) { rows.allSatisfy(tile.qaSessionBoundaries.map(\.text).contains) }
        let drawn = tile.qaSessionBoundaries
        check(rows.allSatisfy(drawn.map(\.text).contains) && drawn.allSatisfy { $0.glyphVisible && $0.ruled },
              "the tile draws the rows with glyph and rule, got \(drawn)")
        let reloadedDocument = tile.qaDocumentForChecks
        check(rows.allSatisfy(boundaryTexts(reloadedDocument).contains),
              "the reloaded transcript model holds the rows, got \(boundaryTexts(reloadedDocument))")
        check(!userTexts(reloadedDocument).contains { $0.contains(AgentMessageEnvelope.titleChangeTag) }
              && userTexts(reloadedDocument).contains("What next?"),
              "no prompt bubble shows the line: \(userTexts(reloadedDocument))")

        // (b2) Relaunch: a new supervisor draws Claude's own session history,
        //      where the line rode the prompt. It comes back as the row.
        let relaunched = makeSupervisor()
        _ = relaunched.restore()
        defer { relaunched.stopAll() }
        func jsonLine(_ object: [String: Any]) -> String {
            String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        }
        let unrelatedTag = "Carry on.\n\n\(tag)example only</\(AgentMessageEnvelope.titleChangeTag)>"
        let history = ClaudeSessionTranscriptReader.parse(lines: [
            jsonLine(["timestamp": "2026-11-30T10:00:00.000Z", "type": "user", "message": ["content": unrelatedTag]]),
            jsonLine(["timestamp": "2026-11-30T10:00:05.000Z", "type": "assistant",
                      "message": ["content": [["type": "text", "text": "Carrying on."]]]]),
            jsonLine(["timestamp": "2026-11-30T10:05:00.000Z", "type": "user", "message": ["content": third ?? ""]]),
            jsonLine(["timestamp": "2026-11-30T10:05:05.000Z", "type": "assistant",
                      "message": ["content": [["type": "text", "text": "Noted the new title."]]]]),
        ], threadId: AgentSupervisor.threadId(for: claude))
        relaunched.seedRehydratedTranscript(history, for: claude)
        let (restoredTile, restoredWindow) = makeTile(claude, on: relaunched)
        defer { restoredWindow.orderOut(nil) }
        let leadRow = "Renamed to “Ship the parser” by Integration lead"
        await spin(10) { restoredTile.qaSessionBoundaries.map(\.text).contains(leadRow) }
        let restoredDocument = restoredTile.qaDocumentForChecks
        let restoredOrder = restoredDocument.entries.map { entry -> String in
            for block in entry.blocks {
                if case let .sessionBoundary(payload) = block.payload { return "row:" + payload.text }
            }
            return entry.role == .user ? "user:" + AgentTranscriptCopyController.plainText(for: entry.blocks) : "\(entry.role)"
        }
        let rowAt = restoredOrder.firstIndex(of: "row:" + leadRow), promptAt = restoredOrder.firstIndex(of: "user:What next?")
        check(restoredTile.qaSessionBoundaries.map(\.text).contains(leadRow) && rowAt != nil && promptAt != nil && rowAt! < promptAt!
              && !restoredOrder.contains { $0.contains(expected) },
              "after a relaunch Claude's history draws the row before its prompt and no line: \(restoredOrder)")
        check(userTexts(restoredDocument).contains(unrelatedTag),
              "provider replay preserves an unrelated title-change tag as prompt text")

        // Stills, in a real transcript, both appearances.
        if let stills = ProcessInfo.processInfo.environment["CONTINUUM_TITLE_ACK_STILLS"], let canvas = tile.qaCanvasTranscript {
            try FileManager.default.createDirectory(atPath: stills, withIntermediateDirectories: true)
            for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                window.appearance = NSAppearance(named: appearance)
                tile.appearance = NSAppearance(named: appearance)
                await pump(0.2)
                canvas.flushPendingVisualUpdate()
                tile.layoutSubtreeIfNeeded()
                if let rep = tile.bitmapImageRepForCachingDisplay(in: tile.bounds) {
                    tile.cacheDisplay(in: tile.bounds, to: rep)
                    try rep.representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: stills).appendingPathComponent("title-ack-\(name).png"))
                }
            }
        }

        guard failures.isEmpty else {
            throw Failure(description: "\(failures.count) failed:\n  - " + failures.joined(separator: "\n  - "))
        }
        return "\(passed.count) assertions"
    }
}
