import AppKit
import ContinuumRevivedCore

/// `--idle-waker-check`: an idle agent is woken once when a process it started
/// exits, and is not woken for work its CLI tracks. A reply that promises later
/// action is never nudged. Through the production supervisor (send,
/// turn-end, runner retention) and the production tracker's job-list diff; only
/// the CLI is a scripted runner.
@MainActor
enum AgentIdleWakerChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    static func run(checkOpenApp: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("idle-waker-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AgentCatalogQAFixture.pi[0]
        let previous = AgentModelCatalog.shared.snapshot(for: .pi)
        defer { AgentModelCatalog.shared.resetForQA(snapshot: previous) }
        AgentModelCatalog.shared.resetForQA(snapshot: .init(harness: .pi, readiness: .ready,
            models: [model], displayNames: [:], refreshedAt: Date()))
        let store = AgentStore(applicationSupportDirectory: root.appendingPathComponent("agents"))
        let agent = AgentID(rawValue: UUID())
        try store.upsert(AgentRecord(id: agent, displayName: "Waker", harness: .pi, model: model, thinking: "medium",
            cwd: root.path, createdAt: Date(), lastActivityAt: Date()))
        let runner = HelperCompletionChecks.HeldWakeRunner(autoEnd: true)
        let supervisor = AgentSupervisor(store: store, makeRunner: { _ in runner }, warn: { _ in },
            nameTitlerCommand: { _ in nil },
            submissionRecoveryStore: AgentComposerDraftStore(applicationSupportDirectory: root.appendingPathComponent("drafts")),
            transcriptStore: AgentTranscriptStore(root: root.appendingPathComponent("transcripts", isDirectory: true)),
            maximumActiveManagedChildren: { nil })
        _ = supervisor.restore()
        defer { supervisor.stopAll() }
        let tracker = AgentProcessTracker(internalPathPrefixes: [])
        tracker.knownAgents = { [agent] }
        supervisor.processTracker = tracker
        supervisor.idleWaker.batchWindow = 0.3

        var failures: [String] = []
        func verdict(_ ok: Bool, _ label: String) {
            print("idle-waker-check: \(label) \(ok ? "PASS" : "FAIL")")
            if !ok { failures.append(label) }
        }
        func settle(_ seconds: TimeInterval) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
        func idle() async -> Bool { await until { !supervisor.isRunning(agent) && runner.openTurns == 0 } }
        func wakes() -> [String] { runner.prompts.filter { $0.contains("background command") } }
        func job(_ pid: Int32, _ label: String, detached: Bool = true) -> AgentBackgroundJob {
            AgentBackgroundJob(id: "job-\(pid)", owner: agent.rawValue.uuidString, rootPid: pid, pids: [pid],
                startTimes: [:], label: label, commandLine: label, ports: [],
                startedAt: Date().addingTimeInterval(-90), detached: detached)
        }
        func publish(_ jobs: [AgentBackgroundJob]) { tracker.publish(jobs.isEmpty ? [:] : [agent.rawValue.uuidString: jobs]) }

        // The agent has run one turn, so its session is retained and it is idle.
        guard supervisor.send("start", to: agent) else { throw Failure(description: "the first turn did not start") }
        verdict(await idle(), "idle after its first turn")

        if checkOpenApp {
            try await runOpenApp(tracker: tracker, supervisor: supervisor, agent: agent, root: root, wakes: wakes)
            if !failures.isEmpty { throw Failure(description: failures.joined(separator: "; ")) }
            return
        }

        // (a) An untracked job exits while the agent is idle: exactly one wake.
        publish([job(9001, "swift build")])
        await settle(0.1)
        publish([])
        verdict(await until { wakes().count == 1 }, "a. one wake after the job exits")
        verdict(wakes().first?.contains("`swift build` finished") == true && wakes().first?.hasSuffix("Continue.") == false,
                "a. the wake reports the command's finish")
        await settle(0.8)
        verdict(wakes().count == 1, "a. still exactly one wake")
        _ = await idle()

        // Exits inside the batch window are one wake.
        publish([job(9002, "xcodebuild test"), job(9003, "npm run build")])
        publish([])
        verdict(await until { wakes().count == 2 }, "a. two exits in one window wake once")
        await settle(0.8)
        verdict(wakes().count == 2 && wakes().last?.contains("xcodebuild test") == true
                && wakes().last?.contains("npm run build") == true, "a. the batch names both commands")
        _ = await idle()

        // A job a person stopped from the panel does not wake the agent.
        let stopped = job(9004, "dev server")
        publish([stopped])
        tracker.stop([stopped])
        await settle(0.1)
        publish([])
        await settle(0.8)
        verdict(wakes().count == 2, "a. a user-stopped job does not wake")
        _ = await idle()

        // (b) The CLI tracks this one (run_in_background): it wakes the agent
        // itself, so Array must not.
        runner.background = true
        publish([job(9005, "npm run dev", detached: false)])
        publish([])
        await settle(1.0)
        verdict(wakes().count == 2, "b. CLI-tracked background work is not double-woken")
        runner.background = false

        // (c) A reply that promises later action is never nudged: phrases match
        // quoted and descriptive text, and the nudge was visible to the person.
        runner.end(saying: "The build is going. I'll check again in 4 minutes.")
        guard supervisor.send("go", to: agent) else { throw Failure(description: "the promise turn did not start") }
        _ = await idle()
        await settle(1.2)
        verdict(supervisor.idleWaker.wakeCount == 2 && !runner.prompts.contains { $0.contains("nothing will wake you") },
                "c. a promise with nothing running earns no nudge")
        runner.end(saying: "A proposed label is \"waiting on 1 helper\".")
        guard supervisor.send("go again", to: agent) else { throw Failure(description: "the quoted-phrase turn did not start") }
        _ = await idle()
        await settle(1.2)
        verdict(!runner.prompts.contains { $0.contains("nothing will wake you") }, "c. quoted 'waiting on' earns no nudge")

        if !failures.isEmpty { throw Failure(description: "FAILED: " + failures.joined(separator: "; ")) }
    }

    /// The LaunchServices app and the orphaned shell job have the same agent
    /// tag and parent. Drive the kernel reader, tracker and supervisor with both.
    private static func runOpenApp(
        tracker: AgentProcessTracker, supervisor: AgentSupervisor, agent: AgentID, root: URL, wakes: () -> [String]
    ) async throws {
        let files = FileManager.default
        defer { tracker.stop() }
        let tag = AgentProcessAttribution.ownerTag(for: agent)
        let environment = PiAgentRunner.childEnvironment(processOwner: tag)
        let bundle = root.appendingPathComponent("WakeFixture.app")
        let executable = bundle.appendingPathComponent("Contents/MacOS/WakeFixture")
        let quit = root.appendingPathComponent("quit-app")
        let appPID = root.appendingPathComponent("app-pid")
        try files.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleExecutable": executable.lastPathComponent,
            "CFBundleIdentifier": "dev.arrayapp.qa.idle-waker.\(UUID().uuidString)",
            "CFBundlePackageType": "APPL",
            "LSBackgroundOnly": true,
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        let source = root.appendingPathComponent("WakeFixture.c")
        try """
            #include <stdio.h>
            #include <unistd.h>
            int main(int argc, char **argv) {
                if (argc < 3) return 1;
                FILE *ready = fopen(argv[2], "w");
                if (!ready) return 2;
                fprintf(ready, "%d", getpid());
                fclose(ready);
                for (int i = 0; i < 600 && access(argv[1], F_OK) != 0; ++i) usleep(100000);
                return 0;
            }
            """.write(to: source, atomically: true, encoding: .utf8)
        try runFixtureCommand("/usr/bin/xcrun", ["clang", source.path, "-o", executable.path])

        // Like dev-app.sh, open from a shell with the managed runner's environment.
        try runFixtureCommand("/bin/sh",
            ["-c", #"/usr/bin/open -n -g "$1" --args "$2" "$3""#, "launch", bundle.path, quit.path, appPID.path],
            environment: environment)
        let reader = ProcessTableReader()
        let app = try await fixtureProcess(appPID, executable: executable, reader: reader)
        defer {
            if AgentProcessControl.isSameProcess(app.pid, startedAt: app.startedAt) { kill(app.pid, SIGTERM) }
        }
        guard app.parentPid == 1, app.ownerTag == tag else {
            throw Failure(description: "LaunchServices fixture should have ppid 1 and the agent tag; saw ppid \(app.parentPid), tag matched=\(app.ownerTag == tag)")
        }
        let age = Date().timeIntervalSince(app.startedAt)
        try await Task.sleep(for: .seconds(max(0, AgentProcessAttribution.minimumJobAge - age)))
        await refresh(tracker)
        let appWasTracked = tracker.jobs(for: agent).contains { $0.pids.contains(app.pid) }
        let appCausedWaiting = supervisor.idleWaitingFact(for: agent, now: Date())?.state == .waitingOnChild
        try Data().write(to: quit)
        guard await until({ !AgentProcessControl.isSameProcess(app.pid, startedAt: app.startedAt) }) else {
            throw Failure(description: "LaunchServices fixture did not quit")
        }
        await refresh(tracker)
        try await Task.sleep(for: .seconds(2 * supervisor.idleWaker.batchWindow))
        let appWakes = wakes().count
        print("open-app wake check: launchd app tracked=\(appWasTracked), waitingOnChild=\(appCausedWaiting), wakes=\(appWakes)")

        // An Array the agent launched (dev-app.sh) starts a daemon, as its tmux
        // server does: the real binary, the agent's environment, and a child
        // launchd adopts. In 0.7.73 the daemon kept the agent's tag, was listed
        // as its job, and woke it on exit.
        let daemonPIDFile = root.appendingPathComponent("daemon-pid")
        var probeEnvironment = environment
        if let keep = ProcessInfo.processInfo.environment["CONTINUUM_QA_KEEP_AGENT_ENVIRONMENT"] {
            probeEnvironment["CONTINUUM_QA_KEEP_AGENT_ENVIRONMENT"] = keep
        }
        let arrayBinary = Bundle.main.executablePath ?? CommandLine.arguments[0]
        try runFixtureCommand(arrayBinary, [AgentEnvironmentBoundary.daemonProbeFlag, daemonPIDFile.path],
                              environment: probeEnvironment)
        let daemon = try await fixtureProcess(daemonPIDFile, executable: URL(fileURLWithPath: arrayBinary), reader: reader)
        defer {
            if AgentProcessControl.isSameProcess(daemon.pid, startedAt: daemon.startedAt) { kill(daemon.pid, SIGTERM) }
        }
        let daemonAge = Date().timeIntervalSince(daemon.startedAt)
        try await Task.sleep(for: .seconds(max(0, AgentProcessAttribution.minimumJobAge - daemonAge) + 0.2))
        await refresh(tracker)
        let daemonTagged = daemon.ownerTag == tag
        let daemonTracked = tracker.jobs(for: agent).contains { $0.pids.contains(daemon.pid) }
        kill(daemon.pid, SIGTERM)
        guard await until({ !AgentProcessControl.isSameProcess(daemon.pid, startedAt: daemon.startedAt) }) else {
            throw Failure(description: "the launched app's daemon did not exit")
        }
        await refresh(tracker)
        try await Task.sleep(for: .seconds(2 * supervisor.idleWaker.batchWindow))
        let daemonWakes = wakes().count - appWakes
        print("open-app wake check: launched Array's daemon ppid=\(daemon.parentPid) tagged=\(daemonTagged), tracked=\(daemonTracked), wakes=\(daemonWakes)")
        guard daemon.parentPid == 1, !daemonTagged, !daemonTracked, daemonWakes == 0 else {
            throw Failure(description: "a daemon started by an Array the agent launched must not be the agent's job or wake it")
        }

        // The same binary now stands in for a shell-launched Xcode build tool.
        // Its stop file lets it exit normally after the tracker lists it.
        let toolchain = root.appendingPathComponent("ToolchainFixture.app/Contents/Developer/usr/bin")
        let command = toolchain.appendingPathComponent("background-command")
        let finish = root.appendingPathComponent("finish-command")
        let pidFile = root.appendingPathComponent("background-pid")
        try files.createDirectory(at: toolchain, withIntermediateDirectories: true)
        try files.copyItem(at: executable, to: command)
        try runFixtureCommand("/bin/sh",
            ["-c", #""$1" "$2" "$3" >/dev/null 2>&1 &"#, "background", command.path, finish.path, pidFile.path],
            environment: environment)
        let job = try await fixtureProcess(pidFile, executable: command, reader: reader)
        defer {
            if AgentProcessControl.isSameProcess(job.pid, startedAt: job.startedAt) { kill(job.pid, SIGTERM) }
        }
        guard job.parentPid == 1, job.ownerTag == tag else {
            throw Failure(description: "background command should have ppid 1 and the agent tag; saw ppid \(job.parentPid), tag matched=\(job.ownerTag == tag)")
        }
        await refresh(tracker)
        guard await until({
            tracker.jobs(for: agent).contains { $0.rootPid == job.pid }
        }, timeout: 10) else {
            throw Failure(description: "real background command was not listed")
        }
        let jobCausedWaiting = supervisor.idleWaitingFact(for: agent, now: Date())?.state == .waitingOnChild
        try Data().write(to: finish)
        let jobWokeAgent = await until { wakes().count == appWakes + 1 }
        let lastWake = wakes().last ?? ""
        print("open-app wake check: shell waitingOnChild=\(jobCausedWaiting), woke=\(jobWokeAgent), text=\(lastWake)")
        guard !appWasTracked, !appCausedWaiting, appWakes == 0, jobCausedWaiting, jobWokeAgent,
              lastWake.contains("`background-command"), lastWake.contains("finished"), !lastWake.hasSuffix("Continue.") else {
            throw Failure(description: "expected a quiet app lifecycle and one factual wake for the shell command")
        }
    }

    private static func fixtureProcess(_ pidFile: URL, executable: URL, reader: ProcessTableReader) async throws -> ProcessSample {
        var sample: ProcessSample?
        let found = await until({
            guard let text = try? String(contentsOf: pidFile, encoding: .utf8), let pid = Int32(text) else { return false }
            sample = reader.sample().first { $0.pid == pid && $0.executablePath.hasSuffix("/" + executable.lastPathComponent) }
            return sample != nil
        }, timeout: 10)
        guard found, let sample else { throw Failure(description: "\(executable.lastPathComponent) never appeared") }
        return sample
    }

    private static func runFixtureCommand(
        _ executable: String, _ arguments: [String], environment: [String: String]? = nil
    ) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(description: "\(executable) exited \(process.terminationStatus)")
        }
    }

    private static func refresh(_ tracker: AgentProcessTracker) async {
        await withCheckedContinuation { continuation in
            tracker.refreshNow { continuation.resume() }
        }
    }

    private static func until(_ condition: () -> Bool, timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }
}
