import ContinuumRevivedAgentContent
import ContinuumRevivedCore
import Foundation
import os

@MainActor
func runHelperNamesChecks() async throws {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }
    guard Bundle.main.bundleIdentifier != AppChannel.prodBundleIdentifier else {
        throw Failure(description: "The helper naming check requires a dev binary")
    }
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory
        .appendingPathComponent("array-helper-names-\(UUID().uuidString)", isDirectory: true)
    let bin = root.appendingPathComponent("bin", isDirectory: true)
    try fileManager.createDirectory(at: bin, withIntermediateDirectories: true)
    let appSupport = ProcessInfo.processInfo.environment["CONTINUUM_APP_SUPPORT"]
    let path = ProcessInfo.processInfo.environment["PATH"]
    let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"]
    let transport = ProcessInfo.processInfo.environment["CONTINUUM_CODEX_TRANSPORT"]
    func restoreEnv(_ key: String, _ value: String?) {
        if let value { setenv(key, value, 1) } else { unsetenv(key) }
    }
    defer {
        FakeCLILifecycleChecks.terminate(in: bin)
        restoreEnv("CONTINUUM_APP_SUPPORT", appSupport)
        restoreEnv("PATH", path)
        restoreEnv("CODEX_HOME", codexHome)
        restoreEnv("CONTINUUM_CODEX_TRANSPORT", transport)
        try? fileManager.removeItem(at: root)
    }

    let codexCases = [
        ("child", "Audit permission inheritance"),
        ("ui", "Review payroll navigation"),
        ("diagnose", "Diagnose Sparkle bundle failures"),
        ("step2 part2", "Reconcile accounting totals part 2"),
        ("review121late", "Review source mapping group 121"),
    ]
    let liveParentThread = "33333333-3333-4333-8333-333333333333"
    let rolloutCase = codexCases.count - 1
    let rolloutFixture = codexCases[rolloutCase]
    let fixtureCodexHome = root.appendingPathComponent("codex-home", isDirectory: true)
    try installHelperNamesCodex(in: bin, cases: codexCases, parentThread: liveParentThread)
    try installHelperNamesRollout(home: fixtureCodexHome, root: root,
                                  parentThread: liveParentThread, childThread: "child-\(rolloutCase)",
                                  call: "spawn-\(rolloutCase)", label: rolloutFixture.0, task: rolloutFixture.1 + ".")
    setenv("PATH", "\(bin.path):\(path ?? "/usr/bin:/bin")", 1)
    let isolatedCodexHome = fixtureCodexHome.path
    setenv("CODEX_HOME", isolatedCodexHome, 1)
    setenv("CONTINUUM_CODEX_TRANSPORT", "app-server", 1)

    let support = root.appendingPathComponent("support", isDirectory: true)
    setenv("CONTINUUM_APP_SUPPORT", support.path, 1)
    let store = AgentStore(applicationSupportDirectory: support)
    func makeSupervisor(
        titler: PiAgentRunner.ResolvedCommand? = nil
    ) -> AgentSupervisor {
        let supervisor = AgentSupervisor(
            store: store,
            makeRunner: { launch in
                if launch.record.parentAgentID == nil, launch.record.harness == .codex {
                    return AgentSupervisor.codexRunner(
                        for: launch.record, codexHome: isolatedCodexHome,
                        hostInstructions: HostLaunchInstructions(sources: []))
                }
                return ScriptedAgentRunner(script: [])
            },
            warn: { _ in },
            nameTitlerCommand: { $0 == .claudeCode ? titler : nil },
            claudeSessionTitle: { _, _ in nil },
            codexRestoredContextSnapshot: { _ in nil })
        supervisor.codexRestoreHomeForQA = fixtureCodexHome
        return supervisor
    }
    let supervisor = makeSupervisor()
    defer { supervisor.stopAll() }
    let codex = AgentCatalogQAFixture.codex
    let claude = AgentCatalogQAFixture.claude
    AgentModelCatalog.shared.resetForQA(snapshot: codex)
    AgentModelCatalog.shared.resetForQA(snapshot: claude)
    guard let codexModel = codex.seedModel, let claudeModel = claude.seedModel else {
        throw Failure(description: "The offline catalogues have no seed model")
    }

    var failures: [String] = []
    func check(_ writer: AgentSupervisor, _ id: AgentID, before: String,
               after: String, source: AgentDisplayNameSource) throws {
        let saved = try store.load(id: id)
        let memory = writer.records[id]
        let observed = saved.map { "\($0.displayName) [\($0.displayNameSource.rawValue)]" } ?? "<missing>"
        print("helper-names: \(before) → \(observed)")
        guard saved?.displayName == after, saved?.displayNameSource == source,
              memory?.displayName == after, memory?.displayNameSource == source else {
            failures.append("\(before) → \(observed), expected \(after) [\(source.rawValue)] in store and supervisor")
            return
        }
    }

    let codexLead = supervisor.spawn(role: nil, prompt: nil, cwd: root,
                                     harness: .codex, model: codexModel, thinking: "medium")
    guard supervisor.send("Start the naming fixtures", to: codexLead),
          await waitUntil(timeout: 10, pollInterval: 0.02, {
              supervisor.children(of: codexLead).count == codexCases.count
          }) else {
        throw Failure(description: "The Codex app-server frames did not create all five observed records")
    }
    let rolloutID = AgentID(rawValue: AgentRecord.observedChildID(
        parentAgentID: codexLead.rawValue, toolUseID: "spawn-\(rolloutCase)"))
    let liveRolloutLanded = await waitUntil(timeout: 5, pollInterval: 0.02) {
        supervisor.records[rolloutID]?.displayName == rolloutFixture.1
    }
    // The fake withholds terminal frames until this exact live rollout lookup
    // has a chance to land. The task for this case never appears on the wire.
    try Data().write(to: root.appendingPathComponent("release-codex"))
    if !liveRolloutLanded { failures.append("Codex did not name the running child from its private rollout") }
    guard await waitUntil(timeout: 5, pollInterval: 0.02, { !supervisor.isRunning(codexLead) }) else {
        throw Failure(description: "The offline Codex parent did not settle after all children ended")
    }
    for (index, fixture) in codexCases.enumerated() {
        let id = AgentID(rawValue: AgentRecord.observedChildID(
            parentAgentID: codexLead.rawValue, toolUseID: "spawn-\(index)"))
        try check(supervisor, id, before: fixture.0, after: fixture.1, source: .prompt)
    }

    let app = try WorkspaceAPIChecks.makeFixture(configureDelegate: { $0.agentSupervisor = supervisor })
    defer { app.tearDown() }
    let claudeLead = supervisor.spawn(role: nil, prompt: nil, cwd: app.pbRoot,
                                     harness: .claudeCode, model: claudeModel, thinking: "medium",
                                     projectId: app.projectPb, projectRoot: app.pbRoot)
    supervisor.setWorkspaceToolsEnabled(agentID: claudeLead, true)
    app.api.approvalHandler = { _ in .allowForSession }
    let boilerplate = "Array repo (Swift, SwiftPM). Read CLAUDE.md first. You are a helper."
    guard let claudeCall = try helperNamesClaudeRequest(
        title: boilerplate, brief: boilerplate + " Implement sidebar personalization.",
        id: "toolu_helper_names"),
        let observed = supervisor.handleSpawnRequest(claudeCall, from: claudeLead)
    else { throw Failure(description: "The Claude Agent announcement did not create an observed record") }
    try check(supervisor, observed, before: boilerplate, after: "Implement sidebar personalization", source: .prompt)

    func delegate(task: String, title: String, key: String) throws -> AgentID {
        let reply = app.api.dispatch(agentId: claudeLead, requestId: key, op: "agent.delegate", payload: [
            "task": task, "title": title, "idempotencyKey": key,
            "presentation": ["camera": "preserve"]
        ])
        guard case let .result(result) = reply, let child = result["childAgentId"]?.string,
              let uuid = UUID(uuidString: child) else {
            throw Failure(description: "array_delegate did not create a record: \(reply)")
        }
        return AgentID(rawValue: uuid)
    }

    let genericTitle = "Map source columns and validate"
    var groupIDs: [AgentID] = []
    for group in [37, 61, 93] {
        let task = group == 93 ? "You are assigned group 93. Map source columns." : "Map source columns for group \(group)."
        let id = try delegate(task: task, title: genericTitle, key: "call_group_\(group)")
        groupIDs.append(id)
        try check(supervisor, id, before: "\(genericTitle) (group \(group))",
                  after: "Map source columns group \(group)", source: .prompt)
    }

    let explicitTitle = "Check Sparkle bundle signature"
    let explicitID = try delegate(task: "Verify the Sparkle bundle signature.", title: explicitTitle, key: "call_explicit")
    try check(supervisor, explicitID, before: "explicit \(explicitTitle)", after: explicitTitle, source: .agent)
    let proactive = app.api.dispatch(agentId: claudeLead, requestId: "bad-proactive-title", op: "agent.update", payload: [
        "agentId": explicitID.rawValue.uuidString, "displayName": "diagnose", "nameIntent": "proactive"
    ])
    guard case let .error(error) = proactive, error.code == .invalidRequest else {
        throw Failure(description: "The helper accepted a one-word proactive rename: \(proactive)")
    }
    let requested = app.api.dispatch(agentId: claudeLead, requestId: "requested-title", op: "agent.update", payload: [
        "agentId": explicitID.rawValue.uuidString, "displayName": "Sparkle", "nameIntent": "requested"
    ])
    guard case .result = requested, supervisor.beginNameGeneration(agentID: explicitID) == nil else {
        throw Failure(description: "A requested helper rename was refused or could be regenerated: \(requested)")
    }
    try check(supervisor, explicitID, before: "requested rename Sparkle", after: "Sparkle", source: .requested)
    let delegated = groupIDs + [explicitID]
    guard await waitUntil(timeout: 5, pollInterval: 0.02, {
        delegated.allSatisfy { !supervisor.isRunning($0) }
    }) else { throw Failure(description: "The offline delegated turns did not settle") }

    // Recreate old disk values without accessing the user's store.
    for (id, name, source) in [
        (groupIDs[0], genericTitle, AgentDisplayNameSource.generated),
        (groupIDs[1], boilerplate, AgentDisplayNameSource.prompt),
    ] {
        guard var old = try store.load(id: id) else { throw Failure(description: "Cannot seed a historical name") }
        old.displayName = name
        old.displayNameSource = source
        old.helperNaming = nil
        try store.upsert(old)
    }
    guard supervisor.rename(agentID: groupIDs[2], to: "child") else {
        throw Failure(description: "The person's deliberate one-word rename failed")
    }

    // Old Codex records used .manual for provider labels. The exact provider
    // call id, child id, and label in a private rollout identify this old write.
    let parentThread = "11111111-1111-4111-8111-111111111111"
    let childThread = "22222222-2222-4222-8222-222222222222"
    let legacyCall = "call_helper_legacy"
    let oldLead = AgentID(rawValue: UUID())
    let oldChild = AgentID(rawValue: AgentRecord.observedChildID(parentAgentID: oldLead.rawValue, toolUseID: legacyCall))
    let now = Date()
    try store.upsert(AgentRecord(
        id: oldLead, displayName: "Legacy Codex lead", harness: .codex,
        model: codexModel, thinking: "medium", cwd: root.path,
        createdAt: now, lastActivityAt: now, codexThreadId: parentThread))
    try store.upsert(AgentRecord(
        id: oldChild, displayName: "child", harness: .codex,
        model: codexModel, thinking: "medium", cwd: root.path,
        parentAgentID: oldLead, capabilities: .observedReadOnly,
        createdAt: now, lastActivityAt: now))
    let oldBrief = "Audit permission inheritance."
    try installHelperNamesRollout(home: fixtureCodexHome, root: root,
                                  parentThread: parentThread, childThread: childThread,
                                  call: legacyCall, label: "child", task: oldBrief)

    let restored = makeSupervisor()
    _ = restored.restore()
    let legacyCodexRenamed = await waitUntil(timeout: 5, pollInterval: 0.02) {
        restored.records[oldChild]?.displayNameSource == .prompt
    }
    if !legacyCodexRenamed { failures.append("The old Codex record did not finish migrating on load") }
    try check(restored, groupIDs[0], before: "legacy \(genericTitle) [generated]",
              after: "Map source columns group 37", source: .prompt)
    try check(restored, groupIDs[1], before: "legacy \(boilerplate) [prompt]",
              after: "Map source columns group 61", source: .prompt)
    try check(restored, groupIDs[2], before: "person's rename child [manual]", after: "child", source: .manual)
    try check(restored, oldChild, before: "legacy Codex child [manual]", after: "Audit permission inheritance", source: .prompt)

    func runOneShot(
        label: String, task: String, output: String?,
        expected: String, source: AgentDisplayNameSource, rename: String? = nil
    ) async throws {
        let fixtureBin = bin.appendingPathComponent(label)
        let fake = try FakeTitlerCLI(
            binDirectory: fixtureBin, harness: .claudeCode,
            log: root.appendingPathComponent("titler-\(label)"),
            behavior: output.map(FakeTitlerCLI.Behavior.succeed) ?? .fail)
        let writer = makeSupervisor(titler: fake.command)
        defer {
            writer.stopAll()
            fake.release()
            FakeCLILifecycleChecks.terminate(in: fixtureBin)
        }
        if rename != nil { try fake.hold() }
        let parent = writer.spawn(role: nil, prompt: nil, cwd: root,
                                  harness: .claudeCode, model: claudeModel, thinking: "medium")
        guard let request = try helperNamesClaudeRequest(title: label, brief: task, id: "toolu_\(label)"),
              let child = writer.handleSpawnRequest(request, from: parent),
              await waitUntil(timeout: 5, pollInterval: 0.02, {
                  fileManager.fileExists(atPath: fake.log.appendingPathComponent("started-1").path)
              }) else {
            throw Failure(description: "\(label): the production one-shot did not start for the observed helper")
        }
        guard fake.recorded("stdin", 1)?.contains(String(task.dropLast())) == true else {
            throw Failure(description: "\(label): the one-shot did not receive the actual task")
        }
        if let rename {
            guard writer.rename(agentID: child, to: rename) else {
                throw Failure(description: "A person's rename did not replace the provisional name")
            }
            fake.release()
        }
        guard await waitUntil(timeout: 5, pollInterval: 0.02, { writer.qaActiveNameGenerationCount == 0 }) else {
            throw Failure(description: "\(label): the fixture one-shot did not settle")
        }
        let titlerResult = output.map { "titler said \($0)" } ?? "titler failed"
        try check(writer, child, before: "\(label), \(titlerResult)", after: expected, source: source)
    }
    try await runOneShot(label: "navigation", task: "Review payroll navigation for overdue links.",
                         output: "Inspect payroll navigation", expected: "Inspect payroll navigation", source: .generated)
    try await runOneShot(label: "group", task: "Map source columns for group 49.",
                         output: genericTitle, expected: "Map source columns group 49", source: .prompt)
    try await runOneShot(label: "shard", task: "Decide schema fields for group 4.",
                         output: "Follow assigned shard instructions", expected: "Decide schema fields group 4", source: .prompt)
    try await runOneShot(label: "failed", task: "Diagnose Sparkle bundle failures.",
                         output: nil, expected: "Diagnose Sparkle bundle failures", source: .prompt)
    try await runOneShot(label: "manual-race", task: "Review payroll navigation for overdue links.",
                         output: "Inspect payroll navigation", expected: "Payroll", source: .manual, rename: "Payroll")
    guard failures.isEmpty else { throw Failure(description: failures.joined(separator: "\n")) }
}

