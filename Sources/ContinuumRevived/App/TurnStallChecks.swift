import AppKit
import ContinuumRevivedAgentContent
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// A turn that stays alive and writes only what the check tells it to.
private final class MuteRunner: AgentRunning, @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var sink: (@Sendable (AgentRuntimeEvent) -> Void)?
    private var received: [String] = []
    private var stops = 0
    private let opening: [AgentRuntimeEvent]
    init(_ opening: [AgentRuntimeEvent] = [.turnStarted(threadId: "t", turnId: "long")]) { self.opening = opening }

    func run(prompt: AgentPrompt, onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) throws {
        lock.withLock { received.append(prompt.text); sink = onEvent }
        opening.forEach(onEvent)
        gate.wait()
        throw AgentRunStopped(detail: nil)
    }
    func send(_ event: AgentRuntimeEvent) { lock.withLock { sink }?(event) }
    func stop() { lock.withLock { stops += 1 }; gate.signal() }
    func observeSpawnRequests(_ handler: @escaping @Sendable (SpawnRequest) -> Void) {}
    func observeRuntimeObservations(_ handler: @escaping @Sendable (AgentRuntimeObservation) -> Void) {}
    var prompts: [String] { lock.withLock { received } }
    var stopCount: Int { lock.withLock { stops } }
}

