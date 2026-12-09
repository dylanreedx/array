import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// `--sidebar-footer-idle-check`. Seen on film 2026-12-03: a lead's sidebar row
/// said "1 working · 1 done" and drew a Working chip while the footer under
/// the lead's composer said "2 idle". The sidebar read the supervisor's turn
/// snapshot; the footer re-derived each helper from the raw event history,
/// which is capped at `replayCap` events and only knew a turn was running from
/// a `sessionStateChanged(.running)` inside that window. A long Claude turn
/// pushes that event out of the window, and Codex's app server sends it once
/// per session, never again for a later turn.
///
/// Drives the production `deliver` path with what each translator emits, then
/// reads the footer line drawn by the mounted lead tile and the lead's tally
/// and rows from a sidebar fed by the app's own row build. Mid-turn both must
/// say working; finished and reported, both must say done.
@MainActor
enum SidebarFooterIdleChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    static func run() async throws -> String {
        let b = try ManagedModeChecks.bench("sidebar-footer-idle")
        defer { b.tearDown() }
        b.f.delegate.qaStubCompanionPublish()
        let supervisor = b.supervisor, lead = b.f.agentId
        // Keep helper results in the collect channel. A wake would start a
        // fake lead turn and could repaint the footer during a queue-only edit.
        supervisor.helperCompletionEnabled = { _ in false }
        let tile = try ManagedLeadPlanChecks.mountLead(b)
        let footer = tile.qaLeadPlanView

        // The lead is mid-turn, as it is while its helpers work: a lead that
        // never took a turn is a draft the sidebar does not list.
        supervisor.qaDeliver(.sessionStateChanged(.running), to: lead)
        supervisor.qaDeliver(.turnStarted(threadId: AgentSupervisor.threadId(for: lead), turnId: "l1"), to: lead)
        func helper(_ name: String, _ harness: AgentHarness) -> AgentID {
            supervisor.spawn(role: nil, prompt: nil, cwd: b.f.pbRoot, harness: harness,
                model: ManagedModeChecks.model, thinking: "medium", projectId: b.f.projectPb,
                projectRoot: b.f.pbRoot, parentAgentID: lead, displayName: name)
        }
        let claude = helper("Download tests", .claudeCode)
        let codex = helper("Offline maps", .codex)
        let ct = AgentSupervisor.threadId(for: claude), xt = AgentSupervisor.threadId(for: codex)

        // Claude: `system/init` opens the turn (ClaudeEventTranslator), then the
        // turn streams. A real turn runs well past the replay window.
        supervisor.qaDeliver(.sessionStateChanged(.ready), to: claude)
        supervisor.qaDeliver(.sessionStateChanged(.running), to: claude)
        supervisor.qaDeliver(.turnStarted(threadId: ct, turnId: "c1"), to: claude)
        for i in 0..<(AgentSupervisor.replayCap + 100) {
            supervisor.qaDeliver(.contentDelta(threadId: ct, turnId: "c1", streamKind: .assistant, delta: "token \(i) "), to: claude)
        }
        // Codex app server: session ready/running on the first thread only
        // (CodexAppServerEventTranslator), a finished first turn, then a second.
        supervisor.qaDeliver(.sessionStateChanged(.ready), to: codex)
        supervisor.qaDeliver(.sessionStateChanged(.running), to: codex)
        supervisor.qaDeliver(.turnStarted(threadId: xt, turnId: "x1"), to: codex)
        supervisor.qaDeliver(.contentDelta(threadId: xt, turnId: "x1", streamKind: .assistant, delta: "first"), to: codex)
        supervisor.qaDeliver(.turnCompleted(threadId: xt, turnId: "x1", outcome: .completed, errorMessage: nil), to: codex)
        supervisor.qaDeliver(.sessionStateChanged(.ready), to: codex)
        supervisor.qaDeliver(.turnStarted(threadId: xt, turnId: "x2"), to: codex)
        supervisor.qaDeliver(.contentDelta(threadId: xt, turnId: "x2", streamKind: .assistant, delta: "second"), to: codex)

        var report: [String] = []
        let stillsDir = ProcessInfo.processInfo.environment["ARRAY_STILLS_DIR"].map { URL(fileURLWithPath: $0) }

