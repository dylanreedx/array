import AppKit
import ContinuumRevivedAgentContent
import ContinuumRevivedAgentUI
import ContinuumRevivedCore
import Darwin

/// Reuses the canvas motion probe's provider and offscreen production window.
/// Measure no-input streaming separately from turn and tool activity.
@MainActor
enum SidebarStreamingBudgetChecks {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private struct Cost {
        let wall = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let mainCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let processCPU = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        let builds: Int
        let copies: Int
        let displayBuilds: Int
        let surfacePushNanos: UInt64

        @MainActor
        init(_ app: AppDelegate, _ inbox: AgentInboxView) {
            builds = app.qaInboxRowValuesBuilt
            copies = app.qaInboxRowValuesCopied
            displayBuilds = inbox.displayBuildCountForQA
            surfacePushNanos = app.qaAgentSurfacePushNanos
        }

        func report(since earlier: Self, phase: String, deltas: Int) {
            let wallSeconds = Double(wall - earlier.wall) / 1e9
            let built = builds - earlier.builds
            let copied = copies - earlier.copies
            let mainMs = Double(mainCPU - earlier.mainCPU) / 1e6
            let processMs = Double(processCPU - earlier.processCPU) / 1e6
            let pushMs = Double(surfacePushNanos - earlier.surfacePushNanos) / 1e6
            print(String(format: "sidebar streaming %@: %d assistant deltas over %.3fs (%.1f/s), %d rows built (%.1f/s), %d rows copied (%.1f/s), %d display builds, %.2f main CPU ms/s, %.2f process CPU ms/s, %.2f scheduled surface-push wall ms/s",
                         phase, deltas, wallSeconds, Double(deltas) / wallSeconds,
                         built, Double(built) / wallSeconds, copied, Double(copied) / wallSeconds,
                         displayBuilds - earlier.displayBuilds, mainMs / wallSeconds, processMs / wallSeconds,
                         pushMs / wallSeconds))
        }
    }

    static func run() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let root = env["CONTINUUM_PROJECT_ROOT"], let support = env["CONTINUUM_APP_SUPPORT"],
              env["CANVAS_MOTION_REPLAY"] == nil,
              env["CANVAS_MOTION_STREAMING_AGENTS"] == nil, env["CANVAS_MOTION_SUBAGENTS"] == nil else {
            throw Failure(description: "sidebar streaming check needs isolated synthetic project and support roots")
        }
        let mixed = env["ARRAY_SIDEBAR_STREAM_MIXED"] == "1"
        let tools = mixed || env["ARRAY_SIDEBAR_STREAM_TOOLS"] == "1"
        let profiling = env["ARRAY_SIDEBAR_STREAM_PROFILE"] == "1"
        let checksPresentation = !tools && !profiling
        let dormantCount = checksPresentation ? 2 : 0
        let fixture = try CanvasMotionWorkload(root: URL(fileURLWithPath: root), support: URL(fileURLWithPath: support),
                                              markdownCount: 0, agentCount: 12, offscreen: true,
                                              dormantAgentCount: dormantCount)
        defer { fixture.close() }
        if checksPresentation {
            // A truly mounted, clipped tile is the case far parking alone misses.
            fixture.canvas.farParkingEnabled = false
            fixture.canvas.occlusionVisibilityProvider = { true }
        }
        fixture.qaConfigureSidebarStream(tools: tools, turnBoundaries: mixed)
        let app = fixture.qaSidebarStreamHost
        let ids = fixture.qaSidebarStreamAgentIDs
        guard let inbox = app.qaVisibleWorkspaceInboxForStreamingBudget(),
              ids.count == 12, !inbox.isHiddenOrHasHiddenAncestor,
              !NSApp.isActive, !fixture.window.isKeyWindow else {
            throw Failure(description: "expected 12 production sidebar rows in a non-key offscreen window")
        }