/// `--turn-stall-check`: a live turn that goes silent reads as stalled after its
/// window, offers Stop and Retry, recovers when output resumes, and is never
/// stopped by Array. The Claude cases run the production runner against a fake
/// `claude` process; the window cases script the runner seam.
@MainActor
func runTurnStallChecks() async throws {
    struct Failure: Error, CustomStringConvertible { let description: String }
    var failures: [String] = []
    var cases = 0
    func require(_ condition: Bool, _ message: String) throws { if !condition { throw Failure(description: message) } }
    func waitFor(_ message: @autoclosure () -> String, timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure(description: message())
    }
    /// True for the whole duration, sampled.
    func holds(_ duration: TimeInterval, _ message: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            try require(condition(), message)
            try await Task.sleep(for: .milliseconds(50))
        }
    }
    func run(_ name: String, _ body: () async throws -> Void) async {
        cases += 1
        do { try await body(); print("turn-stall-check: \(name): PASS") }
        catch { failures.append("\(name): \(error)"); print("turn-stall-check: \(name): FAIL \(error)") }
        fflush(stdout)
    }

    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory.appendingPathComponent("array-turn-stall-\(UUID().uuidString)", isDirectory: true)
    let bin = root.appendingPathComponent("bin", isDirectory: true)
    try fileManager.createDirectory(at: root.appendingPathComponent("support"), withIntermediateDirectories: true)
    _ = try AgentSteeringQAFakes.install(.claude, in: bin)
    let saved = ["PATH", "CONTINUUM_APP_SUPPORT", "CLAUDE_CONFIG_DIR", "CODEX_HOME"].map { ($0, ProcessInfo.processInfo.environment[$0]) }
    setenv("PATH", "\(bin.path):\(ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")", 1)
    setenv("CONTINUUM_APP_SUPPORT", root.appendingPathComponent("support").path, 1)
    setenv("CLAUDE_CONFIG_DIR", root.appendingPathComponent("claude-config").path, 1)
    setenv("CODEX_HOME", root.appendingPathComponent("codex-home").path, 1)
    guard let settings = QAIsolatedDefaults(isolatedSuiteName: "array.qa.turn-stall.\(UUID().uuidString)") else {
        throw Failure(description: "no isolated defaults suite")
    }
    defer {
        for (key, value) in saved { if let value { setenv(key, value, 1) } else { unsetenv(key) } }
        settings.removePersistentDomain(forName: settings.suiteDomainName)
        FakeCLILifecycleChecks.terminate(in: bin)
        try? fileManager.removeItem(at: root)
    }
    let model = ManagedModeChecks.model
    AgentModelCatalog.shared.resetForQA(snapshot: .init(harness: .claudeCode, readiness: .ready, models: [model],
        displayNames: [model: "Fixture"], contextWindows: [model: 200_000]))
    AgentModelCatalog.shared.resetForQA(snapshot: .init(harness: .codex, readiness: .ready, models: [model],
        displayNames: [model: "Fixture"], contextWindows: [model: 200_000]))
    let fixture = try WorkspaceAPIChecks.makeFixture(settings: settings)
    defer { fixture.tearDown() }
    fixture.api.approvalHandler = { _ in .allowForSession }

    func spawn(_ supervisor: AgentSupervisor, _ harness: AgentHarness = .claudeCode) -> AgentID {
        supervisor.spawn(role: nil, prompt: nil, cwd: root, harness: harness, model: model,
                         thinking: AgentModelConfig.resolvedFromDefaults(harness: harness).thinking)
    }
    func quicken(_ supervisor: AgentSupervisor) {
        supervisor.turnStallWindows = AgentStallWindows(streaming: 1.2, silentModel: 3, openWork: 4.5)
        supervisor.turnStallSweepInterval = 0.1
        supervisor.interruptGrace = 0.4
    }
    let production = fixture.delegate.qaAgentSupervisor
    quicken(production)
    defer { production.stopAll() }
    let release = bin.appendingPathComponent("quiet-release")
    func received() -> [String] {
        AgentSteeringQAFakes.receivedFrames(in: bin).compactMap { frame in
            let message = frame["message"] as? [String: Any]
            return (message?["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined()
                ?? message?["content"] as? String
        }
    }
    func inspected(_ id: AgentID) -> (state: String?, detail: String?) {
        let reply = fixture.api.dispatch(agentId: fixture.agentId, requestId: UUID().uuidString, op: "agent.inspect",
                                         payload: ["agentId": id.rawValue.uuidString])
        guard case let .result(object) = reply else { return ("error: \(reply)", nil) }
        let liveness = object["liveness"]?.object
        return (liveness?["state"]?.string, liveness?["detail"]?.string)
    }
    /// A real Claude turn gone quiet, on a real tile, past its window.
    func stalledClaude(_ prompt: String) async throws -> (AgentID, (tile: ManagedAgentTileNSView, window: NSWindow)) {
        try? fileManager.removeItem(at: release)
        let id = spawn(production)
        let tile = AgentContextCompactionTileFixture.makeAttachedTile(supervisor: production, id: id, tileID: UUID(),
                                                                      scratch: root.appendingPathComponent(UUID().uuidString))
        try require(production.send(prompt, to: id), "send refused")
        try await waitFor("the turn runs") { production.turnPresence(for: id)?.isWorking == true }
        try require(production.turnStalls[id] == nil, "flagged at once")
        try await waitFor("a silent live turn was never marked stalled") { production.turnStalls[id] != nil }
        try require((production.turnPresence(for: id)?.quietInterval(now: Date()) ?? 0) >= 1.2, "flagged before the window")
        return (id, tile)
    }

    await run("1 a silent live turn stalls, is reported, and recovers") {
        let (id, tile) = try await stalledClaude("QUIET please")
        defer { tile.window.orderOut(nil); tile.tile.detach() }
        try await waitFor("the tile offers Retry and Stop: \(tile.tile.qaStallNotice)") {
            tile.tile.qaStallNotice == ["No output for 1 min", "Retry", "Stop"]
        }
        // Review stills of the stalled tile, light and dark, only when asked for.
        if let capture = ProcessInfo.processInfo.environment["CONTINUUM_TURN_STALL_CAPTURE_DIR"], !capture.isEmpty {
            let directory = URL(fileURLWithPath: capture, isDirectory: true)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            for (look, name) in [(NSAppearance.Name.aqua, "stalled-tile-light"), (.darkAqua, "stalled-tile-dark")] {
                tile.window.appearance = NSAppearance(named: look)
                try await Task.sleep(for: .milliseconds(600))
                tile.tile.layoutSubtreeIfNeeded()
                CATransaction.flush()
                if let rep = tile.tile.bitmapImageRepForCachingDisplay(in: tile.tile.bounds) {
                    tile.tile.cacheDisplay(in: tile.tile.bounds, to: rep)
                    try rep.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent("\(name).png"))
                }
            }
        }
        try require(tile.tile.qaPresenceTailOverride == "No output for 1 min · stalled",
                    "the transcript tail says: \(tile.tile.qaPresenceTailOverride ?? "nothing")")
        let api = inspected(id)
        try require(api.state == "stalled" && api.detail == "No output for 1 min", "agent.inspect says \(api)")
        try await holds(1.5, "Array stopped or restarted a stalled turn on its own") {
            production.isRunning(id) && received().filter { $0.contains("QUIET please") }.count == 1
        }
        try Data().write(to: release)
        try await waitFor("the stall outlived the output") { production.turnStalls[id] == nil && !production.isRunning(id) }
        try require(production.turnPresence(for: id)?.settleCause == .completed, "the turn did not finish by itself")
        try await waitFor("the notice stayed after recovery") { tile.tile.qaStallNotice.isEmpty }
        try require(inspected(id).state != "stalled", "agent.inspect still says stalled")
    }

    await run("2 frames that become no event still count as output") {
        try? fileManager.removeItem(at: release)
        let id = spawn(production)
        try require(production.send("ARGS please", to: id), "send refused")
        try await waitFor("the turn runs") { production.turnPresence(for: id)?.isWorking == true }
        try await holds(3, "a process streaming tool arguments was marked stalled") {
            production.isRunning(id) && production.turnStalls[id] == nil
        }
        try Data().write(to: release)
        try await waitFor("the turn finishes") { !production.isRunning(id) }
    }

    await run("3 Retry interrupts the hung turn and asks it to carry on") {
        let (id, tile) = try await stalledClaude("QUIET then retry")
        defer { tile.window.orderOut(nil); tile.tile.detach() }
        try await waitFor("no Retry chip") { tile.tile.qaStallNotice.contains("Retry") }
        try require(tile.tile.qaPressStallNotice("Retry"), "Retry did not press")
        try await waitFor("the continuation never reached the CLI: \(received().suffix(3))", timeout: 15) {
            received().contains(AgentSupervisor.stalledContinuationPrompt)
        }
        try await waitFor("the replacement turn did not finish", timeout: 15) { !production.isRunning(id) }
        try require(production.turnStalls[id] == nil && tile.tile.qaStallNotice.isEmpty, "the stall stayed after Retry")
    }

    await run("4 Stop ends the hung turn as the person's own stop") {
        let (id, tile) = try await stalledClaude("QUIET then stop")
        defer { tile.window.orderOut(nil); tile.tile.detach() }
        try await waitFor("no Stop chip") { tile.tile.qaStallNotice.contains("Stop") }
        let before = received().count
        try require(tile.tile.qaPressStallNotice("Stop"), "Stop did not press")
        try await waitFor("Stop did not end the turn", timeout: 15) { !production.isRunning(id) }
        try require(production.turnPresence(for: id)?.settleCause == .stoppedByUser,
                    "settled as \(String(describing: production.turnPresence(for: id)?.phase))")
        try await holds(0.8, "Stop sent another message") { received().count == before && !production.isRunning(id) }
        try require(production.turnStalls[id] == nil && tile.tile.qaStallNotice.isEmpty, "the stall stayed after Stop")
    }

    func scripted(_ name: String, _ runner: MuteRunner, harness: AgentHarness = .claudeCode,
                  _ body: (AgentSupervisor, AgentID) async throws -> Void) async throws {
        let supervisor = AgentSupervisor(store: AgentStore(applicationSupportDirectory: root.appendingPathComponent(name)),
                                         makeRunner: { _ in runner })
        quicken(supervisor)
        defer { supervisor.stopAll() }
        let id = spawn(supervisor, harness)
        try require(supervisor.send("first words", to: id), "send refused")
        try await waitFor("the turn is live") { supervisor.turnPresence(for: id)?.isLive == true && !runner.prompts.isEmpty }
        try await body(supervisor, id)
    }

    await run("5 a long quiet tool call is not flagged early") {
        let runner = MuteRunner()
        try await scripted("tool", runner) { supervisor, id in
            runner.send(.itemStarted(threadId: "t", itemId: "build", kind: .commandExecution, title: "swift build"))
            try await holds(3.2, "a quiet tool call was flagged inside its window") { supervisor.turnStalls[id] == nil }
            try await waitFor("a tool call silent past its window was never flagged") { supervisor.turnStalls[id]?.openWork == true }
            runner.send(.itemCompleted(threadId: "t", itemId: "build", kind: .commandExecution, status: .completed))
            try await waitFor("the stall outlived the tool's result", timeout: 0.5) { supervisor.turnStalls[id] == nil }
            try await waitFor("silence after the tool was never flagged") { supervisor.turnStalls[id]?.openWork == false }
            try require(runner.stopCount == 0, "Array stopped the turn")
        }
    }

    await run("6 a model that streams nothing gets the longer window") {
        let runner = MuteRunner()
        try await scripted("codex", runner, harness: .codex) { supervisor, id in
            try await holds(2.2, "a quiet Codex model was flagged at Claude's window") { supervisor.turnStalls[id] == nil }
            try await waitFor("a Codex turn silent past its window was never flagged") { supervisor.turnStalls[id] != nil }
        }
    }

    await run("7 waiting on a person is not a stall") {
        let runner = MuteRunner()
        try await scripted("approval", runner) { supervisor, id in
            runner.send(.requestOpened(threadId: "t", requestId: "r1", kind: .commandExecutionApproval))
            try await holds(5.5, "a turn waiting on an approval was flagged") { supervisor.turnStalls[id] == nil }
        }
    }

    await run("8 a turn that never started retries the original message") {
        let runner = MuteRunner([])
        try await scripted("starting", runner) { supervisor, id in
            try await waitFor("a launch that never answered was never flagged") { supervisor.turnStalls[id] != nil }
            try require(supervisor.retryStalledTurn(id), "Retry refused")
            try await waitFor("the original message was not sent again: \(runner.prompts)") {
                runner.prompts == ["first words", "first words"]
            }
            try require(runner.stopCount == 1, "stops: \(runner.stopCount)")
            try require(!supervisor.retryStalledTurn(id), "Retry acted on a turn that is not stalled")
        }
    }

    try require(failures.isEmpty, "turn-stall-check failed:\n" + failures.joined(separator: "\n"))
    print("turn-stall-check: PASS (\(cases) cases)")
}
