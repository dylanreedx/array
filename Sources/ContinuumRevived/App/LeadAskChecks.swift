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
        try await AgentPresenceChecks.eventually("lead-ask: the line does not name the ask and the delegate title: \(line.qaLineText)") {
            line.qaLineText.contains("Fix the zoom lag") && line.qaLineText.contains("Benchmark zoom") && !line.qaLineText.contains("section 4")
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

        // 5. A relaunch reads them back: the same line, before anything runs.
        try release(b, "three")
        supervisor.stopAll()
        let restored = AgentSupervisor(store: AgentStore(smokeTest: false))
        restored.configureManagedMode(defaults: b.settings); restored.restore()
        defer { restored.stopAll() }
        tile.detach(); tile.attach(agentID: lead, supervisor: restored)
        defer { tile.detach() }
        try expect(line.qaLineText.contains("Clean up the sidebar") || line.qaLineText.contains("Fix the zoom lag"),
                   "the asks did not survive a relaunch: \(line.qaLineText)")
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
            try? await AgentPresenceChecks.eventually("", timeout: 8) { words.allSatisfy(line.qaLineText.contains) }
            let text = line.qaLineText
            try expect(words.allSatisfy(text.contains), "\(when): the line reads \"\(text)\", not \(words)")
            let tally = #"(?i)\bidle\b|\d+ of \d+|\d+ (running|working|waiting|needs? you|helpers?)\b"#
            for said in [text, line.accessibilityLabel() ?? ""] {
                try expect(said.range(of: tally, options: .regularExpression) == nil, "\(when): the line counts: \"\(said)\"")
            }
            try expect(!line.isHidden && line.frame.width > 0, "\(when): the line is not shown")
        }
        func call(_ id: AgentID, _ tool: String, _ args: [String: Any]) async throws {
            let reply = try await WorkspaceAgentReportChecks.call(b.configuration(for: id), tool, args)
            try expect(!reply.isError, "\(tool) refused: \(reply.reply)")
        }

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
        let zoom = try await delegate(b, "Benchmark zoom", task: "HOLD-bench measure zoom")
        try await running(b, zoom, "the benchmark helper")
        try await call(zoom, "array_status", ["now": "pair 3 of 5 on Release"])
        // The helper's own words may hold numbers; the line adds none.
        try await AgentPresenceChecks.eventually("lead-ask: no live line: \(line.qaLineText)") { line.qaLineText.contains("Benchmark zoom: pair 3") }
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

        // The lead's decision comes first, in words.
        try await call(lead, "array_status", ["now": "Waiting on you", "needsYou": "Ship zoom tonight?", "options": ["Ship it", "Hold"]])
        try await says(["Needs you: Ship zoom tonight?"], "a decision is open")
        try expect(line.qaLineText.hasPrefix("Needs you"), "the decision is not first: \(line.qaLineText)")
        try still("needs-you")
        try still("needs-you-narrow", width: 460)
        line.open()
        try expect(line.isOpen, "the asks did not open")
        let rows = line.list?.glance.steps.map(\.title) ?? []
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
        try await says(["Last: Clean up the sidebar"], "everything reported")
        try expect(line.qaPile.isEmpty, "finished helpers still sit on the line")
        try still("settled")
        print("Lead ask strip passed: names the ask and its live line, decision first, no tallies over six idle leftovers and a stale plan, finished work leaves")
    }
}