        var deliveredBytesByAgent: [AgentID: Int] = [:]
        var toolEvents = 0
        var endedTurns = 0
        var deliveredBurstOutputs = 0
        let observer = app.qaAgentSupervisor.addDeliveredEventObserver { id, event in
            switch event {
            case .contentDelta(_, _, .assistant, let delta): deliveredBytesByAgent[id, default: 0] += delta.utf8.count
            case .contentDelta(_, _, .commandOutput, let delta) where delta.contains("witness-detail-"):
                deliveredBurstOutputs += 1
            case .itemStarted: toolEvents += 1
            case .turnCompleted: endedTurns += 1
            default: break
            }
        }
        defer { app.qaAgentSupervisor.removeDeliveredEventObserver(observer) }

        // Keep all twelve turns open across the pure-text sample. The mixed arm
        // matches run-arm.sh's tool and turn cadence under the same input rate.
        let ticks = profiling ? 400 : 100
        fixture.startStreaming(tickLimit: ticks)
        if checksPresentation {
            for id in fixture.agentTileIDs.prefix(4) {
                (fixture.canvas.tileView(for: id) as? ManagedAgentTileNSView)?.qaTranscriptSurface?.jumpToLatest()
            }
        }
        try await Task.sleep(for: .milliseconds(900))
        let warmCount = fixture.qaSidebarStreamProgress.byAgent.values.reduce(0) { $0 + $1.deltas }
        let warmTools = toolEvents
        let warmTurns = endedTurns
        let rowsBefore = ids.compactMap { inbox.drawnRowForQA(id: $0.rawValue) }
        guard warmCount > 0, warmCount < ticks * ids.count / 2,
              rowsBefore.count == ids.count, rowsBefore.allSatisfy({ $0.state == .working }),
              !inbox.visibleAgentIdsForQA.isEmpty else {
            throw Failure(description: "expected 12 working rows in the scoped list and a live provider source after warmup, got \(warmCount) emitted deltas, \(rowsBefore.map(\.state)) and \(inbox.visibleAgentIdsForQA.count) rows in the viewport")
        }
        // Four tiles are in the viewport. The budget also drives six mounted
        // offscreen and two dormant without any tile body.
        let tiles = fixture.agentTileIDs.compactMap { fixture.canvas.tileView(for: $0) as? ManagedAgentTileNSView }
        let visible = Array(tiles.prefix(4))
        let hidden = Array(tiles.dropFirst(4))
        let dormantTiles = fixture.agentTileIDs.suffix(dormantCount)
        guard visible.count == 4, hidden.count == 8 - dormantCount,
              fixture.canvas.qaTilesIntersectingViewport == 4,
              dormantTiles.allSatisfy({ fixture.canvas.tileView(for: $0) == nil }),
              !checksPresentation || hidden.allSatisfy({ $0.window != nil && !$0.isFarParked }) else {
            throw Failure(description: "expected four visible, \(8 - dormantCount) mounted offscreen, and \(dormantCount) dormant tiles")
        }
        func hiddenWork() -> (deltas: Int, statusTicks: Int) {
            (hidden.reduce(0) { $0 + $1.qaTailContentDeltasApplied },
             hidden.reduce(0) { $0 + $1.qaCompactStatusTickFireCount })
        }
        let hiddenBefore = hiddenWork()
        let visibleDeltasBefore = visible.reduce(0) { $0 + $1.qaTailContentDeltasApplied }
        let visibleTicksBefore = visible.reduce(0) { $0 + $1.qaCompactStatusTickFireCount }
        let elapsedBefore = visible.map(\.qaTailStatusText)
        let detailBefore = visible.reduce(0) { $0 + ($1.qaCanvasTranscript?.qaToolDetailFullRebuildCount ?? 0) }
        let preparationBefore = visible.reduce(0) { $0 + $1.qaStreamPresentationFrames }
        let tailWallBefore = ManagedAgentTileNSView.qaTailEventSeconds
        let statusWallBefore = ManagedAgentTileNSView.qaStatusRefreshSeconds
        let statusBefore = ManagedAgentTileNSView.qaChunkStatusRefreshes
        let tickMsBefore = ManagedAgentTileNSView.qaStatusTickSeconds * 1_000
        let start = Cost(app, inbox)
        if profiling {
            FileHandle.standardOutput.write(Data("sidebar streaming profile ready\n".utf8))
        }
        // Runners can come online on different ticks, and the supervisor may
        // merge provider chunks. Compare emitted bytes with observed content.
        func deliverySummary() -> String {
            let source = fixture.qaSidebarStreamProgress
            return ids.map { id in
                let emitted = source.byAgent[id]
                return "\(deliveredBytesByAgent[id, default: 0])/\(emitted?.bytes ?? 0) bytes (\(emitted?.deltas ?? 0) chunks)"
            }.joined(separator: ", ")
        }
        try await waitFor("the emitted assistant content to reach all 12 supervisor observers (\(deliverySummary()))",
                          timeout: profiling ? 28 : 8) {
            let source = fixture.qaSidebarStreamProgress
            return source.finished && ids.allSatisfy { id in
                guard let emitted = source.byAgent[id], emitted.deltas >= ticks - 10 else { return false }
                return deliveredBytesByAgent[id] == emitted.bytes
            }
        }
        // Include the last coalesced tool update in the mixed CPU sample.
        try await Task.sleep(for: .milliseconds(600))
        let end = Cost(app, inbox)
        let phase = mixed ? "mixed" : tools ? "tools and text" : "plain text"
        let emittedCount = fixture.qaSidebarStreamProgress.byAgent.values.reduce(0) { $0 + $1.deltas }
        end.report(since: start, phase: phase, deltas: emittedCount - warmCount)
        let hiddenAfter = hiddenWork()
        let hiddenDeltas = hiddenAfter.deltas - hiddenBefore.deltas
        let hiddenTicks = hiddenAfter.statusTicks - hiddenBefore.statusTicks
        let visibleDeltas = visible.reduce(0) { $0 + $1.qaTailContentDeltasApplied } - visibleDeltasBefore
        let visibleTicks = visible.reduce(0) { $0 + $1.qaCompactStatusTickFireCount } - visibleTicksBefore
        let fullToolRebuilds = visible.reduce(0) { $0 + ($1.qaCanvasTranscript?.qaToolDetailFullRebuildCount ?? 0) } - detailBefore
        let statusRefreshes = ManagedAgentTileNSView.qaChunkStatusRefreshes - statusBefore
        let visiblePreparations = visible.reduce(0) { $0 + $1.qaStreamPresentationFrames } - preparationBefore
        let sampleSeconds = Double(end.wall - start.wall) / 1e9
        let tailWallMsPerSecond = (ManagedAgentTileNSView.qaTailEventSeconds - tailWallBefore) * 1_000 / sampleSeconds
        let statusWallMsPerSecond = (ManagedAgentTileNSView.qaStatusRefreshSeconds - statusWallBefore) * 1_000 / sampleSeconds
        let tickMs = ManagedAgentTileNSView.qaStatusTickSeconds * 1_000 - tickMsBefore
        print(String(format: "streaming tile work: %d visible delta applications, %d offscreen delta applications, %d visible / %d offscreen status ticks, %d chunk status refreshes, %d full tool detail rebuilds, %.2f status tick wall ms",
                     visibleDeltas, hiddenDeltas, visibleTicks, hiddenTicks, statusRefreshes, fullToolRebuilds, tickMs))
        print(String(format: "streaming tile owner rates: %d visible preparations, %.2f tail delivery wall ms/s, %.2f full status refresh wall ms/s",
                     visiblePreparations, tailWallMsPerSecond, statusWallMsPerSecond))
        if tools {
            guard toolEvents > warmTools, mixed == (endedTurns > warmTurns) else {
                throw Failure(description: "\(phase) did not deliver its expected tool and turn events")
            }
            print("sidebar streaming \(phase) delivered \(toolEvents - warmTools) tool starts and \(endedTurns - warmTurns) turn ends")
            return
        }

