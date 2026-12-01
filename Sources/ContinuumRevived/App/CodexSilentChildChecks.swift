import AppKit
import ContinuumRevivedAgentContent
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// `--codex-silent-child-check`: a Codex sub-agent that never reports finishing
/// does not hold its parent for good, and one that is still writing is not cut.
/// The production supervisor and Codex runner drive a fake `codex app-server`.
@MainActor
func runCodexSilentChildChecks() async throws {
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
    func run(_ name: String, _ body: () async throws -> Void) async {
        cases += 1
        do { try await body(); print("codex-silent-child-check: \(name): PASS") }
        catch { failures.append("\(name): \(error)"); print("codex-silent-child-check: \(name): FAIL \(error)") }
        fflush(stdout)
    }

    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory.appendingPathComponent("array-codex-child-\(UUID().uuidString)", isDirectory: true)
    let bin = root.appendingPathComponent("bin", isDirectory: true)
    try fileManager.createDirectory(at: root.appendingPathComponent("support"), withIntermediateDirectories: true)
    _ = try AgentSteeringQAFakes.install(.codex, in: bin)
    let saved = ["PATH", "CONTINUUM_APP_SUPPORT", "CLAUDE_CONFIG_DIR", "CODEX_HOME", "CONTINUUM_CODEX_TRANSPORT"]
        .map { ($0, ProcessInfo.processInfo.environment[$0]) }
    setenv("PATH", "\(bin.path):\(ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")", 1)
    setenv("CONTINUUM_APP_SUPPORT", root.appendingPathComponent("support").path, 1)
    setenv("CLAUDE_CONFIG_DIR", root.appendingPathComponent("claude-config").path, 1)
    setenv("CODEX_HOME", root.appendingPathComponent("codex-home").path, 1)
    unsetenv("CONTINUUM_CODEX_TRANSPORT")
    guard let settings = QAIsolatedDefaults(isolatedSuiteName: "array.qa.codex-child.\(UUID().uuidString)") else {
        throw Failure(description: "no isolated defaults suite")
    }
    let shippedBounds = CodexAgentRunner.silentChildBounds
    defer {
        CodexAgentRunner.silentChildBounds = shippedBounds
        for (key, value) in saved { if let value { setenv(key, value, 1) } else { unsetenv(key) } }
        settings.removePersistentDomain(forName: settings.suiteDomainName)
        FakeCLILifecycleChecks.terminate(in: bin)
        try? fileManager.removeItem(at: root)
    }
    let model = ManagedModeChecks.model
    AgentModelCatalog.shared.resetForQA(snapshot: .init(harness: .codex, readiness: .ready, models: [model],
        displayNames: [model: "Fixture"], contextWindows: [model: 200_000]))
    let fixture = try WorkspaceAPIChecks.makeFixture(settings: settings)
    defer { fixture.tearDown() }
    let supervisor = fixture.delegate.qaAgentSupervisor
    defer { supervisor.stopAll() }

    func received(_ text: String) -> Bool {
        AgentSteeringQAFakes.receivedFrames(in: bin).contains { frame in
            guard frame["method"] as? String == "turn/start",
                  let input = (frame["params"] as? [String: Any])?["input"] as? [[String: Any]] else { return false }
            return input.contains { ($0["text"] as? String)?.contains(text) == true }
        }
    }
    /// A parent turn that delegates, with a follow-up queued behind it.
    func delegate(_ shape: String, next: String) async throws -> (parent: AgentID, child: AgentID, began: Date) {
        let id = supervisor.spawn(role: nil, prompt: nil, cwd: root, harness: .codex, model: model,
                                  thinking: AgentModelConfig.resolvedFromDefaults(harness: .codex).thinking)
        let began = Date()
        try require(supervisor.send("\(shape) delegate", to: id), "send refused")
        let accepted = await supervisor.accept(.queue(AgentPrompt(next)), for: id)
        try require(accepted == .accepted, "the follow-up was refused: \(accepted)")
        try await waitFor("the sub-agent never appeared") { !supervisor.children(of: id).isEmpty }
        return (id, supervisor.children(of: id)[0], began)
    }
    func stillWaiting(_ id: AgentID, until elapsed: TimeInterval, since began: Date, next: String) async throws {
        while Date().timeIntervalSince(began) < elapsed {
            try require(supervisor.isRunning(id) && !received(next),
                        "the parent gave up on its sub-agent after \(Date().timeIntervalSince(began)) s")
            try await Task.sleep(for: .milliseconds(50))
        }
    }
    func released(_ id: AgentID, _ next: String) async throws {
        try await waitFor("the parent is still held and \"\(next)\" never ran", timeout: 12) { received(next) }
        try await waitFor("the follow-up did not finish", timeout: 12) { !supervisor.isRunning(id) }
    }

    await run("1 a sub-agent that never starts releases its parent") {
        CodexAgentRunner.silentChildBounds = (1.5, 30)
        let turn = try await delegate("ORPHAN", next: "PLAIN after orphan")
        try await stillWaiting(turn.parent, until: 1.0, since: turn.began, next: "PLAIN after orphan")
        try await released(turn.parent, "PLAIN after orphan")
        try await waitFor("the sub-agent is still working: \(String(describing: supervisor.turnPresence(for: turn.child)?.phase))") {
            supervisor.turnPresence(for: turn.child)?.isLive != true
        }
    }

    await run("2 a sub-agent that is still writing is left to finish") {
        CodexAgentRunner.silentChildBounds = (0.8, 1.5)
        let turn = try await delegate("BUSYCHILD", next: "PLAIN after busy")
        try await stillWaiting(turn.parent, until: 2.5, since: turn.began, next: "PLAIN after busy")
        try await released(turn.parent, "PLAIN after busy")
        try await waitFor("the sub-agent settled as \(String(describing: supervisor.turnPresence(for: turn.child)?.phase))") {
            supervisor.turnPresence(for: turn.child)?.settleCause == .completed
        }
    }

    await run("3 a started sub-agent gets the longer wait, then releases its parent") {
        CodexAgentRunner.silentChildBounds = (0.5, 3)
        let turn = try await delegate("MUTECHILD", next: "PLAIN after mute")
        try await stillWaiting(turn.parent, until: 2.2, since: turn.began, next: "PLAIN after mute")
        try await released(turn.parent, "PLAIN after mute")
        try await waitFor("the silent sub-agent is still working") {
            supervisor.turnPresence(for: turn.child)?.isLive == false
        }
    }

    await run("4 a parent held by a silent sub-agent reads as stalled, and Stop frees it") {
        CodexAgentRunner.silentChildBounds = (30, 30)
        supervisor.turnStallWindows = AgentStallWindows(launch: 1, silentModel: 1.5, openWork: 30)
        supervisor.turnStallSweepInterval = 0.1
        supervisor.interruptGrace = 0.4
        let id = supervisor.spawn(role: nil, prompt: nil, cwd: root, harness: .codex, model: model,
                                  thinking: AgentModelConfig.resolvedFromDefaults(harness: .codex).thinking)
        let tile = AgentContextCompactionTileFixture.makeAttachedTile(
            supervisor: supervisor, id: id, tileID: UUID(), scratch: root.appendingPathComponent(UUID().uuidString))
        defer { tile.window.orderOut(nil); tile.tile.detach() }
        try require(supervisor.send("MUTECHILD delegate", to: id), "send refused")
        try await waitFor("the parent's turn ends while its process is held") {
            supervisor.isRunning(id) && supervisor.turnPresence(for: id)?.settleCause == .completed
        }
        try require(supervisor.turnStalls[id] == nil, "flagged at once")
        try await waitFor("a parent held by a silent sub-agent was never marked stalled") { supervisor.turnStalls[id] != nil }
        try await waitFor("the tile offers: \(tile.tile.qaStallNotice)") {
            tile.tile.qaStallNotice == ["No output for 1 min", "Stop"]
        }
        try require(tile.tile.qaPressStallNotice("Stop"), "Stop did not press")
        try await waitFor("Stop did not free the parent", timeout: 12) { !supervisor.isRunning(id) }
        try await waitFor("the notice stayed after Stop") { tile.tile.qaStallNotice.isEmpty && supervisor.turnStalls[id] == nil }
        try await waitFor("the sub-agent is still working") {
            supervisor.children(of: id).allSatisfy { supervisor.turnPresence(for: $0)?.isLive != true }
        }
        // Stop settles the child, and the stopped session's own teardown would
        // settle it again: it must end exactly once.
        try await Task.sleep(for: .seconds(1))
        let ends = supervisor.children(of: id).map { supervisor.records[$0]?.latestTerminalEvent?.sequence ?? 0 }
        try require(ends == [1], "the sub-agent was settled \(ends) times")
    }

    await run("5 a sub-agent writing only command output is never cut") {
        CodexAgentRunner.silentChildBounds = (0.8, 1.5)
        let turn = try await delegate("DELTACHILD", next: "PLAIN after delta")
        try await stillWaiting(turn.parent, until: 2.5, since: turn.began, next: "PLAIN after delta")
        try await released(turn.parent, "PLAIN after delta")
        try await waitFor("the sub-agent settled as \(String(describing: supervisor.turnPresence(for: turn.child)?.phase))") {
            supervisor.turnPresence(for: turn.child)?.settleCause == .completed
        }
    }

    await run("6 a turn with no sub-agent does not wake while it waits") {
        CodexAgentRunner.silentChildBounds = shippedBounds
        let release = bin.appendingPathComponent("quiet-release")
        try? fileManager.removeItem(at: release)
        let id = supervisor.spawn(role: nil, prompt: nil, cwd: root, harness: .codex, model: model,
                                  thinking: AgentModelConfig.resolvedFromDefaults(harness: .codex).thinking)
        try require(supervisor.send("QUIET alone", to: id), "send refused")
        try await waitFor("the turn never reached the CLI") { received("QUIET alone") }
        try await Task.sleep(for: .milliseconds(300))
        let before = CodexAgentRunner.childWaitWakesForQA.count
        try await Task.sleep(for: .milliseconds(2600))
        let woke = CodexAgentRunner.childWaitWakesForQA.count - before
        fileManager.createFile(atPath: release.path, contents: nil)
        try await waitFor("the turn did not finish") { !supervisor.isRunning(id) }
        try? fileManager.removeItem(at: release)
        try require(woke == 0, "the idle turn woke \(woke) times in 2.6 s")
    }

    try require(failures.isEmpty, "codex-silent-child-check failed:\n" + failures.joined(separator: "\n"))
    print("codex-silent-child-check: PASS (\(cases) cases)")
}
