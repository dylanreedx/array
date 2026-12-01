import AppKit
import ContinuumRevivedCore
import Foundation

/// 0.7.64: Dylan switched accounts with both subscriptions nearly spent.
/// Settings said "Switching…" until Array was restarted.
///
/// Drives the production supervisor's `switchAccount` and reads what Settings
/// reads (`settingsAccountRows`, redrawn only on the account notification),
/// with the production Claude runner over a fake `claude`, plus runners that
/// never report their exit. Every case runs; all failures are reported.
@MainActor
func runAccountSwitchStuckChecks() async throws {
    struct Failure: Error, CustomStringConvertible { let description: String }

    /// A turn that emits a script and then never returns, even when stopped.
    final class Deaf: AgentRunning, @unchecked Sendable {
        let script: [AgentRuntimeEvent]
        private let lock = NSLock()
        private var stops = 0
        private var emit: (@Sendable (AgentRuntimeEvent) -> Void)?
        var stopCount: Int { lock.withLock { stops } }
        init(_ script: [AgentRuntimeEvent]) { self.script = script }
        func run(prompt: AgentPrompt, onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) throws {
            lock.withLock { emit = onEvent }
            script.forEach(onEvent)
            DispatchSemaphore(value: 0).wait()
        }
        func send(_ event: AgentRuntimeEvent) { lock.withLock { emit }?(event) }
        func stop() { lock.withLock { stops += 1 } }
        func observeSpawnRequests(_ handler: @escaping @Sendable (SpawnRequest) -> Void) {}
        func observeRuntimeObservations(_ handler: @escaping @Sendable (AgentRuntimeObservation) -> Void) {}
        var commandCapabilities: AgentSessionCommandCapabilities { .init(interpretsLeadingSlash: false, canDelegateCommands: false) }
    }
    final class Answers: AgentRunning, @unchecked Sendable {
        func run(prompt: AgentPrompt, onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) throws {
            onEvent(.turnStarted(threadId: "t", turnId: "next"))
            onEvent(.turnCompleted(threadId: "t", turnId: "next", outcome: .completed, errorMessage: nil))
        }
        func stop() {}
        func observeSpawnRequests(_ handler: @escaping @Sendable (SpawnRequest) -> Void) {}
        func observeRuntimeObservations(_ handler: @escaping @Sendable (AgentRuntimeObservation) -> Void) {}
        var commandCapabilities: AgentSessionCommandCapabilities { .init(interpretsLeadingSlash: false, canDelegateCommands: false) }
    }
    /// Per agent: the deaf runner its first launch gets, and every launch's folder.
    final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var deaf: [AgentID: Deaf] = [:]
        private var used: Set<AgentID> = []
        private var folders: [AgentID: [String]] = [:]
        func set(_ id: AgentID, _ runner: Deaf) { lock.withLock { deaf[id] = runner } }
        func folders(_ id: AgentID) -> [String] { lock.withLock { folders[id] ?? [] } }
        func make(_ launch: AgentRunnerLaunch) -> AgentRunning {
            lock.withLock {
                let id = launch.record.id
                folders[id, default: []].append(launch.accountConfigDirectory ?? "<default>")
                guard let runner = deaf[id] else { return AgentSupervisor.productionRunner(for: launch) }
                return used.insert(id).inserted ? runner : Answers()
            }
        }
    }

    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("account-switch-stuck-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let claudeBin = root.appendingPathComponent("claude-bin", isDirectory: true)
    _ = try AgentSteeringQAFakes.install(.claude, in: claudeBin)
    let originalPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
    setenv("PATH", "\(claudeBin.path):\(originalPath)", 1)
    defer { setenv("PATH", originalPath, 1) }

    var failures: [String] = []
    var caseNumber = 0

    /// One case on its own supervisor, so a stuck switch never leaks into the next.
    struct Bench {
        let supervisor: AgentSupervisor
        let script: Script
        let personal: AgentAccount
        let work: AgentAccount
        let cwd: URL
        @MainActor func spawn() -> AgentID {
            supervisor.spawn(role: nil, prompt: nil, cwd: cwd, harness: .claudeCode,
                             model: "anthropic/claude-haiku-4-5-20251001", thinking: "low")
        }
        func folder(_ a: AgentAccount) -> String { a.configDirectory ?? "<default>" }
        @MainActor func rows() -> [SettingsAccountRow] { supervisor.settingsAccountRows().filter { $0.harness == .claudeCode } }
        @MainActor func switching() -> Bool { rows().contains { $0.switchingDetail != nil } }
        @MainActor func state() -> String {
            rows().map { "\($0.title) active=\($0.isActive) canSwitch=\($0.canSwitch) stalled=\($0.switchStalled) [\($0.switchingDetail ?? "-")]" }.joined(separator: " | ")
        }
    }
    func waitFor(_ message: @autoclosure () -> String, timeout: TimeInterval = 8, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure(description: message())
    }
    func run(_ name: String, _ body: (Bench) async throws -> Void) async {
        caseNumber += 1
        do {
            let dir = root.appendingPathComponent("case-\(caseNumber)", isDirectory: true)
            let personalClaude = dir.appendingPathComponent("personal-claude", isDirectory: true)
            try fm.createDirectory(at: personalClaude.appendingPathComponent("projects"), withIntermediateDirectories: true)
            let cwd = dir.appendingPathComponent("project", isDirectory: true)
            try fm.createDirectory(at: cwd, withIntermediateDirectories: true)
            try? fm.removeItem(at: claudeBin.appendingPathComponent("exhausted.txt"))
            let script = Script()
            let supervisor = AgentSupervisor(
                store: AgentStore(applicationSupportDirectory: dir.appendingPathComponent("support", isDirectory: true)),
                makeRunner: { script.make($0) },
                submissionRecoveryStore: AgentComposerDraftStore(applicationSupportDirectory: dir, debounceInterval: 0))
            supervisor.personalClaudeDirectory = personalClaude
            supervisor.personalCodexDirectory = dir.appendingPathComponent("personal-codex", isDirectory: true)
            supervisor.accountUsageReader = { _ in nil }
            supervisor.accountFallbackPreference = false
            defer { supervisor.stopAll() }
            let work = try supervisor.addAccount(harness: .claudeCode, label: "Work")
            try await body(Bench(supervisor: supervisor, script: script,
                                 personal: AgentAccount.defaultAccount(for: .claudeCode), work: work, cwd: cwd))
            print("account-switch-stuck-check: \(name): PASS")
        } catch {
            failures.append("\(name): \(error)")
            fputs("account-switch-stuck-check: \(name): FAIL: \(error)\n", stderr)
        }
    }
    func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        guard condition else { throw Failure(description: message()) }
    }

    // 1. Settings redraws when the last old-account turn ends.
    await run("1 the switch's end redraws Settings") { b in
        let agent = b.spawn()
        try require(b.supervisor.send("PLAIN first", to: agent), "send refused")
        try await waitFor("the turn runs") { b.supervisor.isRunning(agent) && b.script.folders(agent).count == 1 }
        final class Seen: @unchecked Sendable { var drawn = false }
        let seen = Seen()
        let supervisor = b.supervisor
        // What Settings draws: the rows as of the last account notification.
        let token = NotificationCenter.default.addObserver(
            forName: AgentSupervisor.accountUsageDidChangeNotification, object: supervisor, queue: nil
        ) { [weak supervisor] _ in
            MainActor.assumeIsolated {
                seen.drawn = supervisor?.settingsAccountRows().contains { $0.switchingDetail != nil } == true
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        _ = b.supervisor.switchAccount(to: b.work.id)
        try require(seen.drawn, "the switch must first draw as switching: \(b.state())")
        try await waitFor("the turn finishes") { !b.supervisor.isRunning(agent) }
        try await waitFor("Settings was never redrawn after the turn ended: it still shows Switching…", timeout: 3) { !seen.drawn }
    }

    // 2. A turn the provider is retrying is at a boundary: it moves at once.
    await run("2 a retrying turn moves at once") { b in
        let agent = b.spawn()
        try require(b.supervisor.send("RETRYSTUCK work", to: agent), "send refused")
        try await waitFor("the turn is retrying") { b.supervisor.turnPresence(for: agent)?.retry != nil }
        _ = b.supervisor.switchAccount(to: b.work.id)
        try await waitFor("still switching: \(b.state())") { !b.switching() }
        try await waitFor("the moved turn continues on Work and finishes, got folders \(b.script.folders(agent))") {
            b.script.folders(agent).last == b.folder(b.work) && !b.supervisor.isRunning(agent)
                && b.supervisor.records[agent]?.latestTerminalEvent?.outcome == .succeeded
        }
        let session = AgentSupervisor.claudeSessionId(for: agent)
        let last = AgentSteeringQAFakes.argvLog(in: claudeBin).last { $0.argv.contains(session) }
        try require(last?.argv.contains("--resume") == true && last?.configDir == b.folder(b.work),
                    "the same session resumes on Work, got \(String(describing: last))")
    }

    // 3. A turn that began to retry AFTER the switch moves too.
    await run("3 a turn that starts retrying mid-switch moves") { b in
        let agent = b.spawn()
        try require(b.supervisor.send("DELAYSTART RETRYSTUCK work", to: agent), "send refused")
        try await waitFor("the turn runs") { b.supervisor.isRunning(agent) }
        _ = b.supervisor.switchAccount(to: b.work.id)
        try await waitFor("still switching: \(b.state())") { !b.switching() }
        try await waitFor("the turn continues on Work") { b.script.folders(agent).last == b.folder(b.work) }
    }

    // 4. A turn that never ends: bounded, says so, and can be switched back or finished.
    await run("4 a turn that never ends can be finished or switched back") { b in
        b.supervisor.accountSwitchDeadline = 1
        let agent = b.spawn()
        try require(b.supervisor.send("STUCK work", to: agent), "send refused")
        try await waitFor("the turn runs") { b.supervisor.isRunning(agent) && b.script.folders(agent).count == 1 }
        try require(b.supervisor.switchAccount(to: b.work.id) == .switched(finishingTurns: 1), "switch to Work")
        try require(b.rows().contains { $0.id == b.personal.id && $0.canSwitch },
                    "a switch in progress must offer the way back: \(b.state())")
        try await waitFor("past its deadline the switch still only says Switching…: \(b.state())", timeout: 4) {
            b.rows().contains { $0.id == b.work.id && $0.switchStalled }
        }
        try require(b.supervisor.isRunning(agent), "a healthy turn is not stopped by the deadline")
        try require(b.supervisor.switchAccount(to: b.personal.id) == .switched(finishingTurns: 0), "switch back")
        try require(!b.switching() && b.supervisor.isRunning(agent),
                    "switching back ends the switch and leaves the turn running: \(b.state())")
        try require(b.supervisor.switchAccount(to: b.work.id) == .switched(finishingTurns: 1), "re-issue")
        try require(b.switching() && !b.rows().contains { $0.switchStalled }, "a re-issued switch starts fresh: \(b.state())")
        b.supervisor.finishAccountSwitch(.claudeCode)
        try require(!b.switching(), "Move now ends the switch at once: \(b.state())")
        try await waitFor("the turn continues on Work, got \(b.script.folders(agent))") {
            b.script.folders(agent).last == b.folder(b.work) && !b.supervisor.isRunning(agent)
        }
    }

    // 5. The retired process never reports its exit.
    await run("5 a process that never exits does not hold the switch") { b in
        let agent = b.spawn()
        let deaf = Deaf([.turnStarted(threadId: "t", turnId: "stuck")])
        b.script.set(agent, deaf)
        try require(b.supervisor.send("work", to: agent), "send refused")
        try await waitFor("the turn runs") { b.supervisor.isRunning(agent) }
        _ = b.supervisor.switchAccount(to: b.work.id)
        b.supervisor.finishAccountSwitch(.claudeCode)
        try require(!b.switching() && deaf.stopCount > 0, "Move now must not wait for the exit: \(b.state())")
        try await waitFor("the next turn runs on Work") {
            b.script.folders(agent).last == b.folder(b.work) && !b.supervisor.isRunning(agent)
        }
    }

    // 6. A usage-paused agent whose old process is still bound.
    await run("6 a usage-paused agent is at a boundary") { b in
        let agent = b.spawn()
        let deaf = Deaf([
            .turnStarted(threadId: "t", turnId: "spent"),
            .turnCompleted(threadId: "t", turnId: "spent", outcome: .failed,
                           errorMessage: "You've hit your 5-hour limit · resets 1:40am (America/Toronto)"),
        ])
        b.script.set(agent, deaf)
        try require(b.supervisor.send("work", to: agent), "send refused")
        try await waitFor("the agent pauses for usage") { b.supervisor.usagePause(for: agent) != nil }
        _ = b.supervisor.switchAccount(to: b.work.id)
        try await waitFor("still switching on a paused agent: \(b.state())") { !b.switching() && deaf.stopCount > 0 }
        try await waitFor("the pause resumes on Work, got \(b.script.folders(agent))") {
            b.supervisor.usagePause(for: agent) == nil && b.script.folders(agent).last == b.folder(b.work)
        }
    }

    // 7. A turn waiting on a person does not hold the switch, and is not stopped.
    await run("7 a turn waiting on a person does not hold the switch") { b in
        let agent = b.spawn()
        let deaf = Deaf([
            .turnStarted(threadId: "t", turnId: "ask"),
            .requestOpened(threadId: "t", requestId: "r1", kind: .commandExecutionApproval),
        ])
        b.script.set(agent, deaf)
        try require(b.supervisor.send("work", to: agent), "send refused")
        try await waitFor("the request is open") { b.supervisor.turnSnapshot(for: agent).map { "\($0.state)".contains("needsAction") } == true }
        _ = b.supervisor.switchAccount(to: b.work.id)
        try await waitFor("a pending request holds the switch: \(b.state())", timeout: 2) { !b.switching() }
        try require(deaf.stopCount == 0, "the question stays open")
    }

    // 8. Automatic fallback is not a switch: no "Switching…" on the account in use.
    await run("8 a fallback move is not a switch in progress") { b in
        _ = b.supervisor.switchAccount(to: b.work.id)
        b.supervisor.accountFallbackPreference = true
        try (b.folder(b.work) + "\n").write(to: claudeBin.appendingPathComponent("exhausted.txt"), atomically: true, encoding: .utf8)
        let agent = b.spawn()
        try require(b.supervisor.send("PLAIN spend work", to: agent), "send refused")
        try await waitFor("the agent moves to Personal and finishes") {
            b.script.folders(agent).last == b.folder(b.personal) && !b.supervisor.isRunning(agent)
                && b.supervisor.records[agent]?.latestTerminalEvent?.outcome == .succeeded
        }
        try require(!b.switching(), "Settings shows a switch nobody started: \(b.state())")
        try require(b.rows().contains { $0.id == b.personal.id && $0.canSwitch }, "Personal stays switchable: \(b.state())")
    }

    // 9. Both subscriptions spent (what was reported): the switch still ends,
    //    nothing bounces between them, and switching back is immediate.
    await run("9 both accounts spent") { b in
        b.supervisor.accountFallbackPreference = true
        b.supervisor.accountSwitchDeadline = 1
        let paused = b.spawn(), retrying = b.spawn()
        // One turn is mid-retry when both accounts run out.
        try require(b.supervisor.send("RETRYSTUCK spend", to: retrying), "send refused")
        try await waitFor("the first turn is retrying") { b.supervisor.turnPresence(for: retrying)?.retry != nil }
        try (b.folder(b.personal) + "\n" + b.folder(b.work) + "\n")
            .write(to: claudeBin.appendingPathComponent("exhausted.txt"), atomically: true, encoding: .utf8)
        // Reset times far ahead, so no pause comes due while the case runs.
        try "You've hit your 5-hour limit · resets 1:40am (America/Toronto)"
            .write(to: claudeBin.appendingPathComponent("limit-line.txt"), atomically: true, encoding: .utf8)
        try require(b.supervisor.send("PLAIN spend", to: paused), "send refused")
        try await waitFor("the agent pauses for usage") { b.supervisor.usagePause(for: paused) != nil }
        _ = b.supervisor.switchAccount(to: b.work.id)
        try await waitFor("switching to a spent account never ends: \(b.state())") { !b.switching() }
        try await waitFor("both agents settle") { !b.supervisor.isRunning(paused) && !b.supervisor.isRunning(retrying) }
        let launches = b.script.folders(paused).count + b.script.folders(retrying).count
        try await Task.sleep(for: .seconds(2))
        try require(b.script.folders(paused).count + b.script.folders(retrying).count == launches && launches <= 8,
                    "spent accounts must not be looped on: \(launches) launches, then more")
        try require(!b.switching() && b.rows().contains { $0.id == b.personal.id && $0.canSwitch }, "Personal stays switchable: \(b.state())")
        _ = b.supervisor.switchAccount(to: b.personal.id)
        try await waitFor("switching back never ends: \(b.state())") { !b.switching() }
    }

    guard failures.isEmpty else {
        throw Failure(description: "\(failures.count) of \(caseNumber) cases failed:\n  " + failures.joined(separator: "\n  "))
    }
    print("account-switch-stuck-check: PASS (\(caseNumber) cases)")
}