        var budgetFailures: [String] = []
        if checksPresentation {
            if hiddenDeltas != 0 { budgetFailures.append("clipped, mounted tiles applied \(hiddenDeltas) deltas") }
            if hiddenTicks != 0 { budgetFailures.append("clipped tiles ran \(hiddenTicks) status ticks") }
            if statusRefreshes != 0 { budgetFailures.append("steady text refreshed the full status \(statusRefreshes) times") }
            if visibleDeltas == 0 || visibleTicks == 0 || elapsedBefore == visible.map(\.qaTailStatusText) {
                budgetFailures.append("visible transcript or live elapsed clock made no progress")
            }
            if dormantTiles.contains(where: { fixture.canvas.tileView(for: $0) != nil }) {
                budgetFailures.append("streaming mounted a dormant tile")
            }
        }
        guard end.builds == start.builds, end.copies == start.copies,
              end.displayBuilds == start.displayBuilds,
              rowsBefore.allSatisfy({ row in inbox.drawnRowForQA(id: row.id)?.matchesIgnoringLiveElapsed(row) == true }) else {
            throw Failure(description: "plain assistant deltas changed or rebuilt sidebar rows")
        }

        // A real completion must still get through the same runner, supervisor
        // and coalesced inbox path, while the other 11 rows remain untouched.
        let target = ids[0]
        let beforeCompletion = Cost(app, inbox)
        guard fixture.qaFinishSidebarStream(of: target) else {
            throw Failure(description: "fixture could not complete one provider turn")
        }
        try await waitFor("the completed agent to leave Working") {
            guard let row = inbox.drawnRowForQA(id: target.rawValue) else { return false }
            return row.state != .working
        }
        let afterCompletion = Cost(app, inbox)
        let built = afterCompletion.builds - beforeCompletion.builds
        let copied = afterCompletion.copies - beforeCompletion.copies
        print("sidebar streaming one turn completion: \(built) rows built, \(copied) rows copied")
        guard built == 1, copied <= 1,
              rowsBefore.filter({ $0.id != target.rawValue }).allSatisfy({ row in
                  inbox.drawnRowForQA(id: row.id)?.matchesIgnoringLiveElapsed(row) == true
              }) else {
            throw Failure(description: "one turn completion must update only its changed row")
        }

