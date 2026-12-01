import ContinuumRevivedCore
import Foundation

/// `--live-check-guard-check`: every app flag that can spend subscription usage
/// refuses to run without its opt-in, and no ordinary check turns on the
/// real-CLI work an app launch does.
enum LiveCheckGuardChecks {
    struct Failure: Error { let message: String }

    static func run() throws {
        let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
        var failures = try LiveCheckGate.witness(executable: executable, legs: LiveCheckGate.appLegs)
        // No leg opt-in and no QA variable, whatever the runner has set.
        let environment = ProcessInfo.processInfo.environment.filter { key, _ in
            !LiveCheckGate.appLegs.contains { $0.variable == key }
                && !LiveCheckGate.isAutomatedRun(arguments: [], environment: [key: ""])
        }
        for flag in ["--previous-focus-navigation-check", "--claude-agent-live-check"]
        where LiveCheckGate.allowsLiveProviders(arguments: [executable, flag], environment: environment) {
            failures.append("\(flag) would start real model probes and session titles")
        }
        if !LiveCheckGate.allowsLiveProviders(arguments: [executable], environment: environment) {
            failures.append("an ordinary launch lost its model probes")
        }
        guard failures.isEmpty else { throw Failure(message: failures.joined(separator: "; ")) }
        print("MATRIX-NOTE: --live-check-guard-check passed: \(LiveCheckGate.appLegs.count) live legs refused without their opt-in, no agent CLI started.")
    }
}
