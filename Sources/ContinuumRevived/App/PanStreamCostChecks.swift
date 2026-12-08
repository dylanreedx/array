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

    private static func processCPUSeconds() -> (user: Double, sys: Double) {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let u = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
        let s = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
        return (u, s)
    }

    private static func physicalFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024 * 1024)
    }

    /// A source tick is only an attempted send. Require a conservative fraction
    /// of the configured cadence at both consumers as well: the runner can
    /// coalesce deltas and off-screen tiles can defer work during a gesture.
    /// At most four streaming tiles are assumed to be visible; supervisor
    /// ingests should reflect the full configured set of streaming agents.
    static func requireStreamingDelivery(seconds: Double, deltaMs: Int, streamingAgents: Int, ticks: Int,
                                         tileEvents: Int, ingests: Int) throws {
        let expectedTicks = max(1, seconds * 1_000 / Double(deltaMs))
        let minTicks = max(1, Int((expectedTicks * 0.25).rounded(.down)))
        let agents = max(1, streamingAgents)
        let minTileEvents = max(1, Int((expectedTicks * 0.10 * Double(min(4, agents))).rounded(.down)))
        let minIngests = max(1, Int((expectedTicks * 0.10 * Double(agents)).rounded(.down)))
        guard ticks >= minTicks, tileEvents >= minTileEvents, ingests >= minIngests else {
            throw Failure(description: "positive control: insufficient streaming delivery for \(seconds)s at \(deltaMs)ms cadence with \(streamingAgents) streaming agents: source ticks \(ticks) (minimum \(minTicks)), tile events \(tileEvents) (minimum \(minTileEvents)), supervisor ingests \(ingests) (minimum \(minIngests))")
        }
    }

    static func run() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let rootPath = env["CONTINUUM_PROJECT_ROOT"], let supportPath = env["CONTINUUM_APP_SUPPORT"] else {
            throw Failure(description: "requires isolated CONTINUUM_PROJECT_ROOT and CONTINUUM_APP_SUPPORT")
        }
        let seconds = Double(env["PAN_COST_SECONDS"] ?? "") ?? 6
        let deltaMs = max(5, Int(env["CANVAS_MOTION_DELTA_MS"] ?? "") ?? 50)
        let streams = env["PAN_COST_STREAM"] != "0"
        let zooms = env["PAN_COST_ZOOM"] == "1"
        let pans = zooms ? (env["PAN_COST_PAN"] == "1") : (env["PAN_COST_PAN"] != "0")
        let report = env["PAN_COST_REPORT"] == "1"
        let machineStats = zooms || env["PAN_COST_MACHINE_STATS"] == "1"
        let agentCount = max(1, Int(env["PAN_COST_AGENTS"] ?? "") ?? 12)
        let markdownCount = max(0, Int(env["PAN_COST_MARKDOWN"] ?? "") ?? 6)
        let stepHz = Double(env["PAN_COST_HZ"] ?? "") ?? (zooms ? 120.0 : 60.0)
        FrameGovernor.shared.qaReset()
        if report { CanvasZoomStepCostChecks.installHooks() }
        let fixture = try CanvasMotionWorkload(root: URL(fileURLWithPath: rootPath),
            support: URL(fileURLWithPath: supportPath), markdownCount: markdownCount, agentCount: agentCount, offscreen: true)
        defer { fixture.close() }
        let canvas = fixture.canvas
        FrameGovernor.shared.adopt(canvas: canvas)
        await spin(4)
        fixture.prepareStreaming()
        await spin(1)
        if streams { fixture.startStreaming(delay: 0, tickLimit: Int((seconds + 4) * 1_000 / Double(deltaMs))) }
        await spin(2)

        print("[pan-stream-cost] motion starts pid=\(getpid())"); fflush(stdout)
        let origin = canvas.viewport
        let startApplies = canvas.qaViewportApplyCount
        let cpu = mainThreadCPUSeconds()
        let procStart = processCPUSeconds()
        let started = ProcessInfo.processInfo.systemUptime
        let ticks = fixture.qaSourceTicks
        let applied = ManagedAgentTileNSView.qaTailEventsApplied
        let ingests = fixture.qaSupervisorIngestCount
        var beats: [Double] = []
        var heartbeat: DispatchSourceTimer?
        let slot = 1.0 / 120.0
        if machineStats {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now(), repeating: slot, leeway: .microseconds(100))
            timer.setEventHandler {
                MainActor.assumeIsolated { beats.append(ProcessInfo.processInfo.systemUptime) }
            }
            timer.resume()
            heartbeat = timer
        }
        if report {
            CanvasZoomStepCostChecks.reset()
            CanvasZoomStepCostChecks.counting = true
        }
        var steps = 0, moving = 0, travelled = 0.0, previous = 0.0
        var zoomTravelled = 0.0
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
            if zooms {
                let factor = (steps / 16) % 2 == 0 ? 1.015 : (1.0 / 1.015)
                fixture.postMagnify(delta: factor - 1)
                zoomTravelled += abs(log(factor))
                if canvas.isCameraInMotion { moving += 1 }
            }
            steps += 1
            await spin(1.0 / stepHz)
        }
        if report { CanvasZoomStepCostChecks.counting = false }
        heartbeat?.cancel()
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        let spent = mainThreadCPUSeconds() - cpu
        let procEnd = processCPUSeconds()
        let cameraStates = canvas.qaViewportApplyCount - startApplies
        let tickCount = fixture.qaSourceTicks - ticks
        let tileEvents = ManagedAgentTileNSView.qaTailEventsApplied - applied
        let supervisorIngests = fixture.qaSupervisorIngestCount - ingests
        print(String(format: "[pan-stream-cost] stream=%d pan=%d zoom=%d: %.1f s, %d posts (%d states, %d in motion), main thread %.0f ms CPU = %.1f ms per second, %.2f ms per post; source ticks %d, tile events %d, supervisor ingests %d",
                     streams ? 1 : 0, pans ? 1 : 0, zooms ? 1 : 0, elapsed, steps, cameraStates, moving, spent * 1_000, spent * 1_000 / elapsed,
                     spent * 1_000 / Double(max(1, steps)), tickCount,
                     tileEvents, supervisorIngests))
        if machineStats {
            let totalProcMs = ((procEnd.user - procStart.user) + (procEnd.sys - procStart.sys)) * 1_000
            let userMs = (procEnd.user - procStart.user) * 1_000
            let sysMs = (procEnd.sys - procStart.sys) * 1_000
            var missed = 0
            var worstGapMs = 0.0
            for (a, b) in zip(beats, beats.dropFirst()) {
                let gap = b - a
                worstGapMs = max(worstGapMs, gap * 1_000)
                let slots = Int((gap / slot).rounded())
                if slots > 1 { missed += slots - 1 }
            }
            let totalSlots = beats.count + missed
            let missedPct = totalSlots > 0 ? 100.0 * Double(missed) / Double(totalSlots) : 0
            print(String(format: "[machine-stats] totalCPU=%.0fms (%.1fms/s: user=%.0fms sys=%.0fms) physFootprint=%.1fMB cameraStates/s=%.1f ms/state=%.2f pacing120Hz: beats=%d missed=%d (%.1f%%) worstGap=%.1fms",
                         totalProcMs, totalProcMs / elapsed, userMs, sysMs, physicalFootprintMB(),
                         Double(cameraStates) / elapsed, (spent * 1_000) / Double(max(1, cameraStates)),
                         beats.count, missed, missedPct, worstGapMs))
        }
        if report {
            let denom = Double(max(1, cameraStates))
            let totalDisplays = CanvasZoomStepCostChecks.displays.values.reduce(0, +)
            let totalLayouts = CanvasZoomStepCostChecks.layouts.values.reduce(0, +)
            let totalTiles = CanvasZoomStepCostChecks.tiles.values.reduce(0, +)
            print(String(format: "[motion-hooks] states=%d displays/state=%.1f layouts/state=%.1f scrollTiles/state=%.1f clipSize/state=%.1f clipOrigin/state=%.1f",
                         cameraStates, Double(totalDisplays) / denom, Double(totalLayouts) / denom,
                         Double(totalTiles) / denom, Double(CanvasZoomStepCostChecks.clipSizeWrites) / denom,
                         Double(CanvasZoomStepCostChecks.clipOriginWrites) / denom))
            for (label, table) in [("display", CanvasZoomStepCostChecks.displays), ("layout", CanvasZoomStepCostChecks.layouts), ("tile", CanvasZoomStepCostChecks.tiles)] {
                for (k, v) in table.sorted(by: { $0.value > $1.value }).prefix(20) {
                    print(String(format: "  %@ %8.2f/state  %@", label, Double(v) / denom, k))
                }
            }
        }
        if pans, moving < steps / 2 || travelled < 100 {
            throw Failure(description: "positive control: the pan did not drive the camera (\(moving)/\(steps), start \(origin), end \(canvas.viewport))")
        }
        if zooms, cameraStates < 10 || zoomTravelled < 0.2 {
            throw Failure(description: "positive control: the zoom did not drive the camera (states \(cameraStates), zoomTravelled \(zoomTravelled))")
        }
        if streams {
            try requireStreamingDelivery(seconds: seconds, deltaMs: deltaMs,
                                         streamingAgents: fixture.streamingAgentCount, ticks: tickCount,
                                         tileEvents: tileEvents, ingests: supervisorIngests)
        }
    }
}
