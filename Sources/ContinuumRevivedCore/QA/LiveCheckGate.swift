import Foundation

/// Every check flag that runs a real `claude`, `codex`, `gemini` or `pi` and so can spend
/// subscription usage. A binary refuses such a flag unless that leg's own opt-in
/// variable is set: a gate that lived only in `run-matrix.sh` did nothing for a
/// direct call, and one cost millions of tokens that way.
///
/// A NEW live check adds its flag here, in the same change.
public enum LiveCheckGate {
    public struct Leg: Sendable {
        public let flag: String
        public let variable: String
        /// The variable is the opt-in when it equals "1"; `anyValue` legs take a path.
        public var anyValue = false
    }

    public static let appLegs: [Leg] = [
        Leg(flag: "--agent-context-live-compaction-check", variable: "CONTINUUM_CHECK_CONTEXT_LIVE_COMPACTION"),
        Leg(flag: "--managed-mode-live-check", variable: "ARRAY_MANAGED_LIVE"),
        Leg(flag: "--workspace-api-live-delegation-check", variable: "ARRAY_DELEGATION_LIVE"),
        Leg(flag: "--workspace-api-device-browser-live-check", variable: "ARRAY_DEVICE_BROWSER_LIVE"),
        Leg(flag: "--claude-agent-live-check", variable: "CONTINUUM_CHECK_CLAUDE_AGENT_LIVE"),
        Leg(flag: "--codex-agent-live-check", variable: "CONTINUUM_CHECK_CODEX_AGENT_LIVE"),
        Leg(flag: "--managed-agent-live-check", variable: "CONTINUUM_CHECK_MANAGED_AGENT_LIVE"),
        Leg(flag: "--agent-location-live-check", variable: "CONTINUUM_CHECK_AGENT_LOCATION_LIVE"),
        Leg(flag: "--replay-live-run", variable: "REPLAY_LIVE_CLAUDE", anyValue: true),
        Leg(flag: "--seed-stress-workspace-check", variable: "CONTINUUM_CHECK_SEED_STRESS_LIVE"),
    ]

    public static let coreChecksLegs: [Leg] = [
        Leg(flag: "--context-meter-live-check", variable: "CONTINUUM_CHECK_CONTEXT_METER_LIVE"),
        Leg(flag: "--managed-duckherd-live-check", variable: "CONTINUUM_CHECK_MANAGED_DUCKHERD_LIVE"),
        Leg(flag: "--gemini-agent-live-check", variable: "CONTINUUM_CHECK_GEMINI_AGENT_LIVE"),
    ]

    /// With this set a binary that passed the gate exits at once, so the witness
    /// can prove a flag was NOT refused without ever running the live leg.
    public static let dryRunVariable = "CONTINUUM_LIVE_GATE_DRY_RUN"

    private static func optedIn(_ leg: Leg, _ environment: [String: String]) -> Bool {
        leg.anyValue ? !(environment[leg.variable] ?? "").isEmpty : environment[leg.variable] == "1"
    }

    /// Why this invocation must not run, or nil.
    public static func refusal(arguments: [String], legs: [Leg],
                               environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if environment["CONTINUUM_LEGACY_LIVE_GATE"] == "1" { return nil }
        guard let leg = legs.first(where: { arguments.contains($0.flag) && !optedIn($0, environment) }) else { return nil }
        let value = leg.anyValue ? "<path>" : "1"
        return "\(leg.flag) runs a real agent CLI and spends subscription usage; set \(leg.variable)=\(value) to allow it."
    }

    /// A check, a probe, or a run set up through a QA variable.
    /// `CONTINUUM_APP_SUPPORT` and `CONTINUUM_PROJECT_ROOT` are not QA variables
    /// here: the preview app runs on both.
    public static func isAutomatedRun(arguments: [String],
                                      environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        arguments.contains { $0.hasPrefix("--") && ($0.hasSuffix("-check") || $0.hasSuffix("-probe")) }
            || environment.keys.contains {
                $0.hasPrefix("CONTINUUM_QA_") || $0 == "CONTINUUM_SMOKE_TEST" || $0 == "CONTINUUM_COMPONENT_SNAPSHOT"
            }
    }

    /// Whether an app launch may start real-CLI work: the login shell, model and
    /// hook probes, session titles, account usage, auth probes and the pi
    /// extension install. An automated run may only when it is an opted-in live leg.
    public static func allowsLiveProviders(arguments: [String],
                                           environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        if environment["CONTINUUM_LEGACY_LIVE_GATE"] == "1" { return true }
        guard isAutomatedRun(arguments: arguments, environment: environment) else { return true }
        return appLegs.contains { arguments.contains($0.flag) && optedIn($0, environment) }
    }

    /// Runs first in each binary: exits 2 on a refused flag.
    public static func enforce(legs: [Leg]) {
        let environment = ProcessInfo.processInfo.environment
        if let refusal = refusal(arguments: CommandLine.arguments, legs: legs, environment: environment) {
            fputs("REFUSED: \(refusal)\n", stderr)
            Foundation.exit(2)
        }
        if environment[dryRunVariable] == "1", legs.contains(where: { CommandLine.arguments.contains($0.flag) }) {
            print("live gate: would run")
            Foundation.exit(0)
        }
    }

    #if os(macOS)
    /// The witness both binaries share. Each leg is started without its opt-in and
    /// with stand-in `claude`, `codex`, `gemini` and `pi` first on PATH that record being
    /// run; it must exit 2 quickly, name its variable and start none of them. With
    /// the opt-in it must pass the gate. Every child is a dry run, so no live leg
    /// can run even if the gate is broken.
    public static func witness(executable: String, legs: [Leg]) throws -> [String] {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("live-gate-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let started = root.appendingPathComponent("started")
        for name in ["claude", "codex", "gemini", "pi"] {
            let url = root.appendingPathComponent(name)
            try "#!/bin/sh\necho \(name) >> '\(started.path)'\n".write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        var base = ProcessInfo.processInfo.environment
        for leg in legs { base[leg.variable] = nil }
        base["PATH"] = root.path + ":/usr/bin:/bin"
        base[dryRunVariable] = "1"

        func run(_ flag: String, _ environment: [String: String]) throws -> (status: Int32?, stderr: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = [flag]
            process.environment = environment
            let errors = root.appendingPathComponent("stderr")
            fm.createFile(atPath: errors.path, contents: nil)
            process.standardError = try FileHandle(forWritingTo: errors)
            process.standardOutput = FileHandle.nullDevice
            let done = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in done.signal() }
            try process.run()
            guard done.wait(timeout: .now() + 20) == .success else {
                process.terminate()
                return (nil, "")
            }
            return (process.terminationStatus, (try? String(contentsOf: errors, encoding: .utf8)) ?? "")
        }

        var failures: [String] = []
        for leg in legs {
            let refused = try run(leg.flag, base)
            if refused.status != 2 || !refused.stderr.contains(leg.variable) {
                failures.append("\(leg.flag) without \(leg.variable) was not refused (status \(refused.status.map(String.init) ?? "timeout"))")
            }
            var allowed = base
            allowed[leg.variable] = "1"
            if try run(leg.flag, allowed).status != 0 { failures.append("\(leg.flag) with \(leg.variable) did not pass the gate") }
        }
        if let log = try? String(contentsOf: started, encoding: .utf8) {
            failures.append("an agent CLI was started: \(log.split(separator: "\n").joined(separator: ", "))")
        }
        return failures
    }
    #endif
}
