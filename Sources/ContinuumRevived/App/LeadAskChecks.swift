import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// `.plans/119` S1. Messages go in through the composer's entry point,
/// delegations through the production MCP binary, turns through the production
/// Claude runner over a scripted CLI. What comes out is read where Dylan and a
/// relaunch read it: the mounted tile's line and the saved file.
@MainActor
enum LeadAskChecks {
    typealias Bench = WorkspaceAgentReportChecks.Bench
    struct Failure: Error, CustomStringConvertible { let description: String }
    static func expect(_ value: Bool, _ message: @autoclosure () -> String) throws {
        if !value { throw Failure(description: "lead-ask: " + message()) }
    }

    /// A turn whose prompt says HOLD-x runs until `release("x")`.
    static func bench(_ label: String) throws -> Bench {
        let b = try ManagedModeChecks.bench(label)
        let old = """
        if 'HOLD' in json.dumps(o):
                while not os.path.exists('managed-release'): fixture_pause(.02)
                os.unlink('managed-release')
        """
        let script = ManagedModeChecks.fakeClaude.replacingOccurrences(of: old, with: """
        import re
            # The last one: a helper's message also names its lead, after the lead's own prompt.
            held = re.findall('HOLD-([a-z]+)', json.dumps(o))
            # FAIL-once fails one turn: the lead's turn on that result quotes the task.
            once = os.path.join('\(b.binDir.path)', 'failed-once')
            if 'FAIL-turn' in json.dumps(o) or ('FAIL-once' in json.dumps(o) and not os.path.exists(once)):
                open(once, 'w').close()
                emit({'type':'result','subtype':'error_during_execution','is_error':True,'session_id':sid,'result':'the fixture turn failed','duration_ms':1,'num_turns':1})
                continue
            if held:
                while not os.path.exists(os.path.join('\(b.binDir.path)', 'release-' + held[-1])): fixture_pause(.02)
        """)
        guard script != ManagedModeChecks.fakeClaude else { b.tearDown(); throw Failure(description: "lead-ask: the scripted CLI changed shape") }
        let cli = b.binDir.appendingPathComponent("claude")
        try script.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        // Results stay in the collect channel: no wake turns of their own.
        b.supervisor.helperCompletionEnabled = { _ in false }
        return b
    }
    static func release(_ b: Bench, _ name: String) throws { try Data().write(to: b.binDir.appendingPathComponent("release-" + name)) }

    static func delegate(_ b: Bench, _ title: String, task: String, retryOf: AgentID? = nil, contract: [String: Any]? = nil) async throws -> AgentID {
        var args: [String: Any] = ["task": task, "title": title, "harness": "Claude Code", "model": ManagedModeChecks.model,
                                   "idempotencyKey": UUID().uuidString]
        args["retryOf"] = retryOf?.rawValue.uuidString
        args["contract"] = contract
        let reply = try await WorkspaceAgentReportChecks.call(b.configuration(for: b.f.agentId), "array_delegate", args)
        guard !reply.isError, let raw = (reply.reply["result"] as? [String: Any])?["childAgentId"] as? String, let id = UUID(uuidString: raw) else {
            throw Failure(description: "lead-ask: array_delegate \(title) failed: \(reply.reply)")
        }
        return AgentID(rawValue: id)
    }

    struct Saved { var asks: [(words: String, jobs: [[String: Any]])] = []; var unfiled: [[String: Any]] = [] }
    static func saved(_ b: Bench) throws -> Saved {
        let url = AgentStore(smokeTest: false).layout.applicationSupportDirectory
            .appendingPathComponent("lead-asks/\(b.f.agentId.rawValue.uuidString).json")
        guard let data = try? Data(contentsOf: url) else { throw Failure(description: "lead-ask: no saved asks; the message opened none") }
        let o = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        return Saved(asks: (o["asks"] as? [[String: Any]] ?? []).map { ($0["words"] as? String ?? "", $0["assignments"] as? [[String: Any]] ?? []) },
                     unfiled: o["unfiled"] as? [[String: Any]] ?? [])
    }
    static func helpers(_ jobs: [[String: Any]]) -> [String] { jobs.filter { $0["superseded"] as? Bool != true }.compactMap { $0["helperId"] as? String } }

    static func running(_ b: Bench, _ id: AgentID, _ what: String) async throws {
        try await AgentPresenceChecks.eventually("lead-ask: \(what) did not start: \(b.supervisor.derivedStreamStatus(for: id)) running \(b.supervisor.isRunning(id)) presence \(String(describing: b.supervisor.turnPresence(for: id)?.phase))", timeout: 15) { b.supervisor.derivedStreamStatus(for: id) == .working }
    }
    static func send(_ b: Bench, _ intent: AgentComposerIntent) async throws {
        let result = await b.supervisor.accept(intent, for: b.f.agentId)
        try expect(result == .accepted, "the lead refused a message: \(result)")
    }

    /// `--lead-ask-anchor-check`
    static func runAnchor() async throws {
        let b = try bench("lead-ask-anchor")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        let tile = try ManagedLeadPlanChecks.mountLead(b)
        let line = tile.qaLeadPlanView

        // 1. A message opens an ask; what its turn delegates belongs to it.
        try await send(b, .sendPrompt(AgentPrompt("Fix the zoom lag on big canvases HOLD-one")))
        try await running(b, lead, "the first turn")
        let bench = try await delegate(b, "Benchmark zoom", task: "HOLD-bench measure zoom")
        var file = try saved(b)
        try expect(file.asks.map(\.words) == ["Fix the zoom lag on big canvases HOLD-one"], "asks: \(file.asks.map(\.words))")
        try expect(helpers(file.asks[0].jobs) == [bench.rawValue.uuidString] && file.unfiled.isEmpty, "the delegation is not on the ask: \(file)")

        // 2. A rename never reaches the job's title.
        try await running(b, bench, "the benchmark helper")
        _ = supervisor.rename(agentID: bench, to: "Decide numbers section 4")
        try await AgentPresenceChecks.eventually("lead-ask: the line does not name the ask and the delegate title: \(line.detail)") {
            line.detail.contains("Fix the zoom lag") && line.detail.contains("Benchmark zoom") && !line.detail.contains("section 4")
        }

        // 3. Queued messages: a cancelled one leaves no ask, the other's turn is its own.
        try await send(b, .queue(AgentPrompt("Never mind this one")))
        guard let cancelled = supervisor.queuedMessages(for: lead).last else { throw Failure(description: "lead-ask: nothing queued") }
        try expect(try saved(b).asks.count == 2, "a queued message opened no ask")
        supervisor.cancelQueuedMessage(cancelled.id, for: lead)
        await supervisor.qaQueueWritesSettled(for: lead)
        try expect(try saved(b).asks.count == 1, "a cancelled message kept its ask")
        try await send(b, .queue(AgentPrompt("Clean up the sidebar HOLD-two")))
        // Still the first turn: its work is the first ask's.
        let review = try await delegate(b, "Review zoom", task: "HOLD-review read the diff")
        try release(b, "one")
        try await AgentPresenceChecks.eventually("lead-ask: the queued turn did not start", timeout: 15) {
            supervisor.queuedMessages(for: lead).isEmpty && supervisor.derivedStreamStatus(for: lead) == .working
        }
        let sidebar = try await delegate(b, "Tidy sidebar", task: "HOLD-sidebar tidy")
        file = try saved(b)
        try expect(file.asks.count == 2 && helpers(file.asks[0].jobs) == [bench, review].map(\.rawValue.uuidString)
                   && helpers(file.asks[1].jobs) == [sidebar.rawValue.uuidString], "queued turn linked wrongly: \(file)")
        try release(b, "two")
        try await AgentPresenceChecks.eventually("lead-ask: the second turn did not end", timeout: 15) { !supervisor.isRunning(lead) }

        // 4. A turn another agent started is nobody's ask: its work is unfiled,
        // and the message itself opens none. `retryOf` still finds its ask.
        supervisor.stop(bench)
        try await AgentPresenceChecks.eventually("lead-ask: the helper did not stop: running \(supervisor.isRunning(bench)) presence \(String(describing: supervisor.turnPresence(for: bench)?.phase)) \(supervisor.retryRefusal(bench, from: lead))", timeout: 15) { supervisor.mayRetry(bench, from: lead) }
        try expect(supervisor.sendAgentMessage("HOLD-three the sidebar is ready", from: sidebar, to: lead), "the helper's message was refused")
        try await running(b, lead, "the helper-started turn")
        let loose = try await delegate(b, "Palette footer", task: "HOLD-loose fix the footer")
        let again = try await delegate(b, "Benchmark zoom again", task: "HOLD-retry measure zoom", retryOf: bench)
        file = try saved(b)
        try expect(file.asks.count == 2, "a helper's message opened an ask: \(file.asks.map(\.words))")
        try expect(helpers(file.unfiled) == [loose.rawValue.uuidString], "unfiled: \(file.unfiled)")
        // The same helper continues, as a new attempt on the same ask.
        let attempt = file.asks[0].jobs.last
        try expect(again == bench && helpers(file.asks[0].jobs) == [review, bench].map(\.rawValue.uuidString)
                   && attempt?["title"] as? String == "Benchmark zoom again", "the continued retry is not a new attempt on its own ask: \(file.asks[0].jobs)")
        // A retry with its own contract is a new helper in the old one's place.
        try await running(b, bench, "the continued helper")
        supervisor.stop(bench)
        try await AgentPresenceChecks.eventually("lead-ask: the continued helper did not stop", timeout: 15) { supervisor.mayRetry(bench, from: lead) }
        let retry = try await delegate(b, "Benchmark on Release", task: "HOLD-retry measure zoom", retryOf: bench,
                                       contract: ["owns": [], "shared": [], "mustNotTouch": [], "checks": ["bench"]])
        file = try saved(b)
        try expect(retry != bench && helpers(file.asks[0].jobs) == [review, retry].map(\.rawValue.uuidString),
                   "the new helper did not replace its job on its own ask: \(file.asks[0].jobs)")

        // 5. Array quits with the lead and its helper mid-turn, the lead last. A
        // relaunch reads the asks back: the same line, before anything runs.
        try await running(b, retry, "the new helper")
        // A stop is recorded when the killed turn reports its end, later; wait
        // for each, so the lead's is recorded after its helper's.
        let stoppedAt = Date()
        let helperIDs = supervisor.records.values.filter { $0.parentAgentID == lead }.map(\.id)
        for id in helperIDs { supervisor.stop(id) }
        try await AgentPresenceChecks.eventually("lead-ask: the helper's stop was not recorded", timeout: 15) {
            helperIDs.allSatisfy { !supervisor.isRunning($0) } && (supervisor.records[retry]?.runCompletedAt ?? .distantPast) >= stoppedAt
        }
        supervisor.stop(lead)
        try await AgentPresenceChecks.eventually("lead-ask: the lead's stop was not recorded after its helper's", timeout: 15) {
            !supervisor.isRunning(lead)
                && (supervisor.records[lead]?.runCompletedAt ?? .distantPast) > (supervisor.records[retry]?.runCompletedAt ?? .distantFuture)
        }
        supervisor.stopAll()
        let restored = AgentSupervisor(store: AgentStore(smokeTest: false))
        restored.configureManagedMode(defaults: b.settings); restored.restore()
        defer { restored.stopAll() }
        tile.detach(); tile.attach(agentID: lead, supervisor: restored)
        defer { tile.detach() }
        try expect(line.detail.contains("Clean up the sidebar") || line.detail.contains("Fix the zoom lag"),
                   "the asks did not survive a relaunch: \(line.detail)")
        // The quit cut the job off: it is still open on its ask, not over, once
        // the relaunch has settled and nothing will continue it.
        try await AgentPresenceChecks.eventually("lead-ask: the relaunched helper never settled", timeout: 15) {
            !restored.helperMayContinue(retry, now: Date())
        }
        let job = restored.leadAskLines(for: lead).flatMap(\.jobs).first { $0.helper == retry }
        try expect(job != nil && job?.phase != .ended, "quitting ended unfinished work: \(String(describing: job)), line \(line.detail)")
        restored.sweepLeadAsks()
        let cut = restored.leadAskFile(for: lead).asks[0]
        try expect(cut.closed == nil && restored.records[retry]?.archivedAt == nil, "quitting closed unfinished work: \(String(describing: cut.closed))")
        print("Lead ask anchor passed: messages open asks, turns and retries place work, a cancelled message and a helper's message open none, titles survive renames and a relaunch")
    }

