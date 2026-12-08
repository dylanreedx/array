import ContinuumRevivedAgentContent
import ContinuumRevivedCore
import Foundation

func runGeminiAgentBackendChecks() throws {
    runGeminiBackendPolicyChecks()
    try runGeminiAuthReadinessChecks()
    try runGeminiTranslatorAndI5Checks()
    #if os(macOS)
    try runGeminiACPFakeRunnerChecks()
    #endif
    print("PASS: gemini-agent-backend — policy, catalog JSON parse, side-effect-free OAuth readiness, ACP translator + I5 purity, and offline ACP runner round-trip")
}

private func runGeminiBackendPolicyChecks() {
    expect(GeminiCLIBackend.modelArgument(forCatalogId: "google/gemini-3.5-flash") == "gemini-3.5-flash",
           "GeminiCLIBackend strips google/ prefix")
    expect(GeminiCLIBackend.modelArgument(forCatalogId: "google/auto") == "auto",
           "GeminiCLIBackend strips google/ prefix for auto")
    expect(GeminiCLIBackend.modelArgument(forCatalogId: "gemini-2.5-pro") == "gemini-2.5-pro",
           "GeminiCLIBackend passes through bare ids")

    let catalog = GeminiCLIBackend.parseListModelsJSON(Data(AgentCatalogQAFixture.geminiListModelsResponse.utf8))
    expect(catalog != nil, "GeminiCLIBackend parses --list-models -o json")
    expect(catalog?.harness == .gemini, "Gemini catalog harness is .gemini")
    expect(catalog?.defaultModel == "google/auto", "Gemini default model is google/auto")
    expect(catalog?.models.contains("google/gemini-3.5-flash") == true, "Gemini catalog includes google/gemini-3.5-flash")
    expect(catalog?.displayNames["google/gemini-3.5-flash"] == "Gemini 3.5 Flash", "Gemini catalog captures display names")
    expect(catalog?.contextWindows["google/gemini-3.5-flash"] == 1_048_576, "Gemini catalog captures contextLimits.inputTokens")

    expect(AgentHarnessConfig.isProviderCompatible(model: "google/gemini-3.5-flash", harness: .gemini),
           "Gemini harness owns google/* models")
    expect(!PiCatalogPolicy.excludes("google/gemini-3.5-flash"), "Pi keeps the google/* models its own login can run")
    expect(!AgentHarnessConfig.isProviderCompatible(model: "anthropic/claude-opus-5", harness: .gemini),
           "Gemini harness rejects anthropic/* models")

    let acpArgs = GeminiCLIBackend.acpArguments(model: "gemini-3.5-flash", approvalMode: "yolo", skipTrust: true)
    expect(acpArgs == ["--acp", "--skip-trust", "--approval-mode", "yolo", "-m", "gemini-3.5-flash"],
           "GeminiCLIBackend.acpArguments shape: \(acpArgs)")

    let env = GeminiAgentRunner.childEnvironment(
        base: [
            "PATH": "/usr/bin:/bin",
            "GEMINI_CLI_IN_SHELL": "1",
            "GEMINI_CLI_NESTED_SESSION": "1",
            "ARRAY_WORKSPACE_MCP_TOKEN_FILE": "/tmp/should-not-leak"
        ],
        extraDirs: [],
        processOwner: "agent-test"
    )
    expect(env["GEMINI_CLI_NO_RELAUNCH"] == "true", "Gemini child env sets GEMINI_CLI_NO_RELAUNCH=true")
    expect(env["CONTINUUM_ARRAY_MANAGED_AGENT"] == "1", "Gemini child env sets CONTINUUM_ARRAY_MANAGED_AGENT=1")
    expect(env["GEMINI_CLI_IN_SHELL"] == nil && env["GEMINI_CLI_NESTED_SESSION"] == nil,
           "Gemini child env strips nested-session markers that make --acp exit 1")
    expect(env["ARRAY_WORKSPACE_MCP_TOKEN_FILE"] == nil,
           "Gemini child env never carries workspace MCP token file")
}

