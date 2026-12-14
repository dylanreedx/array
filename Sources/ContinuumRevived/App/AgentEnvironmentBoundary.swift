import Darwin
import Foundation
import ContinuumRevivedCore

/// An Array an agent launched (`scripts/dev-app.sh` from a managed agent's
/// shell) is not that agent's work, and neither is anything it starts.
///
/// `open` hands the app the whole environment of the shell that ran it, the
/// agent's owner tag included. The app's own children then carried the tag.
/// Most stayed under the app and read as the app's, but a tmux server
/// daemonizes: it re-parents to launchd with only its environment left to say
/// whose it is, so it read as the agent's background job, and when the preview
/// app quit, the agent was woken for `tmux new-session -t array-proj-…`.
/// Array drops these variables from its own environment at launch.
/// The managed-agent marker stays: it guards crash witnesses, not ownership.
enum AgentEnvironmentBoundary {
    static let inheritedOwnershipKeys = [
        AgentProcessAttribution.ownerEnvironmentKey,
        AgentProcessAttribution.faceEnvironmentKey,
        AgentInstallIdentity.environmentKey,
    ]

    /// QA only: `CONTINUUM_QA_KEEP_AGENT_ENVIRONMENT=1` is the 0.7.73 behaviour,
    /// so `--agent-idle-waker-open-app-check` shows RED and GREEN on one binary.
    /// A process-tracking stand-in is this binary playing an agent's CLI, and
    /// keeps the tag as a real one would.
    static func dropInheritedOwnership() {
        guard ProcessInfo.processInfo.environment["CONTINUUM_QA_KEEP_AGENT_ENVIRONMENT"] != "1",
              !CommandLine.arguments.contains(ProcessTrackingQAHelper.flag) else { return }
        for key in inheritedOwnershipKeys { unsetenv(key) }
    }

    static let daemonProbeFlag = "--agent-launched-daemon-probe"

    /// The witness's stand-in for the app starting a tmux server: one process
    /// that outlives its shell and is adopted by launchd. Writes its pid and exits.
    static func runDaemonProbeIfAsked() {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: daemonProbeFlag), arguments.indices.contains(index + 1) else { return }
        // The daemon is this binary sleeping, not /bin/sleep: macOS hides a
        // platform binary's environment, and tmux (Homebrew's) is not one.
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", #""$0" </dev/null >/dev/null 2>&1 & printf %s $! > "$1""#,
                           Bundle.main.executablePath ?? arguments[0], arguments[index + 1]]
        shell.environment = ProcessInfo.processInfo.environment
            .merging([OrphanedAgentReaperChecks.sleeperKey: "120"]) { _, new in new }
        do {
            try shell.run()
            shell.waitUntilExit()
            Foundation.exit(shell.terminationStatus)
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            Foundation.exit(1)
        }
    }
}
