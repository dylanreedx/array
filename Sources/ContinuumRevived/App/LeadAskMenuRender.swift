import AppKit
import ContinuumRevivedAgentContent
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// `--lead-ask-menu-render <dir>`: the asks menu that opens from the status
/// strip, in a real lead tile on a real canvas, fed by the production
/// supervisor with asks shaped like his day (one working, one needing him,
/// two done, one unfiled job). Light and dark, at canvas zooms 0.7, 1.0 and
/// 1.4, and at page zoom 80%. Offscreen; never takes the screen.
@MainActor
enum LeadAskMenuRender {
    typealias R = LeadPlanPopoverRender

    struct Case { let name: String; let canvasZoom: Double; let pageZoom: Int; let tile: NSSize }
    static let cases = [
        Case(name: "canvas100", canvasZoom: 1.0, pageZoom: 100, tile: NSSize(width: 960, height: 800)),
        Case(name: "canvas070", canvasZoom: 0.7, pageZoom: 100, tile: NSSize(width: 960, height: 800)),
        Case(name: "canvas140", canvasZoom: 1.4, pageZoom: 100, tile: NSSize(width: 960, height: 800)),
        Case(name: "page80", canvasZoom: 1.0, pageZoom: 80, tile: NSSize(width: 960, height: 800)),
        Case(name: "narrow", canvasZoom: 1.0, pageZoom: 100, tile: NSSize(width: 620, height: 640)),
    ]

    static func fixture(_ s: AgentSupervisor, lead: AgentID, spawn: (String) throws -> AgentID) throws {
        let now = Date()
        func ago(_ m: Double) -> Date { now.addingTimeInterval(-m * 60) }
        func run(_ id: AgentID, from: Date) {
            s.qaDeliver(.sessionStateChanged(.running), to: id, now: from)
            s.qaDeliver(.turnStarted(threadId: AgentSupervisor.threadId(for: id), turnId: "t1"), to: id, now: from)
        }
        func finish(_ id: AgentID, at: Date, report: String) {
            s.qaDeliver(.turnCompleted(threadId: AgentSupervisor.threadId(for: id), turnId: "t1", outcome: .completed, errorMessage: nil), to: id, now: at)
            s.qaDeliver(.sessionStateChanged(.ready), to: id, now: at)
            _ = s.fileReport(AgentReport(summary: report), for: id, at: at)
        }
        let fixer = try spawn("Fix Noah's Case desk bugs (hr-hardening)")
        let reviewer = try spawn("Cold review of the fix commit")
        let hub = try spawn("Draft the hub upload steps")
        let older = try spawn("Address Noah's second review")
        let stray = try spawn("Review HR desk fix commits")
        func job(_ id: AgentID, _ title: String, _ at: Date) -> LeadAssignment {
            LeadAssignment(id: UUID(), helperId: id.rawValue, title: title, requestId: "toolu_\(title.count)", startedAt: at)
        }
        var file = LeadAskFile()
        file.version = 2
        file.leadCompletedAt = ago(3)
        file.asks = [
            LeadAsk(id: UUID(), openedAt: ago(118), words: "review is up!",
                    assignments: [job(older, "Address Noah's second review", ago(116))],
                    intent: LeadAskIntent(understood: "Address Noah's second review on #1356 and get it ready to push again",
                                          doing: ["Exempt HR-logged cases from the 5-case cap", "Refuse trigger switches inside function bodies", "Chrome check, independent review, push summary"],
                                          doneWhen: "Both findings fixed, tested, reviewed; Dylan has the exact push summary", statedAt: ago(117)),
                    closed: LeadAskClose(how: .done, at: ago(95), by: "lead")),
            LeadAsk(id: UUID(), openedAt: ago(96), words: "push",
                    closed: LeadAskClose(how: .done, at: ago(95), by: "lead"), answeredAt: ago(95)),
            LeadAsk(id: UUID(), openedAt: ago(62), words: "okay what do we need to do now when it is merged... we can upload locally to the hub and locate it and install it to dev then eventually prod...",
                    assignments: [job(hub, "Draft the hub upload steps", ago(60))],
                    intent: LeadAskIntent(understood: "Plan how HR goes from merged to the hub, then dev, then prod",
                                          doing: ["Draft the hub upload and install steps", "Check what Ali's hub changes need from us"],
                                          doneWhen: "Dylan has the exact steps for dev and prod", statedAt: ago(61)),
                    decision: LeadAskDecision(question: "Install to dev from your machine, or wait for Ali's hub upload?",
                                              options: ["From my machine", "Wait for Ali"], at: ago(8))),
            LeadAsk(id: UUID(), openedAt: ago(34), words: "yep and lmk when we are ready to push and let noah take another review",
                    assignments: [job(fixer, "Fix Noah's Case desk bugs (hr-hardening)", ago(33)), job(reviewer, "Cold review of the fix commit", ago(4))],
                    intent: LeadAskIntent(understood: "Fix Noah's two Case desk bugs, test and review them, then say when it's ready to push",
                                          doing: ["Helper fixes both page bugs, with a test each and a live check", "Independent cold review of the fix commit", "Report what would be pushed; no push"],
                                          doneWhen: "Fix commit verified and reviewed on hr-hardening, and Dylan gets an exact push summary", statedAt: ago(33))),
        ]
        file.unfiled = [job(stray, "Review HR desk fix commits", ago(80))]
        s.leadAskFiles[lead] = file
        run(older, from: ago(116)); finish(older, at: ago(97), report: "Both findings fixed in 0036; Chrome check green; reviewed")
        run(hub, from: ago(60)); finish(hub, at: ago(9), report: "Steps drafted; one choice left")
        run(stray, from: ago(80)); finish(stray, at: ago(70), report: "Commits look right")
        run(fixer, from: ago(33))
        _ = s.declareStatus(AgentDeclaredStatus(now: "Running the Chrome check on the Case desk", declaredAt: ago(1)), for: fixer)
        run(reviewer, from: ago(4))
        _ = s.declareStatus(AgentDeclaredStatus(now: "Reading the fix commit", declaredAt: ago(2)), for: reviewer)
    }