/// Claude announces an already-running child through the real Agent tool frame.
private func helperNamesClaudeRequest(title: String, brief: String, id: String) throws -> SpawnRequest? {
    let frame: [String: Any] = [
        "type": "assistant", "session_id": "fixture-session",
        "message": ["content": [[
            "type": "tool_use", "name": "Agent", "id": id,
            "input": ["description": title, "subagent_type": "general-purpose", "prompt": brief]
        ]]]
    ]
    let request = OSAllocatedUnfairLock(initialState: Optional<SpawnRequest>.none)
    var translator = ClaudeEventTranslator()
    translator.onSpawnRequest = { call in request.withLock { $0 = call } }
    let line = try JSONSerialization.data(withJSONObject: frame)
    _ = translator.translate(line: String(decoding: line, as: UTF8.self))
    return request.withLock { $0 }
}

/// A private rollout uses the observed child identity persisted by old Codex.
private func installHelperNamesRollout(
    home: URL, root: URL, parentThread: String, childThread: String, call: String, label: String, task: String
) throws {
    let sessions = home.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    let timestamp = ISO8601DateFormatter().string(from: Date())
    let args = try JSONSerialization.data(withJSONObject: ["task_name": label, "message": task])
    let frames: [[String: Any]] = [
        ["type": "session_meta", "payload": ["id": parentThread, "cwd": root.path, "timestamp": timestamp]],
        ["type": "response_item", "payload": [
            "type": "function_call", "name": "spawn_agent", "call_id": call,
            "arguments": String(decoding: args, as: UTF8.self)
        ]],
        ["type": "event_msg", "payload": [
            "type": "sub_agent_activity", "event_id": call, "kind": "started",
            "agent_thread_id": childThread, "agent_path": "/root/\(label)"
        ]],
    ]
    let text = try frames.map { frame in
        String(decoding: try JSONSerialization.data(withJSONObject: frame), as: UTF8.self)
    }.joined(separator: "\n") + "\n"
    try text.write(to: sessions.appendingPathComponent("rollout-2026-11-27T00-00-00-\(parentThread).jsonl"),
                   atomically: true, encoding: .utf8)
}

