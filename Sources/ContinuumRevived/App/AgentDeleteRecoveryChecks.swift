import AppKit
import ContinuumRevivedCore
import Foundation
import GhosttyKit

/// `--agent-delete-recovery-check` — what a recoverable Delete owes beyond the
/// record coming back: one writer per provider session, an honest report when
/// something cannot be removed or restored, the whole transcript, the tiles in
/// any workspace, the Terminal face ended, and no ancestor of a chosen subagent
/// taken with it.
///
/// Delete goes through the sidebar's own bulk handler and restore through the
/// Undo path. Every section runs, and every failure is reported.
@MainActor
enum AgentDeleteRecoveryChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    private actor Gate {
        private(set) var entered = false
        private var open = false
        func hold() async {
            entered = true
            while !open { try? await Task.sleep(for: .milliseconds(5)) }
        }
        func release() { open = true }
    }

    static func run() async throws -> String {
        guard ProcessInfo.processInfo.environment["CONTINUUM_APP_SUPPORT"] != nil else {
            throw Failure(description: "refusing to run without CONTINUUM_APP_SUPPORT")
        }
        let h = try QuickHideChecks.makeHarness(name: "delete-recovery")
        defer { h.tearDown() }
        let fixture = h.fixture
        let delegate = h.delegate
        let supervisor = delegate.qaAgentSupervisor
        let manager = FileManager.default
        let layout = AgentStore(smokeTest: false).layout
        var failures: [String] = []
        var requests: [AgentDeleteConfirmationRequest] = []
        delegate.agentDeleteConfirmationProvider = { requests.append($0); return true }
        var tileDialogs = 0
        delegate.qaTileDeleteAlertRunner = { _ in
            tileDialogs += 1
            return .alertFirstButtonReturn // Cancel
        }
        // No real process or session file is ever read.
        let claudeHome = fixture.tempRoot.appendingPathComponent("claude-home", isDirectory: true)
        try manager.createDirectory(at: claudeHome, withIntermediateDirectories: true)
        supervisor.sessionFilesHome = claudeHome
        delegate.shellHandoffClaudeHome = claudeHome
        supervisor.externalProcessSampler = { [] }

        func fail(_ message: String) {
            failures.append(message)
            fputs("FAIL \(message)\n", stderr)
        }
        func check(_ condition: Bool, _ message: @autoclosure () -> String) {
            if !condition { fail(message()) }
        }
        func wait(_ seconds: Double = 3, until condition: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return condition()
        }
        func spawn(_ name: String, parent: AgentID? = nil, harness: AgentHarness = .pi, cwd: URL? = nil,
                   project: UUID? = nil, root: URL? = nil) -> AgentID {
            supervisor.spawn(
                role: nil, prompt: nil, cwd: cwd ?? fixture.pbRoot, harness: harness,
                model: harness == .claudeCode ? "anthropic/claude-haiku-4-5-20251001" : "openai-codex/gpt-5.6-sol",
                thinking: harness == .claudeCode ? "low" : "high",
                projectId: project ?? fixture.projectPb, projectRoot: root ?? fixture.pbRoot,
                parentAgentID: parent, displayName: name)
        }
        func delete(_ ids: [AgentID]) {
            delegate.qaRefreshAgentSurfaces()
            h.inbox.onBulkAction?(.delete, ids.map(\.rawValue))
        }
        func restore(_ ids: [AgentID]) async { _ = await delegate.restoreDeletedAgents(ids.map(\.rawValue)) }
        func onDisk(_ id: AgentID) -> Bool { manager.fileExists(atPath: layout.agentFile(id: id).path) }
        func message() -> String { delegate.qaWorkspaceManagementMessage ?? "" }

        // 1. The session now belongs to another agent.
        do {
            let a = spawn("Session first owner", harness: .claudeCode)
            let session = AgentSupervisor.claudeSessionId(for: a)
            delete([a])
            let b = spawn("Session second owner", harness: .claudeCode)
            supervisor.linkExternalSession(b, AgentExternalSessionLink(
                mode: .movingHere, provider: .claude, sessionId: session, hostName: "Terminal",
                transcriptPath: nil, tracksProcess: true))
            supervisor.adoptExternalSession(b)
            check(supervisor.records[b]?.providerSessionId == session, "1 precondition: B moved the session in")
            await restore([a])
            check(supervisor.records[a] == nil,
                  "1 TWO WRITERS: the restored agent holds the session another agent moved in")
            check(supervisor.isRestorableDeleted(a), "1 the refused agent stays restorable")
            check(message().contains("Session second owner"), "1 the refusal names the owner — '\(message())'")
        }

        // 2. A terminal holds the session.
        do {
            let a = spawn("Terminal-held", harness: .claudeCode)
            let session = AgentSupervisor.claudeSessionId(for: a)
            delete([a])
            let holder = Process()
            holder.executableURL = URL(fileURLWithPath: "/bin/sleep")
            holder.arguments = ["120"]
            try holder.run()
            defer { holder.terminate() }
            let started = Date().addingTimeInterval(-120)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "UTC")
            formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
            let folder = claudeHome.appendingPathComponent(".claude/sessions", isDirectory: true)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("\(holder.processIdentifier).json")
            try JSONSerialization.data(withJSONObject: [
                "pid": Int(holder.processIdentifier), "sessionId": session, "cwd": fixture.pbRoot.path,
                "status": "idle", "kind": "interactive", "entrypoint": "cli",
                "procStart": formatter.string(from: started),
            ] as [String: Any]).write(to: file)
            let sample = ProcessSample(
                pid: holder.processIdentifier, parentPid: 1, startedAt: started,
                executablePath: "/usr/local/bin/claude", arguments: ["claude", "--resume", session], ownerTag: nil)
            supervisor.externalProcessSampler = { [sample] }
            await restore([a])
            check(supervisor.records[a] == nil, "2 TWO WRITERS: restored while a terminal holds the session")
            check(supervisor.isRestorableDeleted(a), "2 the refused agent stays restorable")
            check(message().localizedCaseInsensitiveContains("open"), "2 the refusal says why — '\(message())'")
            // The terminal exits: now it restores.
            try manager.removeItem(at: file)
            supervisor.externalProcessSampler = { [] }
            await restore([a])
            check(supervisor.records[a] != nil, "2 once the terminal is gone it restores — '\(message())'")
        }

        // 3. The checkout vanished.
        do {
            let checkout = fixture.tempRoot.appendingPathComponent("gone-checkout", isDirectory: true)
            try manager.createDirectory(at: checkout, withIntermediateDirectories: true)
            let a = spawn("Vanished checkout", cwd: checkout)
            delete([a])
            try manager.removeItem(at: checkout)
            await restore([a])
            check(supervisor.isRestorableDeleted(a), "3 THE RECORD WAS CONSUMED by a restore that could not adopt it")
            check(!message().contains("Restored"), "3 it announced success — '\(message())'")
            try manager.createDirectory(at: checkout, withIntermediateDirectories: true)
            await restore([a])
            check(supervisor.records[a] != nil, "3 with the folder back it restores")
        }

        // 4. One copy cannot be removed.
        do {
            let a = spawn("Stubborn copy")
            try manager.createDirectory(at: layout.archiveDirectory, withIntermediateDirectories: true)
            try manager.copyItem(at: layout.agentFile(id: a), to: layout.archivedAgentFile(id: a))
            try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: layout.archiveDirectory.path)
            delete([a])
            let said = message()
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: layout.archiveDirectory.path)
            let listed = supervisor.records[a] != nil
            check(listed == onDisk(a),
                  "4 THE REPORT IS FALSE: listed=\(listed) but onDisk=\(onDisk(a)) after '\(said)'")
            if !listed {
                check(supervisor.isRestorableDeleted(a), "4 a deleted agent can be restored")
            } else {
                check(said.contains("stayed"), "4 it says the agent stayed — '\(said)'")
            }
        }

        // 5. Every ancestor of a chosen subagent stays; the dialog names every lead.
        do {
            let root = spawn("Root lead")
            let nested = spawn("Nested lead", parent: root)
            let middle = spawn("Middle lead", parent: nested)
            let leaf = spawn("Deep reader", parent: middle)
            delete([nested, leaf])
            check(supervisor.records[nested] != nil,
                  "5 A NESTED LEAD WAS DELETED with its grandchild (asked \(requests.last?.agentNames ?? []))")
            check(supervisor.records[leaf] == nil, "5 the chosen subagent goes")
            await restore([nested, leaf])

            let solos = (1...13).map { spawn("Solo \($0)") }
            let twinA = spawn("Twin lead"), twinB = spawn("Twin lead")
            _ = spawn("Twin A helper", parent: twinA)
            _ = spawn("Twin B helper 1", parent: twinB)
            _ = spawn("Twin B helper 2", parent: twinB)
            delete(solos + [twinA, twinB])
            if let request = requests.last {
                let text = AppDelegate.deleteConfirmationText(request)
                check(text.contains("Twin lead (leads 1 subagent)") && text.contains("Twin lead (leads 2 subagents)"),
                      "5 each lead is named with its own count, past twelve targets too — '\(text)'")
                check(!text.contains("leads 3 subagents"), "5 same-named leads are not summed — '\(text)'")
            } else {
                fail("5 never asked")
            }
            await restore(solos + [twinA, twinB])
        }

        // 6. A tile in another workspace, under Always Confirm.
        do {
            // In memory only: the argument domain outranks anything saved.
            let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            UserDefaults.standard.setVolatileDomain(
                arguments.merging([DeleteConfirmPolicy.userDefaultsKey: DeleteConfirmPolicy.always.rawValue]) { _, new in new },
                forName: UserDefaults.argumentDomain)
            defer { UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }
            check(DeleteConfirmPolicy.current == .always, "6 precondition: Always Confirm")

            // The second dialog, in this workspace.
            let here = spawn("Tile here")
            delegate.qaRefreshAgentSurfaces()
            _ = delegate.revealAgentFromInbox(here.rawValue)
            let hereTile = supervisor.records[here]?.tileId
            check(hereTile != nil, "6 precondition: it has a tile")
            tileDialogs = 0
            delete([here])
            check(tileDialogs == 0, "6 A SECOND DIALOG asked about the tile after Delete was confirmed")
            if let hereTile {
                check(fixture.canvas.tileRecord(for: hereTile) == nil, "6 CANCELLING IT LEFT THE TILE of a deleted agent")
                check(!(try fixture.storePb.loadCanvas()).tiles.contains { $0.id == hereTile }, "6 and its saved tile")
            }
            await restore([here])

            // Another workspace.
            check(delegate.qaSwitchWorkspaceFromSidebar(fixture.workspaceWB), "6 precondition: workspace B opens")
            let far = spawn("Tile elsewhere", cwd: fixture.pcRoot, project: fixture.projectPc, root: fixture.pcRoot)
            delegate.qaRefreshAgentSurfaces()
            _ = delegate.revealAgentFromInbox(far.rawValue)
            guard let farTile = supervisor.records[far]?.tileId else { throw Failure(description: "6 no tile in B") }
            let sessions = ManagedAgentSessionStore(projectRoot: fixture.pcRoot)
            if try sessions.load(tileId: farTile) == nil {
                fputs("note: the new tile had no managed session file\n", stderr)
            }
            let hadSession = try sessions.load(tileId: farTile) != nil
            try fixture.runtime.controller(for: fixture.projectPc)?.flushCanvasSave()
            check((try fixture.storePc.loadCanvas()).tiles.contains { $0.id == farTile }, "6 precondition: B saved the tile")
            check(delegate.qaSwitchWorkspaceFromSidebar(fixture.workspaceWA), "6 precondition: back to A")
            delete([far])
            check(supervisor.records[far] == nil, "6 deleted from workspace A")
            check(!(try fixture.storePc.loadCanvas()).tiles.contains { $0.id == farTile },
                  "6 THE OTHER WORKSPACE KEEPS THE TILE of a deleted agent")
            check(try sessions.load(tileId: farTile) == nil, "6 and its managed session file")
            await restore([far])
            check(supervisor.records[far]?.tileId == farTile,
                  "6 restore gives back THAT tile, not a fresh one — \(String(describing: supervisor.records[far]?.tileId))")
            check((try fixture.storePc.loadCanvas()).tiles.contains { $0.id == farTile }, "6 saved in workspace B again")
            check(try sessions.load(tileId: farTile) != nil || !hadSession, "6 with its session file")
            check(delegate.qaSwitchWorkspaceFromSidebar(fixture.workspaceWB), "6 B opens again")
            let shown = await wait { (fixture.canvas.tileView(for: farTile) as? ManagedAgentTileNSView)?.isAttachedToAgent == true }
            check(shown, "6 B shows the restored tile attached")
            check(delegate.qaSwitchWorkspaceFromSidebar(fixture.workspaceWA), "6 back to A")
        }

        // 7. A lead with a pinned popped-out helper, undone straight away.
        do {
            let lead = spawn("Pinning lead")
            delegate.qaRefreshAgentSurfaces()
            _ = delegate.revealAgentFromInbox(lead.rawValue)
            let helper = spawn("Pinned helper", parent: lead)
            delegate.qaRefreshAgentSurfaces()
            let tile = try supervisor.popOut(helper)
            check(supervisor.setPinned(helper, true), "7 precondition: pinned")
            let sessions = ManagedAgentSessionStore(projectRoot: fixture.pbRoot)
            let hadSession = try sessions.load(tileId: tile) != nil
            delete([lead])
            await restore([lead])
            let record = supervisor.records[helper]
            check(record?.tileId == tile && fixture.canvas.tileRecord(for: tile) != nil,
                  "7 THE PINNED HELPER CAME BACK TILELESS — \(String(describing: record?.tileId))")
            check(record?.pinned == true, "7 and unpinned")
            check(try sessions.load(tileId: tile) != nil || !hadSession, "7 and without its session file")
        }

        // 8. Deleted while streaming, with a save in flight; quit right after.
        do {
            let a = spawn("Streaming reader")
            let thread = AgentSupervisor.threadId(for: a)
            func say(_ text: String) {
                supervisor.qaDeliver(.contentDelta(threadId: thread, turnId: "1", streamKind: .assistant, delta: text), to: a)
            }
            supervisor.setEventsPresented(true, for: a)
            supervisor.qaDeliver(.turnStarted(threadId: thread, turnId: "1"), to: a)
            say("stream-first. ")
            for _ in 0..<200 where !(await supervisor.qaSavedTranscriptContains("stream-first", for: a)) {
                await supervisor.qaSaveTranscript(for: a)
                try await Task.sleep(for: .milliseconds(20))
            }
            await supervisor.qaWaitForTranscriptPersistence(for: a)
            let gate = Gate()
            supervisor.qaBeforeTranscriptSave = { await gate.hold() }
            say("stream-second. ")
            let saving = Task { await supervisor.qaSaveTranscript(for: a) }
            for _ in 0..<400 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
            check(await gate.entered, "8 precondition: a save is in flight")
            say("stream-third-after-the-save-began. ")
            supervisor.qaBeforeTranscriptSave = nil
            delete([a])
            var quitReturned = false
            let quit = Task { @MainActor in
                _ = await supervisor.finishTranscriptSavesForQuit(within: .seconds(10))
                quitReturned = true
            }
            try await Task.sleep(for: .milliseconds(300))
            check(!quitReturned, "8 QUIT DID NOT WAIT for the deleted agent's save")
            await gate.release()
            await quit.value
            await saving.value
            await restore([a])
            let kept = await wait { supervisor.records[a] != nil }
            check(kept, "8 restored")
            var found = false
            for _ in 0..<100 where !found {
                found = await supervisor.qaSavedTranscriptContains("stream-third-after-the-save-began", for: a)
                if !found { try await Task.sleep(for: .milliseconds(10)) }
            }
            check(found, "8 TEXT WAS LOST: what streamed after the in-flight save began is not in the transcript")
        }

        // 9. A busy Terminal face ends with the Delete.
        do {
            AgentModelCatalog.shared.resetForQA(snapshot: AgentCatalogQAFixture.claude)
            let ghostty = try GhosttyRuntimeContext()
            defer { ghostty.shutdown() }
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 2000, height: 1200),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = fixture.canvas
            window.orderFrontOffscreenForChecks()
            defer { window.orderOut(nil) }
            delegate.qaAttachWindowForOfflineCheck(window)
            let pidFile = fixture.tempRoot.appendingPathComponent("face.pid")
            let script = fixture.tempRoot.appendingPathComponent("claude")
            try "#!/bin/sh\necho $$ > '\(pidFile.path)'\nexec /bin/sleep 120\n".write(to: script, atomically: true, encoding: .utf8)
            try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            let a = spawn("Terminal face", harness: .claudeCode)
            delegate.qaRefreshAgentSurfaces()
            _ = delegate.revealAgentFromInbox(a.rawValue)
            guard let tile = supervisor.records[a]?.tileId,
                  let view = fixture.canvas.tileView(for: tile) as? ManagedAgentTileNSView else {
                throw Failure(description: "9 no tile view")
            }
            var environment = AgentTerminalFaceEnvironment(
                ghostty: ghostty, tmuxPath: nil, defaults: h.suite, claudeHome: claudeHome)
            environment.claudeCommand = { PiAgentRunner.ResolvedCommand(executable: script.path, prefixArgs: []) }
            environment.pollInterval = 0.2
            environment.confirm = { _, _ in true }
            view.terminalFaceEnvironment = environment
            _ = view.toggleFace()
            func pump(_ seconds: Double, until condition: () -> Bool) -> Bool {
                let end = Date().addingTimeInterval(seconds)
                while Date() < end, !condition() {
                    if let app = try? ghostty.app { ghostty_app_tick(app) }
                    RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
                }
                return condition()
            }
            func pid() -> pid_t? {
                (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            }
            let up = pump(10) { pid() != nil }
            check(up && view.face == .terminal, "9 precondition: claude runs in the Terminal face (face \(view.face))")
            if up, let child = pid() {
                supervisor.noteTerminalFaceBusy(a, busy: true)
                delete([a])
                check((requests.last?.runningCount ?? 0) == 1, "9 the dialog says the Terminal turn will be stopped")
                let ended = pump(6) { kill(child, 0) != 0 }
                check(ended, "9 THE TERMINAL CLAUDE KEEPS RUNNING after Delete")
                if !ended { kill(child, SIGKILL) }
                view.prepareForRemovalFromScene()
            }
        }

        supervisor.stopAll()
        guard failures.isEmpty else {
            throw Failure(description: "AgentDeleteRecovery: \(failures.count) failed\n" + failures.joined(separator: "\n"))
        }
        return "AgentDeleteRecovery passed: restore refuses a session another agent or a terminal holds; a vanished checkout "
            + "keeps the record; a copy that cannot be removed is reported truthfully; ancestors of a chosen subagent stay and "
            + "every lead is named; tiles in any workspace close without a second dialog and return; a pinned helper returns "
            + "pinned; text streamed during the delete survives and quit waits for it; the Terminal face ends"
    }
}
