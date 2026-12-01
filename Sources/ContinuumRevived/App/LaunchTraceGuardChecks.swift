import AppKit
import ContinuumRevivedCore
import Foundation

/// A traced launch measures a copy: it must never run on a store it did not
/// create, and a stalled main thread must still leave a trace.
@MainActor
enum LaunchTraceGuardChecks {
    struct Failure: Error { let message: String }
    private static func expect(_ value: Bool, _ message: String) throws { if !value { throw Failure(message: message) } }

    static func run() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("launch-trace-guard-\(UUID())")
        defer { try? fm.removeItem(at: root) }
        let live = root.appendingPathComponent("live-support").path
        let support = root.appendingPathComponent("fixture/support")
        let project = root.appendingPathComponent("fixture/D/project")
        let elsewhere = root.appendingPathComponent("elsewhere/project")
        for url in [support, project, elsewhere] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        func refusal(_ environment: [String: String]) -> String? {
            LaunchTimeline.traceRefusal(environment: environment, liveSupportPath: live)
        }
        let trace = [LaunchTimeline.traceEnvironmentKey: root.appendingPathComponent("trace.json").path]
        func env(support: String?, project: String?) -> [String: String] {
            var e = trace
            if let support { e["CONTINUUM_APP_SUPPORT"] = support }
            if let project { e["CONTINUUM_PROJECT_ROOT"] = project }
            return e
        }
        try expect(refusal([:]) == nil, "an untraced launch must never be refused")
        try expect(refusal(env(support: nil, project: project.path)) != nil, "a traced launch on the live store (no CONTINUUM_APP_SUPPORT) must be refused")
        try expect(refusal(env(support: live, project: project.path)) != nil, "a traced launch on the live app-support directory must be refused")
        try expect(refusal(env(support: support.path, project: project.path)) != nil, "a support directory that is not a marked fixture must be refused")
        try Data().write(to: support.appendingPathComponent(LaunchTimeline.fixtureMarkerName))
        try expect(refusal(env(support: support.path, project: nil)) != nil, "a traced launch with no project root must be refused")
        try expect(refusal(env(support: support.path, project: elsewhere.path)) != nil, "a project root outside the fixture must be refused")
        try expect(refusal(env(support: support.path, project: project.path)) == nil, "a marked fixture with its own project root must be allowed")

        // A stalled main thread still leaves a trace: the probe's wait has a deadline.
        let output = root.appendingPathComponent("stalled-trace.json")
        let timeline = LaunchTimeline()
        timeline.outputPathForQA = output.path
        timeline.startProbe(giveUp: 400)
        // The main thread sleeps right through the deadline; the answer is taken
        // before it returns to the run loop, so no reply can have arrived.
        Thread.sleep(forTimeInterval: 1.6)
        try expect(fm.fileExists(atPath: output.path), "a main thread stalled past the deadline left no trace")
        print("MATRIX-NOTE: --launch-trace-guard-check passed: a traced launch is refused off a marked fixture, and a stalled main thread still writes its trace.")
    }
}
