import ContinuumRevivedCore
import Darwin
import Foundation

/// A relaunch must stop the agent CLIs its own previous run left behind, and
/// nothing else. Real processes: the agent is started by the production
/// `PiAgentRunner` (so its environment and its launch record are the ones an
/// agent gets) from a host that then dies, so launchd adopts it exactly as it
/// adopts a CLI after a crash. `pi` is a link to this binary, which sleeps.
enum OrphanedAgentReaperChecks {
    struct Failure: Error { let message: String }

    /// A fixture agent: this binary sleeping. macOS hides the environment of a
    /// system binary such as `sleep`, and a managed CLI is never one.
    static let sleeperKey = "CONTINUUM_REAPER_FIXTURE_SLEEP"
    /// Runs the production runner from a host process that then dies. Roles are
    /// read from the command line, so no fixture process can take the wrong one.
    private static let hostArgument = "--reaper-fixture-host"

    private static var binary: String { URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath().path }

    /// Called first in `main()`: a fixture process does its part and exits.
    static func runAsSleeperIfAsked() {
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: hostArgument), arguments.indices.contains(index + 1) {
            runHost(URL(fileURLWithPath: arguments[index + 1]))
        }
        let invoked = URL(fileURLWithPath: arguments[0])
        let directory = invoked.deletingLastPathComponent()
        if invoked.lastPathComponent == "pi", FileManager.default.fileExists(atPath: directory.appendingPathComponent("reaper-fixture").path) {
            // What an agent does when it starts a dev server: detached, and
            // carrying everything the agent's environment carries.
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.arguments = ["-c", "/usr/bin/nohup \"$0\" >/dev/null 2>&1 & echo \"$1 $!\" > \"$2\"",
                               binary, "\(getpid())", directory.appendingPathComponent("pids").path]
            var environment = ProcessInfo.processInfo.environment
            environment[sleeperKey] = "60"
            shell.environment = environment
            try? shell.run()
            shell.waitUntilExit()
            sleep(60)
            Foundation.exit(0)
        }
        guard let value = ProcessInfo.processInfo.environment[sleeperKey], let seconds = UInt32(value) else { return }
        sleep(min(seconds, 120))
        Foundation.exit(0)
    }

    private static func runHost(_ directory: URL) -> Never {
        // Never a real CLI: stop unless `pi` resolves to the fixture link.
        guard PiAgentRunner.liveResolvedCommand().executable == directory.appendingPathComponent("pi").path else {
            fputs("reaper fixture: pi did not resolve to the stand-in\n", stderr)
            _exit(3)
        }
        let runner = PiAgentRunner(config: PiAgentRunner.Config(model: "fixture/model", thinking: "off", cwd: directory, extensionPaths: []))
        Thread.detachNewThread { try? runner.run(prompt: AgentPrompt(text: "fixture")) { _ in } }
        let pids = directory.appendingPathComponent("pids")
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, (try? String(contentsOf: pids, encoding: .utf8))?.hasSuffix("\n") != true { usleep(50_000) }
        // Gone without stopping anything, as after a crash.
        _exit(0)
    }

    /// Runs a host on `support` to completion; its agent and the agent's child.
    private static func crashedRun(in directory: URL, support: String) throws -> (agent: pid_t, child: pid_t) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("pi"), withDestinationURL: URL(fileURLWithPath: binary))
        FileManager.default.createFile(atPath: directory.appendingPathComponent("reaper-fixture").path, contents: nil)
        let host = Process()
        host.executableURL = URL(fileURLWithPath: binary)
        host.arguments = [hostArgument, directory.path]
        host.environment = ["PATH": directory.path + ":/usr/bin:/bin", "HOME": directory.path,
                            "CONTINUUM_APP_SUPPORT": support]
        try host.run()
        host.waitUntilExit()
        let text = (try? String(contentsOf: directory.appendingPathComponent("pids"), encoding: .utf8)) ?? ""
        let pids = text.split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
        guard host.terminationStatus == 0, pids.count == 2 else { throw Failure(message: "the fixture host did not start its agent") }
        return (pids[0], pids[1])
    }

    /// A process launchd has adopted, carrying `environment`.
    private static func orphan(environment: [String: String]) throws -> pid_t {
        var environment = environment
        environment[sleeperKey] = "60"
        let shell = Process()
        let pipe = Pipe()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "\"$0\" >/dev/null 2>&1 & echo $!", binary]
        shell.environment = environment
        shell.standardOutput = pipe
        try shell.run()
        shell.waitUntilExit()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw Failure(message: "could not start a fixture orphan")
        }
        return pid
    }

    static func run() throws {
        guard let support = ProcessInfo.processInfo.environment["CONTINUUM_APP_SUPPORT"], !support.isEmpty else {
            throw Failure(message: "orphan-reaper requires isolated CONTINUUM_APP_SUPPORT")
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("reaper-check-\(UUID().uuidString)")
        let otherSupport = root.appendingPathComponent("other-support").path
        var started: [pid_t] = []
        defer { for pid in started { kill(pid, SIGKILL) }; try? fm.removeItem(at: root) }
        let ledger = AgentLaunchLedger.directory

        let mine = try crashedRun(in: root.appendingPathComponent("mine"), support: support)
        started += [mine.agent, mine.child]
        let other = try crashedRun(in: root.appendingPathComponent("other"), support: otherSupport)
        started += [other.agent, other.child]
        // Even listed here, another install's agent keeps its own tag.
        try fm.copyItem(at: URL(fileURLWithPath: otherSupport).appendingPathComponent("launched-agents/\(other.agent).json"),
                        to: ledger.appendingPathComponent("\(other.agent).json"))

        let agentEnvironment = PiAgentRunner.childEnvironment(base: ["PATH": "/usr/bin:/bin", "CONTINUUM_APP_SUPPORT": support], extraDirs: [])
        func listed(_ pid: pid_t, executable: String, alter: Double = 0) throws {
            AgentLaunchLedger.record(pid: pid, executable: executable, arguments: [])
            guard alter != 0 else { return }
            let file = ledger.appendingPathComponent("\(pid).json")
            var entry = try JSONDecoder().decode(AgentLaunchLedger.Entry.self, from: Data(contentsOf: file))
            entry.startedAt += alter
            try JSONEncoder().encode(entry).write(to: file)
        }
        let reusedPid = try orphan(environment: agentEnvironment)
        let otherExecutable = try orphan(environment: agentEnvironment)
        var unmarked = agentEnvironment
        unmarked[PiAgentRunner.arrayHostedEnvironmentKey] = nil
        let noMarker = try orphan(environment: unmarked)
        started += [reusedPid, otherExecutable, noMarker]
        Thread.sleep(forTimeInterval: 1)
        try listed(reusedPid, executable: binary, alter: -5)
        try listed(otherExecutable, executable: "/opt/homebrew/bin/not-this-program")
        try listed(noMarker, executable: binary)
        let live = try ProcessGroupChild.spawn(executable: binary, arguments: [],
                                               environment: agentEnvironment.merging([sleeperKey: "60"]) { $1 },
                                               currentDirectory: root, recordsAgentLaunch: true)
        started.append(live.pid)
        Thread.sleep(forTimeInterval: 0.5)
        for pid in started where kill(pid, 0) != 0 { throw Failure(message: "fixture process \(pid) did not start") }

        let reaped = OrphanedAgentReaper.reap(grace: 2)
        Thread.sleep(forTimeInterval: 0.3)
        func alive(_ pid: pid_t) -> Bool {
            if pid == live.pid { var status: Int32 = 0; return waitpid(pid, &status, WNOHANG) == 0 }
            return kill(pid, 0) == 0
        }
        var failures: [String] = []
        if alive(mine.agent) { failures.append("this install's orphaned agent CLI was left running") }
        if !alive(mine.child) { failures.append("the agent's own nohup child was killed") }
        if !alive(other.agent) || !alive(other.child) { failures.append("another install's process was killed") }
        if !alive(reusedPid) { failures.append("a process that only reused a recorded pid was killed") }
        if !alive(otherExecutable) { failures.append("a process running another executable than recorded was killed") }
        if !alive(noMarker) { failures.append("a process without the managed-agent marker was killed") }
        if !alive(live.pid) { failures.append("a live child of this app was killed") }
        print("METRIC orphan reaper reaped=\(reaped.count) agentAlive=\(alive(mine.agent)) nohupChildAlive=\(alive(mine.child)) otherInstallAlive=\(alive(other.agent)) reusedPidAlive=\(alive(reusedPid)) otherExecutableAlive=\(alive(otherExecutable)) noMarkerAlive=\(alive(noMarker)) liveChildAlive=\(alive(live.pid))")
        guard failures.isEmpty else { throw Failure(message: failures.joined(separator: "; ")) }
        print("MATRIX-NOTE: --orphan-reaper-check passed: the orphaned agent CLI this install launched was stopped; its nohup child, another install's, a reused pid, another executable, a marker-less and a live child process were left alone.")
    }
}
