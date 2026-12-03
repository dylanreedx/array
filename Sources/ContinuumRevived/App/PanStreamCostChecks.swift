import AppKit
import ContinuumRevivedCore
import Darwin
import Foundation

/// `--pan-stream-cost-check`: what a pan costs while twelve agents stream. The
/// motion probe's real scene in an off-screen window, panned by the production
/// scroll responder, one input per yield so deliveries and display cycles land
/// between steps. Main-thread CPU is reported per pan step.
@MainActor
enum PanStreamCostChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    private static func spin(_ seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    private static func mainThreadCPUSeconds() -> Double {
        var value = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &value)
        return Double(value.tv_sec) + Double(value.tv_nsec) / 1e9
    }

    static func run() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let rootPath = env["CONTINUUM_PROJECT_ROOT"], let supportPath = env["CONTINUUM_APP_SUPPORT"] else {
            throw Failure(description: "requires isolated CONTINUUM_PROJECT_ROOT and CONTINUUM_APP_SUPPORT")
        }
        let seconds = Double(env["PAN_COST_SECONDS"] ?? "") ?? 6
        let streams = env["PAN_COST_STREAM"] != "0"
        let pans = env["PAN_COST_PAN"] != "0"
        FrameGovernor.shared.qaReset()
        let fixture = try CanvasMotionWorkload(root: URL(fileURLWithPath: rootPath),
            support: URL(fileURLWithPath: supportPath), markdownCount: 6, agentCount: 12, offscreen: true)
        defer { fixture.close() }
        let canvas = fixture.canvas
        FrameGovernor.shared.adopt(canvas: canvas)
        await spin(4)
        fixture.prepareStreaming()
        await spin(1)
        if streams { fixture.startStreaming(delay: 0, tickLimit: Int((seconds + 4) * 20)) }
        await spin(2)

        print("[pan-stream-cost] motion starts pid=\(getpid())"); fflush(stdout)
        let origin = canvas.viewport
        let cpu = mainThreadCPUSeconds()
        let started = ProcessInfo.processInfo.systemUptime
        let ticks = fixture.qaSourceTicks
        let applied = ManagedAgentTileNSView.qaTailEventsApplied
        let ingests = fixture.qaSupervisorIngestCount
        var steps = 0, moving = 0, travelled = 0.0, previous = 0.0
        let omega = 2 * Double.pi / 3
        // Paced by wall clock so streaming work is shared among the same number
        // of steps in both arms of a comparison.
        while true {
            let t = ProcessInfo.processInfo.systemUptime - started
            if t >= seconds { break }
            if pans {
                let x = 100 * sin(omega * t)
                fixture.postPan(dx: x - previous, dy: (x - previous) * 0.6)
                travelled += abs(x - previous)
                previous = x
                if canvas.isCameraInMotion { moving += 1 }
            }
            steps += 1
            await spin(1.0 / 60)
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        let spent = mainThreadCPUSeconds() - cpu
        let tickCount = fixture.qaSourceTicks - ticks
        print(String(format: "[pan-stream-cost] stream=%d pan=%d: %.1f s, %d steps (%d in motion), main thread %.0f ms CPU = %.1f ms per second, %.2f ms per step; source ticks %d, tile events %d, supervisor ingests %d",
                     streams ? 1 : 0, pans ? 1 : 0, elapsed, steps, moving, spent * 1_000, spent * 1_000 / elapsed,
                     spent * 1_000 / Double(max(1, steps)), tickCount,
                     ManagedAgentTileNSView.qaTailEventsApplied - applied, fixture.qaSupervisorIngestCount - ingests))
        if pans, moving < steps / 2 || travelled < 100 {
            throw Failure(description: "positive control: the pan did not drive the camera (\(moving)/\(steps), start \(origin), end \(canvas.viewport))")
        }
        if streams, tickCount == 0 { throw Failure(description: "positive control: nothing streamed") }
    }
}