        func sidebar(_ phase: String) throws -> (line: String, working: Int, done: Int, chips: [String]) {
            var seen: (String, Int, Int, [String])?
            for dark in [false, true] {
                let f = try SidebarHelperHoverChecks.fixture(style: "duplex", dark: dark)
                defer { f.close() }
                f.inbox.clock = { Date() }
                f.inbox.restoreParentFolds([lead.rawValue: true])
                f.inbox.reload(rows: b.f.delegate.agentInboxRowsForQA())
                f.inbox.layoutForQA()
                if let stillsDir {
                    try SidebarParityCapture.capture(f.inbox, to: stillsDir.appendingPathComponent("sidebar-\(phase)-\(dark ? "dark" : "light").png"))
                }
                guard let tally = f.inbox.sidebarTallies[lead.rawValue] else {
                    let rows = f.inbox.allRowsForQA.map { "\($0.title) parent=\($0.parentId.map { $0 == lead.rawValue ? "lead" : "other" } ?? "none") id=\($0.id == lead.rawValue ? "lead" : "-")" }
                    throw Failure(description: "\(phase): the lead has no tally in the sidebar; rows \(rows)")
                }
                let chips = [claude, codex].map { id in
                    f.inbox.pushedRowForQA(id: id.rawValue).map { "\($0.state)" } ?? "missing"
                }
                let line = f.inbox.countLineTextForQA(id: lead.rawValue) ?? ""
                seen = (line, tally.count(.working), tally.count(.done), chips)
            }
            return seen!
        }
        func footerLine(_ phase: String) throws -> String {
            footer.layoutSubtreeIfNeeded()
            if let stillsDir, !footer.isHidden {
                try ManagedLeadPlanChecks.stills(tile, view: footer, to: stillsDir, name: "footer-\(phase)")
            }
            return footer.qaLineText
        }

        // 1. Mid-turn: both helpers working, on every surface.
        try await AgentPresenceChecks.eventually("mid-turn: the footer never counted two helpers", timeout: 5) {
            (footer.presentation?.counts.working ?? 0) + (footer.presentation?.counts.waiting ?? 0) >= 2
        }
        try await Task.sleep(for: .milliseconds(400))
        let mid = try sidebar("working")
        let midFooter = try footerLine("working")
        report.append("mid-turn: sidebar \"\(mid.line)\" chips \(mid.chips), footer \"\(midFooter)\"")
        guard mid.working == 2, mid.chips == ["working", "working"] else {
            throw Failure(description: "mid-turn: the sidebar did not show two working helpers: \(report.joined(separator: "; "))")
        }
        guard footer.presentation?.counts.working == 2, midFooter.contains("Unfiled"), !midFooter.contains("idle") else {
            throw Failure(description: "mid-turn: the footer disagrees with the sidebar: \(report.joined(separator: "; "))")
        }

        // 2. Finished and reported: both done, nothing running or idle anywhere.
        for (id, thread, turn) in [(claude, ct, "c1"), (codex, xt, "x2")] {
            supervisor.qaDeliver(.turnCompleted(threadId: thread, turnId: turn, outcome: .completed, errorMessage: nil), to: id)
            supervisor.qaDeliver(.sessionStateChanged(.ready), to: id)
            guard supervisor.fileReport(AgentReport(summary: "Finished"), for: id, at: Date().addingTimeInterval(1)) else {
                throw Failure(description: "finish: the helper's report was refused")
            }
        }
        try await AgentPresenceChecks.eventually("finish: the footer never moved both helpers to done", timeout: 5) {
            footer.presentation?.counts.finished == 2
        }
        try await Task.sleep(for: .milliseconds(400))
        let end = try sidebar("done")
        let endFooter = try footerLine("done")
        report.append("finished: sidebar \"\(end.line)\" chips \(end.chips), footer \"\(endFooter)\"")
        guard end.working == 0, end.done == 2, endFooter == "Earlier work" else {
            throw Failure(description: "finished: the footer and sidebar disagree: \(report.joined(separator: "; "))")
        }
        var unexpectedEvents: [String] = []
        let eventObserver = supervisor.addDeliveredEventObserver { id, event in
            if id == lead || id == claude || id == codex {
                let kind = String(describing: event).prefix { $0 != "(" }
                unexpectedEvents.append("\(id == lead ? "lead" : id == claude ? "Claude" : "Codex") \(kind)")
            }
        }
        defer { supervisor.removeDeliveredEventObserver(eventObserver) }