        if checksPresentation {
            guard let transcript = visible[1].qaCanvasTranscript else {
                throw Failure(description: "budget needs the production canvas transcript")
            }
            let streamTile = visible[1]
            let deltaAppsBefore = streamTile.qaTailContentDeltasApplied
            let prepBefore = streamTile.qaStreamPresentationFrames
            guard fixture.qaEmitSidebarDeltaBurst(of: ids[1]) else {
                throw Failure(description: "could not stream the presentation burst")
            }
            try await waitFor("the last of the burst to be laid out") {
                transcript.qaLaidOutText.contains("frame-witness-assistant-7")
            }
            let deltaApps = streamTile.qaTailContentDeltasApplied - deltaAppsBefore
            let preparations = streamTile.qaStreamPresentationFrames - prepBefore
            print("streaming tile frame budget: \(deltaApps) delivered deltas, \(preparations) presentation preparations")
            if deltaApps < 8 || preparations == 0 || preparations > min(4, deltaApps / 2) {
                budgetFailures.append("the visible burst prepared \(preparations) presentations for \(deltaApps) deltas")
            }

            let appliesBefore = transcript.qaVisualApplyCount
            let rebuildsBefore = transcript.qaToolDetailFullRebuildCount
            let detailAppliesBefore = transcript.qaToolDetailUpdatesApplied
            guard fixture.qaEmitSidebarStreamBurst(of: ids[1]) else {
                throw Failure(description: "could not stream the command output burst")
            }
            try await waitFor("the tool burst to reach the supervisor and the final prose to be laid out") {
                let commandWasDrawn = streamTile.qaDocumentForChecks.entries.contains { entry in
                    guard case let .providerItem(_, itemID?) = entry.provenance,
                          itemID.contains("-witness-") else { return false }
                    return entry.blocks.contains { block in
                        guard case .toolCall(let payload)? = streamTile.qaPresentedToolBlock(for: block.id)?.payload else { return false }
                        return payload.presentedToolNameText != nil
                    }
                }
                return deliveredBurstOutputs > 0 && commandWasDrawn && transcript.qaLaidOutText.contains("viewport-witness-last")
            }
            // Give the asynchronous detail store a chance to deliver its final
            // presentation changes after the assistant marker reaches the canvas.
            try await Task.sleep(for: .milliseconds(300))
            let applies = transcript.qaVisualApplyCount - appliesBefore
            let rebuilds = transcript.qaToolDetailFullRebuildCount - rebuildsBefore
            let detailApplies = transcript.qaToolDetailUpdatesApplied - detailAppliesBefore
            print("streaming tile burst: \(deliveredBurstOutputs) output deliveries, \(applies) document applies, \(detailApplies) detail batches, \(rebuilds) full detail rebuilds")
            if rebuilds != 0 { budgetFailures.append("command output triggered \(rebuilds) full transcript rebuilds") }
            if applies == 0 || detailApplies == 0 { budgetFailures.append("the tool burst did not update document and detail presentation") }

            transcript.scrollTranscript(toY: 0)
            try await Task.sleep(for: .milliseconds(80))
            if streamTile.qaCompactStatusTickScheduled { budgetFailures.append("a scrolled-out elapsed label kept its timer") }
            transcript.jumpToLatest()
            try await waitFor("the visible elapsed label to rearm its timer") { streamTile.qaCompactStatusTickScheduled }

            let returning = hidden[0]
            let returningID = ids[4]
            guard let source = fixture.qaSidebarStreamProgress.byAgent[returningID] else {
                throw Failure(description: "missing source for returning tile")
            }
            let marker = "motion-stream-\((source.deltas / 8) * 8 - 1)"
            let frame = returning.frame
            fixture.canvas.setViewport(CanvasViewport(x: frame.minX - 80, y: frame.minY - 80,
                                                       zoom: fixture.canvas.canvasState.viewport.zoom))
            try await waitFor("a returned tile to lay out its skipped text") {
                returning.qaCanvasTranscript?.qaLaidOutText.contains(marker) == true
            }
            print("streaming tile return: laid out \(marker) after reveal")
        }