    /// `--lead-ask-strip-check`
    static func runStrip() async throws {
        let b = try bench("lead-ask-strip")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        let tile = try ManagedLeadPlanChecks.mountLead(b)
        let line = tile.qaLeadPlanView
        tile.removeFromSuperview()
        tile.frame = NSRect(x: 0, y: 0, width: 960, height: 620)
        let window = SidebarParityCapture.KeyWindow(contentRect: tile.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = tile
        window.orderFrontOffscreenForChecks()
        defer { line.close(); window.orderOut(nil) }

        let stills = ProcessInfo.processInfo.environment["ARRAY_STILLS_DIR"].map { URL(fileURLWithPath: $0) }
        func still(_ name: String, width: CGFloat = 960) throws {
            guard let stills else { return }
            try FileManager.default.createDirectory(at: stills, withIntermediateDirectories: true)
            let previous = NSApp.appearance
            defer { NSApp.appearance = previous }
            for (label, named) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                let theme = NSAppearance(named: named)!
                NSApp.appearance = theme; window.appearance = theme; tile.appearance = theme
                window.setContentSize(NSSize(width: width, height: 620))
                tile.wakeChrome(); window.layoutIfNeeded(); tile.layoutSubtreeIfNeeded()
                var views: [(String, NSView)] = [(name, tile)]
                if let panel = line.popover.panel, line.isOpen, let content = panel.contentView {
                    panel.appearance = theme; content.layoutSubtreeIfNeeded()
                    views = [(name, content)]
                }
                for (file, view) in views {
                    var result: Result<NSBitmapImageRep, Error>!
                    theme.performAsCurrentDrawingAppearance { result = Result { try UIProbe.bitmap(of: view, id: "lead-ask-\(file)") } }
                    try result.get().representation(using: .png, properties: [:])!.write(to: stills.appendingPathComponent("\(file)-\(label).png"))
                }
            }
            window.setContentSize(NSSize(width: 960, height: 620))
            tile.layoutSubtreeIfNeeded()
        }
        /// The line says `words` and, whatever it says, tallies nothing.
        func says(_ words: [String], _ when: String) async throws {
            try? await AgentPresenceChecks.eventually("", timeout: 8) { words.allSatisfy(line.detail.contains) }
            let text = line.detail
            try expect(words.allSatisfy(text.contains), "\(when): the line reads \"\(text)\", not \(words)")
            let tally = #"(?i)\bidle\b|\d+ of \d+|\d+ (running|helpers?)\b"#
            for said in [line.qaLineText, text, line.accessibilityLabel() ?? ""] {
                try expect(said.range(of: tally, options: .regularExpression) == nil, "\(when): the line counts: \"\(said)\"")
            }
            try expect(!line.isHidden && line.frame.width > 0, "\(when): the line is not shown")
        }
        func call(_ id: AgentID, _ tool: String, _ args: [String: Any]) async throws {
            let reply = try await WorkspaceAgentReportChecks.call(b.configuration(for: id), tool, args)
            try expect(!reply.isError, "\(tool) refused: \(reply.reply)")
        }

        /// The pill's exact words, at its natural width however wide the row
        /// is, with every question in the tooltip, the label and, on a click, the list.
        func pill(_ words: String, questions: [String], under limit: CGFloat, _ name: String) async throws {
            try? await AgentPresenceChecks.eventually("", timeout: 8) { line.qaLineText == words }
            tile.layoutSubtreeIfNeeded()
            try expect(line.qaLineText == words, "\(name): the strip reads \"\(line.qaLineText)\", not \"\(words)\"")
            try expect(line.frame.width == line.naturalWidth && line.frame.width < limit, "\(name): the strip is \(line.frame.width) pt wide, natural \(line.naturalWidth)")
            let spoken = line.accessibilityLabel() ?? ""
            try expect(questions.allSatisfy { line.detail.contains($0) && spoken.contains($0) }, "\(name): a question is cut or missing: \(line.detail)")
            print("strip \(name): \"\(words)\" \(line.frame.width) pt")
            try still(name)
            try still(name + "-narrow", width: 380)
            // However little room the row has, the question is what stays.
            let first = words.components(separatedBy: " · ")[0]
            for width in [CGFloat(380), 300, 260] {
                window.setContentSize(NSSize(width: width, height: 620)); tile.layoutSubtreeIfNeeded()
                try expect(line.qaLineText.hasPrefix(first) && line.frame.width == line.intrinsicContentSize.width && tile.bounds.contains(tile.convert(line.bounds, from: line)),
                           "\(name): in a \(width) pt tile the strip reads \"\(line.qaLineText)\" at \(line.frame.width) of \(line.intrinsicContentSize.width) pt")
            }
            window.setContentSize(NSSize(width: 960, height: 620)); tile.layoutSubtreeIfNeeded()
            line.open()
            let listed = line.askMenu?.qaRows ?? []
            try expect(questions.allSatisfy(listed.contains), "\(name): the list misses a question: \(listed)")
            try still(name + "-open")
            line.close()
        }
        let lid = "Keep the Mac plugged in with the lid open tonight so the release can finish?"
        let pot = "Design mock-up of two redesigned tiles: try the pot or the plain one?"

        // His leftovers: helpers from before asks, idle, and a stale plan.
        for i in 0..<6 {
            let old = supervisor.spawn(role: nil, prompt: nil, cwd: b.f.pbRoot, harness: .claudeCode, model: ManagedModeChecks.model, thinking: "high",
                                       projectId: b.f.projectPb, projectRoot: b.f.pbRoot, parentAgentID: lead, displayName: "Leftover \(i)")
            supervisor.qaDeliver(.sessionStateChanged(.ready), to: old)
        }
        try await call(lead, "array_status", ["now": "Planning", "plan": [["title": "Old step", "owner": "lead"], ["title": "Older step", "owner": "lead"]]])

        try await send(b, .sendPrompt(AgentPrompt("Fix the zoom lag on big canvases\nHOLD-one")))
        try await running(b, lead, "the first turn")
        try await says(["Fix the zoom lag on big canvases"], "the lead alone is working")
        try await call(lead, "array_status", ["now": "Waiting on you", "needsYou": lid])
        try await pill("Needs you", questions: [lid], under: 130, "one-question")
        try await call(lead, "array_status", ["now": "Measuring"])
        let zoom = try await delegate(b, "Benchmark zoom", task: "HOLD-bench measure zoom")
        try await running(b, zoom, "the benchmark helper")
        try await call(zoom, "array_status", ["now": "pair 3 of 5 on Release"])
        // The helper's own words may hold numbers; the line adds none.
        try await AgentPresenceChecks.eventually("lead-ask: no live line: \(line.detail)") { line.detail.contains("Benchmark zoom: pair 3") }
        try await call(zoom, "array_status", ["now": "measuring on Release"])
        try await says(["Fix the zoom lag on big canvases", "Benchmark zoom: measuring on Release"], "a helper is working")
        try expect(line.qaPile.map(\.kind) == [.agent(zoom, working: true)], "the orbs are not that ask's helper: \(line.qaPile.map(\.kind))")

        try await send(b, .queue(AgentPrompt("Clean up the sidebar\nHOLD-two")))
        try release(b, "one")
        try await AgentPresenceChecks.eventually("lead-ask: the second turn did not start", timeout: 15) {
            supervisor.queuedMessages(for: lead).isEmpty && supervisor.derivedStreamStatus(for: lead) == .working
        }
        let sidebar = try await delegate(b, "Tidy sidebar", task: "HOLD-sidebar tidy")
        try await running(b, sidebar, "the sidebar helper")
        try await says(["Clean up the sidebar", "Fix the zoom lag"], "two asks are open")
        try still("working")
        try await call(lead, "array_status", ["now": "Waiting on you", "needsYou": lid])
        try await pill("Needs you · 1 working", questions: [lid], under: 240, "mix")
        guard let zoomAsk = supervisor.leadAskLines(for: lead).first(where: { $0.title.hasPrefix("Fix the zoom lag") })?.id else {
            throw Failure(description: "lead-ask: the zoom ask is gone")
        }
        try await call(lead, "array_status", ["now": "Waiting on you", "needsYou": pot, "askId": zoomAsk])
        try await pill("2 need you", questions: [lid, pot], under: 200, "two-questions")
        try await call(lead, "array_status", ["now": "Measuring", "askId": zoomAsk])

        // The lead's decision comes first, in words.
        try await call(lead, "array_status", ["now": "Waiting on you", "needsYou": "Ship zoom tonight?", "options": ["Ship it", "Hold"]])
        try await says(["Needs you: Ship zoom tonight?"], "a decision is open")
        try expect(line.qaLineText.hasPrefix("Needs you"), "the decision is not first: \(line.qaLineText)")
        try still("needs-you")
        try still("needs-you-narrow", width: 460)
        line.open()
        try expect(line.isOpen, "the asks did not open")
        let rows = line.askMenu?.qaRows ?? []
        try expect(rows.contains("Clean up the sidebar") && rows.contains("Tidy sidebar") && rows.contains { $0.hasPrefix("Benchmark zoom") }
                   && !rows.contains("Old step"), "the open list is not the asks and their jobs: \(rows)")
        try still("popover")
        line.close()

        // A report ends the job; the ask stops claiming work and nothing idles.
        try await call(lead, "array_status", ["now": "Reviewing"])
        for (id, name) in [(zoom, "bench"), (sidebar, "sidebar")] {
            try await call(id, "array_report", ["summary": "Finished"])
            try release(b, name)
            try await ManagedModeChecks.settled(b, id)
        }
        try release(b, "two")
        try await AgentPresenceChecks.eventually("lead-ask: the lead did not settle", timeout: 15) { !supervisor.isRunning(lead) }
        try await says(["Done: Clean up the sidebar"], "everything reported")
        try expect(line.qaPile.isEmpty, "finished helpers still sit on the line")
        try still("settled")
        print("Lead ask strip passed: names the ask and its live line, decision first, no tallies over six idle leftovers and a stale plan, finished work leaves")
    }
}

extension LeadAskChecks {
    /// `--lead-ask-ended-check`. A helper that never reports must not keep its
    /// ask on the line for good, however its turn ended; one that will go on by
    /// itself (paused for usage, or waiting on a process) must.
    static func runEnded() async throws {
        try await scenarios([("jobs", runEndedJobs), ("unrelated turn", endedUnrelated)])
    }

