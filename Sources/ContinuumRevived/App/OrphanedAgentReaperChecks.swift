import ContinuumRevivedCore
import Darwin
import Foundation

/// A relaunch must stop the agent CLIs its own previous run left behind, and
/// nothing else. Real processes: each is started under a shell that exits at
/// once, so launchd adopts it exactly as it adopts a CLI after a crash.
enum OrphanedAgentReaperChecks {
    struct Failure: Error { let message: String }

    /// The fixture process is this binary itself: macOS hides the environment of a
    /// system binary such as `sleep`, and a managed CLI is never one.
    static let sleeperKey = "CONTINUUM_REAPER_FIXTURE_SLEEP"

    /// Called first in `main()`: a fixture process sleeps and exits.
    static func runAsSleeperIfAsked() {
        guard let value = ProcessInfo.processInfo.environment[sleeperKey], let seconds = UInt32(value) else { return }
        sleep(min(seconds, 120))
        Foundation.exit(0)
    }

    private static func start(environment: [String: String], orphaned: Bool) throws -> pid_t {
        let binary = Bundle.main.executablePath ?? CommandLine.arguments[0]
        var environment = environment
        environment[sleeperKey] = "60"
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = orphaned ? ["-c", "\"$0\" >/dev/null 2>&1 & echo $!", binary] : ["-c", "exec \"$0\"", binary]
        process.environment = environment
        if orphaned {
            process.standardOutput = pipe
            try process.run()
            process.waitUntilExit()
            let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            guard let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw Failure(message: "could not start a fixture orphan")
            }
            return pid
        }
        try process.run()
        return process.processIdentifier
    }

    static func run() throws {
        let mine = "dev.arrayapp.macos.reaper-check|/tmp/reaper-check-\(UUID().uuidString)"
        let other = mine + "-other-install"
        let marker = [PiAgentRunner.arrayHostedEnvironmentKey: "1"]
        let base = ["PATH": "/usr/bin:/bin"]
        func env(_ extra: [String: String]) -> [String: String] { base.merging(extra) { $1 } }
        var started: [pid_t] = []
        defer { for pid in started { kill(pid, SIGKILL) } }

        let leftover = try start(environment: env(marker.merging([AgentInstallIdentity.environmentKey: mine]) { $1 }), orphaned: true)
        let otherInstall = try start(environment: env(marker.merging([AgentInstallIdentity.environmentKey: other]) { $1 }), orphaned: true)
        let noTag = try start(environment: env(marker), orphaned: true)
        let noMarker = try start(environment: env([AgentInstallIdentity.environmentKey: mine]), orphaned: true)
        let liveChild = try start(environment: env(marker.merging([AgentInstallIdentity.environmentKey: mine]) { $1 }), orphaned: false)
        started = [leftover, otherInstall, noTag, noMarker, liveChild]
        // The shells have exec'd and launchd has adopted the orphans.
        Thread.sleep(forTimeInterval: 1)
        for pid in started where kill(pid, 0) != 0 { throw Failure(message: "fixture process \(pid) did not start") }

        let reaped = OrphanedAgentReaper.reap(install: mine, hostPid: getpid(), grace: 2)
        func alive(_ pid: pid_t) -> Bool {
            if pid == liveChild { var status: Int32 = 0; return waitpid(pid, &status, WNOHANG) == 0 }
            return kill(pid, 0) == 0
        }
        var failures: [String] = []
        if alive(leftover) { failures.append("this install's orphaned agent CLI was left running") }
        if !alive(otherInstall) { failures.append("another install's process was killed") }
        if !alive(noTag) { failures.append("a marker-only process with no install tag was killed") }
        if !alive(noMarker) { failures.append("a tagged process without the managed-agent marker was killed") }
        if !alive(liveChild) { failures.append("a live child of this app was killed") }
        print("METRIC orphan reaper reaped=\(reaped) leftoverAlive=\(alive(leftover)) otherInstallAlive=\(alive(otherInstall)) noTagAlive=\(alive(noTag)) noMarkerAlive=\(alive(noMarker)) liveChildAlive=\(alive(liveChild))")
        guard failures.isEmpty else { throw Failure(message: failures.joined(separator: "; ")) }
        print("MATRIX-NOTE: --orphan-reaper-check passed: this install's orphaned agent CLI was stopped; another install's, a tag-less, a marker-less and a live child process were left alone.")
    }
}