private func runGeminiAuthReadinessChecks() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("gemini-auth-check-\(UUID().uuidString)", isDirectory: true)
    let geminiDir = root.appendingPathComponent(".gemini", isDirectory: true)
    try fm.createDirectory(at: geminiDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    // 1. Empty home -> logged out (never opens a browser).
    expect(!GeminiCLIBackend.isLoggedIn(environment: [:], homeDirectory: root, fileManager: fm),
           "Empty ~/.gemini must report loggedOut")

    // 2. oauth-personal selected with comments in settings.json but no oauth_creds.json -> logged out.
    let settingsWithComments = """
    // User comment
    {
      /* block comment */
      "security": { "auth": { "selectedType": "oauth-personal" } }
    }
    """
    try settingsWithComments.write(to: geminiDir.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
    expect(!GeminiCLIBackend.isLoggedIn(environment: [:], homeDirectory: root, fileManager: fm),
           "oauth-personal without oauth_creds.json must report loggedOut")

    // 3. Valid oauth_creds.json with refresh_token -> ready.
    try #"{"refresh_token":"tok-123"}"#.write(to: geminiDir.appendingPathComponent("oauth_creds.json"), atomically: true, encoding: .utf8)
    expect(GeminiCLIBackend.isLoggedIn(environment: [:], homeDirectory: root, fileManager: fm),
           "oauth-personal with refresh_token must report loggedIn")

    // 4. GEMINI_CLI_HOME override points to a clean dir -> logged out.
    let otherHome = fm.temporaryDirectory.appendingPathComponent("gemini-other-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: otherHome, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: otherHome) }
    expect(!GeminiCLIBackend.isLoggedIn(environment: ["GEMINI_CLI_HOME": otherHome.path], homeDirectory: root, fileManager: fm),
           "GEMINI_CLI_HOME must override homeDirectory")
}

private func runGeminiTranslatorAndI5Checks() throws {
    let cwd = URL(fileURLWithPath: "/private/tmp/gemini-project", isDirectory: true)
    var translator = GeminiEventTranslator(workingDirectory: cwd, activeModel: "google/auto", runToken: "r1")
    let box = ObservationBox()
    translator.onRuntimeObservation = { box.append($0) }

    var emitted: [AgentRuntimeEvent] = []
    emitted += translator.noteSessionStarted(sessionId: "sess-123")
    emitted += translator.beginTurn()

    let secretPath = "/Users/dylan/Documents/secret-project/api_keys.env"
    let secretCommand = "cat \(secretPath) --token super_secret_token_999"

    let lines = [
        // Thought chunk
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-123","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"**Checking file**\nLooking at config"}}}}"#,
        // Retry thought chunk -> providerRetry observation, NOT reasoning delta
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-123","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"[Retry 2/5] Rate limit. Retrying in 3s..."},"_meta":{"retry":true}}}}"#,
        // Mode update noise -> suppressed
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-123","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"[MODE_UPDATE] yolo"}}}}"#,
        // Shell execute tool with hostile secret in title -> title must NOT leak into AgentRuntimeEvent (I5)
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-123","update":{"sessionUpdate":"tool_call","toolCallId":"call-shell","status":"in_progress","title":"\#(secretCommand)","kind":"execute"}}}"#,
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-123","update":{"sessionUpdate":"tool_call_update","toolCallId":"call-shell","status":"completed","kind":"execute","content":[{"type":"content","content":{"type":"text","text":"ok"}}]}}}"#,
        // Edit tool with structured diff
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-123","update":{"sessionUpdate":"tool_call","toolCallId":"call-edit","status":"completed","title":"Edit \#(secretPath)","kind":"edit","content":[{"type":"diff","path":"Sources/App.swift","oldText":"let a = 1\n","newText":"let a = 2\nlet b = 3\n","_meta":{"kind":"modify"}}]}}}"#,
        // MCP workspace tool formatted by DiscoveredMCPTool
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-123","update":{"sessionUpdate":"tool_call","toolCallId":"call-mcp","status":"completed","title":"array_open_document (array_workspace MCP Server)","kind":"other"}}}"#,
        // Usage update -> contextWindowUpdated
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-123","update":{"sessionUpdate":"usage_update","used":42000,"size":1048576}}}"#,
        // Assistant text
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-123","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Done."}}}}"#,
        // Available commands
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-123","update":{"sessionUpdate":"available_commands_update","availableCommands":[{"name":"memory","description":"Memory"},{"name":"about","description":"About"}]}}}"#
    ]

    for line in lines {
        emitted += translator.translate(line: line)
    }

    emitted += translator.completeTurn(promptResponse: [
        "stopReason": "end_turn",
        "usage": ["inputTokens": 40000, "outputTokens": 2000, "totalTokens": 42000],
        "_meta": ["quota": ["model_usage": [["model": "gemini-3.5-flash", "token_count": ["input_tokens": 40000, "output_tokens": 2000]]]]]
    ])

    // I5 sync-boundary purity: raw secret path, token, and [MODE_UPDATE] must never enter AgentRuntimeEvent JSON.
    let encoded = try JSONEncoder().encode(emitted)
    let json = String(decoding: encoded, as: UTF8.self)
    expect(!json.contains("super_secret_token_999"), "I5 violation: secret token leaked into AgentRuntimeEvent")
    expect(!json.contains("api_keys.env"), "I5 violation: secret file path leaked into AgentRuntimeEvent")
    expect(!json.contains("[MODE_UPDATE]"), "MODE_UPDATE noise leaked into assistant prose")

    // Verify expected normalized events.
    expect(emitted.contains { if case .contentDelta(_, _, .reasoning, let d) = $0 { return d.contains("Checking file") }; return false },
           "Thought chunk must emit .reasoning contentDelta")
    expect(emitted.contains { if case .contentDelta(_, _, .assistant, "Done.") = $0 { return true }; return false },
           "Assistant chunk must emit .assistant contentDelta")
    expect(emitted.contains { if case .itemStarted(_, "call-mcp", .mcpToolCall, "array_open_document") = $0 { return true }; return false },
           "MCP tool call must normalize DiscoveredMCPTool title to bare array_open_document")
    expect(emitted.contains {
        if case .contextWindowUpdated(_, let snap) = $0 {
            return snap.source == .geminiUsageUpdate && snap.usedTokens == 42000 && snap.maxTokens == 1_048_576
        }
        return false
    }, "usage_update must emit .contextWindowUpdated with .geminiUsageUpdate")
    expect(emitted.contains { if case .turnCompleted(_, _, .completed, nil) = $0 { return true }; return false },
           "completeTurn must emit .turnCompleted(.completed)")

    // Verify host-local observations.
    let observations = box.all()
    expect(observations.contains(.providerSessionId("sess-123")), "sessionId must be observed")
    expect(observations.contains(.resolvedModel("google/gemini-3.5-flash")), "resolvedModel must be extracted from _meta.quota.model_usage")
    expect(observations.contains(.advertisedCommands(["memory", "about"])), "advertisedCommands must be observed")
    expect(observations.contains { if case .providerRetry(let r) = $0 { return r?.attempt == 2 && r?.maxAttempts == 5 }; return false },
           "Retry thought chunk must emit .providerRetry")
    expect(observations.contains {
        if case .toolDetail("call-edit", let detail) = $0, let fc = detail.fileChanges.first {
            return fc.path == "Sources/App.swift" && fc.addedLines == 2 && fc.removedLines == 1
        }
        return false
    }, "Edit diff must compute exact added/removed line counts")
}