    private static func runEndedJobs() async throws {
        let b = try bench("lead-ask-ended")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        let tile = try ManagedLeadPlanChecks.mountLead(b)
        let line = tile.qaLeadPlanView
        // Wide enough for the line to say why, not only what.
        tile.removeFromSuperview()
        tile.frame = NSRect(x: 0, y: 0, width: 960, height: 620)
        let window = SidebarParityCapture.KeyWindow(contentRect: tile.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = tile
        window.orderFrontOffscreenForChecks()
        defer { line.close(); window.orderOut(nil) }
        let tracker = AgentProcessTracker(internalPathPrefixes: [])
        let previous = supervisor.processTracker
        supervisor.processTracker = tracker
        tracker.onJobsEnded = nil
        defer { supervisor.processTracker = previous }

        func leadEnds(_ name: String) async throws {
            try release(b, name)
            try await AgentPresenceChecks.eventually("lead-ask: the lead's turn \(name) did not end", timeout: 15) { !supervisor.isRunning(lead) }
        }
        /// The helper's turn is over and reported nothing.
        func over(_ id: AgentID, _ what: String) async throws {
            try await AgentPresenceChecks.eventually("lead-ask: \(what) did not end", timeout: 15) {
                supervisor.records[id]?.runCompletedAt != nil && !supervisor.isRunning(id)
            }
            try expect(supervisor.records[id]?.lastReport == nil, "\(what) reported")
        }
        func gone(_ ask: String, _ when: String, word: String = "Ended: ") async throws {
            supervisor.sweepLeadAsks()
            try? await AgentPresenceChecks.eventually("", timeout: 5) { line.detail == word + ask }
            try expect(line.detail == word + ask, "\(when): the line still reads \"\(line.detail)\"")
            try expect(line.qaPile.isEmpty, "\(when): its helper still sits on the line")
        }
        func stays(_ words: String, _ when: String) async throws {
            // Longer than the line's repaint cadence, so a late repaint counts.
            try await Task.sleep(for: .milliseconds(800))
            try expect(line.detail.contains(words), "\(when): the line reads \"\(line.detail)\", not \"\(words)\"")
        }
        func row(_ title: String) -> PlanGlance.Step? { line.glance?.steps.first { $0.title.hasPrefix(title) } }

        var failures: [String] = []
        func attempt(_ body: () async throws -> Void) async { do { try await body() } catch { failures.append("\(error)") } }

        // Ended. The lead's turn ends first, so the job is open until it has had another.
        try await send(b, .sendPrompt(AgentPrompt("Tidy the palette\nHOLD-enda")))
        try await running(b, lead, "the first turn")
        let ended = try await delegate(b, "Palette job", task: "HOLD-palette tidy")
        try await running(b, ended, "the palette helper")
        try await leadEnds("enda")
        try release(b, "palette")
        try await over(ended, "the palette helper")
        try await stays("Palette job, no report yet", "the lead has not had a turn since")
        try await send(b, .sendPrompt(AgentPrompt("Check the footer\nHOLD-endb")))
        try await running(b, lead, "the next turn")
        try await leadEnds("endb")
        await attempt { try await gone("Check the footer", "ended without a report", word: "Done: ") }

        // Stopped.
        try await send(b, .sendPrompt(AgentPrompt("Speed up search\nHOLD-stop")))
        try await running(b, lead, "the search turn")
        let stopped = try await delegate(b, "Search job", task: "HOLD-search measure")
        try await running(b, stopped, "the search helper")
        supervisor.stop(stopped)
        try await over(stopped, "the stopped helper")
        try await leadEnds("stop")
        await attempt { try await gone("Speed up search", "stopped without a report") }

        // Failed, then the lead ended a turn.
        try await send(b, .sendPrompt(AgentPrompt("Fix the export\nHOLD-fail")))
        try await running(b, lead, "the export turn")
        let failed = try await delegate(b, "Export job", task: "FAIL-turn export")
        try await over(failed, "the failing helper")
        try expect(supervisor.records[failed]?.latestTerminalEvent?.outcome == .failed, "the helper did not fail: \(String(describing: supervisor.records[failed]?.latestTerminalEvent))")
        // The lead puts another job in its place.
        let instead = try await delegate(b, "Export again", task: "HOLD-again export")
        try await running(b, instead, "the second export helper")
        let redone = try await WorkspaceAgentReportChecks.call(b.configuration(for: instead), "array_report", ["summary": "Exported"])
        try expect(!redone.isError, "the report was refused: \(redone.reply)")
        try release(b, "again")
        try await ManagedModeChecks.settled(b, instead)
        try await leadEnds("fail")
        await attempt { try await gone("Fix the export", "failed and replaced") }

        // All three are still in the list, and none reads as finished well.
        for title in ["Palette job", "Search job", "Export job"] {
            let found = row(title)
            if found.map({ $0.title.contains("no report") && PlanGlance.word($0.phase) == "Ended" }) != true {
                failures.append("\(title) in the list reads \(String(describing: found))")
            }
        }
        guard failures.isEmpty else { throw Failure(description: failures.joined(separator: "\n")) }

        // Waiting on a process of its own: still open after the lead's turn.
        try await send(b, .sendPrompt(AgentPrompt("Run the long benchmark\nHOLD-wait")))
        try await running(b, lead, "the benchmark turn")
        let waiting = try await delegate(b, "Benchmark job", task: "HOLD-long bench")
        try await running(b, waiting, "the benchmark helper")
        tracker.knownAgents = { [waiting] }
        tracker.publish([waiting.rawValue.uuidString: [AgentBackgroundJob(id: "job-4242", owner: waiting.rawValue.uuidString, rootPid: 4242,
            pids: [4242], startTimes: [:], label: "swift build", commandLine: "swift build", ports: [], startedAt: Date(), detached: true)]])
        try release(b, "long")
        try await over(waiting, "the benchmark helper")
        try await leadEnds("wait")
        try await stays("Benchmark job, waiting on swift build", "its process still runs")
        tracker.publish([:])
        try await gone("Run the long benchmark", "its process ended and nothing followed")

        // Paused for usage: a failed turn that Array resumes by itself.
        try await send(b, .sendPrompt(AgentPrompt("Review the release\nHOLD-pause")))
        try await running(b, lead, "the review turn")
        let paused = try await delegate(b, "Review job", task: "FAIL-turn review")
        try await over(paused, "the paused helper")
        guard let stop = AgentUsageLimitStop.classify(errorMessage: "You've hit your usage limit", now: Date()) else { throw Failure(description: "lead-ask: no usage stop") }
        supervisor.qaSetUsagePause(AgentUsagePause(harness: .claudeCode, accountId: nil, stop: stop, stoppedAt: Date(), resumesAutomatically: true), for: paused)
        try await leadEnds("pause")
        try await stays("Review job: Claude Code out of usage", "the helper is paused")
        supervisor.qaSetUsagePause(nil, for: paused)
        try await stays("Review job failed, nothing replaced it", "the pause ended and nothing followed")
        print("Lead ask ended passed: ended, stopped and replaced failed jobs leave the line after the lead's turn and stay listed as Ended; waiting and paused helpers stay on it")
    }
}

extension LeadAskChecks {
    /// `--lead-ask-intent-check` (S2). The lead states what it understood
    /// through the production MCP binary: split, merge, close, refusals. Dylan
    /// corrects one through the popover's Correct and the composer.
    static func runIntent() async throws {
        let b = try bench("lead-ask-intent")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        let tile = try ManagedLeadPlanChecks.mountLead(b)
        let line = tile.qaLeadPlanView
        tile.removeFromSuperview()
        tile.frame = NSRect(x: 0, y: 0, width: 960, height: 620)
        let window = SidebarParityCapture.KeyWindow(contentRect: tile.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = tile
        window.orderFrontOffscreenForChecks()
        defer { line.close(); window.orderOut(nil) }

        func status(_ args: [String: Any]) async throws -> [String: Any] {
            let reply = try await WorkspaceAgentReportChecks.call(b.configuration(for: lead), "array_status", args)
            try expect(!reply.isError, "array_status refused: \(reply.reply)")
            return reply.reply["result"] as? [String: Any] ?? [:]
        }
        func refused(_ args: [String: Any], _ why: String) async throws {
            let reply = try await WorkspaceAgentReportChecks.call(b.configuration(for: lead), "array_status", args)
            try expect(reply.isError, "\(why) was recorded: \(reply.reply)")
        }
        func file() throws -> [[String: Any]] {
            let url = AgentStore(smokeTest: false).layout.applicationSupportDirectory
                .appendingPathComponent("lead-asks/\(lead.rawValue.uuidString).json")
            let o = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] ?? [:]
            return o["asks"] as? [[String: Any]] ?? []
        }
        func rows() -> [String] { line.askMenu?.qaRows ?? [] }

        // 1. One message, two things: the lead states the first and splits off the second.
        try await send(b, .sendPrompt(AgentPrompt("Fix the zoom lag and also tidy the sidebar HOLD-one")))
        try await running(b, lead, "the first turn")
        try await refused(["now": "Reading", "ask": ["understood": "Zoom lag"]], "an intent without doing and doneWhen")
        try await refused(["now": "Reading", "ask": ["askId": UUID().uuidString, "close": "done"]], "an ask that is not the lead's")
        let zoomReply = try await status(["now": "Reading", "ask": ["understood": "Zoom lags on big canvases",
            "doing": ["Benchmark zoom on Release", "Fix the hot path"], "doneWhen": "Zoom holds 60 fps on the big fixture"]])
        let zoomAsk = zoomReply["askId"] as? String
        try expect(zoomAsk != nil && (zoomReply["openAsks"] as? [[String: Any]])?.count == 1, "the reply did not name the ask: \(zoomReply)")
        let bench = try await delegate(b, "Benchmark zoom", task: "HOLD-bench measure zoom")
        let sidebarReply = try await status(["now": "Splitting", "ask": ["understood": "Sidebar rows are untidy",
            "doing": ["Tidy the sidebar rows"], "doneWhen": "Finished helpers leave the sidebar"]])
        let sidebarAsk = sidebarReply["askId"] as? String
        try expect(sidebarAsk != nil && sidebarAsk != zoomAsk && (sidebarReply["openAsks"] as? [[String: Any]])?.count == 2,
                   "a second statement did not split the message: \(sidebarReply)")
        let tidy = try await delegate(b, "Tidy sidebar", task: "HOLD-tidy tidy rows")
        var asks = try file()
        try expect(asks.count == 2 && helpers(asks[0]["assignments"] as? [[String: Any]] ?? []) == [bench.rawValue.uuidString]
                   && helpers(asks[1]["assignments"] as? [[String: Any]] ?? []) == [tidy.rawValue.uuidString],
                   "each delegation did not land on the ask stated before it: \(asks)")
        try await AgentPresenceChecks.eventually("lead-ask: the line does not name what the lead understood: \(line.detail)") {
            line.detail.contains("Zoom lags on big canvases") || line.detail.contains("Sidebar rows are untidy")
        }

        // 2. A later message that belongs to an open ask merges into it.
        try release(b, "one")
        try await AgentPresenceChecks.eventually("lead-ask: the first turn did not end", timeout: 15) { !supervisor.isRunning(lead) }
        try await send(b, .sendPrompt(AgentPrompt("Pan lags too HOLD-two")))
        try await running(b, lead, "the second turn")
        let merged = try await status(["now": "Same work", "ask": ["mergeInto": zoomAsk!]])
        try expect(merged["askId"] as? String == zoomAsk && (merged["openAsks"] as? [[String: Any]])?.count == 2,
                   "the merge did not leave two open asks: \(merged)")
        let pan = try await delegate(b, "Benchmark pan", task: "HOLD-pan measure pan")
        asks = try file()
        let zoom = asks.first { $0["id"] as? String == zoomAsk }
        try expect(helpers(zoom?["assignments"] as? [[String: Any]] ?? []) == [bench, pan].map(\.rawValue.uuidString)
                   && (zoom?["anchors"] as? [String])?.count == 1, "the merged message's work is not on the ask it joined: \(asks)")

        // 3. Correct: the popover's control starts a message about the ask;
        // sent, it corrects that ask and opens none.
        line.open()
        try expect(line.isOpen, "the asks did not open")
        guard let list = line.askMenu, let panel = line.popover.panel,
              let chip = sidebarAsk.flatMap({ list.correctChips[$0] }) else {
            throw Failure(description: "lead-ask: no Correct on the stated ask: \(rows())")
        }
        try expect(rows().contains("Sidebar rows are untidy"), "the popover does not name what the lead understood: \(rows())")
        try still("intent", tile: tile, line: line, window: window)
        try expect(!panel.contentView!.bounds.isEmpty && chip.frame.width > 0 && list.bounds.contains(chip.frame), "Correct is not laid out: \(chip.frame)")
        chip.performClick(nil)
        try expect(!line.isOpen, "Correct left the popover open")
        let draft = tile.qaComposerDraftText
        try expect(draft.hasPrefix("About \u{201C}Sidebar rows are untidy"), "Correct did not start a message about the ask: \(draft)")
        try release(b, "two")
        try await AgentPresenceChecks.eventually("lead-ask: the second turn did not end", timeout: 15) { !supervisor.isRunning(lead) }
        try await send(b, .sendPrompt(AgentPrompt(draft.trimmingCharacters(in: .whitespaces) + " only the lead's own helpers HOLD-fix")))
        asks = try file()
        try expect(asks.count == 3, "the correction opened an ask: \(asks.map { $0["words"] ?? "" })")
        let corrected = asks.first { $0["id"] as? String == sidebarAsk }
        try expect((corrected?["correction"] as? [String: Any])?["words"] as? String == "only the lead's own helpers HOLD-fix",
                   "the correction is not on its ask: \(String(describing: corrected))")
        try await running(b, lead, "the corrected turn")
        line.open()
        // The menu prints no correction; the corrected ask keeps its Correct.
        try expect(sidebarAsk.flatMap { line.askMenu?.correctChips[$0] } != nil, "the corrected ask lost its Correct: \(rows())")
        try still("corrected", tile: tile, line: line, window: window)
        line.close()

        // 4. In the corrected turn the lead restates it without askId: the
        // correction is answered and nothing splits. Then it closes the zoom ask.
        let restated = try await status(["now": "Restated", "ask": ["understood": "Only the lead's own helpers leave",
            "doing": ["Archive finished helpers of this lead"], "doneWhen": "This lead's finished helpers are gone"]])
        asks = try file()
        try expect(restated["askId"] as? String == sidebarAsk && asks.count == 3,
                   "restating after a correction split off an ask: \(restated), \(asks.map { $0["words"] ?? "" })")
        try release(b, "fix")
        try await AgentPresenceChecks.eventually("lead-ask: the corrected turn did not end", timeout: 15) { !supervisor.isRunning(lead) }
        try await refused(["now": "x", "ask": ["askId": zoomAsk!, "close": "notMet"]], "notMet without a reason")
        let closed = try await status(["now": "Closing", "ask": ["askId": zoomAsk!, "close": "notMet", "reason": "zoom -52%, target -50% late frames"]])
        try expect((closed["openAsks"] as? [[String: Any]])?.count == 1, "the closed ask is still open: \(closed)")
        asks = try file()
        try expect(asks.first { $0["id"] as? String == sidebarAsk }?["correction"] == nil, "restating kept the correction")
        // Its benchmarks still run, so the close keeps it on the strip until they settle.
        func zoomLine() -> LeadAskLine? { supervisor.leadAskLines(for: lead).first { $0.id == zoomAsk } }
        try expect(zoomLine()?.phase == .working && zoomLine()?.closedWord == "Not met",
                   "closing the ask hid its running work: \(String(describing: zoomLine()))")
        try await AgentPresenceChecks.eventually("lead-ask: the closed ask's running work is not on the line: \(line.detail)") {
            line.detail.contains("Zoom lags") || line.detail.contains("Benchmark")
        }
        for name in ["bench", "pan"] { try release(b, name) }
        try await AgentPresenceChecks.eventually("lead-ask: the closed ask is still on the line after its work settled: \(line.detail)", timeout: 15) {
            zoomLine()?.phase == .quiet && !line.detail.contains("Zoom lags") && !line.detail.contains("Benchmark")
                && line.detail.contains("Only the lead's own helpers")
        }
        line.open()
        try expect(rows().contains("Zoom lags on big canvases") && line.askMenu?.qaTimes.contains { $0.hasPrefix("Not met") } == true,
                   "the closed ask does not say how it ended: \(rows()) \(line.askMenu?.qaTimes ?? [])")
        try still("closed", tile: tile, line: line, window: window)
        line.close()
        try release(b, "tidy")
        print("Lead ask intent passed: stated, split, merged, refused without doing/doneWhen or a reason, corrected from the popover without a new ask, restated, closed only once its work settled")
    }