        func seedFooter(working: Int) async throws {
            // Drain old coalesced refreshes, then set the visible precondition
            // through the plan observer. The next mutation gets no provider event.
            try await AgentPresenceChecks.eventually("earlier plan refresh did not settle") {
                supervisor.leadPlanActivityPending.isEmpty
            }
            supervisor.notifyLeadPlanChanged(lead)
            guard footer.presentation?.counts.working == working else {
                throw Failure(description: "footer fixture expected \(working) running, drew \(footer.qaLineText)")
            }
        }

        // The ready helper still has a runner slot while its turn drains.
        // Queue through the composer, then let a session hold block execution
        // after the slot is freed. The queue is its only source of Running.
        supervisor.qaBindRunnerForCapabilities(ScriptedAgentRunner(script: []), for: codex)
        try await seedFooter(working: 0)
        guard await supervisor.accept(.queue(AgentPrompt("One last follow-up")), for: codex) == .accepted,
              let queued = supervisor.queuedMessages(for: codex).first else {
            throw Failure(description: "queue: the fixture follow-up was refused")
        }
        var stale: [String] = []
        func verifyRunning(_ phase: String, _ running: Bool, for helper: AgentID) async throws {
            guard let snapshot = supervisor.sidebarTurnSnapshot(for: helper),
                  (InboxState.state(forSnapshot: snapshot) == .working) == running else {
                throw Failure(description: "\(phase): the supervisor snapshot did not change as expected")
            }
            do {
                try await AgentPresenceChecks.eventually("\(phase): footer did not refresh", timeout: 2) {
                    footer.presentation?.counts.working == (running ? 1 : 0)
                }
            } catch {
                // Capture both effects of the queue, even when the first
                // mutation failed to wake the presentation on the baseline.
            }
            let line = try footerLine(phase)
            report.append("\(phase): \(line)")
            if footer.presentation?.counts.working != (running ? 1 : 0)
                || line.contains("Unfiled") != running {
                stale.append("\(phase) expected Running=\(running), got \"\(line)\"")
            }
        }
        try await verifyRunning("queue-added", true, for: codex)
        guard supervisor.beginExternalHold(for: codex, hostName: "Fixture session owner") else {
            throw Failure(description: "queue: could not hold the session")
        }
        supervisor.qaBindRunnerForCapabilities(nil, for: codex)
        supervisor.qaDrainQueueForChecks(codex)
        await supervisor.qaQueueWritesSettled(for: codex)
        guard supervisor.queuedMessages(for: codex).map(\.id) == [queued.id] else {
            throw Failure(description: "queue: the follow-up escaped the session hold")
        }
        try await seedFooter(working: 1)
        supervisor.cancelQueuedMessage(queued.id, for: codex)
        await supervisor.qaQueueWritesSettled(for: codex)
        try await verifyRunning("queue-cancelled", false, for: codex)

        // Usage auto-resume projects a queued turn even with an empty queue.
        // Its toggle and removal also have no provider event of their own.
        let now = Date()
        let stop = AgentUsageLimitStop(window: "weekly", resetsAt: now.addingTimeInterval(3600))
        supervisor.qaSetUsagePause(AgentUsagePause(harness: .codex, accountId: nil, stop: stop,
                                                  stoppedAt: now, resumesAutomatically: false), for: codex)
        try await seedFooter(working: 0)
        supervisor.setUsageAutoResume(true, for: codex)
        try await verifyRunning("usage-auto-resume-on", true, for: codex)
        try await seedFooter(working: 1)
        supervisor.setUsageAutoResume(false, for: codex)
        try await verifyRunning("usage-auto-resume-off", false, for: codex)

        // The Terminal face reports busy independently of provider events.
        guard supervisor.beginTerminalFace(for: claude, reattaching: true) != nil else {
            throw Failure(description: "terminal face: could not prepare the status-only fixture")
        }
        try await seedFooter(working: 0)
        supervisor.noteTerminalFaceBusy(claude, busy: true)
        try await verifyRunning("terminal-face-busy", true, for: claude)
        try await seedFooter(working: 1)
        supervisor.endTerminalFace(for: claude, sessionId: nil, model: nil, tookTurns: false)
        try await verifyRunning("terminal-face-ended", false, for: claude)

        guard unexpectedEvents.isEmpty else {
            throw Failure(description: "unexpected runtime events: \(unexpectedEvents), footer mismatches: \(stale)")
        }
        guard stale.isEmpty else {
            throw Failure(description: "snapshot refresh: " + stale.joined(separator: "; "))
        }
        return "sidebar-footer-idle: footer, rows and chips agree for Claude and Codex helpers: " + report.joined(separator: "; ")
    }
}