    static func scene(_ c: Case, appearance: NSAppearance) async throws -> R.Scene {
        let size = NSSize(width: c.tile.width * c.canvasZoom + 140, height: max(c.tile.height * c.canvasZoom + 140, 720))
        let canvas = CanvasNSView(canvasState: CanvasState(viewport: CanvasViewport(x: 0, y: 0, zoom: c.canvasZoom), tiles: [], groups: [], lastActiveTileId: nil))
        canvas.focusBroker = FocusBroker()
        canvas.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: canvas.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = appearance
        window.contentView = canvas
        window.orderFrontOffscreenForChecks()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("array-ask-menu-\(UUID().uuidString)", isDirectory: true)
        let work = root.appendingPathComponent("Array", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let support = root.appendingPathComponent("support", isDirectory: true)
        let supervisor = AgentSupervisor(
            store: AgentStore(applicationSupportDirectory: support),
            makeRunner: AgentSupervisor.productionRunner,
            submissionRecoveryStore: AgentComposerDraftStore(applicationSupportDirectory: support, debounceInterval: 0),
            transcriptStore: AgentTranscriptStore(root: root.appendingPathComponent("transcripts", isDirectory: true)))
        let s = R.Scene(window: window, canvas: canvas, supervisor: supervisor, root: root)
        let title = "HR desk fixes"
        let leadID = R.id("lead-asks-" + title)
        _ = try supervisor.spawn(role: nil, prompt: nil, cwd: work, harness: .claudeCode, mode: .managed, model: "anthropic/claude-opus-5-5",
                                 thinking: "medium", parentAgentID: nil, isolated: false, displayName: title, id: leadID)
        let tile = Tile(id: UUID(), kind: .managedAgent, title: title,
                        frame: TileFrame(x: 70 / c.canvasZoom, y: 70 / c.canvasZoom, width: c.tile.width, height: c.tile.height),
                        zPosition: .fromLegacyRank(1), runtimeRef: nil, metadata: TileMetadata(launchProfileId: "managed"))
        let view = ManagedAgentTileNSView(tile: tile)
        canvas.install(tileView: view, for: tile)
        view.attach(agentID: leadID, supervisor: supervisor)
        s.lead = view
        if c.pageZoom != 100 { _ = view.setPageZoom(AgentPageZoom(percent: c.pageZoom)) }
        canvas.layoutSubtreeIfNeeded()
        view.appendUserPrompt("yep and lmk when we are ready to push and let noah take another review")
        let spawn: (String) throws -> AgentID = { name in
            try supervisor.spawn(role: nil, prompt: nil, cwd: work, harness: .claudeCode, mode: .free, model: "anthropic/claude-sonnet-5-5",
                                 thinking: "medium", parentAgentID: leadID, isolated: false, displayName: name, id: R.id(name))
        }
        try fixture(supervisor, lead: leadID, spawn: spawn)
        let t = AgentSupervisor.threadId(for: leadID)
        supervisor.qaDeliver(.sessionStateChanged(.running), to: leadID, now: Date().addingTimeInterval(-60))
        supervisor.qaDeliver(.turnStarted(threadId: t, turnId: "l1"), to: leadID, now: Date().addingTimeInterval(-60))
        supervisor.qaDeliver(.contentDelta(threadId: t, turnId: "l1", streamKind: .assistant,
                                           delta: "The fix helper is on the Chrome check and a reviewer has started on the commit. I'll tell you when it's ready to push."), to: leadID, now: Date().addingTimeInterval(-50))
        supervisor.qaDeliver(.turnCompleted(threadId: t, turnId: "l1", outcome: .completed, errorMessage: nil), to: leadID, now: Date().addingTimeInterval(-40))
        supervisor.qaDeliver(.sessionStateChanged(.ready), to: leadID, now: Date().addingTimeInterval(-40))
        try? await Task.sleep(for: .seconds(0.8))
        view.agentStatus = .needsAttention
        guard !view.qaLeadPlanView.isHidden else { throw R.Failure(description: "\(c.name): the strip did not appear") }
        return s
    }

    static func render(to dir: URL) async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "ArrayAskMenu-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = AgentCharacterController.shared
        controller.reduceMotion = { true }
        controller.windowIsVisible = { _ in true }
        defaults.set(true, forKey: AgentCharacterConfig.enabledKey)
        defaults.set(AgentCharacterConfig.BubbleStyle.orb.rawValue, forKey: AgentCharacterConfig.bubbleStyleKey)
        controller.adopt(defaults: defaults)
        controller.reload(force: true)
        AgentModelCatalog.shared.resetForQA(snapshot: AgentCatalogQAFixture.claude)
        var log: [String] = []
        for (appearanceName, tag) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            let appearance = NSAppearance(named: appearanceName)!
            NSApp.appearance = appearance
            for c in cases {
                let s = try await scene(c, appearance: appearance)
                defer { s.close() }
                let line = s.lead.qaLeadPlanView
                s.lead.wakeChrome(); s.lead.layoutSubtreeIfNeeded()
                line.open()
                guard line.isOpen, let panel = line.popover.panel else { throw R.Failure(description: "\(c.name): the menu did not open") }
                let image = try await R.capture(s, rect: s.leadRect.insetBy(dx: -44, dy: -44))
                try R.write(image, to: dir.appendingPathComponent("\(c.name)-\(tag).png"))
                // The menu alone, at its own size.
                try R.write(try R.image(of: panel), to: dir.appendingPathComponent("\(c.name)-menu-\(tag).png"))
                log.append("\(c.name)/\(tag): strip \"\(line.sentence)\"; menu \(Int(panel.frame.width))x\(Int(panel.frame.height)) pt; tile on screen \(Int(s.leadRect.width)) pt wide; canvas scale \(String(format: "%.2f", line.canvasScale))")
            }
        }
        NSApp.appearance = nil
        print(log.joined(separator: "\n"))
    }
}