    static func still(_ name: String, tile: ManagedAgentTileNSView, line: AgentLeadPlanView, window: NSWindow) throws {
        guard let dir = ProcessInfo.processInfo.environment["ARRAY_STILLS_DIR"].map({ URL(fileURLWithPath: $0) }) else { return }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let previous = NSApp.appearance
        defer { NSApp.appearance = previous }
        for (label, named) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let theme = NSAppearance(named: named)!
            NSApp.appearance = theme; window.appearance = theme; tile.appearance = theme
            tile.wakeChrome(); window.layoutIfNeeded(); tile.layoutSubtreeIfNeeded()
            var view: NSView = tile
            if let panel = line.popover.panel, line.isOpen, let content = panel.contentView {
                panel.appearance = theme; content.layoutSubtreeIfNeeded(); view = content
            }
            var result: Result<NSBitmapImageRep, Error>!
            theme.performAsCurrentDrawingAppearance { result = Result { try UIProbe.bitmap(of: view, id: "lead-ask-\(name)") } }
            try result.get().representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent("\(name)-\(label).png"))
        }
    }
}

extension LeadAskChecks {
    /// `--lead-ask-results-check`. The lead is not finished with an ask while it
    /// works on what its helpers reported, or waits on a command of its own; and
    /// a saved file this build cannot read is kept, not written over.
    static func runResults() async throws {
        let b = try bench("lead-ask-results")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        let tile = try ManagedLeadPlanChecks.mountLead(b)
        let line = tile.qaLeadPlanView
        tile.removeFromSuperview()
        tile.frame = NSRect(x: 0, y: 0, width: 960, height: 620)
        let window = SidebarParityCapture.KeyWindow(contentRect: tile.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = tile
        window.orderFrontOffscreenForChecks()
        defer { window.orderOut(nil) }
        let tracker = AgentProcessTracker(internalPathPrefixes: [])
        let previous = supervisor.processTracker
        supervisor.processTracker = tracker
        tracker.onJobsEnded = nil
        defer { supervisor.processTracker = previous }
        func says(_ words: String, _ when: String) async throws {
            try? await AgentPresenceChecks.eventually("", timeout: 5) { line.detail.contains(words) }
            // Past the line's repaint cadence, so a later repaint counts.
            try await Task.sleep(for: .milliseconds(600))
            try expect(line.detail.contains(words), "\(when): the line reads \"\(line.detail)\", not \"\(words)\"")
        }

        // A file from some other build.
        let dir = AgentStore(smokeTest: false).layout.applicationSupportDirectory.appendingPathComponent("lead-asks")
        let url = dir.appendingPathComponent("\(lead.rawValue.uuidString).json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let foreign = Data(#"{"asks":"a shape this build does not know"}"#.utf8)
        try foreign.write(to: url)
        supervisor.leadAskFiles[lead] = nil

        try await send(b, .sendPrompt(AgentPrompt("Ship the zoom fix\nHOLD-one")))
        try await running(b, lead, "the first turn")
        let kept = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0 != url }
        try expect(try kept.contains { try Data(contentsOf: $0) == foreign }, "the unreadable file was written over: \(kept.map(\.lastPathComponent))")
        try expect(try saved(b).asks.count == 1, "nothing was saved after the unreadable file")

        let helper = try await delegate(b, "Zoom fix", task: "HOLD-fix fix zoom")
        try await running(b, helper, "the helper")
        try release(b, "one")
        try await AgentPresenceChecks.eventually("lead-ask: the lead's turn did not end", timeout: 15) { !supervisor.isRunning(lead) }
        let reply = try await WorkspaceAgentReportChecks.call(b.configuration(for: helper), "array_report", ["summary": "Fixed"])
        try expect(!reply.isError, "the report was refused: \(reply.reply)")
        try release(b, "fix")
        try await ManagedModeChecks.settled(b, helper)
        try await says("Ship the zoom fix: results are in", "the helper reported and the lead has not read it")
        // A lead that never completes another turn (stopped, failed, quit) does
        // not keep it there past a day.
        let dayLater = Date().addingTimeInterval(AgentSupervisor.leadAskRecentWindow + 60)
        let stale = supervisor.leadAskLines(for: lead, now: dayLater).first { $0.title.hasPrefix("Ship the zoom fix") }
        try expect(stale?.line != "results are in", "a day-old report still says results are in: \(String(describing: stale))")

        // The turn that reads the result is not one Dylan started.
        try expect(supervisor.sendAgentMessage("HOLD-read the fix is in", from: helper, to: lead), "the helper's message was refused")
        try await running(b, lead, "the results turn")
        try await says("Ship the zoom fix: lead is on the results", "the lead is working on the result")

        // Its turn ends with its own command still running.
        tracker.knownAgents = { [lead] }
        tracker.publish([lead.rawValue.uuidString: [AgentBackgroundJob(id: "job-4343", owner: lead.rawValue.uuidString, rootPid: 4343,
            pids: [4343], startTimes: [:], label: "swift build", commandLine: "swift build", ports: [], startedAt: Date(), detached: true)]])
        try release(b, "read")
        try await AgentPresenceChecks.eventually("lead-ask: the results turn did not end", timeout: 15) { !supervisor.isRunning(lead) }
        try await says("Ship the zoom fix: lead is waiting on swift build", "the lead's own command runs")
        tracker.publish([:])
        supervisor.sweepLeadAsks()
        try? await AgentPresenceChecks.eventually("", timeout: 5) { line.detail == "Done: Ship the zoom fix" }
        try expect(line.detail == "Done: Ship the zoom fix", "nothing is left to do: the line reads \"\(line.detail)\"")

        // The same through Array's own wake: the result starts the lead's turn.
        supervisor.helperCompletionEnabled = { _ in true }
        try await send(b, .sendPrompt(AgentPrompt("Tidy the palette\nHOLD-two")))
        try await running(b, lead, "the palette turn")
        let tidy = try await delegate(b, "Palette job", task: "HOLD-tidy tidy")
        try await running(b, tidy, "the palette helper")
        try release(b, "two")
        try await AgentPresenceChecks.eventually("lead-ask: the palette turn did not end", timeout: 15) { !supervisor.isRunning(lead) }
        let woke = try await WorkspaceAgentReportChecks.call(b.configuration(for: tidy), "array_report", ["summary": "Tidied HOLD-wake"])
        try expect(!woke.isError, "the report was refused: \(woke.reply)")
        try release(b, "tidy")
        try await ManagedModeChecks.settled(b, tidy)
        try await AgentPresenceChecks.eventually("lead-ask: the result did not wake the lead", timeout: 40) { supervisor.derivedStreamStatus(for: lead) == .working }
        try await says("Tidy the palette: lead is on the results", "the woken lead is working on the result")
        try release(b, "wake")
        print("Lead ask results passed: an ask stays open while the lead has its results (for a day at most) or a command of its own runs; an unreadable file is kept")
    }
}

extension LeadAskChecks {
    /// `--lead-ask-state-check` (S3). The done rule, through the production
    /// supervisor, runner and MCP binary: not while a job runs or before the
    /// lead has had its say; done after; an acknowledgement does not reopen it;
    /// the strip says Done once and then goes.
    static func runState() async throws {
        try await scenarios([("rule", runStateRule), ("records", stateRecords)])
    }