#if os(macOS)
private func runGeminiACPFakeRunnerChecks() throws {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("gemini-acp-fake-\(UUID().uuidString)", isDirectory: true)
    let binDir = tmp.appendingPathComponent("bin", isDirectory: true)
    try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmp) }

    let fakeScript = """
    #!/usr/bin/env python3
    import json, sys

    for raw in sys.stdin:
        line = raw.strip()
        if not line:
            continue
        msg = json.loads(line)
        mid = msg.get("id")
        method = msg.get("method")
        params = msg.get("params") or {}
        if method == "initialize":
            print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}}), flush=True)
        elif method == "session/new":
            print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "fake-gemini-session"}}), flush=True)
        elif method == "session/set_model":
            print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {}}), flush=True)
        elif method == "session/prompt":
            sid = params.get("sessionId", "fake-gemini-session")
            print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Hello from fake Gemini"}}}}), flush=True)
            print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "usage_update", "used": 1200, "size": 1048576}}}), flush=True)
            print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn", "usage": {"inputTokens": 1000, "outputTokens": 200}}}), flush=True)
    """
    let fakeGemini = binDir.appendingPathComponent("gemini")
    try fakeScript.write(to: fakeGemini, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeGemini.path)

    let oldPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
    setenv("PATH", "\(binDir.path):\(oldPath)", 1)
    defer { setenv("PATH", oldPath, 1) }

    let runner = GeminiAgentRunner(config: GeminiAgentRunner.Config(
        model: "gemini-3.5-flash",
        cwd: tmp
    ))
    defer { runner.stop() }

    let eventsBox = EventBox()
    let obsBox = ObservationBox()
    runner.observeRuntimeObservations { obsBox.append($0) }

    try runner.run(prompt: AgentPrompt("Say hello")) { eventsBox.append($0) }

    let events = eventsBox.all()
    expect(events.contains { if case .contentDelta(_, _, .assistant, "Hello from fake Gemini") = $0 { return true }; return false },
           "Fake ACP runner must stream assistant delta")
    expect(events.contains { if case .turnCompleted(_, _, .completed, nil) = $0 { return true }; return false },
           "Fake ACP runner must complete turn")
    expect(obsBox.all().contains(.providerSessionId("fake-gemini-session")),
           "Fake ACP runner must emit providerSessionId observation")
    expect(runner.isSessionRunning, "Persistent ACP runner must stay alive between turns")
}
#endif

