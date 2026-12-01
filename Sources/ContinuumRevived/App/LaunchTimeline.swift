import ContinuumRevivedCore
import Darwin
import Foundation
import os

/// Where a launch's time goes, from process start to a main thread that answers.
///
/// Every stage is a mark in milliseconds since the process started. After
/// `applicationDidFinishLaunching` returns, a background probe asks the main
/// thread for a reply every 25 ms: the first reply is the first moment input
/// can be handled, and "settled" is the start of the first two seconds in which
/// every reply came back quickly. One `continuum.boot` / `launch` line carries
/// the result; `ARRAY_LAUNCH_TRACE=<file>` also writes it as JSON.
final class LaunchTimeline: @unchecked Sendable {
    static let shared = LaunchTimeline()

    static let traceEnvironmentKey = "ARRAY_LAUNCH_TRACE"
    static var tracePath: String? { ProcessInfo.processInfo.environment[traceEnvironmentKey] }
    /// A copy of a store carries this file; `make-fixture` and the launch script write it.
    static let fixtureMarkerName = ".array-launch-fixture"
    /// A check points the trace somewhere of its own.
    var outputPathForQA: String?

    /// Why a traced launch may not run, or nil. It swaps in inert runners but keeps
    /// the stores it was given, so it may only run on a store a fixture made: the
    /// app-support directory is not the live one and holds the fixture marker, and
    /// the project root lies beside it. `CONTINUUM_LEGACY_TRACE_GUARD=1` turns the
    /// guard off for the RED arm.
    static func traceRefusal(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        liveSupportPath: String = RegistryStore.defaultApplicationSupportDirectory().standardizedFileURL.path
    ) -> String? {
        guard environment[traceEnvironmentKey] != nil else { return nil }
        if ProcessInfo.processInfo.environment["CONTINUUM_LEGACY_TRACE_GUARD"] == "1" { return nil }
        guard let support = environment["CONTINUUM_APP_SUPPORT"], !support.isEmpty else {
            return "CONTINUUM_APP_SUPPORT is not set, so this would trace on the live store"
        }
        let supportURL = URL(fileURLWithPath: support).standardizedFileURL
        guard supportURL.path != liveSupportPath else { return "CONTINUUM_APP_SUPPORT is the live app-support directory" }
        guard FileManager.default.fileExists(atPath: supportURL.appendingPathComponent(fixtureMarkerName).path) else {
            return "\(supportURL.path) is not a launch fixture (no \(fixtureMarkerName))"
        }
        guard let project = environment["CONTINUUM_PROJECT_ROOT"], !project.isEmpty else {
            return "CONTINUUM_PROJECT_ROOT is not set"
        }
        let fixtureRoot = supportURL.deletingLastPathComponent().path + "/"
        guard URL(fileURLWithPath: project).standardizedFileURL.path.hasPrefix(fixtureRoot) else {
            return "the project root is outside the fixture"
        }
        return nil
    }

    /// The runner a launch builds: the real one, or an inert one when traced.
    static func runner(for launch: AgentRunnerLaunch) -> AgentRunning {
        if tracePath == nil { return AgentSupervisor.productionRunner(for: launch) }
        return LaunchTraceRunner()
    }

    /// A traced launch never resolves a titler CLI; otherwise the supervisor's default.
    static var nameTitlerCommand: (@Sendable (AgentHarness) -> PiAgentRunner.ResolvedCommand?)? {
        guard tracePath != nil else { return nil }
        let none: @Sendable (AgentHarness) -> PiAgentRunner.ResolvedCommand? = { _ in nil }
        return none
    }

    private let lock = NSLock()
    private var marks: [(stage: String, ms: Double)] = []
    private var probing = false
    private let logger = Logger(subsystem: "continuum.boot", category: "launch")

    private let processStart: Double = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return Date().timeIntervalSince1970 }
        let started = info.kp_proc.p_starttime
        return Double(started.tv_sec) + Double(started.tv_usec) / 1_000_000
    }()

    private func now() -> Double { (Date().timeIntervalSince1970 - processStart) * 1000 }

    func mark(_ stage: String) {
        let ms = now()
        lock.withLock { marks.append((stage, ms)) }
    }

    /// Starts the responsiveness probe once; later calls do nothing.
    func startProbe(calmWindow: Double = 2_000, slowReply: Double = 100, giveUp: Double = 180_000) {
        guard lock.withLock({ if probing { return false }; probing = true; return true }) else { return }
        Thread.detachNewThread { [self] in
            var firstReply: Double?
            var calmSince: Double?
            var blocked = 0.0
            var worst = 0.0
            while now() < giveUp {
                let asked = now()
                let reply = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { reply.signal() }
                // A main thread that never answers still ends the probe, with a trace.
                let remaining = max(1, giveUp - now())
                let timedOut = Self.legacyUntimedWait
                    ? { reply.wait(); return false }()
                    : reply.wait(timeout: .now() + .milliseconds(Int(remaining))) == .timedOut
                let answered = now()
                if timedOut {
                    worst = max(worst, answered - asked)
                    blocked += answered - asked
                    break
                }
                let latency = answered - asked
                if firstReply == nil {
                    firstReply = answered
                    mark("firstMainReply")
                }
                worst = max(worst, latency)
                if latency > slowReply {
                    blocked += latency
                    calmSince = nil
                } else if calmSince == nil {
                    calmSince = asked
                }
                if let calmSince, answered - calmSince >= calmWindow {
                    finish(settled: calmSince, blocked: blocked, worst: worst)
                    return
                }
                Thread.sleep(forTimeInterval: 0.025)
            }
            finish(settled: nil, blocked: blocked, worst: worst)
        }
    }

    /// `CONTINUUM_LEGACY_PROBE_WAIT=1`: the old wait with no deadline (the RED arm).
    private static var legacyUntimedWait: Bool { ProcessInfo.processInfo.environment["CONTINUUM_LEGACY_PROBE_WAIT"] == "1" }

    private func finish(settled: Double?, blocked: Double, worst: Double) {
        if let settled { lock.withLock { marks.append(("settled", settled)) } }
        let all = lock.withLock { marks }
        let stages = all.map { "\($0.stage) \(Int($0.ms))" }.joined(separator: " | ")
        logger.log("launch: \(stages, privacy: .public) | blocked after launch \(Int(blocked)) ms, worst reply \(Int(worst)) ms")
        guard let path = outputPathForQA ?? Self.tracePath else { return }
        let payload: [String: Any] = [
            "marks": all.map { ["stage": $0.stage, "ms": $0.ms] },
            "blockedAfterLaunchMs": blocked,
            "worstReplyMs": worst,
            "settled": settled != nil,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

/// The runner of a traced launch: accepts the turn and does nothing.
final class LaunchTraceRunner: AgentRunning, @unchecked Sendable {
    var commandCapabilities: AgentSessionCommandCapabilities {
        .init(interpretsLeadingSlash: false, canDelegateCommands: false)
    }
    func run(prompt: AgentPrompt, onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) throws {
        fputs("LaunchTrace: a turn was refused\n", stderr)
    }
    func stop() {}
    func observeSpawnRequests(_ handler: @escaping @Sendable (SpawnRequest) -> Void) {}
    func observeRuntimeObservations(_ handler: @escaping @Sendable (AgentRuntimeObservation) -> Void) {}
}