    private static func runStateRule() async throws {
        let b = try bench("lead-ask-state")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        let tile = try ManagedLeadPlanChecks.mountLead(b)
        let line = tile.qaLeadPlanView
        func closed() throws -> [String: Any]? { try rawAsks(b).first?["closed"] as? [String: Any] }
        tile.frame = NSRect(x: 0, y: 0, width: 960, height: 620)

        try await send(b, .sendPrompt(AgentPrompt("Fix the zoom lag HOLD-one")))
        try await running(b, lead, "the first turn")
        let helper = try await delegate(b, "Benchmark zoom", task: "HOLD-bench measure zoom")
        try await running(b, helper, "the helper")
        supervisor.sweepLeadAsks()
        try expect(try closed() == nil, "an ask with a running job was closed")

        // Reported and settled, but the lead has not had its say.
        let reply = try await WorkspaceAgentReportChecks.call(b.configuration(for: helper), "array_report", ["summary": "Zoom holds 60 fps"])
        try expect(!reply.isError, "the report was refused: \(reply.reply)")
        try release(b, "bench")
        try await ManagedModeChecks.settled(b, helper)
        supervisor.sweepLeadAsks()
        try expect(try closed() == nil, "the ask closed before the lead's turn ended")
        try expect(line.detail.contains("Fix the zoom lag"), "the open ask left the line: \(line.detail)")

        // The lead's turn ends after the report: done, by the rule.
        try release(b, "one")
        try await AgentPresenceChecks.eventually("lead-ask: the lead's turn did not end", timeout: 15) { !supervisor.isRunning(lead) }
        try await AgentPresenceChecks.eventually("lead-ask: the rule did not close the ask when the lead's turn ended") { (try? closed()) != nil }
        let close = try closed()
        try expect(close?["how"] as? String == "done" && close?["by"] as? String == "rule", "the rule did not close the ask: \(String(describing: close))")
        try await AgentPresenceChecks.eventually("lead-ask: the line does not say Done: \(line.detail)") { line.detail.hasPrefix("Done: Fix the zoom lag") }
        try expect(line.qaPile.isEmpty, "a finished helper is still on the line")

        // A message still queued behind a running turn is not done with it.
        try await send(b, .sendPrompt(AgentPrompt("Keep going HOLD-keep")))
        try await running(b, lead, "the busy turn")
        try await send(b, .queue(AgentPrompt("And the palette HOLD-palette")))
        try release(b, "keep")
        try await AgentPresenceChecks.eventually("lead-ask: the queued turn did not start", timeout: 15) {
            supervisor.queuedMessages(for: lead).isEmpty && supervisor.derivedStreamStatus(for: lead) == .working
        }
        supervisor.sweepLeadAsks()
        try expect(try rawAsks(b).last?["closed"] == nil, "a queued message was done before its own turn")
        try release(b, "palette")
        try await AgentPresenceChecks.eventually("lead-ask: the queued turn did not end", timeout: 15) {
            !supervisor.isRunning(lead) && ((try? rawAsks(b))?.allSatisfy { $0["closed"] != nil } ?? false)
        }

        // An acknowledgement turn does not reopen it.
        try expect(supervisor.sendAgentMessage("thanks, all good", from: helper, to: lead), "the acknowledgement was refused")
        try await AgentPresenceChecks.eventually("lead-ask: the acknowledgement turn did not end", timeout: 15) {
            supervisor.records[lead]?.latestTurnAt.map { $0 > (supervisor.records[helper]?.lastReport?.filedAt ?? .distantFuture) } == true
                && !supervisor.isRunning(lead)
        }
        supervisor.sweepLeadAsks()
        try expect(try closed()?["how"] as? String == "done" && rawAsks(b).count == 3, "the acknowledgement reopened or opened an ask")

        // Two minutes on, or once seen, the strip has nothing to say.
        try expect(supervisor.leadAskLines(for: lead, now: Date().addingTimeInterval(130)).allSatisfy { !$0.freshlyClosed },
                   "a done ask stays on the strip past two minutes")
        supervisor.noteLeadAsksSeen(lead)
        try await AgentPresenceChecks.eventually("lead-ask: a seen Done stays on the line: \(line.detail)") { line.isHidden }

        // A question answered inline: no job, the turn ends, done.
        try await send(b, .sendPrompt(AgentPrompt("What did we do last night?")))
        try await AgentPresenceChecks.eventually("lead-ask: the answer turn did not end", timeout: 15) {
            !supervisor.isRunning(lead) && (try? rawAsks(b).count) == 4
        }
        supervisor.sweepLeadAsks()
        try expect((try rawAsks(b).last?["closed"] as? [String: Any])?["how"] as? String == "done", "an answered question stayed open")
        print("Lead ask state passed: open while a job runs and until the lead has had its say, done by the rule after, an acknowledgement does not reopen it, Done shows once and goes, an inline answer is done")
    }

    /// `--lead-ask-replay-check` (S5). The night of 2026-12-06/07 (`replay.md`),
    /// cut to the hours where filing went wrong: one message with two asks, the
    /// "going to bed" staffing turn, a turn Dylan did not start, and a reviewer
    /// working for two asks. Sends go through the composer's entry point, every
    /// tool call through the production MCP binary.
    static func runReplay() async throws {
        try await scenarios([("night", runReplayNight), ("filing", replayFiling)])
    }

    private static func runReplayNight() async throws {
        let b = try bench("lead-ask-replay")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        let tile = try ManagedLeadPlanChecks.mountLead(b)
        let line = tile.qaLeadPlanView
        tile.frame = NSRect(x: 0, y: 0, width: 960, height: 620)
        var held: [String] = []
        defer { for name in held { try? release(b, name) } }

        func call(_ tool: String, _ args: [String: Any], as caller: AgentID? = nil) async throws -> WorkspaceAgentReportChecks.ToolReply {
            try await WorkspaceAgentReportChecks.call(b.configuration(for: caller ?? lead), tool, args)
        }
        func state(_ understood: String) async throws -> String {
            let reply = try await call("array_status", ["now": understood, "ask": ["understood": understood, "doing": [understood], "doneWhen": "Dylan has it"]])
            guard !reply.isError, let id = (reply.reply["result"] as? [String: Any])?["askId"] as? String else {
                throw Failure(description: "lead-ask: the ask \(understood) was not stated: \(reply.reply)")
            }
            return id
        }
        func work(_ title: String, hold: String, askId: String? = nil) async throws -> (AgentID, [String: Any]) {
            held.append(hold)
            var args: [String: Any] = ["task": "HOLD-\(hold) \(title)", "title": title, "harness": "Claude Code", "model": ManagedModeChecks.model,
                                       "idempotencyKey": UUID().uuidString]
            args["askId"] = askId
            let reply = try await call("array_delegate", args)
            guard !reply.isError, let result = reply.reply["result"] as? [String: Any],
                  let raw = result["childAgentId"] as? String, let id = UUID(uuidString: raw) else {
                throw Failure(description: "lead-ask: array_delegate \(title) failed: \(reply.reply)")
            }
            return (AgentID(rawValue: id), result)
        }
        /// Each ask's live jobs by title, keyed by its id; "unfiled" for the rest.
        func filed() throws -> [String: [String]] {
            let url = AgentStore(smokeTest: false).layout.applicationSupportDirectory
                .appendingPathComponent("lead-asks/\(lead.rawValue.uuidString).json")
            let o = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] ?? [:]
            func titles(_ jobs: [[String: Any]]) -> [String] { jobs.filter { $0["superseded"] as? Bool != true }.compactMap { $0["title"] as? String } }
            var out = ["unfiled": titles(o["unfiled"] as? [[String: Any]] ?? [])]
            for ask in o["asks"] as? [[String: Any]] ?? [] { out[ask["id"] as? String ?? "?"] = titles(ask["assignments"] as? [[String: Any]] ?? []) }
            return out
        }
        func turn(_ words: String, hold: String) async throws {
            held.append(hold)
            try await send(b, .sendPrompt(AgentPrompt("\(words) HOLD-\(hold)")))
            try await running(b, lead, words)
        }
        func leadEnds(_ hold: String) async throws {
            try release(b, hold)
            try await AgentPresenceChecks.eventually("lead-ask: the lead's turn \(hold) did not end", timeout: 15) { !supervisor.isRunning(lead) }
        }
        func job(_ askId: String, _ title: String) -> LeadAskLine.Job? {
            supervisor.leadAskLines(for: lead).first { $0.id == askId }?.jobs.first { $0.title == title }
        }

        // 23:46. Every delegation in Dylan's own turn files on his ask.
        try await turn("Zoom and pan 50% better by morning", hold: "night")
        let zoom = try await state("Zoom and pan 50% faster")
        let (bench, _) = try await work("Benchmark zoom", hold: "bench")
        try await leadEnds("night")

        // 00:05. One message, two asks: state, delegate, state, delegate.
        try await turn("The sidebar arrows are unclear, and compaction gets stuck", hold: "two")
        let sidebar = try await state("Sidebar switching is obvious")
        let (arrows, _) = try await work("Sidebar arrows", hold: "arrows")
        let compaction = try await state("Compaction never gets stuck")
        _ = try await work("Diagnose compaction", hold: "diag")
        try await leadEnds("two")

        // 00:26. "Going to bed": work for earlier asks names them. Work that
        // does not stays on the bedtime ask, where Dylan would see it.
        try await turn("Going to bed. Max 8 Claude agents", hold: "bed")
        let helpersBefore = supervisor.children(of: lead).count
        let wrong = try await call("array_delegate", ["task": "HOLD-never x", "title": "Wrong ask", "harness": "Claude Code",
                                                      "model": ManagedModeChecks.model, "idempotencyKey": UUID().uuidString, "askId": UUID().uuidString])
        try expect(wrong.isError && "\(wrong.reply)".contains(zoom) && supervisor.children(of: lead).count == helpersBefore,
                   "a delegation to an ask that is not the lead's was not refused, with the open asks, before any helper: \(wrong.reply)")
        _ = try await work("Compaction fix", hold: "fix", askId: compaction)
        _ = try await work("Background CPU", hold: "cpu")
        try await leadEnds("bed")
        var now = try filed()
        try expect(now[zoom] == ["Benchmark zoom"] && now[sidebar] == ["Sidebar arrows"]
                   && now[compaction] == ["Diagnose compaction", "Compaction fix"],
                   "the night's work is not on the asks it was for: \(now)")
        try expect(now.filter { ![zoom, sidebar, compaction, "unfiled"].contains($0.key) }.values.contains(["Background CPU"]),
                   "work given no ask in the bedtime turn left that turn's ask: \(now)")

        // 03:00. A turn Dylan did not start: askId files the work; without one
        // it is unfiled, and the reply says which asks it could have gone to.
        held.append("wake")
        try expect(supervisor.sendAgentMessage("Benchmark numbers are in HOLD-wake", from: bench, to: lead), "the helper's message was refused")
        try await running(b, lead, "the helper-started turn")
        _ = try await work("Brainstorm zoom", hold: "brain", askId: zoom)
        let (_, stray) = try await work("Stray work", hold: "stray")
        try expect((stray["contractNotes"] as? [String])?.contains { $0.hasPrefix("Filed as unfiled") && $0.contains(zoom) } == true,
                   "unfiled work did not say which asks were open: \(stray)")
        try await leadEnds("wake")
        now = try filed()
        try expect(now[zoom] == ["Benchmark zoom", "Brainstorm zoom"] && now["unfiled"] == ["Stray work"],
                   "a turn Dylan did not start misfiled its work: \(now)")

        // 04:20. A reviewer works for two asks. The tile's short id reaches it.
        let (reviewer, _) = try await work("Review sidebar", hold: "reviewone", askId: sidebar)
        try await running(b, reviewer, "the reviewer")
        let short = String(reviewer.rawValue.uuidString.prefix(8))
        let busy = try await call("array_message_agent", ["agentId": short, "text": "Review CPU too", "idempotencyKey": UUID().uuidString,
                                                          "assign": ["title": "Review CPU", "askId": compaction]])
        try expect(busy.isError && "\(busy.reply)".contains("has not reported"), "new work went to a helper whose job had not reported: \(busy.reply)")
        let report = try await call("array_report", ["summary": "Sidebar arrows reviewed: clean"], as: reviewer)
        try expect(!report.isError, "the review report was refused: \(report.reply)")
        try release(b, "reviewone")
        try await ManagedModeChecks.settled(b, reviewer)
        let nobody = try await call("array_message_agent", ["agentId": "ffffffff", "text": "x", "idempotencyKey": UUID().uuidString])
        try expect(nobody.isError && "\(nobody.reply)".contains("No agent you can message"), "a short id that names nobody was not refused plainly: \(nobody.reply)")
        let found = try await call("array_find_agent", ["query": short])
        let first = ((found.reply["result"] as? [String: Any])?["candidates"] as? [[String: Any]])?.first?["agent"] as? [String: Any]
        try expect(!found.isError && (first?["agentId"] as? String)?.uppercased() == reviewer.rawValue.uuidString,
                   "array_find_agent did not find the tile's short id: \(found.reply)")
        held.append("reviewtwo")
        let handOver: [String: Any] = ["agentId": short, "text": "HOLD-reviewtwo review the compaction fix",
                                       "idempotencyKey": UUID().uuidString, "assign": ["title": "Review compaction fix", "askId": compaction]]
        let handed = try await call("array_message_agent", handOver)
        try expect(!handed.isError && (handed.reply["result"] as? [String: Any])?["delivery"] as? String == "delivered",
                   "the tile's short id with assign did not deliver: \(handed.reply)")
        try await running(b, reviewer, "the second review")
        // A transport retry of the hand-over replays it: no second job, no "busy" refusal.
        let again = try await call("array_message_agent", handOver)
        try expect(!again.isError && (again.reply["result"] as? [String: Any])?["delivery"] as? String == "delivered",
                   "a retry of the hand-over did not replay: \(again.reply)")
        now = try filed()
        try expect(now[sidebar] == ["Sidebar arrows", "Review sidebar"] && now[compaction] == ["Diagnose compaction", "Compaction fix", "Review compaction fix"],
                   "the reviewer's new job is not on its own ask: \(now)")
        try expect(job(sidebar, "Review sidebar")?.phase == .done && job(compaction, "Review compaction fix")?.phase == .working,
                   "the reviewer's first job follows its second turn: \(String(describing: job(sidebar, "Review sidebar"))) \(String(describing: job(compaction, "Review compaction fix")))")