/// The offline app-server sends start frames, child inputs and raw spawn calls
/// on both sides of an announcement. The last child has only rollout evidence.
@MainActor
private func installHelperNamesCodex(in bin: URL, cases: [(String, String)], parentThread: String) throws {
    let fixture: [String: Any] = ["parent": parentThread, "cases": cases.map { [$0.0, $0.1] }]
    let data = try JSONSerialization.data(withJSONObject: fixture)
    try data.write(to: bin.appendingPathComponent("cases.json"))
    let source = #"""
    #!/usr/bin/env python3
    import json, pathlib, sys

    def emit(method, **params):
        print(json.dumps({"method": method, "params": params}), flush=True)

    fixture = json.loads(pathlib.Path(__file__).with_name("cases.json").read_text())
    parent = fixture["parent"]

    def spawn_brief(i, title):
        emit("rawResponseItem/completed", threadId=parent, item={
            "type":"function_call", "name":"spawn_agent", "call_id":f"spawn-{i}",
            "arguments":json.dumps({"message":title + "."})
        })

    for line in sys.stdin:
        message = json.loads(line)
        if "id" not in message:
            continue
        method = message.get("method")
        result = {}
        if method == "thread/start":
            result = {"thread": {"id": parent}}
        if method == "turn/start":
            result = {"turn": {"id": "parent-turn"}}
        print(json.dumps({"id": message["id"], "result": result}), flush=True)
        if method != "turn/start":
            continue
        emit("turn/started", threadId=parent, turn=result["turn"])
        cases = fixture["cases"]
        for i, (label, title) in enumerate(cases):
            child = f"child-{i}"
            if i == 1:
                spawn_brief(i, title)
            emit("item/started", threadId=parent, turnId="parent-turn", item={
                "type":"subAgentActivity", "kind":"started", "id":f"spawn-{i}",
                "agentThreadId":child, "agentPath":"/root/" + label.replace(" ", "_"),
                "agentNickname":"Fixture nickname"
            })
            emit("turn/started", threadId=child, turn={"id":child})
            if i == 2:
                spawn_brief(i, title)
            elif i == len(cases) - 1:
                while not pathlib.Path("release-codex").exists():
                    fixture_pause(0.02)
            elif i != 1:
                emit("item/started", threadId=child, turnId=child, item={
                    "type":"userMessage", "id":f"brief-{i}",
                    "content":[{"type":"text", "text":title + "."}]
                })
            emit("turn/completed", threadId=child, turn={"id":child, "status":"completed"})
        emit("turn/completed", threadId=parent, turn={"id":"parent-turn", "status":"completed"})
    """#
    let executable = bin.appendingPathComponent("codex")
    try FakeCLILifecycleChecks.protectPython(source).write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
}
