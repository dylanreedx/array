import ContinuumRevivedCore
import Foundation

@MainActor
func runClaudeLightHelperChecks() async throws {
    struct Failure: Error, CustomStringConvertible { let description: String }
    func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(description: message) }
    }
    func waitFor(_ message: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure(description: message)
    }

    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("continuum-claude-light-\(UUID())", isDirectory: true)
    let bin = root.appendingPathComponent("bin", isDirectory: true)
    let fake = try AgentSteeringQAFakes.install(.claude, in: bin)
    let account = root.appendingPathComponent("config", isDirectory: true)
    try FileManager.default.createDirectory(at: account, withIntermediateDirectories: true)
    let environment = ProcessInfo.processInfo.environment
    let optIn = "CONTINUUM_CLAUDE_LIGHT_HELPERS"
    let originalPath = environment["PATH"] ?? "/usr/bin:/bin"
    setenv("PATH", "\(bin.path):\(originalPath)", 1)
    defer {
        setenv("PATH", originalPath, 1)
        if let value = environment[optIn] { setenv(optIn, value, 1) } else { unsetenv(optIn) }
        try? FileManager.default.removeItem(at: root)
    }
    try expect(ClaudeAgentRunner.liveResolvedCommand().executable == fake.path, "Claude fixture resolution failed")
    let capture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("ContinuumRevivedCoreChecks/Fixtures/claude-delegation-two-agents.jsonl")
    try FileManager.default.copyItem(at: capture, to: bin.appendingPathComponent("replay.jsonl"))
    let supervisor = AgentSupervisor(store: AgentStore(applicationSupportDirectory: root), makeRunner: { launch in
        var isolated = launch
        isolated.accountConfigDirectory = account.path
        return AgentSupervisor.productionRunner(for: isolated)
    })
    guard let settings = UserDefaults(suiteName: root.lastPathComponent) else {
        throw Failure(description: "could not create fixture settings")
    }
    defer {
        supervisor.stopAll()
        settings.removePersistentDomain(forName: root.lastPathComponent)
    }
    settings.set(false, forKey: AgentManagedModeConfig.enabledKey)
    supervisor.configureManagedMode(defaults: settings)
    var replies: [AgentID: String] = [:]
    var outcomes: [AgentID: TurnOutcome] = [:]
    var chips: Set<AgentID> = []
    let observation = supervisor.addDeliveredEventObserver { id, event in
        if case let .contentDelta(_, _, .assistant, delta) = event { replies[id, default: ""] += delta }
        if case let .turnCompleted(_, _, outcome, _) = event { outcomes[id] = outcome }
        if case let .childAgentSpawned(_, child, _, _, _, _, _) = event { chips.insert(AgentID(rawValue: child)) }
    }
    defer { supervisor.removeDeliveredEventObserver(observation) }

    func spawn() -> AgentID {
        supervisor.spawn(role: nil, prompt: nil, cwd: root, harness: .claudeCode,
                         model: "anthropic/claude-haiku-4-5-20251001", thinking: "low")
    }
    func children(of lead: AgentID) -> [AgentID] {
        supervisor.records.values.filter { $0.parentAgentID == lead }.map(\.id)
    }

    unsetenv(optIn)
    let regular = spawn()
    try expect(supervisor.send("LIGHTREVIEW", to: regular), "default lead refused prompt")
    try await waitFor("default lead did not finish") { outcomes[regular] == .completed }
    try expect(children(of: regular).isEmpty && !AgentSteeringQAFakes.argv(in: bin).contains("--agents"),
               "light helpers were enabled by default")
    supervisor.stop(regular)

    if environment["CONTINUUM_QA_CLAUDE_LIGHT_BASELINE"] != "1" { setenv(optIn, "1", 1) }
    let before = AgentSteeringQAFakes.spawnCount(in: bin)
    let lead = spawn()
    try expect(supervisor.records[lead]?.mode == .free, "fixture lead did not take Free mode from Settings")
    try expect(supervisor.send("LIGHTREVIEW", to: lead), "opted-in lead refused prompt")
    try await waitFor("opted-in lead did not finish") { outcomes[lead] == .completed }
    let registered = AgentSteeringQAFakes.argv(in: bin).contains("--agents")
    try await waitFor("opted-in lead did not create two visible native helpers (registered: \(registered))") {
        children(of: lead).count == 2
    }
    let helpers = children(of: lead)
    try await waitFor("native helper lost its chip, read-only transcript, or completion") {
        helpers.allSatisfy { id in
            supervisor.records[id]?.capabilities == .observedReadOnly && chips.contains(id)
                && !(replies[id] ?? "").isEmpty && outcomes[id] == .completed
        }
    }
    try expect(AgentSteeringQAFakes.spawnCount(in: bin) == before + 1, "native helpers launched separate Claude processes")
    let args = AgentSteeringQAFakes.argv(in: bin)
    guard let flag = args.firstIndex(of: "--agents"), flag + 1 < args.count,
          let definition = try JSONSerialization.jsonObject(with: Data(args[flag + 1].utf8)) as? [String: [String: Any]],
          let reviewer = definition["array-light-reviewer"] else {
        throw Failure(description: "Claude did not receive the reviewer definition")
    }
    try expect(reviewer["tools"] as? [String] == ["Read", "Grep", "Glob"]
               && reviewer["model"] as? String == "inherit" && reviewer["maxTurns"] as? Int == 8,
               "light reviewer did not receive the bounded read-only definition")
    try expect(AgentSteeringQAFakes.configDirectories(in: bin).last == account.path,
               "light lead lost its configured account")

    supervisor.stop(lead)
    settings.set(true, forKey: AgentManagedModeConfig.enabledKey)
    let managed = spawn()
    try expect(supervisor.records[managed]?.mode == .managed, "fixture lead did not take Managed mode from Settings")
    try expect(supervisor.send("LIGHTREVIEW", to: managed), "Managed lead refused prompt")
    try await waitFor("Managed lead did not finish") { outcomes[managed] == .completed }
    try expect(children(of: managed).isEmpty && !AgentSteeringQAFakes.argv(in: bin).contains("--agents"),
               "the experiment leaked into Managed mode")
    print("Claude light helpers passed: opt-in Free lead, two read-only mirrored helpers in one CLI, Managed unchanged")
}