        // The sidebar ask finishes while its reviewer works for another.
        let arrowsReport = try await call("array_report", ["summary": "Arrows say where they go"], as: arrows)
        try expect(!arrowsReport.isError, "the arrows report was refused: \(arrowsReport.reply)")
        try release(b, "arrows")
        try await ManagedModeChecks.settled(b, arrows)
        try await send(b, .sendPrompt(AgentPrompt("What is running?")))
        try await AgentPresenceChecks.eventually("lead-ask: the answer turn did not end", timeout: 15) { !supervisor.isRunning(lead) && supervisor.queuedMessages(for: lead).isEmpty }
        supervisor.sweepLeadAsks()
        let closed = try rawAsks(b).first { $0["id"] as? String == sidebar }?["closed"] as? [String: Any]
        try expect(closed?["how"] as? String == "done", "the sidebar ask stayed open while its reviewer worked for another: \(String(describing: closed))")
        try expect(rawAsks(b).first { $0["id"] as? String == compaction }?["closed"] == nil, "the compaction ask closed while its review runs")

        // 11:53. What Dylan saw as "0 of 6 · 3 running · 29 idle" names his asks.
        // The bedtime ask leads: its misfiled job is the one still running.
        try await AgentPresenceChecks.eventually("lead-ask: the strip does not name an ask: \(line.detail)") {
            ["Zoom and pan 50% faster", "Compaction never gets stuck", "Going to bed"].contains(where: line.detail.contains)
        }
        let listed = supervisor.leadAskLines(for: lead).filter { $0.phase != .quiet }.map(\.title)
        try expect(listed.contains("Zoom and pan 50% faster") && listed.contains("Compaction never gets stuck") && listed.contains { $0.hasPrefix("Going to bed") }
                   && !listed.contains("Sidebar switching is obvious"), "the open asks are not the ones still working: \(listed)")
        let text = line.detail
        try expect(!text.contains("idle") && !text.contains(" of "), "the strip counts again: \(text)")
        print("Lead ask replay passed: two asks in one message file apart, askId files the bedtime and helper-started turns' work and a wrong one creates nothing, unfiled work names the open asks, a reviewer's tile id hands it a second ask's job, its first job stays done, the first ask closes while it works on the second, the strip names asks")
    }

    /// `--lead-ask-phone-check` (S6). What the Mac publishes to the relay for a
    /// lead's task: unfinished while the ask is open, whatever its runs say,
    /// finished once when the rule closes the ask. The relay's policy (T-02
    /// quiet, T-06 one completion) is its own witness's.
    static func runPhone() async throws {
        try await scenarios([("close", phoneClose), ("earlier turn", phoneEarlierTurn), ("relaunch", phoneRelaunch),
                             ("one alert", phoneOneAlert), ("failed turn", phoneFailedTurn), ("failed with a helper", phoneFailedWithHelper),
                             ("retry", phoneRetry), ("cut off", phoneCutOff), ("failed result", phoneFailedResult), ("follow-up", phoneFollowUp)])
    }

    private static func phoneTask(_ supervisor: AgentSupervisor, _ id: UUID?) throws -> CompanionTaskSnapshot? {
        try supervisor.companionTaskSnapshot().tasks.first { $0.taskID == id }
    }
    private static func leadSays(_ b: Bench, _ ask: [String: Any]) async throws {
        let reply = try await WorkspaceAgentReportChecks.call(b.configuration(for: b.f.agentId), "array_status", ["now": "Working", "ask": ask])
        try expect(!reply.isError, "array_status refused \(ask): \(reply.reply)")
    }

    /// A helper started in one turn still runs when a later turn, in another
    /// phone task, closes the ask: the later task waits for it too.
    private static func phoneEarlierTurn() async throws {
        let b = try bench("lead-ask-phone-earlier")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        _ = try ManagedLeadPlanChecks.mountLead(b)
        func ended(_ what: String) async throws {
            try await AgentPresenceChecks.eventually("lead-ask: \(what) did not end", timeout: 15) { !supervisor.isRunning(lead) }
        }
        try await send(b, .sendPrompt(AgentPrompt("Measure startup\nHOLD-one")))
        try await running(b, lead, "the first turn")
        let slow = try await delegate(b, "Measure startup", task: "HOLD-slow measure startup")
        try await running(b, slow, "the slow helper")
        try release(b, "one")
        try await ended("the first turn")
        let earlier = Set(try supervisor.companionTaskSnapshot().tasks.map(\.taskID))
        let ask = try rawAsks(b).last?["id"] as? String ?? ""

        try await send(b, .sendPrompt(AgentPrompt("And on battery\nHOLD-two")))
        try await running(b, lead, "the second turn")
        try await leadSays(b, ["mergeInto": ask])
        try await leadSays(b, ["askId": ask, "close": "done"])
        try release(b, "two")
        try await ended("the second turn")
        try await Task.sleep(for: .seconds(1))
        let later = try supervisor.companionTaskSnapshot().tasks.first { !earlier.contains($0.taskID) }
        try expect(supervisor.isRunning(slow) && later?.members.map(\.agentID) == [lead.rawValue] && later?.members.first?.state == .succeeded,
                   "nonvacuity: the later task should hold only the lead's settled run while the helper runs: \(String(describing: later))")
        try expect(later?.membershipComplete == false, "the phone would hear 'finished' while a helper from an earlier turn runs")
        try release(b, "slow")
        try await ManagedModeChecks.settled(b, slow)
        try await AgentPresenceChecks.eventually("lead-ask: the later task did not finish once the helper settled", timeout: 10) {
            (try? phoneTask(supervisor, later?.taskID))?.membershipComplete == true
        }
        print("Lead ask phone, earlier turn passed: a later turn's task waits for a helper an earlier turn started")
    }

    /// Array quits while a closed ask is held. The relaunch re-checks it once,
    /// through the production restore, and "finished" goes out exactly once.
    private static func phoneRelaunch() async throws {
        let b = try bench("lead-ask-phone-relaunch")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        _ = try ManagedLeadPlanChecks.mountLead(b)
        try await send(b, .sendPrompt(AgentPrompt("Check the pan numbers\nHOLD-one")))
        try await running(b, lead, "the lead's turn")
        let asker = try await delegate(b, "Pan numbers", task: "HOLD-ask measure pan")
        try await running(b, asker, "the asking helper")
        try expect(supervisor.declareStatus(.init(now: "Waiting", needsYou: "Which fixture?", declaredAt: Date()), for: asker), "setup: the question was refused")
        try release(b, "ask")
        try await ManagedModeChecks.settled(b, asker)
        try await leadSays(b, ["close": "done"])
        try release(b, "one")
        try await AgentPresenceChecks.eventually("lead-ask: the lead's turn did not end", timeout: 15) { !supervisor.isRunning(lead) }
        let task = try supervisor.companionTaskSnapshot().tasks.first { $0.members.contains { $0.agentID == asker.rawValue } }?.taskID
        try expect(try phoneTask(supervisor, task)?.membershipComplete == false, "nonvacuity: the closed ask's task should be held before the quit")
        // Leads with nothing held. A launch must not open their asks.
        let store = AgentStore(smokeTest: false)
        guard let model = supervisor.records[lead] else { throw Failure(description: "lead-ask: no lead record") }
        for i in 0..<20 {
            var other = AgentRecord(id: AgentID(rawValue: UUID()), displayName: "Other lead \(i)", harness: model.harness, model: model.model,
                                    thinking: model.thinking, cwd: model.cwd, projectId: model.projectId, createdAt: Date(), lastActivityAt: Date())
            other.mode = model.mode
            try store.upsert(other)
        }
        supervisor.stopAll()

        /// What the relay is sent for this task, over every launch.
        var sent: [Bool] = []
        func launch() -> AgentSupervisor {
            let s = AgentSupervisor(store: AgentStore(smokeTest: false))
            s.onCompanionTasksChanged = { [weak s] in
                if let s, let t = try? phoneTask(s, task) { sent.append(t.membershipComplete) }
            }
            s.configureManagedMode(defaults: b.settings); s.restore()
            if let t = try? phoneTask(s, task) { sent.append(t.membershipComplete) }
            return s
        }
        func finished() -> Int { zip([false] + sent, sent).filter { !$0 && $1 }.count }
        var wrong: [String] = []

        // 1. The helper still needs Dylan: the hold stays.
        var app = launch()
        try await Task.sleep(for: .seconds(1))
        if finished() != 0 { wrong.append("a relaunch said 'finished' while the helper needs Dylan") }
        let opened = app.leadAskFiles.keys.filter { $0 != lead }.count
        if opened != 0 { wrong.append("the launch opened the asks of \(opened) leads with nothing held") }

        // 2. Its question is answered, and Array quits before it can act on that.
        try expect(app.declareStatus(.init(now: "Using the big fixture", declaredAt: Date()), for: asker), "the answer was refused")
        app.stopAll()
        try expect(try phoneTask(app, task)?.membershipComplete == false, "nonvacuity: the quit should come before the release")
        try await Task.sleep(for: .seconds(1))
        app = launch()
        try? await AgentPresenceChecks.eventually("", timeout: 5) { finished() == 1 }
        if finished() != 1 { wrong.append("everything settled, and the relaunch said 'finished' \(finished()) times") }

        // 3. Later work on the closed ask, and another launch, say nothing more.
        _ = app.declareStatus(.init(now: "Waiting", needsYou: "One more thing?", declaredAt: Date()), for: asker)
        try await Task.sleep(for: .seconds(1))
        _ = app.declareStatus(.init(now: "Never mind", declaredAt: Date()), for: asker)
        try await Task.sleep(for: .seconds(1))
        app.stopAll()
        app = launch()
        try await Task.sleep(for: .seconds(1))
        app.stopAll()
        if finished() != 1 || sent.last != true { wrong.append("'finished' went out \(finished()) times: \(sent)") }
        try expect(wrong.isEmpty, wrong.joined(separator: "; "))
        print("Lead ask phone, relaunch passed: a held task stays held while its helper needs Dylan, finishes once after the relaunch that finds it settled, and no other lead's asks are opened")
    }

