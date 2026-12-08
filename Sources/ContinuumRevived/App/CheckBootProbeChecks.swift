import ContinuumRevivedCore
import Foundation

/// `--check-boot-probe-check`: a mistyped check flag, a check that boots the whole
/// app and a QA run start no `claude`, `codex`, `pi` or login shell and write no pi
/// extension. An agent terminal in a QA run requires an explicit fixture executable.
///
/// Every child gets an environment built from nothing: stand-ins that record being
/// run lead its PATH, and its home, stores and tmux namespace are throwaway
/// folders. The mistyped runs have the gate switched off, so only the refusal
/// coming before any probe keeps them quiet. A last child, also with the gate off,
/// boots the app and must be seen doing all of it, so a silent result cannot come
/// from a witness that sees nothing.
enum CheckBootProbeChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    private struct Run {
        var status: Int32?
        var stderr = ""
        var started: [String] = []
        var wroteExtension = false
        var booted = false
        var claudeTerminalCommands: [String] = []
        var usedTerminalFixture = false
    }

    private static let bootingChecks = [
        "--terminal-scroll-ergonomics-check",
        "--previous-focus-navigation-check",
    ]
    /// The refusal races the work it must precede, so one quiet run proves little.
    private static let typoRuns = 20

    @MainActor
    static func run() throws {
        let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
        var failures = gateFailures(executable)

        var typoStarted: [String: Int] = [:]
        for _ in 0..<typoRuns {
            let typo = try child(executable, ["--no-such-leg-check"],
                                 extra: ["CONTINUUM_LEGACY_LIVE_GATE": "1"], timeout: 20)
            if typo.status != 1 || !typo.stderr.contains("unknown check flag") {
                failures.append("a mistyped flag was not refused (status \(typo.status.map(String.init) ?? "timeout"))")
                break
            }
            if typo.booted || typo.wroteExtension { failures.append("a mistyped flag booted the app") }
            for name in Set(typo.started) { typoStarted[name, default: 0] += 1 }
        }
        for (name, count) in typoStarted.sorted(by: { $0.key < $1.key }) {
            failures.append("a mistyped flag started \(name) in \(count) of \(typoRuns) runs")
        }

        var quiet: [(label: String, arguments: [String], environment: [String: String])] =
            bootingChecks.map { ($0, [$0], [:]) }
        quiet.append(("a QA run (CONTINUUM_SMOKE_TEST)", [], ["CONTINUUM_SMOKE_TEST": "1"]))
        for arm in quiet {
            let result = try child(executable, arm.arguments, extra: arm.environment, timeout: 90)
            // An app that never launched would be quiet for the wrong reason.
            if !result.booted { failures.append("\(arm.label) never booted the app: \(result.stderr.suffix(300))") }
            if !result.started.isEmpty {
                failures.append("\(arm.label) started \(Set(result.started).sorted().joined(separator: ", "))")
            }
            if result.wroteExtension { failures.append("\(arm.label) installed the pi extension") }
        }

        let terminalFlow = ["CONTINUUM_SMOKE_TEST": "1", "CONTINUUM_QA_FLOW": "cmd-1-claude"]
        let blocked = try child(executable, [], extra: terminalFlow, timeout: 90)
        if !blocked.booted || blocked.status != 0 || !blocked.claudeTerminalCommands.isEmpty || !blocked.started.isEmpty {
            failures.append("an offline terminal fell back to PATH or failed to boot: status=\(String(describing: blocked.status)) commands=\(blocked.claudeTerminalCommands) started=\(blocked.started)")
        }
        let fixture = try child(executable, [], extra: terminalFlow, timeout: 90, allowTerminalFixture: true)
        if !fixture.booted || fixture.status != 0 || !fixture.usedTerminalFixture
            || fixture.started.contains(where: { $0 != "terminal-fixture" }) {
            failures.append("the offline terminal did not select its absolute fixture command: status=\(String(describing: fixture.status)) commands=\(fixture.claudeTerminalCommands) started=\(fixture.started)")
        }

        let control = try child(executable, ["--previous-focus-navigation-check"],
                                extra: ["CONTINUUM_LEGACY_LIVE_GATE": "1"], timeout: 90)
        let missed = ["claude", "codex", "pi", "login-shell"].filter { !control.started.contains($0) }
        if !missed.isEmpty { failures.append("control: with the gate off, \(missed.joined(separator: ", ")) was never seen") }
        if !control.wroteExtension { failures.append("control: with the gate off, no pi extension was seen") }

        guard failures.isEmpty else { throw Failure(description: failures.joined(separator: "\n")) }
        print("CheckBootProbeChecks passed: \(typoRuns) mistyped runs and \(quiet.count) boots started nothing; offline terminals require an explicit fixture")
    }

    /// The gate itself, for the launch shapes no child covers.
    @MainActor
    private static func gateFailures(_ executable: String) -> [String] {
        func allows(_ arguments: [String], _ environment: [String: String] = [:]) -> Bool {
            LiveCheckGate.allowsLiveProviders(arguments: [executable] + arguments, environment: environment)
        }
        var failures: [String] = []
        for flag in ["--no-such-leg-check", "--agent-tile-v2-boot-probe", "--seed-stress-workspace-check"]
        where allows([flag]) {
            failures.append("\(flag) would start live work")
        }
        for key in ["CONTINUUM_QA_FLOW", "CONTINUUM_QA_CAPTURE", "CONTINUUM_SMOKE_TEST", "CONTINUUM_COMPONENT_SNAPSHOT"]
        where allows([], [key: "1"]) {
            failures.append("a run with \(key) would start live work")
        }
        if !allows([]) { failures.append("an ordinary launch lost its live work") }
        if !allows([], ["CONTINUUM_APP_SUPPORT": "/tmp/store", "CONTINUUM_PROJECT_ROOT": "/tmp/project"]) {
            failures.append("the preview app lost its live work")
        }
        if !allows(["--claude-agent-live-check"], ["CONTINUUM_CHECK_CLAUDE_AGENT_LIVE": "1"]) {
            failures.append("an opted-in live leg lost its live work")
        }
        if AgentCLIUpdateCenter.livePermitted(environment: ["CONTINUUM_QA_CAPTURE": "1"], arguments: [executable],
                                              bundleURL: URL(fileURLWithPath: "/tmp/Array.app")) {
            failures.append("a QA capture would check for agent CLI updates")
        }
        if !OnboardingPanel.appProbes(arguments: [executable, "--no-such-leg-check"], environment: [:]).isEmpty {
            failures.append("a check run would ask the CLIs for their login state")
        }
        return failures
    }

    private static func child(_ executable: String, _ arguments: [String],
                              extra: [String: String] = [:], timeout: TimeInterval,
                              allowTerminalFixture: Bool = false) throws -> Run {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("check-boot-probe-\(UUID().uuidString)")
        let tmux = URL(fileURLWithPath: "/tmp/array-boot-probe-\(UUID().uuidString.prefix(8))")
        let bin = root.appendingPathComponent("bin")
        let home = root.appendingPathComponent("home")
        let support = root.appendingPathComponent("support")
        let project = root.appendingPathComponent("project")
        for url in [bin, home, support, project, tmux] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        defer {
            try? fm.removeItem(at: root)
            try? fm.removeItem(at: tmux)
        }
        let log = root.appendingPathComponent("started")
        func script(_ name: String, _ body: String) throws -> String {
            let url = bin.appendingPathComponent(name)
            try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url.path
        }
        for name in ["claude", "codex", "gemini", "pi"] { _ = try script(name, "echo \(name) >> '\(log.path)'") }
        let path = "\(bin.path):/usr/bin:/bin"
        // Only the app's PATH probe counts; a terminal tile opening a shell gets a real one.
        let shell = try script("login-shell", """
        case "$*" in
        *__CONTINUUM_LOGIN_PATH__*) echo login-shell >> '\(log.path)'; printf '\\n__CONTINUUM_LOGIN_PATH__%s\\n' '\(path)' ;;
        *) exec /bin/zsh "$@" ;;
        esac
        """)

        let inherited = ProcessInfo.processInfo.environment
        var environment = inherited.filter { key, _ in
            ["TMPDIR", "USER", "LOGNAME", "LANG", "CONTINUUM_ARRAY_MANAGED_AGENT"].contains(key)
        }
        environment.merge([
            "PATH": path, "SHELL": shell, "HOME": home.path, "CFFIXED_USER_HOME": home.path,
            "CONTINUUM_APP_SUPPORT": support.path, "CONTINUUM_PROJECT_ROOT": project.path,
            "TMUX_TMPDIR": tmux.path, "TERM": "xterm-256color",
        ]) { _, new in new }
        environment.merge(extra) { _, new in new }
        var expectedFixtureCommand: String?
        if allowTerminalFixture {
            let fixtureDirectory = root.appendingPathComponent("terminal-fixtures", isDirectory: true)
            try fm.createDirectory(at: fixtureDirectory, withIntermediateDirectories: true)
            let command = fixtureDirectory.appendingPathComponent("claude")
            try "#!/bin/sh\necho terminal-fixture >> '\(log.path)'\n".write(to: command, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
            environment["CONTINUUM_QA_TERMINAL_CLI_DIR"] = fixtureDirectory.path
            expectedFixtureCommand = command.path
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments + ["-continuum.terminal.tmux.enabled", "NO", "-continuum.terminal.tmux.path", ""]
        process.environment = environment
        process.currentDirectoryURL = project
        let errors = root.appendingPathComponent("stderr")
        fm.createFile(atPath: errors.path, contents: nil)
        process.standardError = try FileHandle(forWritingTo: errors)
        process.standardOutput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        var result = Run()
        if done.wait(timeout: .now() + timeout) == .success {
            result.status = process.terminationStatus
        } else {
            kill(process.processIdentifier, SIGKILL)
            _ = done.wait(timeout: .now() + 5)
        }
        // A stand-in started just before the exit still gets to write its line.
        Thread.sleep(forTimeInterval: 0.3)
        result.stderr = (try? String(contentsOf: errors, encoding: .utf8)) ?? ""
        result.started = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        result.wroteExtension = fm.fileExists(atPath: home.appendingPathComponent(".pi/agent/extensions").path)
        result.booted = fm.fileExists(atPath: support.appendingPathComponent("registry.json").path)
        if extra["CONTINUUM_QA_FLOW"] == "cmd-1-claude" {
            result.claudeTerminalCommands = try ProjectStore(projectRoot: project).listSessions()
                .filter { $0.launchProfileId == "claude" }.map(\.command)
            if let expectedFixtureCommand {
                result.usedTerminalFixture = result.claudeTerminalCommands == [expectedFixtureCommand]
            }
        }
        return result
    }
}