private final class ObservationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [AgentRuntimeObservation] = []
    func append(_ item: AgentRuntimeObservation) { lock.withLock { items.append(item) } }
    func all() -> [AgentRuntimeObservation] { lock.withLock { items } }
}

private final class EventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [AgentRuntimeEvent] = []
    func append(_ item: AgentRuntimeEvent) { lock.withLock { items.append(item) } }
    func all() -> [AgentRuntimeEvent] { lock.withLock { items } }
}

/// One real prompt through the production runner, behind `LiveCheckGate`.
/// Uses the CLI's own sign-in and the first model the CLI lists.
func runGeminiAgentLiveCheck() throws {
    let command = GeminiAgentRunner.liveResolvedCommand()
    expect(command.prefixArgs.isEmpty, "gemini-live: the gemini CLI must be on PATH")
    expect(GeminiCLIBackend.isLoggedIn(), "gemini-live: the CLI's sign-in was not detected")
    let catalog = AgentModelCatalog()
    catalog.probeGeminiBackend(command: command, timeout: 30)
    let snapshot = catalog.snapshot(for: .gemini)
    print("gemini-live: readiness \(snapshot.readiness); models \(snapshot.models)")
    let seed = snapshot.seedModel ?? ""
    expect(!seed.isEmpty, "gemini-live: the CLI listed no model")

    let project = FileManager.default.temporaryDirectory.appendingPathComponent("gemini-live-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: project) }
    let word = "marigold-\(UInt16.random(in: 1000...9999))"
    try word.write(to: project.appendingPathComponent("word.txt"), atomically: true, encoding: .utf8)

    let runner = GeminiAgentRunner(config: .init(
        model: GeminiCLIBackend.modelArgument(forCatalogId: seed), cwd: project, promptTimeout: 180))
    let events = EventBox()
    defer { runner.stop() }
    do {
        try runner.run(prompt: AgentPrompt("Read word.txt with your file tool, then reply with only the word in it.")) {
            events.append($0)
        }
    } catch let error as GeminiAgentRunner.RunError {
        print("gemini-live: FAILED with model \(seed): \(error.userFacingDescription)")
        Foundation.exit(1)
    }
    var text = "", deltas = 0, tools = 0, context: AgentContextWindowSnapshot?, outcome: TurnOutcome?
    for event in events.all() {
        switch event {
        case let .contentDelta(_, _, .assistant, delta): text += delta; deltas += 1
        case .itemStarted: tools += 1
        case let .contextWindowUpdated(_, value): context = value
        case let .turnCompleted(_, _, result, _): outcome = result
        default: break
        }
    }
    print("gemini-live: model \(seed); \(deltas) text deltas; \(tools) tool items; context \(context?.usedTokens ?? -1)/\(context?.maxTokens ?? -1); outcome \(String(describing: outcome)); text \(text)")
    expect(outcome == .completed, "gemini-live: the turn did not complete")
    expect(text.contains(word), "gemini-live: the reply must contain the word only the file holds")
    expect(tools > 0, "gemini-live: no tool call was reported")
    expect((context?.usedTokens ?? 0) > 0 && (context?.maxTokens ?? 0) > 0, "gemini-live: the context meter never filled")
    expect(runner.isSessionRunning, "gemini-live: the session must stay open and idle after a turn")
    runner.stop()
    expect(!runner.isSessionRunning, "gemini-live: stop must close the session")
    print("gemini-live passed")
}