    private static func phoneClose() async throws {
        let b = try bench("lead-ask-phone")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        let tile = try ManagedLeadPlanChecks.mountLead(b)
        tile.frame = NSRect(x: 0, y: 0, width: 960, height: 620)
        /// Read from what the relay is sent, not from the asks file.
        func task(with agent: AgentID, besides old: Set<UUID> = []) throws -> CompanionTaskSnapshot? {
            try supervisor.companionTaskSnapshot().tasks.first { !old.contains($0.taskID) && $0.members.contains { $0.agentID == agent.rawValue } }
        }
        func says(_ t: CompanionTaskSnapshot?) -> String { t.map { "complete \($0.membershipComplete), \($0.members.map(\.state.rawValue))" } ?? "no task" }

        try await send(b, .sendPrompt(AgentPrompt("Fix the zoom lag\nHOLD-one")))
        try await running(b, lead, "the first turn")
        let helper = try await delegate(b, "Benchmark zoom", task: "HOLD-bench measure zoom")
        try await running(b, helper, "the helper")
        try release(b, "one")
        try await AgentPresenceChecks.eventually("lead-ask: the lead's turn did not end: \(supervisor.derivedStreamStatus(for: lead)) queued \(supervisor.queuedMessages(for: lead).count) helper \(supervisor.derivedStreamStatus(for: helper))", timeout: 15) { !supervisor.isRunning(lead) }
        let reply = try await WorkspaceAgentReportChecks.call(b.configuration(for: helper), "array_report", ["summary": "Zoom holds 60 fps"])
        try expect(!reply.isError, "the report was refused: \(reply.reply)")
        try release(b, "bench")
        try await ManagedModeChecks.settled(b, helper)
        // Every run has settled, but the lead has not had its say: the ask is open.
        let open = try task(with: helper)
        try expect(open?.members.count == 2 && open?.members.allSatisfy({ $0.state == .succeeded }) == true,
                   "nonvacuity: the lead's task should hold both settled runs: \(says(open))")
        try expect(open?.membershipComplete == false, "the phone would hear of the task before its ask closed: \(says(open))")

        // The lead's next turn ends: the rule closes the first ask, and its task finishes once.
        try await send(b, .sendPrompt(AgentPrompt("Thanks. Is that all?")))
        try await AgentPresenceChecks.eventually("lead-ask: the rule did not close the first ask", timeout: 15) {
            !supervisor.isRunning(lead) && ((try? rawAsks(b))?.first?["closed"] as? [String: Any])?["how"] as? String == "done"
        }
        let done = try task(with: helper)
        try expect(done?.membershipComplete == true && done?.members.allSatisfy({ $0.state == .succeeded }) == true,
                   "the closed ask's task did not finish: \(says(done))")

        // A dropped ask never reaches the phone.
        let earlier = Set(try supervisor.companionTaskSnapshot().tasks.map(\.taskID))
        try await send(b, .sendPrompt(AgentPrompt("Also look at pan HOLD-pan")))
        try await running(b, lead, "the pan turn")
        let dropped = try await WorkspaceAgentReportChecks.call(b.configuration(for: lead), "array_status", ["now": "Dropping", "ask": ["close": "dropped", "reason": "Dylan withdrew it"]])
        try expect(!dropped.isError, "the drop was refused: \(dropped.reply)")
        try release(b, "pan")
        try await AgentPresenceChecks.eventually("lead-ask: the pan turn did not end", timeout: 15) { !supervisor.isRunning(lead) }
        let quiet = try task(with: lead, besides: earlier)
        try expect(quiet != nil && quiet?.membershipComplete == false, "a dropped ask's task would alert: \(says(quiet))")

        // The lead closes an ask while its helper still needs Dylan: no early "finished".
        let beforeAsker = Set(try supervisor.companionTaskSnapshot().tasks.map(\.taskID))
        try await send(b, .sendPrompt(AgentPrompt("Check the pan numbers\nHOLD-three")))
        try await running(b, lead, "the pan numbers turn")
        let asker = try await delegate(b, "Pan numbers", task: "HOLD-ask measure pan")
        try await running(b, asker, "the asking helper")
        let asked = try await WorkspaceAgentReportChecks.call(b.configuration(for: asker), "array_status", ["now": "Waiting", "needsYou": "Which fixture, big or huge?"])
        try expect(!asked.isError, "the helper's question was refused: \(asked.reply)")
        try release(b, "ask")
        try await ManagedModeChecks.settled(b, asker)
        let closing = try await WorkspaceAgentReportChecks.call(b.configuration(for: lead), "array_status", ["now": "Closing", "ask": ["close": "done"]])
        try expect(!closing.isError, "the close was refused: \(closing.reply)")
        try release(b, "three")
        try await AgentPresenceChecks.eventually("lead-ask: the pan numbers turn did not end", timeout: 15) { !supervisor.isRunning(lead) }
        try await Task.sleep(for: .seconds(1))
        let waiting = try task(with: asker, besides: beforeAsker)
        try expect(waiting?.members.allSatisfy({ $0.state == .succeeded }) == true,
                   "nonvacuity: every run of the closed ask's task should have settled: \(says(waiting))")
        try expect(waiting?.membershipComplete == false, "the phone would hear 'finished' while the helper needs Dylan: \(says(waiting))")
        // Its question is answered: the task finishes, once.
        let answered = try await WorkspaceAgentReportChecks.call(b.configuration(for: asker), "array_status", ["now": "Using the big fixture"])
        try expect(!answered.isError, "the helper's update was refused: \(answered.reply)")
        try await AgentPresenceChecks.eventually("lead-ask: the settled ask's task did not finish: \(says(try? task(with: asker, besides: beforeAsker)))", timeout: 10) {
            (try? task(with: asker, besides: beforeAsker))?.membershipComplete == true
        }
        print("Lead ask phone passed: a lead's task stays unfinished while its ask is open, though every run settled; it finishes once when the rule closes the ask; a dropped ask's task stays quiet; a closed ask's task waits for a helper that needs Dylan")
    }

