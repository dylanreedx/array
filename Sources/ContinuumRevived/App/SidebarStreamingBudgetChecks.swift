import AppKit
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
        let fixture = try CanvasMotionWorkload(root: URL(fileURLWithPath: root), support: URL(fileURLWithPath: support),
                                              markdownCount: 0, agentCount: 12, offscreen: true)
        defer { fixture.close() }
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
        let observer = app.qaAgentSupervisor.addDeliveredEventObserver { id, event in
            switch event {
            case .contentDelta(_, _, .assistant, let delta): deliveredBytesByAgent[id, default: 0] += delta.utf8.count
            case .itemStarted: toolEvents += 1
            case .turnCompleted: endedTurns += 1
            default: break
            }
        }
        defer { app.qaAgentSupervisor.removeDeliveredEventObserver(observer) }

        // Keep all twelve turns open across the pure-text sample. The mixed arm
        // matches run-arm.sh's tool and turn cadence under the same input rate.
        let ticks = 100
        fixture.startStreaming(tickLimit: ticks)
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
        let start = Cost(app, inbox)
        // Runners can come online on different ticks, and the supervisor may
        // merge provider chunks. Compare emitted bytes with observed content.
        func deliverySummary() -> String {
            let source = fixture.qaSidebarStreamProgress
            return ids.map { id in
                let emitted = source.byAgent[id]
                return "\(deliveredBytesByAgent[id, default: 0])/\(emitted?.bytes ?? 0) bytes (\(emitted?.deltas ?? 0) chunks)"
            }.joined(separator: ", ")
        }
        try await waitFor("the emitted assistant content to reach all 12 supervisor observers (\(deliverySummary()))") {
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
        if tools {
            guard toolEvents > warmTools, mixed == (endedTurns > warmTurns) else {
                throw Failure(description: "\(phase) did not deliver its expected tool and turn events")
            }
            print("sidebar streaming \(phase) delivered \(toolEvents - warmTools) tool starts and \(endedTurns - warmTurns) turn ends")
            return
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
    }

    private static func waitFor(_ description: @autoclosure () -> String, until ready: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        while !ready() {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw Failure(description: "timed out waiting for \(description())")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