        if checksPresentation {
            // Focus Mode reparents the tile into an overlay pane whose bounds start
            // at 0,0, so its frame is no longer in world coordinates. The agent the
            // person is looking at must keep streaming, not read as clipped.
            let focused = visible[2]
            let focusedID = ids[2]
            app.qaAttachWindowForOfflineCheck(fixture.window)
            app.qaOpenFocusMode(primaryTileId: fixture.agentTileIDs[2])
            guard focused.superview !== fixture.canvas.worldPlane, focused.window != nil,
                  let focusTranscript = focused.qaCanvasTranscript else {
                throw Failure(description: "Focus Mode did not reparent the streaming tile")
            }
            guard fixture.qaEmitSidebarDeltaBurst(of: focusedID) else {
                throw Failure(description: "could not stream into the Focus Mode tile")
            }
            do {
                try await waitFor("streamed text to render in Focus Mode", timeout: 4) {
                    focusTranscript.qaLaidOutText.contains("frame-witness-assistant-7")
                }
            } catch {
                budgetFailures.append("Focus Mode froze the focused agent: the burst never rendered")
            }
            print("streaming tile focus mode: the burst rendered live in the reparented tile")
        }

        guard budgetFailures.isEmpty else {
            throw Failure(description: budgetFailures.joined(separator: "; "))
        }
    }

    private static func waitFor(_ description: @autoclosure () -> String, timeout: TimeInterval = 8,
                                until ready: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !ready() {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw Failure(description: "timed out waiting for \(description())")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