    static func rawAsks(_ b: Bench) throws -> [[String: Any]] {
        let url = AgentStore(smokeTest: false).layout.applicationSupportDirectory
            .appendingPathComponent("lead-asks/\(b.f.agentId.rawValue.uuidString).json")
        let o = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] ?? [:]
        return o["asks"] as? [[String: Any]] ?? []
    }

    /// `--lead-ask-archive-check` (S3). Helpers stay while their ask is open,
    /// and go to History once its Done was seen or an hour on. What is read is
    /// the drawn sidebar. Helpers from before asks go only with the click.
    static func runArchive() async throws {
        try await scenarios([("finished", runArchiveFinished), ("cut off", archiveCutOff), ("refuses", archiveRefuses), ("lead wakeup", archiveLeadWakeup), ("old leftovers", archiveOldLeftovers), ("nested", archiveNested)])
    }

    private static func runArchiveFinished() async throws {
        let b = try bench("lead-ask-archive")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        let tile = try ManagedLeadPlanChecks.mountLead(b)
        let line = tile.qaLeadPlanView
        tile.removeFromSuperview()
        tile.frame = NSRect(x: 0, y: 0, width: 960, height: 620)
        let window = SidebarParityCapture.KeyWindow(contentRect: tile.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = tile
        window.orderFrontOffscreenForChecks()
        defer { line.close(); window.orderOut(nil) }
        let stills = ProcessInfo.processInfo.environment["ARRAY_STILLS_DIR"].map { URL(fileURLWithPath: $0) }
        /// The helpers the sidebar draws under the lead, unfolded.
        var tally = ""
        func sidebar(_ name: String? = nil) throws -> Set<UUID> {
            var drawn: Set<UUID> = []
            for dark in [false, true] {
                let f = try SidebarHelperHoverChecks.fixture(style: "duplex", dark: dark)
                defer { f.close() }
                f.inbox.clock = { Date() }
                f.inbox.restoreParentFolds([lead.rawValue: true])
                f.inbox.reload(rows: b.f.delegate.agentInboxRowsForQA())
                f.inbox.toggleFanout(parentId: lead.rawValue)
                f.inbox.layoutForQA()
                if let name, let stills {
                    try SidebarParityCapture.capture(f.inbox, to: stills.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
                }
                drawn = Set(f.inbox.rowIdsForQA)
                tally = f.inbox.leadCountLinesForQA.first { $0.0 == lead.rawValue }?.1 ?? ""
            }
            return drawn
        }
        func archived(_ id: AgentID) -> Bool { supervisor.records[id]?.archivedAt != nil }
        func report(_ id: AgentID, release name: String) async throws {
            let reply = try await WorkspaceAgentReportChecks.call(b.configuration(for: id), "array_report", ["summary": "Finished"])
            try expect(!reply.isError, "report refused: \(reply.reply)")
            try release(b, name)
            try await ManagedModeChecks.settled(b, id)
        }
        func leadEnds() async throws {
            try await AgentPresenceChecks.eventually("lead-ask: the ask did not close after the lead's turn", timeout: 15) {
                !supervisor.isRunning(lead) && ((try? rawAsks(b))?.allSatisfy { $0["closed"] != nil } ?? false)
            }
        }

        var leftovers: [AgentID] = []
        for i in 0..<4 {
            let old = supervisor.spawn(role: nil, prompt: nil, cwd: b.f.pbRoot, harness: .claudeCode, model: ManagedModeChecks.model, thinking: "high",
                                       projectId: b.f.projectPb, projectRoot: b.f.pbRoot, parentAgentID: lead, displayName: "Leftover \(i)")
            let thread = AgentSupervisor.threadId(for: old), then = Date().addingTimeInterval(-7200)
            supervisor.qaDeliver(.turnStarted(threadId: thread, turnId: "old"), to: old, now: then)
            supervisor.qaDeliver(.turnCompleted(threadId: thread, turnId: "old", outcome: .completed, errorMessage: nil), to: old, now: then.addingTimeInterval(60))
            supervisor.qaDeliver(.sessionStateChanged(.ready), to: old, now: then.addingTimeInterval(60))
            leftovers.append(old)
        }

        // 1. The ask is open: a finished helper stays, for work sent back to it.
        try await send(b, .sendPrompt(AgentPrompt("Fix zoom HOLD-one")))
        try await running(b, lead, "the lead")
        let first = try await delegate(b, "Benchmark zoom", task: "HOLD-bench measure")
        let second = try await delegate(b, "Review zoom", task: "HOLD-review review")
        try await running(b, first, "the first helper"); try await running(b, second, "the second helper")
        try await report(first, release: "bench")
        supervisor.sweepLeadAsks(now: Date().addingTimeInterval(7200))
        try expect(!archived(first) && !archived(second), "a helper of an open ask was archived")
        try expect(try sidebar("sidebar-before").isSuperset(of: ([first, second] + leftovers).map(\.rawValue)), "the sidebar does not draw the helpers before any is archived")

        // 2. Done, not seen: it waits the hour, then leaves the drawn sidebar.
        try await report(second, release: "review")
        try release(b, "one")
        try await leadEnds()
        supervisor.sweepLeadAsks(now: Date().addingTimeInterval(3000))
        try expect(!archived(first) && !archived(second), "a Done nobody saw archived its helpers within the hour")
        supervisor.sweepLeadAsks(now: Date().addingTimeInterval(3700))
        try expect(archived(first) && archived(second), "the finished helpers were not archived after the hour")
        try expect(try sidebar().isDisjoint(with: [first, second].map(\.rawValue)), "archived helpers are still drawn under their lead")
        try expect(leftovers.allSatisfy { !archived($0) }, "the sweep took helpers from before asks")
        try expect(FileManager.default.fileExists(atPath: supervisor.records[first]?.cwd ?? ""), "archiving removed the helper's checkout")

        // 3. One Dylan brings back stays; one the lead uses again comes back.
        try expect(supervisor.reopen(agentID: first), "the helper cannot come back from History")
        supervisor.sweepLeadAsks(now: Date().addingTimeInterval(90_000))
        try expect(!archived(first), "a helper Dylan brought back was archived again")
        try expect(supervisor.sendAgentMessage("HOLD-again one more look", from: lead, to: second), "the lead cannot message an archived helper")
        try await running(b, second, "the archived helper")
        try expect(!archived(second) && (try sidebar()).contains(second.rawValue), "an archived helper works out of sight")
        try release(b, "again")
        try await ManagedModeChecks.settled(b, second)

        // 4. Seen: he opens the asks after Done, and the helper leaves at once.
        try await send(b, .sendPrompt(AgentPrompt("Tidy the sidebar HOLD-two")))
        try await running(b, lead, "the second turn")
        let third = try await delegate(b, "Tidy sidebar", task: "HOLD-tidy tidy")
        try await running(b, third, "the third helper")
        try await report(third, release: "tidy")
        try release(b, "two")
        try await leadEnds()
        supervisor.sweepLeadAsks()
        try expect(!archived(third), "a helper left before its Done was seen")
        line.open()
        try expect(line.isOpen, "the asks did not open")
        // Nothing here asks for it: the app's own 30 s timer does.
        try await AgentPresenceChecks.eventually("lead-ask: a helper whose Done was seen is still there", timeout: 45) { archived(third) }

        // 4b. One that never reports: its ask ends without claiming Done, and
        // it leaves the sidebar the same way.
        line.close()
        try await send(b, .sendPrompt(AgentPrompt("Try the idea HOLD-three")))
        try await running(b, lead, "the third turn")
        let silent = try await delegate(b, "Idea job", task: "HOLD-idea try")
        try await running(b, silent, "the silent helper")
        try release(b, "idea")
        try await ManagedModeChecks.settled(b, silent)
        try release(b, "three")
        try await leadEnds()
        // On disk Ended is a Not met with a mark, which 0.7.68 can read.
        let over = try rawAsks(b).last?["closed"] as? [String: Any]
        try expect(over?["how"] as? String == "notMet" && over?["endedByRule"] as? Bool == true, "an ask whose helper never reported is not Ended: \(String(describing: over))")
        supervisor.sweepLeadAsks(now: Date().addingTimeInterval(3700))
        try expect(archived(silent) && !(try sidebar()).contains(silent.rawValue), "a helper that never reported stays in the sidebar")
        line.open()
        // Earlier is one line per ask: one whose helper never reported reads Ended, never Done.
        try expect(line.askMenu?.qaTimes.contains { $0.hasPrefix("Ended ") } == true,
                   "the ask whose helper never reported does not read Ended: \(line.askMenu?.qaRows ?? []) \(line.askMenu?.qaTimes ?? [])")

        // 5. Earlier work: Dylan's one click.
        guard let list = line.askMenu, let chip = list.archiveChip else { throw Failure(description: "lead-ask: no Archive for earlier work") }
        list.layoutSubtreeIfNeeded()
        try expect(list.bounds.contains(chip.frame) && chip.frame.width > 0, "Archive is not laid out: \(chip.frame) in \(list.bounds)")
        try still("earlier-work", tile: tile, line: line, window: window)
        chip.performClick(nil)
        try expect(leftovers.allSatisfy(archived), "the click did not archive the earlier work")
        try expect(try sidebar("sidebar-after").isDisjoint(with: leftovers.map(\.rawValue)), "earlier work is still drawn")
        // The lead's line counts what is left, not History.
        let left = supervisor.records.values.filter { $0.parentAgentID == lead && $0.archivedAt == nil }.count
        try expect(tally == "\(left) done", "the lead's line counts archived helpers: \"\(tally)\" with \(left) in the list")
        print("Lead ask archive passed: helpers stay while their ask is open, leave the drawn sidebar once Done is seen or an hour on, come back when used, stay when Dylan reopens them; earlier work goes only with the click")
    }
}

extension LeadAskChecks {
    /// `--lead-ask-needs-you-check` (S4). A question stays on the ask it is about,
    /// whatever the lead says about another, until Dylan answers or the lead
    /// settles it. A failure is the lead's first, and Dylan's once the lead
    /// completed a turn without replacing it.
    static func runNeedsYou() async throws {
        try await scenarios([("questions", runNeedsYouQuestions), ("taken back", needsYouTakenBack)])
    }

    private static func runNeedsYouQuestions() async throws {
        let b = try bench("lead-ask-needs-you")
        defer { b.tearDown() }
        let supervisor = b.supervisor, lead = b.f.agentId
        let tile = try ManagedLeadPlanChecks.mountLead(b)
        let line = tile.qaLeadPlanView
        tile.removeFromSuperview()
        tile.frame = NSRect(x: 0, y: 0, width: 960, height: 620)
        let window = SidebarParityCapture.KeyWindow(contentRect: tile.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = tile
        window.orderFrontOffscreenForChecks()
        defer { line.close(); window.orderOut(nil) }

        func status(_ args: [String: Any]) async throws -> [String: Any] {
            let reply = try await WorkspaceAgentReportChecks.call(b.configuration(for: lead), "array_status", args)
            try expect(!reply.isError, "array_status refused: \(reply.reply)")
            return reply.reply["result"] as? [String: Any] ?? [:]
        }
        func leadEnds(_ name: String) async throws {
            try release(b, name)
            try await AgentPresenceChecks.eventually("lead-ask: the lead's turn \(name) did not end", timeout: 15) { !supervisor.isRunning(lead) }
        }
        func says(_ words: [String], _ when: String, not: [String] = []) async throws {
            func right() -> Bool { words.allSatisfy(line.detail.contains) && !not.contains(where: line.detail.contains) }
            try? await AgentPresenceChecks.eventually("", timeout: 6) { right() }
            // Past the line's repaint cadence, so a later repaint counts.
            try await Task.sleep(for: .milliseconds(600))
            try expect(right(), "\(when): the line reads \"\(line.detail)\", not \(words) without \(not)")
        }
        func asks() throws -> [(id: String, question: String?, closed: String?)] {
            try rawAsks(b).map { ($0["id"] as? String ?? "", ($0["decision"] as? [String: Any])?["question"] as? String,
                                  ($0["closed"] as? [String: Any])?["how"] as? String) }
        }
        func seen() -> String { (try? asks()).map { "\($0)" } ?? "unreadable" }
        func still(_ name: String) throws {
            guard let dir = ProcessInfo.processInfo.environment["ARRAY_STILLS_DIR"].map({ URL(fileURLWithPath: $0) }),
                  let panel = line.popover.panel, let content = panel.contentView else { return }
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let previous = NSApp.appearance
            defer { NSApp.appearance = previous }
            for (label, named) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                let theme = NSAppearance(named: named)!
                NSApp.appearance = theme; window.appearance = theme; tile.appearance = theme
                panel.appearance = theme; content.layoutSubtreeIfNeeded()
                var result: Result<NSBitmapImageRep, Error>!
                theme.performAsCurrentDrawingAppearance { result = Result { try UIProbe.bitmap(of: content, id: "lead-ask-\(name)") } }
                try result.get().representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent("\(name)-\(label).png"))
            }
        }

        // 1. A question keeps its ask open, and stays while the lead works on another.
        try await send(b, .sendPrompt(AgentPrompt("Get the release out HOLD-one")))
        try await running(b, lead, "the first turn")
        _ = try await status(["now": "Waiting on you", "needsYou": "Stable 0.7.66, or stay on Tip?", "options": ["Ship Stable", "Stay on Tip"]])
        try await leadEnds("one")
        supervisor.sweepLeadAsks()
        try await says(["Needs you: Stable 0.7.66"], "the lead asked")
        try await send(b, .sendPrompt(AgentPrompt("Fix the export HOLD-two")))
        try await running(b, lead, "the second turn")
        let told = try await status(["now": "Looking at the export"])
        try await says(["Needs you: Stable 0.7.66"], "the lead moved on to another ask")
        let open = told["openAsks"] as? [[String: Any]] ?? []
        try expect(open.contains { $0["needsYou"] as? String == "Stable 0.7.66, or stay on Tip?" }, "the lead is not told its question is still open: \(told)")

        // 2. Two questions at once, each under its own ask.
        _ = try await status(["now": "Waiting on you", "needsYou": "Drop the old CSV format?", "options": ["Drop it", "Keep it"]])
        let both = try asks()
        try expect(both.count == 2 && both.map(\.question) == ["Stable 0.7.66, or stay on Tip?", "Drop the old CSV format?"], "each question is not on its own ask: \(both)")
        let bad = try await WorkspaceAgentReportChecks.call(b.configuration(for: lead), "array_status", ["now": "x", "needsYou": "y", "askId": UUID().uuidString])
        try expect(bad.isError && (try asks()).map(\.question) == both.map(\.question), "a question on no ask of the lead's was recorded")
        try await AgentPresenceChecks.eventually("lead-ask: the second question is not on the line's asks") { line.glance?.asks.filter { $0.decision != nil }.count == 2 }
        line.open()
        let rows = line.askMenu?.qaRows ?? []
        for ask in both {
            let title = line.glance?.asks.first { $0.id == ask.id }?.title
            let at = rows.firstIndex { $0 == title }
            try expect(at.map { rows.indices.contains($0 + 1) && rows[$0 + 1] == ask.question } == true && line.askMenu?.answerRails[ask.id]?.qaOptions.count == 2,
                       "the question is not under its ask: \(rows)")
        }
        try expect(line.askMenu?.answerRails[""] == nil && rows.filter { $0 == both[0].question }.count == 1, "a question filed on an ask is shown twice")
        try still("questions")
        line.close()

        // 3. The lead settles the one it names, and only that one.
        _ = try await status(["now": "Keeping CSV", "askId": both[1].id])
        try expect(try asks().map(\.question) == ["Stable 0.7.66, or stay on Tip?", nil], "settling one question touched another: \(seen())")

        // 4. A failure: the lead's while its turn runs, Dylan's once it ends with nothing in its place.
        let failed = try await delegate(b, "Export job", task: "FAIL-turn export")
        try await AgentPresenceChecks.eventually("lead-ask: the helper did not fail", timeout: 15) {
            supervisor.records[failed]?.latestTerminalEvent?.outcome == .failed && !supervisor.isRunning(failed)
        }
        func export(_ now: Date = Date()) -> LeadAskLine? { supervisor.leadAskLines(for: lead, now: now).first { $0.id == both[1].id } }
        try expect(export()?.phase != .needsYou, "a failure went to Dylan before the lead had it: \(String(describing: export()))")
        try await leadEnds("two")
        supervisor.sweepLeadAsks()
        try expect(export()?.phase == .needsYou && export()?.line == "Export job failed, nothing replaced it" && (try asks())[1].closed == nil,
                   "an unhandled failure does not need Dylan: \(String(describing: export())) \(seen())")
        try expect(export(Date().addingTimeInterval(25 * 3600))?.phase != .needsYou, "a day-old failure still needs Dylan")

        // A failure never covers the older question.
        try? await AgentPresenceChecks.eventually("", timeout: 6) { line.qaLineText == "Needs you · 1 failed" }
        try expect(line.qaLineText == "Needs you · 1 failed", "a failure hides the question: \(line.qaLineText)")

        // 5. A chip answers its own ask: no new ask, the question goes, the failure stays.
        line.open()
        try expect(line.askMenu?.answerRails[both[0].id]?.qaPressChip(titled: "Ship Stable") == true, "the answer could not be pressed")
        try expect(tile.qaComposerDraftText == "Ship Stable" && !line.isOpen, "the chip did not answer into the composer: \(tile.qaComposerDraftText)")
        try await send(b, .sendPrompt(AgentPrompt("Ship Stable HOLD-answer")))
        try await running(b, lead, "the answer's turn")
        try expect(try asks().count == 2 && (try asks())[0].question == nil && (try asks())[0].closed == nil, "the answer is not on its ask: \(seen())")
        try await says(["Failed: Export job failed", "Get the release out"], "the answer is being acted on", not: ["Stable 0.7.66"])
        try await leadEnds("answer")
        supervisor.sweepLeadAsks()
        try await AgentPresenceChecks.eventually("lead-ask: the answered ask did not close") { (try? asks().first?.closed) == "done" }

        // 6. A replacement takes the failure off Dylan. A failing check in its report is not a failure.
        try await send(b, .sendPrompt(AgentPrompt("Try the export again HOLD-three")))
        try await running(b, lead, "the third turn")
        _ = try await status(["now": "Again", "ask": ["mergeInto": both[1].id]])
        let again = try await delegate(b, "Export again", task: "HOLD-again export")
        try await running(b, again, "the replacement")
        try await says(["Fix the export"], "a replacement runs", not: ["Needs you", "need you", "Failed"])
        let report = try await WorkspaceAgentReportChecks.call(b.configuration(for: again), "array_report",
            ["summary": "Exported", "checks": [["what": "RED before the fix", "result": "fail"]]])
        try expect(!report.isError, "the report was refused: \(report.reply)")
        try release(b, "again")
        try await ManagedModeChecks.settled(b, again)
        try await says(["Fix the export"], "the replacement reported a failing check", not: ["Needs you", "need you", "Failed"])
        try await leadEnds("three")
        print("Lead ask needs-you passed: each question stays on its ask until answered or settled, a chip answers its own ask, a failure is the lead's first and Dylan's only when nothing replaced it")
    }
}
