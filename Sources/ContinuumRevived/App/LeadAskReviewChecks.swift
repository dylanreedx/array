import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// `.plans/119`: the scenarios from the review of S3 to S6. Each runs on its
/// own bench inside the `--lead-ask-*-check` it belongs to.
extension LeadAskChecks {
    typealias Scenario = (name: String, run: @MainActor () async throws -> Void)

    /// One failure does not hide the next.
    static func scenarios(_ list: [Scenario]) async throws {
        var failures: [String] = []
        for s in list { do { try await s.run() } catch { failures.append("[\(s.name)] \(error)") } }
        guard failures.isEmpty else { throw Failure(description: failures.joined(separator: "\nFAIL: ")) }
    }

    private static func tool(_ b: Bench, _ id: AgentID, _ name: String, _ args: [String: Any]) async throws -> [String: Any] {
        let reply = try await WorkspaceAgentReportChecks.call(b.configuration(for: id), name, args)
        try expect(!reply.isError, "\(name) \(args) was refused: \(reply.reply)")
        return reply.reply["result"] as? [String: Any] ?? [:]
    }
    private static func leadEnds(_ b: Bench, _ hold: String? = nil) async throws {
        if let hold { try release(b, hold) }
        try await AgentPresenceChecks.eventually("lead-ask: the lead's turn \(hold ?? "") did not end", timeout: 15) {
            !b.supervisor.isRunning(b.f.agentId) && b.supervisor.queuedMessages(for: b.f.agentId).isEmpty
        }
    }
    private static func reports(_ b: Bench, _ id: AgentID, release name: String) async throws {
        _ = try await tool(b, id, "array_report", ["summary": "Finished"])
        try release(b, name)
        try await ManagedModeChecks.settled(b, id)
    }
    private static func turn(_ b: Bench, _ words: String, hold: String) async throws {
        try await send(b, .sendPrompt(AgentPrompt("\(words)\nHOLD-\(hold)")))
        try await running(b, b.f.agentId, words)
    }
    private static func state(_ b: Bench, _ understood: String) async throws -> String {
        let said = try await tool(b, b.f.agentId, "array_status", ["now": understood, "ask": ["understood": understood, "doing": [understood], "doneWhen": "Dylan has it"]])
        guard let id = said["askId"] as? String else { throw Failure(description: "lead-ask: \(understood) was not stated: \(said)") }
        return id
    }
    private static func ask(_ b: Bench, _ id: String) throws -> [String: Any]? { try rawAsks(b).first { $0["id"] as? String == id } }
    private static func how(_ ask: [String: Any]?) -> String? { (ask?["closed"] as? [String: Any])?["how"] as? String }
    private static func window(_ tile: ManagedAgentTileNSView) -> NSWindow {
        tile.removeFromSuperview()
        tile.frame = NSRect(x: 0, y: 0, width: 960, height: 620)
        let window = SidebarParityCapture.KeyWindow(contentRect: tile.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = tile
        window.orderFrontOffscreenForChecks()
        return window
    }
    private static func helper(_ b: Bench, _ name: String, on s: AgentSupervisor, parent: AgentID? = nil) -> AgentID {
        s.spawn(role: nil, prompt: nil, cwd: b.f.pbRoot, harness: .claudeCode, model: ManagedModeChecks.model, thinking: "high",
                projectId: b.f.projectPb, projectRoot: b.f.pbRoot, parentAgentID: parent ?? b.f.agentId, displayName: name)
    }

    // MARK: --lead-ask-archive-check

    /// Array quits (an update) with a helper from before asks mid-turn. It is
    /// unfinished work, not earlier work, and Archive never takes it.
    static func archiveCutOff() async throws {
        let b = try bench("lead-ask-archive-cut-off")
        defer { b.tearDown() }
        let lead = b.f.agentId
        let tile = try ManagedLeadPlanChecks.mountLead(b)
        let line = tile.qaLeadPlanView
        let window = window(tile)
        defer { line.close(); window.orderOut(nil) }
        let cut = helper(b, "Offline maps", on: b.supervisor), finished = helper(b, "Download tests", on: b.supervisor)
        try expect(b.supervisor.send("run the tests", to: finished), "setup: the finished helper's message was refused")
        try await ManagedModeChecks.settled(b, finished)
        try expect(b.supervisor.send("HOLD-cut draw the maps", to: cut), "setup: the cut-off helper's message was refused")
        try await running(b, cut, "the helper to cut off")
        b.supervisor.stopAll()

        let app = AgentSupervisor(store: AgentStore(smokeTest: false))
        app.helperCompletionEnabled = { _ in false }
        app.configureManagedMode(defaults: b.settings); app.restore()
        defer { app.stopAll() }
        tile.detach(); tile.attach(agentID: lead, supervisor: app)
        defer { tile.detach() }
        try expect(app.leadAskFile(for: lead).asks.isEmpty && app.leadAskFile(for: lead).unfiled.isEmpty, "nonvacuity: the lead has asks")
        var wrong: [String] = []
        let want = "Unfiled: Offline maps, no report yet"
        func onTheLine(_ when: String) async {
            try? await AgentPresenceChecks.eventually("", timeout: 5) { line.qaLineText == want }
            if line.qaLineText != want || line.qaPile.map(\.kind) != [.agent(cut, working: true)] {
                wrong.append("\(when) the line reads \"\(line.qaLineText)\" with \(line.qaPile.count) orbs, not \"\(want)\"")
            }
        }
        await onTheLine("after the relaunch")
        try still("cut-off", tile: tile, line: line, window: window)
        line.open()
        guard let chip = line.list?.archiveChip else { throw Failure(description: "lead-ask: no Archive for the finished helper; \(wrong)") }
        try still("cut-off-list", tile: tile, line: line, window: window)
        chip.performClick(nil)
        line.close()
        if app.records[finished]?.archivedAt == nil { wrong.append("Archive left the finished helper") }
        if app.records[cut]?.archivedAt != nil { wrong.append("Archive put the cut-off helper in History") }
        // A turn of the lead's about something else does not finish it.
        let said = await app.accept(.sendPrompt(AgentPrompt("What is the time plan?")), for: lead)
        try expect(said == .accepted, "setup: the lead refused a message")
        try await AgentPresenceChecks.eventually("lead-ask: the unrelated turn did not end", timeout: 15) {
            !app.isRunning(lead) && app.records[lead]?.latestTerminalEvent?.outcome == .succeeded
        }
        app.noteLeadAsksSeen(lead)
        await onTheLine("after an unrelated turn")
        try expect(wrong.isEmpty, wrong.joined(separator: "; "))
        print("Lead ask archive, cut off passed: after a relaunch a helper cut off mid-turn stays on the line as unfinished, and Archive takes only the finished one")
    }

    /// The lead closed the ask. The sweep and the Archive button take the helper
    /// that finished, and none that is unfinished, alive or waiting on Dylan.
    static func archiveRefuses() async throws {
        let b = try bench("lead-ask-archive-refuses")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        _ = try ManagedLeadPlanChecks.mountLead(b)
        try await turn(b, "Check the release", hold: "lead")
        func work(_ name: String, _ task: String) async throws -> AgentID { try await delegate(b, name, task: task) }
        let done = try await work("done", "HOLD-done x")
        let asking = try await work("open question", "HOLD-asking x")
        let failed = try await work("failed", "FAIL-turn x")
        let stopped = try await work("cut off", "HOLD-stopped x")
        let late = try await work("follow-up failed", "HOLD-late x")
        let waking = try await work("scheduled wakeup", "HOLD-waking x")
        let queued = try await work("queued message", "HOLD-queued x")
        for id in [done, asking, stopped, late, waking, queued] { try await running(b, id, "a helper") }
        _ = try await tool(b, asking, "array_status", ["now": "Waiting", "needsYou": "Delete the old table?"])
        _ = try await tool(b, waking, "array_schedule_agent", ["op": "create", "idempotencyKey": "check", "prompt": "Check the benchmark",
                                                               "runAt": ISO8601DateFormatter().string(from: Date().addingTimeInterval(36_000))])
        try release(b, "asking"); try await ManagedModeChecks.settled(b, asking)
        for (id, name) in [(done, "done"), (late, "late"), (waking, "waking")] { try await reports(b, id, release: name) }
        // It reported, and a message for it waits behind a stop.
        _ = try await tool(b, queued, "array_report", ["summary": "Finished"])
        let accepted = await supervisor.accept(.queue(AgentPrompt("One more thing")), for: queued)
        try expect(accepted == .accepted, "setup: the follow-up was refused")
        supervisor.stop(queued, byUser: true); supervisor.stop(stopped)
        try await AgentPresenceChecks.eventually("lead-ask: the stops were not recorded", timeout: 15) {
            [queued, stopped].allSatisfy { !supervisor.isRunning($0) && supervisor.records[$0]?.runCompletedAt != nil }
        }
        _ = try await tool(b, lead, "array_status", ["now": "Closing", "ask": ["close": "done"]])
        try await leadEnds(b, "lead")
        try expect(supervisor.send("FAIL-turn one more look", to: late), "setup: the follow-up was refused")
        try await AgentPresenceChecks.eventually("lead-ask: the failures were not recorded", timeout: 15) {
            [failed, late].allSatisfy { supervisor.records[$0]?.latestTerminalEvent?.outcome == .failed && !supervisor.isRunning($0) }
        }
        // Subagents the lead's CLI runs inside itself.
        func native(_ source: String) throws -> AgentID {
            guard let id = supervisor.handleSpawnRequest(SpawnRequest(role: "general-purpose", prompt: source, isolated: false,
                                                                      sourceItemID: source, observedOnly: true), from: lead) else {
                throw Failure(description: "lead-ask: the CLI's subagent was not adopted")
            }
            supervisor.qaDeliver(.turnStarted(threadId: AgentSupervisor.threadId(for: id), turnId: source), to: id)
            return id
        }
        let subagent = try native("toolu_running")
        try expect(supervisor.queuedMessages(for: queued).count == 1, "nonvacuity: nothing is queued for the queued helper")

        supervisor.noteLeadAsksSeen(lead, now: Date().addingTimeInterval(60))
        supervisor.sweepLeadAsks(now: Date().addingTimeInterval(3700))
        let counted = supervisor.leadPlan(for: lead)?.earlierWork ?? 0
        supervisor.archiveEarlierWork(of: lead)
        var wrong: [String] = []
        if supervisor.records[done]?.archivedAt == nil { wrong.append("the finished helper stayed") }
        let mustStay = [("an open question", asking), ("a failed turn", failed), ("a cut-off turn", stopped), ("a failed follow-up", late),
                        ("a scheduled wakeup", waking), ("a queued message", queued), ("a running CLI subagent", subagent)]
        let taken = mustStay.filter { supervisor.records[$0.1]?.archivedAt != nil }.map(\.0)
        if !taken.isEmpty { wrong.append("History took helpers with: " + taken.joined(separator: ", ")) }
        if counted != 0 { wrong.append("\"Earlier work\" counts \(counted) helpers, and none is from before asks") }
        if !supervisor.leadAskLines(for: lead).contains(where: { $0.phase == .needsYou && $0.line?.contains("Delete the old table?") == true }) {
            wrong.append("the open question left the strip")
        }
        if !supervisor.canDeliverScheduledWakeup(to: waking) { wrong.append("the helper's scheduled wakeup can no longer reach it") }
        try expect(wrong.isEmpty, wrong.joined(separator: "; "))
        print("Lead ask archive, refuses passed: only the finished helper went; a question, a failure, a cut-off turn, a wakeup, a queued message and a running CLI subagent each kept theirs")
    }

    /// An ask is not done while its lead scheduled itself to come back to it. A
    /// schedule for one ask keeps no other open.
    static func archiveLeadWakeup() async throws {
        let b = try bench("lead-ask-wakeup")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        _ = try ManagedLeadPlanChecks.mountLead(b)
        try await turn(b, "Watch the benchmark", hold: "one")
        _ = try await tool(b, lead, "array_schedule_agent", ["op": "create", "idempotencyKey": "check", "prompt": "Check the benchmark HOLD-wake",
                                                             "runAt": ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))])
        try await leadEnds(b, "one")
        try await send(b, .sendPrompt(AgentPrompt("What time is it?")))
        try await leadEnds(b)
        supervisor.sweepLeadAsks()
        var wrong: [String] = []
        if let how = how(try rawAsks(b).first) { wrong.append("the ask closed as \(how) with the lead's wakeup for it an hour away") }
        if how(try rawAsks(b).last) != "done" { wrong.append("the wakeup kept another ask open") }
        let line = supervisor.leadAskLines(for: lead).last { $0.title.hasPrefix("Watch the benchmark") }?.line
        if line?.hasPrefix("lead checks back") != true { wrong.append("the strip does not say the lead checks back: \(line ?? "nothing")") }
        try expect(wrong.isEmpty, wrong.joined(separator: "; "))
        try await supervisor.qaTickWakeups(now: Date().addingTimeInterval(3601))
        try await running(b, lead, "the woken turn")
        supervisor.sweepLeadAsks()
        try expect(how(try rawAsks(b).first) == nil, "the ask closed while the lead works on its wakeup")
        try await leadEnds(b, "wake")
        try await AgentPresenceChecks.eventually("lead-ask: the ask did not close after the wakeup's turn") { (try? how(rawAsks(b).first)) == "done" }
        print("Lead ask archive, wakeup passed: an ask waits for the wakeup its lead scheduled for it, and closes after that turn")
    }

    /// All a lead has left is a helper that finished days ago; and the strip's
    /// refresh does not slow down with records that are not this lead's.
    static func archiveOldLeftovers() async throws {
        let b = try bench("lead-ask-archive-old")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        _ = try ManagedLeadPlanChecks.mountLead(b)
        let then = Date().addingTimeInterval(-3 * 86_400)
        for i in 0..<30 {
            let old = helper(b, "Leftover \(i)", on: supervisor), thread = AgentSupervisor.threadId(for: old)
            supervisor.qaDeliver(.turnStarted(threadId: thread, turnId: "old"), to: old, now: then)
            supervisor.qaDeliver(.turnCompleted(threadId: thread, turnId: "old", outcome: .completed, errorMessage: nil), to: old, now: then.addingTimeInterval(60))
            supervisor.qaDeliver(.sessionStateChanged(.ready), to: old, now: then.addingTimeInterval(60))
            try expect(supervisor.fileReport(AgentReport(summary: "Finished"), for: old, at: then.addingTimeInterval(61)), "setup: the old report was refused")
        }
        let store = AgentStore(smokeTest: false)
        guard let model = supervisor.records[lead] else { throw Failure(description: "lead-ask: no lead record") }
        for i in 0..<1500 {
            try store.upsert(AgentRecord(id: AgentID(rawValue: UUID()), displayName: "Other \(i)", harness: model.harness, model: model.model,
                                         thinking: model.thinking, cwd: model.cwd, projectId: model.projectId, createdAt: Date(), lastActivityAt: Date()))
        }
        func refresh(_ s: AgentSupervisor) -> Double {
            // What the refresh adds for leftovers, timed by itself: the plan may
            // return before it, and then says nothing about its cost.
            _ = s.earlierWorkHelpers(of: lead)
            let samples = (0..<15).map { _ -> Double in
                let start = DispatchTime.now().uptimeNanoseconds
                _ = s.earlierWorkHelpers(of: lead)
                return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            }
            return samples.sorted()[samples.count / 2]
        }
        let few = refresh(supervisor)
        supervisor.stopAll()
        let app = AgentSupervisor(store: store)
        app.configureManagedMode(defaults: b.settings); app.restore()
        defer { app.stopAll() }
        let many = refresh(app)
        try expect(app.records.count > 1500, "nonvacuity: the relaunch read \(app.records.count) records")
        var wrong: [String] = []
        if app.leadPlan(for: lead)?.earlierWork != 30 { wrong.append("30 helpers that finished days ago are no \"Earlier work\": \(String(describing: app.leadPlan(for: lead)?.earlierWork))") }
        let cost = String(format: "%.1f ms with 31 records, %.1f ms with 1531", few, many)
        print("lead-ask: one strip refresh takes \(cost)")
        // 30 walks of 1,500 records each cost several times this.
        if many - few > 12 { wrong.append("a strip refresh walks every record for each helper: \(cost)") }
        try expect(wrong.isEmpty, wrong.joined(separator: "; "))
        print("Lead ask archive, old leftovers passed: the Archive button is there when they are all that is left")
    }

    /// A helper reported and its ask closed, and a helper of its own has a
    /// question or unfinished work. History would hide that one too.
    static func archiveNested() async throws {
        let b = try bench("lead-ask-archive-nested")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        _ = try ManagedLeadPlanChecks.mountLead(b)
        try await turn(b, "Check the release", hold: "lead")
        let parent = try await delegate(b, "Parent", task: "HOLD-parent check")
        try await running(b, parent, "the parent helper")
        let nested = helper(b, "Nested", on: supervisor, parent: parent)
        func works(_ text: String, _ outcome: AgentTerminalOutcome) async throws {
            let before = Date()
            try expect(supervisor.send(text, to: nested), "setup: the nested helper refused a message")
            try await AgentPresenceChecks.eventually("lead-ask: the nested turn did not end", timeout: 15) {
                !supervisor.isRunning(nested) && supervisor.records[nested]?.latestTerminalEvent.map { $0.endedAt >= before && $0.outcome == outcome } == true
            }
        }
        try await works("look", .succeeded)
        try expect(supervisor.declareStatus(.init(now: "Waiting", needsYou: "Delete it?", declaredAt: Date()), for: nested), "setup: the question was refused")
        try await reports(b, parent, release: "parent")
        _ = try await tool(b, lead, "array_status", ["now": "Closing", "ask": ["close": "done"]])
        try await leadEnds(b, "lead")
        var wrong: [String] = []
        func sweep() -> Bool {
            supervisor.noteLeadAsksSeen(lead, now: Date().addingTimeInterval(60))
            supervisor.sweepLeadAsks(now: Date().addingTimeInterval(3700))
            return supervisor.records[parent]?.archivedAt != nil
        }
        if sweep() { wrong.append("History took a helper whose own helper has a question for Dylan") }
        if wrong.isEmpty {
            _ = supervisor.declareStatus(.init(now: "Never mind", declaredAt: Date()), for: nested)
            try await works("FAIL-turn look again", .failed)
            if sweep() { wrong.append("History took a helper whose own helper is unfinished") }
        }
        if wrong.isEmpty {
            try await works("and once more", .succeeded)
            if !sweep() { wrong.append("nothing below it is open, and the helper stayed") }
        }
        try expect(wrong.isEmpty, wrong.joined(separator: "; "))
        print("Lead ask archive, nested passed: a helper stays while one below it has a question or is unfinished, and goes after")
    }

    // MARK: --lead-ask-needs-you-check

    /// Dylan presses a chip while the lead is busy, then takes it back. The ask
    /// and its question are as they were. A chip swallows no other message.
    static func needsYouTakenBack() async throws {
        let b = try bench("lead-ask-taken-back")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        let tile = try ManagedLeadPlanChecks.mountLead(b)
        let line = tile.qaLeadPlanView
        let window = window(tile)
        defer { line.close(); window.orderOut(nil) }
        func question(_ id: String) throws -> String? { (try ask(b, id)?["decision"] as? [String: Any])?["question"] as? String }
        func press(_ chip: String, on id: String) async throws {
            try await AgentPresenceChecks.eventually("lead-ask: the question is not on the line") { line.glance?.asks.contains { $0.id == id && $0.decision != nil } == true }
            line.open()
            try expect(line.list?.answerRails[id]?.qaPressChip(titled: chip) == true, "the answer \(chip) could not be pressed")
        }

        // One ask the lead never stated, and one it did.
        try await turn(b, "Get the release out", hold: "one")
        guard let plain = try rawAsks(b).last?["id"] as? String else { throw Failure(description: "lead-ask: no ask") }
        _ = try await tool(b, lead, "array_status", ["now": "Waiting on you", "needsYou": "Stable, or stay on Tip?", "options": ["Ship Stable", "Stay on Tip"]])
        try await leadEnds(b, "one")
        try await turn(b, "Fix the export", hold: "two")
        let stated = try await state(b, "The export is broken")
        _ = try await tool(b, lead, "array_status", ["now": "Waiting on you", "needsYou": "Drop the old CSV format?", "options": ["No", "Yes"], "askId": stated])
        try await leadEnds(b, "two")
        try await turn(b, "What else is open?", hold: "busy")

        var wrong: [String] = []
        try await press("Ship Stable", on: plain)
        try await send(b, .queue(AgentPrompt("Ship Stable")))
        guard let item = supervisor.queuedMessages(for: lead).last else { throw Failure(description: "lead-ask: the answer was not queued") }
        try expect(question(plain) == nil, "nonvacuity: the queued answer left the question open")
        supervisor.cancelQueuedMessage(item.id, for: lead)
        await supervisor.qaQueueWritesSettled(for: lead)
        if try ask(b, plain) == nil { wrong.append("cancelling the queued answer deleted the ask") }
        else if try question(plain) != "Stable, or stay on Tip?" { wrong.append("cancelling the queued answer lost the question") }
        try await press("Yes", on: stated)
        try await send(b, .queue(AgentPrompt("Yes")))
        supervisor.clearQueuedMessages(for: lead)
        await supervisor.qaQueueWritesSettled(for: lead)
        if try question(stated) != "Drop the old CSV format?" { wrong.append("clearing the queue lost the stated ask's question") }
        try await leadEnds(b, "busy")

        // "No" is pressed, cleared, and something else typed that starts with it.
        if try question(stated) != nil {
            try await press("No", on: stated)
            let before = try rawAsks(b).count
            try await send(b, .sendPrompt(AgentPrompt("Now look at pan")))
            try await leadEnds(b)
            if try rawAsks(b).count != before + 1 { wrong.append("\"Now look at pan\" was taken for the answer \"No\"") }
            if try question(stated) != "Drop the old CSV format?" { wrong.append("an unrelated message answered the question") }
        }
        // An answer that goes through still answers, with words of his own after it.
        if wrong.isEmpty {
            try await press("No", on: stated)
            try await turn(b, "No, keep reading it", hold: "answer")
            try expect(question(stated) == nil && rawAsks(b).filter { ($0["words"] as? String)?.hasPrefix("No, keep") == true }.isEmpty,
                       "a pressed answer with more words did not answer its ask")
            try await leadEnds(b, "answer")
        }
        try expect(wrong.isEmpty, wrong.joined(separator: "; "))
        print("Lead ask needs-you, taken back passed: a cancelled or cleared answer leaves the ask and its question, and a chip swallows no other message")
    }

    // MARK: --lead-ask-phone-check

    /// Tasks the phone would call finished, or failed, that this lead started.
    private static func told(_ b: Bench, on app: AgentSupervisor? = nil) throws -> (finished: Set<UUID>, failed: Set<UUID>) {
        let mine = try (app ?? b.supervisor).companionTaskSnapshot().tasks.filter { t in
            t.membershipComplete && t.members.first { $0.runID == t.rootRunID }?.agentID == b.f.agentId.rawValue && t.members.allSatisfy { $0.state.terminal }
        }
        return (Set(mine.filter { $0.members.allSatisfy { $0.state == .succeeded } }.map(\.taskID)),
                Set(mine.filter { $0.members.contains { $0.state == .failed } }.map(\.taskID)))
    }

    /// However many of Dylan's messages an ask took, the phone hears one "finished".
    static func phoneOneAlert() async throws {
        let b = try bench("lead-ask-phone-one")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        _ = try ManagedLeadPlanChecks.mountLead(b)
        var wrong: [String] = []
        var before = try told(b).finished
        func hears(_ count: Int, _ when: String) async throws {
            try? await AgentPresenceChecks.eventually("", timeout: 4) { (try? told(b).finished.subtracting(before).count) == count }
            try await Task.sleep(for: .seconds(1))
            let now = try told(b).finished
            if now.subtracting(before).count != count { wrong.append("\(when): the phone hears \"finished\" \(now.subtracting(before).count) times, not \(count)") }
            before = now
        }

        // A correction, after the first turn has ended.
        try await turn(b, "Fix the export", hold: "corra")
        let export = try await state(b, "The export is slow")
        try await leadSaysNeeds(b, "Which format?")
        try await leadEnds(b, "corra")
        _ = try await tool(b, lead, "array_status", ["now": "Going on", "askId": export])
        let prefix = AgentSupervisor.correctionPrefix(for: "The export is slow")
        supervisor.armLeadAskCorrection(UUID(uuidString: export)!, prefix: prefix, for: lead)
        try await turn(b, prefix + " it is wrong, not slow", hold: "corrb")
        try expect(try rawAsks(b).count == 1, "nonvacuity: the correction opened an ask")
        _ = try await tool(b, lead, "array_status", ["now": "Done", "ask": ["askId": export, "close": "done"]])
        try await leadEnds(b, "corrb")
        try await hears(1, "a corrected ask")

        // An answer chip.
        try await turn(b, "Get the release out", hold: "answera")
        let release = try rawAsks(b).last?["id"] as? String ?? ""
        try await leadSaysNeeds(b, "Stable or Tip?", options: ["Ship Stable", "Stay on Tip"])
        try await leadEnds(b, "answera")
        supervisor.armLeadAskAnswer(UUID(uuidString: release)!, answer: "Ship Stable", for: lead)
        try await turn(b, "Ship Stable", hold: "answerb")
        try await leadEnds(b, "answerb")
        try await AgentPresenceChecks.eventually("lead-ask: the answered ask did not close") { (try? how(ask(b, release))) == "done" }
        try await hears(1, "an ask answered with a chip")

        // A second message the lead merges, then a third merge on top of it.
        try await turn(b, "Measure startup", hold: "mergea")
        let startup = try rawAsks(b).last?["id"] as? String ?? ""
        let slow = try await delegate(b, "Measure startup", task: "HOLD-slow measure")
        try await running(b, slow, "the slow helper")
        try await leadEnds(b, "mergea")
        for (words, hold) in [("And on battery", "mergeb"), ("And cold", "mergec")] {
            try await turn(b, words, hold: hold)
            _ = try await tool(b, lead, "array_status", ["now": "Same work", "ask": ["mergeInto": startup]])
            try await leadEnds(b, hold)
        }
        try await reports(b, slow, release: "slow")
        try await hears(0, "a merged ask that is still open")
        _ = try await tool(b, lead, "array_status", ["now": "Done", "ask": ["askId": startup, "close": "done"]])
        try await hears(1, "an ask with two merged messages")

        // One message, two asks: the phone waits for both.
        try await turn(b, "Fix zoom and tidy the sidebar", hold: "split")
        let zoom = try await state(b, "Zoom lags"), sidebar = try await state(b, "The sidebar is untidy")
        _ = try await tool(b, lead, "array_status", ["now": "Zoom done", "ask": ["askId": zoom, "close": "done"]])
        let tidy = try await delegate(b, "Tidy sidebar", task: "HOLD-tidy tidy")
        try await running(b, tidy, "the sidebar helper")
        try await leadEnds(b, "split")
        try await reports(b, tidy, release: "tidy")
        try await hears(0, "one of a message's two asks is done")
        _ = try await tool(b, lead, "array_status", ["now": "Sidebar done", "ask": ["askId": sidebar, "close": "done"]])
        try await hears(1, "both of a message's asks are done")
        try expect(wrong.isEmpty, wrong.joined(separator: "; "))
        print("Lead ask phone, one alert passed: a corrected, answered, merged or split ask says \"finished\" once")
    }
    private static func leadSaysNeeds(_ b: Bench, _ question: String, options: [String] = []) async throws {
        _ = try await tool(b, b.f.agentId, "array_status", ["now": "Waiting on you", "needsYou": question].merging(options.isEmpty ? [:] : ["options": options]) { a, _ in a })
    }

    /// The lead's turn fails before it delegates anything: the phone says
    /// failed. What Dylan does about it then finishes once.
    static func phoneFailedTurn() async throws {
        let b = try bench("lead-ask-phone-failed")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        _ = try ManagedLeadPlanChecks.mountLead(b)
        try await send(b, .sendPrompt(AgentPrompt("FAIL-turn measure startup")))
        try await AgentPresenceChecks.eventually("lead-ask: the lead's turn did not fail", timeout: 15) {
            !supervisor.isRunning(lead) && supervisor.records[lead]?.latestTerminalEvent?.outcome == .failed
        }
        try? await AgentPresenceChecks.eventually("", timeout: 5) { (try? told(b).failed.count) == 1 }
        let failed = try told(b)
        try expect(failed.failed.count == 1 && failed.finished.isEmpty, "the lead's turn failed with nothing delegated and the phone hears nothing: \(failed)")
        guard let ask = try rawAsks(b).first, ask["closed"] == nil, let id = ask["id"] as? String else { throw Failure(description: "lead-ask: the failed turn closed its ask") }
        try await turn(b, "Try again", hold: "again")
        _ = try await tool(b, lead, "array_status", ["now": "Again", "ask": ["mergeInto": id]])
        _ = try await tool(b, lead, "array_status", ["now": "Done", "ask": ["askId": id, "close": "done"]])
        try await leadEnds(b, "again")
        try? await AgentPresenceChecks.eventually("", timeout: 5) { (try? told(b).finished.count) == 1 }
        let after = try told(b)
        try expect(after.finished.count == 1 && after.failed == failed.failed, "after the retry the phone hears finished \(after.finished.count) times, failed \(after.failed.count)")
        print("Lead ask phone, failed turn passed: a lead's turn that fails before delegating says failed once, and its retry finishes once")
    }

    /// With a helper at work the lead's failure is not the end of it: quiet. On
    /// its own bench: a helper's prompt names its lead, and so its first message.
    static func phoneFailedWithHelper() async throws {
        let b = try bench("lead-ask-phone-failed-helper")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        _ = try ManagedLeadPlanChecks.mountLead(b)
        try await turn(b, "Measure pan", hold: "pan")
        let pan = try await delegate(b, "Measure pan", task: "HOLD-slowpan measure")
        try await running(b, pan, "the pan helper")
        supervisor.qaDeliver(.turnCompleted(threadId: AgentSupervisor.threadId(for: lead), turnId: "failed:pan", outcome: .failed, errorMessage: "the turn failed"), to: lead)
        try await Task.sleep(for: .seconds(1))
        try expect(try told(b).failed.isEmpty, "the phone hears \"failed\" while the ask's helper still works")
        try release(b, "pan"); try release(b, "slowpan")
        print("Lead ask phone, failed with a helper passed: a lead's failure while a helper works stays quiet")
    }

    /// The lead's turn that Array starts with a helper's result.
    private static func woken(_ s: AgentSupervisor, _ lead: AgentID, after: Date, _ what: String) async throws {
        try await AgentPresenceChecks.eventually("lead-ask: \(what) did not wake the lead", timeout: 60) { (s.records[lead]?.latestTurnAt ?? .distantPast) > after }
    }
    private static func askClosesDone(_ s: AgentSupervisor, _ lead: AgentID) async throws {
        try await AgentPresenceChecks.eventually("lead-ask: the ask did not close as done", timeout: 60) {
            s.sweepLeadAsks()
            return s.leadAskFile(for: lead).asks.first?.closed?.how == .done
        }
    }

    /// A helper fails, the lead retries, and the retry reports: one "finished", no "failed".
    static func phoneRetry() async throws {
        let b = try bench("lead-ask-phone-retry")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        supervisor.helperCompletionEnabled = { _ in true }
        _ = try ManagedLeadPlanChecks.mountLead(b)
        try await turn(b, "Measure startup", hold: "one")
        let first = Date()
        // The result names the helper by its task, so the lead's turn on it holds too.
        let failing = try await delegate(b, "Startup", task: "FAIL-once HOLD-wakea measure")
        try await AgentPresenceChecks.eventually("lead-ask: the helper did not fail", timeout: 15) {
            supervisor.records[failing]?.latestTerminalEvent?.outcome == .failed && !supervisor.isRunning(failing)
        }
        try release(b, "one")
        try await woken(supervisor, lead, after: first, "the failure")
        try await running(b, lead, "the turn on the failure")
        let retry = try await delegate(b, "Startup again", task: "HOLD-again measure", retryOf: failing)
        try await running(b, retry, "the retry")
        let second = Date()
        try await leadEnds(b, "wakea")
        try await reports(b, retry, release: "again")
        try await woken(supervisor, lead, after: second, "the retry's report")
        try await askClosesDone(supervisor, lead)
        try? await AgentPresenceChecks.eventually("", timeout: 5) { (try? told(b).finished.count) == 1 }
        try await Task.sleep(for: .seconds(1))
        let heard = try told(b)
        try expect(heard.finished.count == 1 && heard.failed.isEmpty, "the retry worked and its ask is Done: the phone hears finished \(heard.finished.count) times, failed \(heard.failed.count)")
        print("Lead ask phone, retry passed: a failed helper whose retry worked says \"finished\" once and never \"failed\"")
    }

    /// Array quits while a helper works; the work goes on after the relaunch and
    /// finishes: one "finished", and no more after another relaunch.
    static func phoneCutOff() async throws {
        let b = try bench("lead-ask-phone-cut-off")
        defer { b.tearDown() }
        let lead = b.f.agentId
        _ = try ManagedLeadPlanChecks.mountLead(b)
        try await turn(b, "Measure startup", hold: "one")
        let worker = try await delegate(b, "Startup", task: "HOLD-work measure")
        try await running(b, worker, "the helper")
        try await leadEnds(b, "one")
        b.supervisor.stopAll()
        // The helper is named by this task, and the lead's turn on its result holds on that name.
        try release(b, "work")
        func launch() -> AgentSupervisor {
            let store = AgentStore(smokeTest: false)
            // A result reaches the lead through its saved queue.
            let s = AgentSupervisor(store: store, submissionRecoveryStore: AgentComposerDraftStore(
                applicationSupportDirectory: store.layout.applicationSupportDirectory, debounceInterval: 0))
            s.helperCompletionEnabled = { _ in true }
            s.configureManagedMode(defaults: b.settings); s.restore()
            return s
        }
        var app = launch()
        defer { app.stopAll() }
        try expect(try told(b, on: app).finished.isEmpty, "the relaunch said finished with the work cut off")
        let resumed = Date()
        try expect(app.sendAgentMessage("HOLD-more go on", from: lead, to: worker), "the helper refused to go on")
        try await AgentPresenceChecks.eventually("lead-ask: the helper did not go on", timeout: 15) { app.derivedStreamStatus(for: worker) == .working }
        try expect(app.fileReport(AgentReport(summary: "Finished"), for: worker, at: Date()), "the report was refused")
        try release(b, "more")
        try await woken(app, lead, after: resumed, "the report")
        try await askClosesDone(app, lead)
        try? await AgentPresenceChecks.eventually("", timeout: 5) { (try? told(b, on: app).finished.count) == 1 }
        let heard = try told(b, on: app)
        try expect(heard.finished.count == 1 && heard.failed.isEmpty, "work finished after a quit: the phone hears finished \(heard.finished.count) times, failed \(heard.failed.count)")
        app.stopAll()
        app = launch()
        try await Task.sleep(for: .seconds(1))
        let again = try told(b, on: app)
        try expect(again == heard, "another relaunch changed what the phone hears: \(heard), then \(again)")
        print("Lead ask phone, cut off passed: work a quit cut off says \"finished\" once when it is done, and nothing more after another relaunch")
    }

    /// A failed helper's result starts the lead's turn, and that turn fails too:
    /// one "failed", and no second one when the ask ends by itself.
    static func phoneFailedResult() async throws {
        let b = try bench("lead-ask-phone-failed-result")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        supervisor.helperCompletionEnabled = { _ in true }
        _ = try ManagedLeadPlanChecks.mountLead(b)
        try await turn(b, "Measure startup", hold: "one")
        let first = Date()
        _ = try await delegate(b, "Startup FAIL-turn", task: "FAIL-turn measure")
        try release(b, "one")
        try await woken(supervisor, lead, after: first, "the failure")
        try await AgentPresenceChecks.eventually("lead-ask: the turn on the failure did not fail", timeout: 15) {
            !supervisor.isRunning(lead) && supervisor.records[lead]?.latestTerminalEvent?.outcome == .failed
        }
        try? await AgentPresenceChecks.eventually("", timeout: 5) { (try? told(b).failed.count) == 1 }
        let heard = try told(b)
        try expect(heard.failed.count == 1 && heard.finished.isEmpty, "the helper and then the lead failed: the phone hears failed \(heard.failed.count) times, finished \(heard.finished.count)")
        supervisor.sweepLeadAsks(now: Date().addingTimeInterval(2 * 86_400))
        try await Task.sleep(for: .seconds(1))
        try expect(supervisor.leadAskFile(for: lead).asks.first?.closed?.how == .ended, "nonvacuity: the ask did not end by itself")
        let later = try told(b)
        try expect(later == heard, "the ask ended by itself and the phone hears more: \(later)")
        print("Lead ask phone, failed result passed: a lead's turn on a failed helper's result that fails too says \"failed\" once")
    }

    /// A helper reports, and a follow-up sent without `assign` fails, or a quit
    /// cuts it off. The old report does not make the ask Done.
    static func phoneFollowUp() async throws {
        for quits in [false, true] {
            let b = try bench("lead-ask-phone-follow-up")
            defer { b.tearDown() }
            let lead = b.f.agentId
            _ = try ManagedLeadPlanChecks.mountLead(b)
            try await turn(b, "Review the export", hold: "one")
            let reviewer = try await delegate(b, "Review", task: "HOLD-review read it")
            try await running(b, reviewer, "the reviewer")
            try await reports(b, reviewer, release: "review")
            _ = try await tool(b, lead, "array_message_agent", ["agentId": reviewer.rawValue.uuidString, "idempotencyKey": UUID().uuidString,
                                                                "text": quits ? "HOLD-fix fix these two as well" : "FAIL-turn fix these two as well"])
            var app = b.supervisor
            if quits {
                try await running(b, reviewer, "the follow-up")
                try await leadEnds(b, "one")
                app.stopAll()
                app = AgentSupervisor(store: AgentStore(smokeTest: false))
                app.helperCompletionEnabled = { _ in false }
                app.configureManagedMode(defaults: b.settings); app.restore()
                try await AgentPresenceChecks.eventually("lead-ask: the relaunched helper never settled", timeout: 15) { !app.helperMayContinue(reviewer, now: Date()) }
            } else {
                try await AgentPresenceChecks.eventually("lead-ask: the follow-up did not fail", timeout: 15) {
                    app.records[reviewer]?.latestTerminalEvent?.outcome == .failed && !app.isRunning(reviewer)
                }
                try await leadEnds(b, "one")
            }
            defer { if quits { app.stopAll() } }
            app.sweepLeadAsks()
            try await Task.sleep(for: .seconds(1))
            let what = quits ? "cut off by a quit" : "failed"
            let ask = app.leadAskFile(for: lead).asks.first, phase = app.leadAskLines(for: lead).flatMap(\.jobs).first { $0.helper == reviewer }?.phase
            try expect(ask != nil && ask?.closed == nil && phase != .done, "the follow-up was \(what) and its ask reads \(String(describing: ask?.closed?.how)), its job \(String(describing: phase))")
            try expect(try told(b, on: app).finished.isEmpty, "the follow-up was \(what) and the phone hears \"finished\"")
        }
        print("Lead ask phone, follow-up passed: a follow-up that failed or was cut off keeps its ask open and the phone quiet, whatever was reported before it")
    }

    // MARK: --lead-ask-state-check

    /// The records as 0.7.68 has them (79907f028), frozen.
    private enum Shipped {
        struct Job: Codable { var id: UUID, helperId: UUID, title: String, requestId: String, startedAt: Date, retryOf: UUID?, superseded: Bool? }
        struct Intent: Codable { var understood: String, doing: [String], doneWhen: String, statedAt: Date }
        struct Correction: Codable { var words: String, at: Date }
        struct Close: Codable {
            enum How: String, Codable { case done, notMet, dropped, merged }
            var how: How, reason: String?, into: UUID?, at: Date, by: String
        }
        struct Ask: Codable {
            var id: UUID, openedAt: Date, words: String
            var assignments: [Job] = []
            var intent: Intent? = nil
            var correction: Correction? = nil
            var closed: Close? = nil
            var anchors: [UUID]? = nil
        }
        struct File: Codable { var leadCompletedAt: Date?, asks: [Ask] = [], unfiled: [Job] = [], turnAsk: UUID? }
    }

    /// Questions answered inline under 0.7.68 close, and their number no longer
    /// breaks the only-open-ask default. A file this build wrote opens there.
    static func stateRecords() async throws {
        let b = try bench("lead-ask-records")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        _ = try ManagedLeadPlanChecks.mountLead(b)
        let url = AgentStore(smokeTest: false).layout.applicationSupportDirectory.appendingPathComponent("lead-asks/\(lead.rawValue.uuidString).json")
        let hour: TimeInterval = 3600, now = Date()
        // Two answered questions; one opened after the lead's last completed turn.
        let old = Shipped.Ask(id: UUID(), openedAt: now - 5 * hour, words: "What did we do last night?")
        let stated = Shipped.Ask(id: UUID(), openedAt: now - 4 * hour, words: "Is zoom done?",
                                 intent: .init(understood: "Say where zoom is", doing: ["Answer"], doneWhen: "Answered", statedAt: now - 4 * hour))
        let cut = Shipped.Ask(id: UUID(), openedAt: now - hour, words: "Fix the export")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try AtomicWriter(prettyPrint: false).write(Shipped.File(leadCompletedAt: now - 3 * hour, asks: [old, stated, cut], turnAsk: cut.id), to: url)
        supervisor.leadAskFiles[lead] = nil
        try expect(supervisor.leadAskFile(for: lead).asks.count == 3, "a file 0.7.68 wrote was not read")
        supervisor.sweepLeadAsks()
        var wrong: [String] = []
        func how(_ id: UUID, at date: Date? = nil) -> LeadAskClose.How? { supervisor.leadAskFile(for: lead).asks.first { $0.id == id }?.closed?.how }
        if how(old.id) != .done || how(stated.id) != .done { wrong.append("questions answered under 0.7.68 stay open") }
        if how(cut.id) != nil { wrong.append("a message whose turn never completed closed as \(String(describing: how(cut.id)))") }
        if supervisor.leadAskForDelegation(lead: lead, retryOf: nil) != cut.id { wrong.append("work for the only open ask does not go to it") }

        // Stopped, and Dylan moved on: it ends, a day later, and claims nothing.
        try await turn(b, "Look at pan", hold: "stop")
        supervisor.stop(lead)
        try await AgentPresenceChecks.eventually("lead-ask: the lead did not stop", timeout: 15) { !supervisor.isRunning(lead) }
        let stopped = supervisor.leadAskFile(for: lead).asks.last!.id
        supervisor.sweepLeadAsks(now: Date().addingTimeInterval(23 * hour))
        if how(stopped) != nil { wrong.append("a stopped message closed within the day") }
        supervisor.sweepLeadAsks(now: Date().addingTimeInterval(25 * hour))
        if how(stopped) != .ended { wrong.append("a message whose turn was stopped stays open for good") }

        // Back to 0.7.68, and forward again.
        let back = Self.endedFile(b, url: url)
        do {
            let read: Shipped.File = try AtomicWriter(prettyPrint: false).read(at: try back())
            if read.asks.first?.closed?.how != .notMet { wrong.append("0.7.68 reads an Ended ask as \(String(describing: read.asks.first?.closed?.how))") }
        } catch { wrong.append("0.7.68 cannot read a file with an Ended ask: \(error)") }
        let again: LeadAskFile = try AtomicWriter(prettyPrint: false).read(at: try back())
        if again.asks.first?.closed?.how != .ended { wrong.append("this build does not read its own Ended back") }
        try expect(wrong.isEmpty, wrong.joined(separator: "; "))
        print("Lead ask state, records passed: 0.7.68's answered questions close, a cut-off one does not, a stopped message ends after a day, and 0.7.68 can read an Ended ask")
    }
    private static func endedFile(_ b: Bench, url: URL) -> () throws -> URL {
        {
            var file = LeadAskFile()
            file.asks = [LeadAsk(id: UUID(), openedAt: Date(), words: "x", closed: LeadAskClose(how: .ended, at: Date(), by: "rule"))]
            let copy = url.deletingLastPathComponent().appendingPathComponent("ended-copy.json")
            try AtomicWriter(prettyPrint: false).write(file, to: copy)
            return copy
        }
    }

    // MARK: --lead-ask-ended-check

    /// A quit cuts a helper off. A later turn about something else does not end
    /// its work; a turn about it does.
    static func endedUnrelated() async throws {
        let b = try bench("lead-ask-unrelated")
        defer { b.tearDown() }
        let lead = b.f.agentId
        _ = try ManagedLeadPlanChecks.mountLead(b)
        try await turn(b, "Run the benchmark", hold: "one")
        let bench = try await delegate(b, "Benchmark", task: "HOLD-bench measure")
        try await running(b, bench, "the benchmark helper")
        try await leadEnds(b, "one")
        b.supervisor.stopAll()
        let app = AgentSupervisor(store: AgentStore(smokeTest: false))
        app.helperCompletionEnabled = { _ in false }
        app.configureManagedMode(defaults: b.settings); app.restore()
        defer { app.stopAll() }
        func says(_ words: String) async throws {
            let before = app.records[lead]?.latestTerminalEvent?.endedAt ?? .distantPast
            let result = await app.accept(.sendPrompt(AgentPrompt(words)), for: lead)
            try expect(result == .accepted, "the relaunched lead refused a message: \(result)")
            try await AgentPresenceChecks.eventually("lead-ask: \"\(words)\" did not end", timeout: 15) {
                !app.isRunning(lead) && (app.records[lead]?.latestTerminalEvent.map { $0.endedAt > before && $0.outcome == .succeeded } ?? false)
            }
        }
        func first() -> LeadAsk? { app.leadAskFile(for: lead).asks.first }
        func job() -> LeadAskLine.Job? { app.leadAskLines(for: lead).flatMap(\.jobs).first { $0.helper == bench } }
        try await says("What is the time plan?")
        app.noteLeadAsksSeen(lead, now: Date().addingTimeInterval(60))
        app.sweepLeadAsks(now: Date().addingTimeInterval(120))
        try expect(first()?.closed == nil && job()?.phase == .idle && app.records[bench]?.archivedAt == nil,
                   "an unrelated turn ended work a quit cut off: \(String(describing: first()?.closed?.how)), \(String(describing: job()?.phase)), archived \(app.records[bench]?.archivedAt != nil)")
        // About it: the lead has had its chance and did not continue it.
        guard let ask = first() else { throw Failure(description: "lead-ask: no ask") }
        app.armLeadAskCorrection(ask.id, prefix: "About it:", for: lead)
        try await says("About it: leave the benchmark")
        app.sweepLeadAsks()
        try expect(first()?.closed?.how == .ended && app.records[bench]?.archivedAt == nil, "a turn about the cut-off work did not end it: \(String(describing: first()?.closed))")
        print("Lead ask ended, unrelated passed: work a quit cut off outlasts a turn about something else and ends after one about it")
    }

    // MARK: --lead-ask-replay-check

    /// Whose job a report, a retry and a hand-over belong to.
    static func replayFiling() async throws {
        let b = try bench("lead-ask-filing")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        _ = try ManagedLeadPlanChecks.mountLead(b)
        let tracker = AgentProcessTracker(internalPathPrefixes: []), previous = supervisor.processTracker
        supervisor.processTracker = tracker
        tracker.onJobsEnded = nil
        defer { supervisor.processTracker = previous }
        func assign(_ id: AgentID, _ title: String, text: String, ask: String) async throws -> WorkspaceAgentReportChecks.ToolReply {
            try await WorkspaceAgentReportChecks.call(b.configuration(for: lead), "array_message_agent",
                ["agentId": id.rawValue.uuidString, "text": text, "idempotencyKey": UUID().uuidString, "assign": ["title": title, "askId": ask]])
        }
        func jobs(_ id: String) throws -> [String] {
            (try ask(b, id)?["assignments"] as? [[String: Any]] ?? []).filter { $0["superseded"] as? Bool != true }.compactMap { $0["title"] as? String }
        }
        var wrong: [String] = []

        try await turn(b, "Fix the export", hold: "one")
        let older = try await state(b, "The export is broken")
        let keeps = try await delegate(b, "Fix export", task: "HOLD-keep fix")
        try await leadEnds(b, "one")
        try await turn(b, "Tidy the sidebar", hold: "two")
        let newer = try await state(b, "The sidebar is untidy")
        let alsoKeeps = try await delegate(b, "Tidy sidebar", task: "HOLD-keeptwo tidy")
        let reviewer = try await delegate(b, "Review sidebar", task: "HOLD-review review")
        for id in [keeps, alsoKeeps, reviewer] { try await running(b, id, "a helper") }

        // Its turn is over and its build is not: the job is still its own.
        tracker.knownAgents = { [reviewer] }
        tracker.publish([reviewer.rawValue.uuidString: [AgentBackgroundJob(id: "job-1", owner: reviewer.rawValue.uuidString, rootPid: 4242,
            pids: [4242], startTimes: [:], label: "swift build", commandLine: "swift build", ports: [], startedAt: Date(), detached: true)]])
        try release(b, "review")
        try await ManagedModeChecks.settled(b, reviewer)
        let early = try await assign(reviewer, "Review export", text: "FAIL-turn review the export", ask: older)
        if !early.isError { wrong.append("new work went to a helper whose build still runs and which has not reported") }
        tracker.publish([:])

        // It finishes on the newer ask and fails on the older one. The retry is the older one's.
        if early.isError {
            _ = try await tool(b, reviewer, "array_report", ["summary": "Sidebar reviewed"])
            let handed = try await assign(reviewer, "Review export", text: "FAIL-turn review the export", ask: older)
            try expect(!handed.isError, "the hand-over was refused: \(handed.reply)")
        }
        try await AgentPresenceChecks.eventually("lead-ask: the export review did not fail", timeout: 15) {
            supervisor.records[reviewer]?.latestTerminalEvent?.outcome == .failed && supervisor.mayRetry(reviewer, from: lead)
        }
        _ = try await delegate(b, "Review export again", task: "HOLD-again review", retryOf: reviewer)
        if try jobs(older) != ["Fix export", "Review export again"] || jobs(newer) != ["Tidy sidebar", "Review sidebar"] {
            wrong.append("the retry is not on the ask it repeats, or took a finished job along: older \(try jobs(older)), newer \(try jobs(newer))")
        }

        // A helper's helper is not the lead's to hand work to.
        let nested = helper(b, "Nested", on: supervisor, parent: keeps)
        if try await !assign(nested, "Nested work", text: "HOLD-nested x", ask: older).isError { wrong.append("a helper's own helper was given a job on the lead's ask") }

        // Merged twice: the first ask's id still finds where the work is.
        try await leadEnds(b, "two")
        try await turn(b, "Also the footer", hold: "three")
        let third = try await state(b, "The footer is untidy")
        _ = try await tool(b, lead, "array_status", ["now": "Same", "ask": ["askId": newer, "mergeInto": third]])
        _ = try await tool(b, lead, "array_status", ["now": "Waiting on you", "needsYou": "Keep the icon?", "askId": third])
        _ = try await tool(b, lead, "array_status", ["now": "Same", "ask": ["askId": third, "mergeInto": older]])
        if (try ask(b, older)?["decision"] as? [String: Any])?["question"] as? String != "Keep the icon?" { wrong.append("a merge dropped the open question") }
        let named = supervisor.leadAskNamed(newer, lead: lead)
        if case .success(let id) = named, id.uuidString == older {} else { wrong.append("an ask merged twice is no longer found by its first id: \(named)") }
        for name in ["three", "keep", "keeptwo", "again", "nested"] { try release(b, name) }
        try expect(wrong.isEmpty, wrong.joined(separator: "; "))
        print("Lead ask replay, filing passed: a helper with a build running keeps its job, a retry stays on the ask it repeats, only the lead's own helpers take its jobs, merges keep the question and the id")
    }
}
