import AppKit
import ContinuumRevivedCore
import Foundation

/// `--zone-hydration-stall-check` — bringing a dormant zone live must not
/// freeze the canvas.
///
/// Reported on 0.7.64: a zone below the live hydration tier popped in all at
/// once and the canvas froze for 1–2 s while it did. The fixture is a realistic
/// dormant zone — ten agent tiles with long transcripts, two terminals (tmux on,
/// through an in-memory control and a client stand-in, never a real server) and
/// two browsers — far from the camera. The camera is then pointed at it and
/// hydration runs through the production reconcile.
///
/// A 1 ms main-queue heartbeat runs throughout. The longest gap between two
/// beats is the longest time the main thread could not serve an event or a
/// frame: that is the stall, whatever code caused it. It must stay inside
/// `budgetMs`, every tile must end as its real view, and no tmux round trip may
/// block the main thread. Stage totals come from `ZoneHydrationStageClock`.
@MainActor
enum ZoneHydrationStallChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    static let agentCount = 10
    /// A coarse Debug wall-clock ceiling with room for a cold native view.
    /// The stall report also exposes every missed 60 Hz frame.
    static let budgetMs: Double = 200
    static let marker = "HYDRATION-STALL-FIXTURE"

    static func run() throws -> String {
        guard ProcessInfo.processInfo.environment["CONTINUUM_APP_SUPPORT"] != nil,
              Bundle.main.bundleIdentifier != AppChannel.prodBundleIdentifier else {
            throw Failure(description: "zone-hydration-stall requires isolated CONTINUUM_APP_SUPPORT and a dev binary")
        }
        AgentModelCatalog.shared.resetForQA(snapshot: .init(
            harness: .pi, readiness: .ready, models: [WorkspaceAgentReportChecks.model],
            displayNames: [WorkspaceAgentReportChecks.model: "Fixture"],
            contextWindows: [WorkspaceAgentReportChecks.model: 200_000]))
        // tmux ON for the spawners, pointed at an in-memory control.
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }
        var isolated = arguments
        isolated[TmuxPersistenceConfig.enabledKey] = true
        isolated[ZoneHydrationBudgetConfig.maxLiveZonesKey] = ZoneHydrationBudgetConfig.defaultMaxLiveZones
        UserDefaults.standard.setVolatileDomain(isolated, forName: UserDefaults.argumentDomain)

        guard let settings = QAIsolatedDefaults(isolatedSuiteName: "array.qa.zone-hydration-stall.\(UUID().uuidString)") else {
            throw Failure(description: "no isolated defaults suite")
        }
        defer { settings.removePersistentDomain(forName: settings.suiteDomainName) }

        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("zone-hydration-stall-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let clientPath = scratch.appendingPathComponent("tmux-client-stand-in").path
        try "#!/bin/sh\nexec /bin/cat >/dev/null\n".write(toFile: clientPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: clientPath)
        let control = WorkspaceSwitchConfidenceChecks.SerialTmuxControl()
        setenv("ARRAY_SKIP_USER_GHOSTTY_CONFIG", "1", 1)
        let ghostty = try GhosttyRuntimeContext()

        // A 4×4 grid in zoneB2 (origin 9000,9000): ten agents, two terminals, two browsers.
        let cell = (w: 440.0, h: 320.0)
        var agentTiles: [UUID] = []
        var runtimeTiles: [UUID] = []
        var agents: [AgentID] = []
        let f = try WorkspaceAPIChecks.makeFixture(
            settings: settings, ghostty: ghostty,
            configureRuntime: { runtime in
                runtime.spawnerTmuxPathResolver = { _ in clientPath }
                runtime.spawnerTmuxControlFactory = { _ in control }
            },
            beforeMount: { delegate, tempRoot in
                let store = ProjectStore(projectRoot: tempRoot.appendingPathComponent("Pb", isDirectory: true))
                guard var canvas = try store.tryLoadCanvas() else { throw Failure(description: "Pb has no canvas") }
                let kinds: [TileKind] = Array(repeating: .managedAgent, count: agentCount) + [.terminal, .terminal, .browser, .browser]
                for (index, kind) in kinds.enumerated() {
                    let frame = TileFrame(x: 9040 + Double(index % 4) * cell.w, y: 9040 + Double(index / 4) * cell.h,
                                          width: cell.w - 20, height: cell.h - 20)
                    var metadata = TileMetadata()
                    switch kind {
                    case .terminal: metadata.launchProfileId = "shell"
                    case .browser: metadata.url = "about:blank"
                    default: metadata.launchProfileId = "managed"
                    }
                    var tile = Tile(id: UUID(), kind: kind, title: "\(kind.rawValue) \(index)", frame: frame,
                                    zPosition: .fromLegacyRank(30 + index), runtimeRef: nil, metadata: metadata)
                    tile.zoneId = UUID(uuidString: "00000000-0000-0000-0000-0000000CA108")!
                    canvas.tiles.append(tile)
                    if kind == .managedAgent {
                        agentTiles.append(tile.id)
                        let id = delegate.qaAgentSupervisor.spawn(
                            role: nil, prompt: nil, cwd: tempRoot.appendingPathComponent("Pb"), harness: .pi,
                            model: WorkspaceAgentReportChecks.model, thinking: "high",
                            projectId: UUID(uuidString: "00000000-0000-0000-0000-0000000CA104")!,
                            projectRoot: tempRoot.appendingPathComponent("Pb"), tileId: tile.id)
                        agents.append(id)
                    } else {
                        runtimeTiles.append(tile.id)
                    }
                }
                try store.saveCanvas(canvas)
            },
            zoneB2Size: ZoneSize(width: 4 * cell.w + 80, height: 4 * cell.h + 80))
        defer { f.tearDown() }
        let supervisor = f.delegate.qaAgentSupervisor
        for (index, id) in agents.enumerated() {
            supervisor.seedRehydratedTranscript(longTranscript(for: id, index: index), for: id)
        }

        // Ghostty starts a surface only once its view is in a window.
        let window = NSWindow(contentRect: f.canvas.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = f.canvas
        window.orderFrontOffscreenForChecks()
        defer { window.orderOut(nil) }
        f.canvas.layoutSubtreeIfNeeded()
        spin(0.5)

        guard f.canvas.installedZonePlacement(for: f.zoneB2) == nil else {
            throw Failure(description: "precondition: zoneB2 is already hydrated")
        }

        let heartbeat = Heartbeat()
        heartbeat.start()
        spin(0.3)
        let tmuxBefore = WorkspaceSwitchCounters.snapshot()
        let surfaceCountBefore = GhosttyTerminalView.liveSurfaceCount
        ZoneHydrationStageClock.reset()
        ZoneHydrationStageClock.isRecording = true
        let triggeredAt = ProcessInfo.processInfo.systemUptime
        var triggerMs = 0.0
        // The camera arrives on the zone and the debounced reconcile fires, as
        // after a pan. Run from the run loop, so the heartbeat brackets it.
        DispatchQueue.main.async {
            let start = ProcessInfo.processInfo.systemUptime
            f.canvas.setViewport(CanvasViewport(x: 8900, y: 8900, zoom: 1))
            f.runtime.flushPendingHydrationReconcile()
            triggerMs = (ProcessInfo.processInfo.systemUptime - start) * 1_000
        }
        func allReal() -> Bool {
            guard f.canvas.installedZonePlacement(for: f.zoneB2) != nil else { return false }
            for tile in agentTiles {
                guard let view = f.canvas.tileView(for: tile) as? ManagedAgentTileNSView,
                      view.isAttachedToAgent else { return false }
            }
            return runtimeTiles.allSatisfy { f.canvas.tileView(for: $0).map { !($0 is DescriptorTileNSView) } ?? false }
        }
        var completedMs: Double?
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            if allReal() { completedMs = (ProcessInfo.processInfo.systemUptime - triggeredAt) * 1_000; break }
        }
        spin(0.5)
        heartbeat.stop()
        ZoneHydrationStageClock.isRecording = false
        // Looking at the fixture's rendered cards allocates compatibility
        // cards. Verifying them after the heartbeat keeps that fixture work
        // outside the timing sample.
        let historyRendered = agentTiles.allSatisfy { tile in
            (f.canvas.tileView(for: tile) as? ManagedAgentTileNSView)?.qaLastAssistantCardBody?.contains(marker) == true
        }
        let tmux = WorkspaceSwitchCounters.snapshot() - tmuxBefore
        let intervals = heartbeat.gaps(after: triggeredAt)
        let gaps = intervals.map { ($0.upperBound - $0.lowerBound) * 1_000 }
        let peak = intervals.max { $0.upperBound - $0.lowerBound < $1.upperBound - $1.lowerBound }
        let longest = gaps.max() ?? 0
        let over16 = gaps.filter { $0 > 16.7 }

        var lines: [String] = []
        lines.append(String(format: "  longest main-thread block: %.1f ms (budget %.0f ms)", longest, budgetMs))
        if let peak {
            let overlapping = ZoneHydrationStageClock.stages(during: peak).joined(separator: ", ")
            lines.append("  stages in longest gap: " + (overlapping.isEmpty ? "outside instrumented work" : overlapping))
        }
        lines.append(String(format: "  trigger call (setViewport + reconcile): %.1f ms", triggerMs))
        lines.append(String(format: "  blocks over one 60 Hz frame: %d, totalling %.1f ms", over16.count, over16.reduce(0, +)))
        lines.append("  every tile real: " + (completedMs.map { String(format: "after %.0f ms", $0) } ?? "NO, not within 15 s"))
        lines.append("  synchronous tmux round trips on main: \(tmux.syncTmuxOperationsOnMain)")
        lines.append("  Ghostty surfaces created: \(GhosttyTerminalView.liveSurfaceCount - surfaceCountBefore)")
        lines.append("  stages:")
        lines += ZoneHydrationStageClock.report().map { "    " + $0 }

        var failures: [String] = []
        if completedMs == nil { failures.append("the zone never finished hydrating") }
        if !historyRendered { failures.append("an agent tile is missing the end of its restored transcript") }
        if gaps.isEmpty { failures.append("the main-loop heartbeat recorded no gaps") }
        if GhosttyTerminalView.liveSurfaceCount - surfaceCountBefore != 2 {
            failures.append("both terminals must create a real Ghostty surface")
        }
        if ZoneHydrationStageClock.stages["transcript.present"]?.count != agentCount {
            failures.append("each agent must present its prepared transcript")
        }
        if ZoneHydrationStageClock.stages["transcript.replay"] != nil {
            failures.append("a transcript was replayed on the main thread")
        }
        if longest > budgetMs { failures.append(String(format: "the main thread blocked for %.1f ms (budget %.0f ms)", longest, budgetMs)) }
        if tmux.syncTmuxOperationsOnMain > 0 { failures.append("\(tmux.syncTmuxOperationsOnMain) tmux round trip(s) blocked the main thread") }
        do {
            try checkCameraApproach(settings: settings)
            lines.append("  camera approach: installed a loading tile before the zone entered the viewport, then hydrated its real view")
        } catch {
            failures.append(String(describing: error))
        }
        let report = lines.joined(separator: "\n")
        guard failures.isEmpty else {
            throw Failure(description: "zone-hydration-stall: " + failures.joined(separator: "; ") + "\n" + report)
        }
        return report
    }

    private static func checkCameraApproach(settings: QAIsolatedDefaults) throws {
        let approach = try WorkspaceAPIChecks.makeFixture(settings: settings)
        defer { approach.tearDown() }
        guard approach.canvas.installedZonePlacement(for: approach.zoneB2) == nil else {
            throw Failure(description: "precondition: a far zone was installed")
        }
        let width = approach.canvas.bounds.width
        // Stop just outside the zone. The real viewport does not reach it.
        approach.canvas.setViewport(CanvasViewport(x: 8_900 - Double(width), y: 8_900, zoom: 1))
        approach.runtime.flushPendingHydrationReconcile()
        guard approach.canvas.installedZonePlacement(for: approach.zoneB2) != nil,
              (approach.canvas.tileView(for: approach.hiddenB) as? DescriptorTileNSView)?.isLoading == true
        else { throw Failure(description: "approaching the dormant zone did not install a loading tile") }
        let approachDeadline = Date().addingTimeInterval(3)
        while !(approach.canvas.tileView(for: approach.hiddenB) is NoteTileNSView), Date() < approachDeadline {
            spin(0.01)
        }
        guard approach.canvas.tileView(for: approach.hiddenB) is NoteTileNSView else {
            throw Failure(description: "approaching the zone did not finish loading its real tile")
        }
    }

    /// About 30 turns of markdown — headings, paragraphs, a list and a code
    /// block each — the shape of a long working session.
    static func longTranscript(for id: AgentID, index: Int) -> RehydratedTranscript {
        let thread = AgentSupervisor.threadId(for: id)
        var steps: [RehydratedTranscriptStep] = []
        for turn in 0..<30 {
            let turnId = "t\(turn)"
            steps.append(.userPrompt("Turn \(turn): look at the zone hydration path and tell me what the canvas does when the camera arrives."))
            steps.append(.event(.turnStarted(threadId: thread, turnId: turnId)))
            var reply = "## Finding \(turn)\n\n"
            reply += "The layer is built for every tile at once, on the main thread, which is why the canvas stops while it happens. "
            reply += "Each agent tile replays its whole transcript before the next one starts.\n\n"
            reply += "- membership is resolved from the project canvas\n- descriptor views are replaced by real views\n- runtimes start for terminals and browsers\n\n"
            reply += "```swift\nfunc installZoneLayerIfMissing(_ zone: ZonePlacement) {\n    let layer = makeProjectZoneLayer(zone: zone)\n    for tile in layer.tiles {\n        layer.tileViews[tile.id] = makeHydratedTileView(tile)\n    }\n    canvasView.upsertZoneLayer(layer)\n}\n```\n\n"
            reply += "That is \(index)-\(turn) of the fixture. \(turn == 29 ? marker : "")\n"
            steps.append(.event(.contentDelta(threadId: thread, turnId: turnId, streamKind: .assistant, delta: reply)))
            steps.append(.event(.turnCompleted(threadId: thread, turnId: turnId, outcome: .completed, errorMessage: nil)))
        }
        return RehydratedTranscript(steps: steps, restoredMessageCount: 60, omittedEarlier: false)
    }

    private static func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// A 1 ms main-queue timer. A gap between two beats is time the main
    /// thread could not serve anything else.
    @MainActor
    final class Heartbeat {
        private var timer: Timer?
        private(set) var beats: [TimeInterval] = []

        func start() {
            beats.reserveCapacity(40_000)
            let timer = Timer(timeInterval: 0.001, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.beats.append(ProcessInfo.processInfo.systemUptime) }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }

        func stop() { timer?.invalidate(); timer = nil }

        /// Elapsed intervals between consecutive beats, clipped to the start of hydration.
        func gaps(after start: TimeInterval) -> [Range<TimeInterval>] {
            zip(beats.dropFirst(), beats).compactMap { next, previous in
                guard next > start else { return nil }
                return max(previous, start)..<next
            }
        }
    }
}
