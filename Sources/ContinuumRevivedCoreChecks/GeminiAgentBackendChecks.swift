import ContinuumRevivedAgentContent
import ContinuumRevivedCore
import Foundation

func runGeminiAgentBackendChecks() throws {
    runGeminiBackendPolicyChecks()
    try runGeminiTranslatorAndI5Checks()
    try runGeminiRecordedSessionReplay()
    #if os(macOS)
    try runGeminiReadinessChecks()
    try runGeminiACPFakeRunnerChecks()
    try runGeminiReviewWitnesses()
    #endif
    print("PASS: gemini-agent-backend — agy policy and model listing, readiness from `agy models`, ACP translator + I5 purity, recorded agy session replay, and offline agy ACP runner (new, resume, load fallback, strict model, signed out)")
}

private func runGeminiBackendPolicyChecks() {
    expect(GeminiCLIBackend.executableName == "agy", "the Gemini harness runs Antigravity's agy")
    expect(GeminiCLIBackend.modelArgument(forCatalogId: "google/gemini-4-hydrogen-low") == "gemini-4-hydrogen-low",
           "GeminiCLIBackend strips the google/ prefix")
    expect(GeminiCLIBackend.modelArgument(forCatalogId: "gemini-4-neon-high") == "gemini-4-neon-high",
           "GeminiCLIBackend passes bare ids through")
    expect(GeminiCLIBackend.modelArgument(
        forCatalogId: "google/gemini-4-neon",
        thinking: "high",
        supportedEfforts: ["low", "medium", "high", "xhigh"]) == "gemini-4-neon-high",
           "GeminiCLIBackend reconstructs exact agy modelId from base model + thinking")
    expect(GeminiCLIBackend.modelArgument(
        forCatalogId: "google/gemini-4-carbon",
        thinking: "xhigh",
        supportedEfforts: ["low", "medium", "high"]) == "gemini-4-carbon-medium",
           "unsupported thinking falls back to medium when available")
    expect(GeminiCLIBackend.modelArgument(
        forCatalogId: "google/gemini-pro-orchestrator-neon",
        thinking: "high",
        supportedEfforts: []) == "gemini-pro-orchestrator-neon",
           "standalone Gemini models pass through without an effort suffix")

    // The recorded `agy models` listing: effort-suffixed families collapse to
    // base models with canonical effortLevels; standalone Orchestrator models
    // stay standalone; Claude rows stay on Claude Code.
    let catalog = AgentCatalogQAFixture.gemini
    expect(catalog.harness == .gemini && catalog.readiness == .ready, "the agy listing parses as a ready Gemini catalogue")
    expect(catalog.models == [
        "google/gemini-4-neon",
        "google/gemini-4-carbon",
        "google/gemini-4-hydrogen",
        "google/gemini-pro-orchestrator-neon",
        "google/gemini-pro-orchestrator",
        "google/gemini-pro-orchestrator-argon",
    ], "effort variants collapse into base models in agy's order: \(catalog.models)")
    expect(!catalog.models.contains { $0.contains("claude") }, "agy's Claude models must not be offered on the Gemini harness")
    expect(catalog.displayNames["google/gemini-4-neon"] == "Gemini 4 Neon", "base display name strips trailing effort tag")
    expect(catalog.displayNames["google/gemini-4-hydrogen"] == "Gemini 4 Hydrogen", "Hydrogen display name strips trailing effort tag")
    expect(catalog.displayNames["google/gemini-pro-orchestrator-neon"] == "Orchestrator (Neon)", "non-effort tags stay intact")
    expect(catalog.effortLevels["google/gemini-4-neon"] == ["low", "medium", "high", "xhigh"],
           "Neon efforts are sorted canonically: \(String(describing: catalog.effortLevels["google/gemini-4-neon"]))")
    expect(catalog.effortLevels["google/gemini-4-carbon"] == ["low", "medium", "high"],
           "Carbon efforts are sorted canonically: \(String(describing: catalog.effortLevels["google/gemini-4-carbon"]))")
    expect(catalog.effortLevels["google/gemini-4-hydrogen"] == ["low", "medium", "high", "xhigh"],
           "Hydrogen efforts are sorted canonically: \(String(describing: catalog.effortLevels["google/gemini-4-hydrogen"]))")
    expect(catalog.effortLevels["google/gemini-pro-orchestrator-neon"] == nil,
           "standalone Orchestrator models advertise no effort list")
    expect(GeminiCLIBackend.parseModelsListing("Fetching available models...\n") == nil, "a listing with no model is not a catalogue")
    expect(GeminiCLIBackend.parseModelsListing("claude-opus-5-5-high\tClaude Opus 5.5 (High)\n") == nil,
           "an account with only Claude models has no Gemini catalogue")

    // `agy usage --json` parsing: converts remaining_fraction -> used fraction,
    // reads 5h + weekly reset times, and ignores the 3p Claude/GPT group.
    let usageJSON = Data("""
    {
      "status": "SUCCESS",
      "command": {
        "name": "usage",
        "data": {
          "groups": [
            {
              "name": "Gemini Models",
              "buckets": [
                {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.39, "reset_time": "2026-12-14T15:04:11Z"},
                {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.89, "reset_time": "2026-12-09T22:37:33Z"}
              ]
            },
            {
              "name": "Claude and GPT models",
              "buckets": [
                {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 0.5, "reset_time": "2026-12-14T16:36:54Z"},
                {"id": "3p-5h", "window": "5h", "remaining_fraction": 1.0}
              ]
            }
          ]
        }
      }
    }
    """.utf8)
    let observedAt = Date(timeIntervalSince1970: 1_796_840_000)
    let quota = AgentAccountQuota.geminiUsageSnapshot(usageJSON: usageJSON, observedAt: observedAt)
    expect(quota?.harness == .gemini && quota?.source == .geminiUsageCommand, "agy usage parses as a Gemini quota snapshot")
    expect(quota?.windows.count == 2, "only Gemini 5h and weekly windows are kept: \(String(describing: quota?.windows))")
    let fiveH = quota?.window(.fiveHour)
    let sevenD = quota?.window(.sevenDay)
    expect(fiveH?.utilization.map { abs($0 - 0.11) < 0.0001 } == true && fiveH?.resetsAt != nil,
           "5h converts remaining_fraction 0.89 -> 0.11 used with reset time: \(String(describing: fiveH))")
    expect(sevenD?.utilization.map { abs($0 - 0.61) < 0.0001 } == true && sevenD?.resetsAt != nil,
           "weekly converts remaining_fraction 0.39 -> 0.61 used with reset time: \(String(describing: sevenD))")

    expect(AgentHarnessConfig.isProviderCompatible(model: "google/gemini-4-hydrogen-low", harness: .gemini),
           "the Gemini harness owns google/* models")
    expect(!PiCatalogPolicy.excludes("google/gemini-4-hydrogen-low"), "Pi keeps the google/* models its own login can run")
    expect(!AgentHarnessConfig.isProviderCompatible(model: "anthropic/claude-opus-5-5", harness: .gemini),
           "the Gemini harness rejects anthropic/* models")

    let acpArgs = GeminiCLIBackend.acpArguments()
    expect(acpArgs == ["acp", "--dangerously-skip-permissions"], "agy ACP argv: \(acpArgs)")

    let env = GeminiAgentRunner.childEnvironment(
        base: ["PATH": "/usr/bin:/bin", "ARRAY_WORKSPACE_MCP_TOKEN_FILE": "/tmp/should-not-leak"],
        extraDirs: [], processOwner: "agent-test")
    expect(env["CONTINUUM_ARRAY_MANAGED_AGENT"] == "1", "the agy child carries CONTINUUM_ARRAY_MANAGED_AGENT=1")
    expect(env["ARRAY_WORKSPACE_MCP_TOKEN_FILE"] == nil, "the agy child never carries the workspace MCP token file")
    expect(GeminiCLIBackend.signInInstruction == "run `agy` in a terminal and sign in there",
           "signed out, the user is told to sign in through agy")
}

#if os(macOS)
/// A fake `agy` that prints a short listing signed in (shorter than the QA
/// fixture, so a probe result cannot be mistaken for the fixture fallback) and
/// agy's measured signed-out refusal (exit 1) when the signed-out file exists.
private func writeFakeAgy(in binDir: URL, log: URL) throws {
    let listing = "gemini-4-hydrogen-low\tGemini 4 Hydrogen (Low)\nclaude-opus-5-5-high\tClaude Opus 5.5 (High)\ngemini-4-neon-high\tGemini 4 Neon (High)\n"
    let script = """
    #!/usr/bin/env python3
    import json, os, sys, threading, time
    args = sys.argv[1:]
    signed_out = os.path.exists(os.environ.get("AGY_FAKE_SIGNED_OUT_FILE", "/nonexistent"))
    def log(text):
        with open(\(String(reflecting: log.path)), "a") as f:
            f.write(text + "\\n")
    log("argv " + " ".join(args))
    if args[:1] == ["models"]:
        sys.stderr.write("Fetching available models...\\n")
        if signed_out:
            sys.stderr.write("Error: Please sign in to view available models. Launch the CLI without arguments to sign in.\\n")
            sys.exit(1)
        if os.path.exists(os.environ.get("AGY_FAKE_OFFLINE_FILE", "/nonexistent")):
            sys.stderr.write("Error: failed to fetch models: dial tcp: network is unreachable\\n")
            sys.exit(1)
        sys.stdout.write(\(String(reflecting: listing)))
        sys.exit(0)
    if args[:1] == ["usage"]:
        if signed_out:
            sys.stdout.write("Error: Please sign in to view usage.\\n")
            sys.exit(1)
        payload = {
            "status": "SUCCESS",
            "command": {
                "name": "usage",
                "data": {
                    "groups": [{
                        "name": "Gemini Models",
                        "buckets": [
                            {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.4, "reset_time": "2026-12-14T15:04:11Z"},
                            {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.85, "reset_time": "2026-12-09T22:37:33Z"},
                        ]
                    }]
                }
            }
        }
        sys.stdout.write(json.dumps(payload) + "\\n")
        sys.exit(0)
    if args[:1] != ["acp"]:
        sys.exit(2)
    log("pid " + str(os.getpid()))
    if os.environ.get("AGY_FAKE_LINGER"):
        # Outlives its stdin, so only a signal ends it.
        time.sleep(120)
    known = {"gemini-4-hydrogen-low", "gemini-4-neon-high"}
    def send(obj):
        print(json.dumps(obj), flush=True)
    for raw in sys.stdin:
        line = raw.strip()
        if not line:
            continue
        msg = json.loads(line)
        mid = msg.get("id")
        method = msg.get("method")
        params = msg.get("params") or {}
        log("method " + str(method) + " " + json.dumps(params.get("modelId") or params.get("sessionId") or ""))
        if method == "initialize":
            send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}})
        elif method == "session/new":
            if signed_out:
                send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32000, "message": "Authentication required"}})
            else:
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "fake-new-session"}})
        elif method == "session/resume" and params.get("sessionId") == "slow-session":
            pass
        elif method == "session/resume" and params.get("sessionId") == "busy-session":
            send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32603, "message": "Internal error: the session is busy"}})
        elif method == "session/resume":
            if params.get("sessionId") == "known-session":
                send({"jsonrpc": "2.0", "id": mid, "result": {}})
            else:
                send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32603, "message": "Failed to read session; retry, or load it with session/load"}})
        elif method == "session/load" and params.get("sessionId") == "slow-load-session":
            pass
        elif method == "session/load":
            send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32002, "message": "Session not found"}})
        elif method == "session/set_model":
            if params.get("modelId") in known:
                send({"jsonrpc": "2.0", "id": mid, "result": {}})
            else:
                send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": "Unknown model ID: " + str(params.get("modelId"))}})
        elif method == "session/prompt":
            sid = params.get("sessionId")
            text = "".join(b.get("text", "") for b in params.get("prompt", []))
            if text in ("FLOOD", "FLOODREQUESTS"):
                # Keep reading stdin while streaming, so cancels and answers never block.
                def drain():
                    while os.read(0, 65536):
                        pass
                threading.Thread(target=drain, daemon=True).start()
                for i in range(20000):
                    if text == "FLOODREQUESTS" and i % 10 == 0:
                        send({"jsonrpc": "2.0", "id": "ask-" + str(i), "method": "session/request_permission", "params": {"sessionId": sid, "toolCall": {"toolCallId": "t" + str(i), "kind": "execute"}, "options": [{"optionId": "allow", "kind": "allow_once"}, {"optionId": "deny", "kind": "reject_once"}]}})
                    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "x"}}}})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                continue
            if text == "MAXTOKENS":
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "max_tokens"}})
                continue
            if text == "CLOSESTDIN":
                # agy dies mid-turn: its stdin goes first, so a cancel cannot be written.
                os.close(0)
                log("stdin closed")
                time.sleep(0.5)
                os._exit(1)
            if text == "CANCELEXIT":
                # agy takes the cancel and closes at once, without answering the prompt.
                sys.stdin.readline()
                os._exit(0)
            if text == "NOREAD":
                # agy stops reading its stdin but still answers the prompt.
                threading.Timer(1.0, lambda: send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})).start()
                time.sleep(4)
                os._exit(0)
            if text == "CRASH":
                os._exit(1)
            if text == "ASKBARE":
                send({"jsonrpc": "2.0", "id": "bare-1", "method": "session/request_permission", "params": {"sessionId": sid, "toolCall": {"toolCallId": "t-bare", "kind": "execute"}, "options": []}})
                answer = json.loads(sys.stdin.readline())
                log("answer " + json.dumps(answer.get("result")))
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                continue
            if text == "PAUSE":
                time.sleep(0.5)
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                continue
            if text == "REFUSAL":
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "refusal"}})
                continue
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Hello from fake agy"}}}})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "usage_update", "used": 1200, "size": 1048576}}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif mid is not None:
            send({"jsonrpc": "2.0", "id": mid, "result": {}})
    """
    let fake = binDir.appendingPathComponent("agy")
    try script.write(to: fake, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
}

/// Readiness is exactly what `agy models` says: listed models mean ready, its
/// signed-out refusal means signed out. Array reads no credential file.
private func runGeminiReadinessChecks() throws {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("agy-readiness-\(UUID().uuidString)", isDirectory: true)
    let binDir = tmp.appendingPathComponent("bin", isDirectory: true)
    try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmp) }
    let log = tmp.appendingPathComponent("agy.log")
    try writeFakeAgy(in: binDir, log: log)
    let signedOutFile = tmp.appendingPathComponent("signed-out")
    setenv("AGY_FAKE_SIGNED_OUT_FILE", signedOutFile.path, 1)
    defer { unsetenv("AGY_FAKE_SIGNED_OUT_FILE") }
    let command = PiAgentRunner.ResolvedCommand(executable: binDir.appendingPathComponent("agy").path, prefixArgs: [])

    let signedIn = AgentModelCatalog()
    signedIn.probeGeminiBackend(command: command, timeout: 10)
    let ready = signedIn.snapshot(for: .gemini)
    expect(ready.readiness == .ready, "a listing from agy means ready: \(ready.readiness)")
    expect(ready.models == ["google/gemini-4-hydrogen", "google/gemini-4-neon"],
           "the live probe decomposes agy's effort-suffixed gemini rows into base models: \(ready.models)")
    expect(ready.effortLevels["google/gemini-4-hydrogen"] == ["low"]
           && ready.effortLevels["google/gemini-4-neon"] == ["high"],
           "the live probe preserves exact effort levels per base model: \(ready.effortLevels)")

    let usageReading = AgentAccountUsageProbe.readGemini(command: command, timeout: 10)
    expect(usageReading.identity?.harness == .gemini && !usageReading.signedOut,
           "readGemini returns a Gemini account identity when signed in")
    expect(usageReading.quota?.window(.fiveHour)?.utilization.map { abs($0 - 0.15) < 0.0001 } == true
           && usageReading.quota?.window(.sevenDay)?.utilization.map { abs($0 - 0.60) < 0.0001 } == true,
           "readGemini parses 5h and weekly windows from `agy usage --json`: \(String(describing: usageReading.quota))")

    try "".write(to: signedOutFile, atomically: true, encoding: .utf8)
    let signedOut = AgentModelCatalog()
    signedOut.probeGeminiBackend(command: command, timeout: 10)
    let out = signedOut.snapshot(for: .gemini)
    expect(out.readiness == .loggedOut, "agy's signed-out refusal means signed out: \(out.readiness)")
    let signedOutUsage = AgentAccountUsageProbe.readGemini(command: command, timeout: 10)
    expect(signedOutUsage.identity == nil && signedOutUsage.quota == nil && signedOutUsage.signedOut,
           "readGemini reports signedOut when agy asks to sign in")
    let probes = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
    expect(probes.components(separatedBy: "\n").filter { $0.hasPrefix("argv") }.allSatisfy {
        $0 == "argv models" || $0 == "argv usage --json"
    }, "readiness and usage run only `agy models` and `agy usage --json`: \(probes)")
}
#endif

private func runGeminiTranslatorAndI5Checks() throws {
    let cwd = URL(fileURLWithPath: "/private/tmp/gemini-project", isDirectory: true)
    var translator = GeminiEventTranslator(workingDirectory: cwd, activeModel: "google/gemini-4-hydrogen-low", runToken: "r1")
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
        // Shell execute tool with hostile secret in title -> title must NOT leak into AgentRuntimeEvent (I5)
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-123","update":{"sessionUpdate":"tool_call","toolCallId":"call-shell","status":"in_progress","title":"\#(secretCommand)","kind":"execute"}}}"#,
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-123","update":{"sessionUpdate":"tool_call_update","toolCallId":"call-shell","status":"completed","kind":"execute","content":[{"type":"content","content":{"type":"text","text":"ok"}}]}}}"#,
        // Edit tool with structured diff
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-123","update":{"sessionUpdate":"tool_call","toolCallId":"call-edit","status":"completed","title":"Edit \#(secretPath)","kind":"edit","content":[{"type":"diff","path":"Sources/App.swift","oldText":"let a = 1\n","newText":"let a = 2\nlet b = 3\n","_meta":{"kind":"modify"}}]}}}"#,
        // An MCP workspace tool in agy's shape: call_mcp_tool, kind execute, names in rawInput
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-123","update":{"sessionUpdate":"tool_call","toolCallId":"call-mcp","name":"call_mcp_tool","status":"completed","title":"MCP Tool array_open_document","kind":"execute","rawInput":{"ServerName":"array_workspace","ToolName":"array_open_document","Arguments":{"path":"\#(secretPath)"}}}}}"#,
        // agy's own session title
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-123","update":{"sessionUpdate":"session_info_update","title":"Check the config file"}}}"#,
        // Usage update -> contextWindowUpdated
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-123","update":{"sessionUpdate":"usage_update","used":42000,"size":1048576}}}"#,
        // Assistant text
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-123","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Done."}}}}"#,
        // Available commands
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-123","update":{"sessionUpdate":"available_commands_update","availableCommands":[{"name":"goal","description":"Goal"},{"name":"compact","description":"Compact"}]}}}"#
    ]

    for line in lines {
        emitted += translator.translate(line: line)
    }

    emitted += translator.completeTurn(promptResponse: [
        "stopReason": "end_turn",
        "usage": ["inputTokens": 40000, "outputTokens": 2000, "totalTokens": 42000],
    ])

    // I5 sync-boundary purity: a raw secret path or token must never enter AgentRuntimeEvent JSON.
    let encoded = try JSONEncoder().encode(emitted)
    let json = String(decoding: encoded, as: UTF8.self)
    expect(!json.contains("super_secret_token_999"), "I5 violation: secret token leaked into AgentRuntimeEvent")
    expect(!json.contains("api_keys.env"), "I5 violation: secret file path leaked into AgentRuntimeEvent")

    // Verify expected normalized events.
    expect(emitted.contains { if case .contentDelta(_, _, .reasoning, let d) = $0 { return d.contains("Checking file") }; return false },
           "Thought chunk must emit .reasoning contentDelta")
    expect(emitted.contains { if case .contentDelta(_, _, .assistant, "Done.") = $0 { return true }; return false },
           "Assistant chunk must emit .assistant contentDelta")
    expect(emitted.contains { if case .itemStarted(_, "call-mcp", .mcpToolCall, "array_open_document") = $0 { return true }; return false },
           "an agy MCP call must read as the bare array_open_document MCP tool, not a shell command")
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
    expect(observations.contains(.advertisedCommands(["goal", "compact"])), "advertisedCommands must be observed")
    expect(observations.contains(.providerTitle("Check the config file")), "agy's session title must be observed for naming")
    expect(observations.contains {
        if case .toolDetail("call-edit", let detail) = $0, let fc = detail.fileChanges.first {
            return fc.path == "Sources/App.swift" && fc.addedLines == 2 && fc.removedLines == 1
        }
        return false
    }, "Edit diff must compute exact added/removed line counts")
}

/// The recorded `agy acp` session (agy 1.5.26, Gemini 4 Hydrogen Low), replayed
/// through the production translator: what a real session produces, not what
/// a fake was written to produce.
private func runGeminiRecordedSessionReplay() throws {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/context-meter/agy-1.5.26.jsonl")
    let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
    var processes: [[String]] = []
    for line in lines {
        if line.hasPrefix(#"{"_fixture""#) { processes.append([]) } else if !processes.isEmpty { processes[processes.count - 1].append(line) }
    }
    guard processes.count == 3 else {
        expect(false, "the agy recording holds three processes, found \(processes.count)")
        return
    }

    struct Turn { var events: [AgentRuntimeEvent] = []; var response: [String: Any] = [:] }
    func replay(_ frames: [String]) -> (turns: [Turn], observations: [AgentRuntimeObservation]) {
        var translator = GeminiEventTranslator(workingDirectory: URL(fileURLWithPath: "/Users/<user>/array-scratch/gemini-smoke/ws-live"),
                                               activeModel: "google/gemini-4-hydrogen-low", runToken: "replay")
        let box = ObservationBox()
        translator.onRuntimeObservation = { box.append($0) }
        _ = translator.noteSessionStarted(sessionId: "<session>")
        var turns: [Turn] = []
        var current = Turn()
        current.events += translator.beginTurn()
        for frame in frames {
            let object = (try? JSONSerialization.jsonObject(with: Data(frame.utf8))) as? [String: Any] ?? [:]
            if let result = object["result"] as? [String: Any], result["stopReason"] != nil {
                current.events += translator.completeTurn(promptResponse: result)
                current.response = result
                turns.append(current)
                current = Turn()
                current.events += translator.beginTurn()
            } else {
                current.events += translator.translate(line: frame)
            }
        }
        return (turns, box.all())
    }
    func text(_ turn: Turn) -> String {
        turn.events.reduce(into: "") { if case let .contentDelta(_, _, .assistant, delta) = $1 { $0 += delta } }
    }
    func outcome(_ turn: Turn) -> TurnOutcome? {
        turn.events.lazy.compactMap { if case let .turnCompleted(_, _, value, _) = $0 { return value }; return nil }.first
    }
    func context(_ turn: Turn) -> AgentContextWindowSnapshot? {
        turn.events.compactMap { if case let .contextWindowUpdated(_, value) = $0 { return value }; return nil }.last
    }

    // 1. A plain answer, then one read_file tool call.
    let first = replay(processes[0])
    expect(first.turns.count == 2, "process 1 has two turns")
    expect(text(first.turns[0]) == "hydrogen" && outcome(first.turns[0]) == .completed, "the plain answer replays as text")
    let usage = context(first.turns[0])
    expect(usage?.usedTokens == 10030 && usage?.maxTokens == 1_048_576 && usage?.source == .geminiUsageUpdate,
           "agy's usage_update fills the context meter: \(String(describing: usage))")
    let read = first.turns[1].events.compactMap { event -> (ItemKind, String?)? in
        if case let .itemStarted(_, _, kind, title) = event { return (kind, title) }; return nil
    }
    expect(read.count == 1 && read[0].1 == "read_file", "agy's read tool replays as one read_file item: \(read)")
    expect(text(first.turns[1]).hasPrefix("marigold-"), "the tool turn answers from the file")
    expect(first.observations.contains(.providerTitle("Literal Reply Instruction Test")), "agy's session title is observed")
    expect(first.observations.contains { if case let .advertisedCommands(names) = $0 { return names.contains("compact") }; return false },
           "agy's advertised commands are observed")
    expect(first.observations.contains {
        if case let .toolActivity(_, activity) = $0 { return activity.operation == .reading && activity.targetPath?.lastPathComponent == "word.txt" }
        return false
    }, "the read is located at word.txt")

    // 2. A resumed session answers from history, then a cancelled turn.
    let second = replay(processes[1])
    expect(second.turns.count == 2, "process 2 has two turns")
    expect(text(second.turns[0]).hasPrefix("marigold-") && second.turns[0].events.allSatisfy {
        if case .itemStarted = $0 { return false }; return true
    }, "the resumed turn answers from history without a tool")
    expect(second.turns[1].response["stopReason"] as? String == "cancelled" && outcome(second.turns[1]) == .interrupted,
           "agy's cancelled stop reason ends the turn as interrupted")

    // 3. An MCP call through array_workspace, with agy's permission request.
    let third = replay(processes[2])
    let mcp = third.turns.first?.events.compactMap { event -> (ItemKind, String?)? in
        if case let .itemStarted(_, _, kind, title) = event { return (kind, title) }; return nil
    } ?? []
    expect(mcp.count == 1 && mcp[0].0 == .mcpToolCall && mcp[0].1 == "array_probe_echo",
           "agy's call_mcp_tool replays as the named MCP tool: \(mcp)")
    expect(third.turns.first?.events.contains { if case .requestOpened(_, "1", .commandExecutionApproval) = $0 { return true }; return false } == true,
           "agy's session/request_permission opens a request")
    var permission = GeminiEventTranslator(workingDirectory: nil, activeModel: nil)
    _ = permission.translate(line: processes[2].first { $0.contains("session/request_permission") } ?? "")
    let context = permission.permissionContext(for: "1")
    expect(context?.allowOnceOptionID == "allow" && context?.allowAlwaysOptionID == "allow" && context?.cancelOptionID == "deny",
           "agy's allow/deny options are chosen by kind: \(String(describing: context))")
}

#if os(macOS)
private func runGeminiACPFakeRunnerChecks() throws {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("agy-acp-fake-\(UUID().uuidString)", isDirectory: true)
    let binDir = tmp.appendingPathComponent("bin", isDirectory: true)
    try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmp) }
    let log = tmp.appendingPathComponent("agy.log")
    try writeFakeAgy(in: binDir, log: log)
    let signedOutFile = tmp.appendingPathComponent("signed-out")
    setenv("AGY_FAKE_SIGNED_OUT_FILE", signedOutFile.path, 1)
    defer { unsetenv("AGY_FAKE_SIGNED_OUT_FILE") }

    let oldPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
    setenv("PATH", "\(binDir.path):\(oldPath)", 1)
    defer { setenv("PATH", oldPath, 1) }
    func methods() -> [String] {
        let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        try? "".write(to: log, atomically: true, encoding: .utf8)
        return text.split(separator: "\n").map(String.init).filter { !$0.hasPrefix("argv models") }
    }

    // 1. A fresh session: `agy acp --dangerously-skip-permissions`, new, exact model.
    let runner = GeminiAgentRunner(config: .init(model: "gemini-4-hydrogen-low", cwd: tmp))
    defer { runner.stop() }
    let eventsBox = EventBox()
    let obsBox = ObservationBox()
    runner.observeRuntimeObservations { obsBox.append($0) }
    try runner.run(prompt: AgentPrompt("Say hello")) { eventsBox.append($0) }
    let events = eventsBox.all()
    expect(events.contains { if case .contentDelta(_, _, .assistant, "Hello from fake agy") = $0 { return true }; return false },
           "the agy runner streams the assistant delta")
    expect(events.contains { if case .turnCompleted(_, _, .completed, nil) = $0 { return true }; return false },
           "the agy runner completes the turn")
    expect(obsBox.all().contains(.providerSessionId("fake-new-session")), "the agy runner reports the provider session id")
    expect(runner.isSessionRunning, "the agy session stays alive between turns")
    runner.stop()
    let fresh = methods()
    expect(fresh.first == "argv acp --dangerously-skip-permissions", "agy is launched as `agy acp --dangerously-skip-permissions`: \(fresh)")
    expect(fresh.contains("method session/new \"\"") && fresh.contains("method session/set_model \"gemini-4-hydrogen-low\""),
           "a fresh agent opens a new session and sets its exact model: \(fresh)")

    // 2. A known session resumes without a new one.
    let resumed = GeminiAgentRunner(config: .init(model: "gemini-4-hydrogen-low", cwd: tmp, sessionId: "known-session"))
    let resumedObs = ObservationBox()
    resumed.observeRuntimeObservations { resumedObs.append($0) }
    try resumed.run(prompt: AgentPrompt("again")) { _ in }
    resumed.stop()
    let resumeLog = methods()
    expect(resumeLog.contains("method session/resume \"known-session\"") && !resumeLog.contains { $0.hasPrefix("method session/new") },
           "a stored session resumes in place: \(resumeLog)")
    expect(resumedObs.all().contains(.providerSessionId("known-session")), "the resumed session keeps its id")

    // 3. A session agy cannot read: resume, then load, then a fresh session.
    let stale = GeminiAgentRunner(config: .init(model: "gemini-4-hydrogen-low", cwd: tmp, sessionId: "stale-session"))
    try stale.run(prompt: AgentPrompt("again")) { _ in }
    stale.stop()
    let staleLog = methods().filter { $0.hasPrefix("method session/") }
    expect(staleLog.prefix(3) == ["method session/resume \"stale-session\"", "method session/load \"stale-session\"", "method session/new \"\""],
           "an unreadable session falls back resume, load, new: \(staleLog)")

    // 4. A model agy does not know fails the launch instead of running another.
    let wrong = GeminiAgentRunner(config: .init(model: "gemini-4-nonsense", cwd: tmp))
    do {
        try wrong.run(prompt: AgentPrompt("hello")) { _ in }
        expect(false, "an unknown model must fail the launch")
    } catch let error as GeminiAgentRunner.RunError {
        expect(error.userFacingDescription.contains("Unknown model ID"), "the unknown model is named: \(error.userFacingDescription)")
    }
    wrong.stop()
    _ = methods()

    // 5. Signed out: agy's measured -32000 becomes the sign-in instruction.
    try "".write(to: signedOutFile, atomically: true, encoding: .utf8)
    let signedOut = GeminiAgentRunner(config: .init(model: "gemini-4-hydrogen-low", cwd: tmp))
    do {
        try signedOut.run(prompt: AgentPrompt("hello")) { _ in }
        expect(false, "a signed-out agy must fail the launch")
    } catch let error as GeminiAgentRunner.RunError {
        expect(error.userFacingDescription == "Gemini is signed out. To sign in, run `agy` in a terminal and sign in there.",
               "signed out reads as a sign-in instruction: \(error.userFacingDescription)")
    }
    signedOut.stop()
}
#endif

/// The five review findings (gemini-agy.md B1, S1, S2, S4, S5), each through
/// the production runner and transport against the fake agy. Each prints its
/// own verdict so one run shows every witness; any red fails the leg.
private func runGeminiReviewWitnesses() throws {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("agy-review-\(UUID().uuidString)", isDirectory: true)
    let binDir = tmp.appendingPathComponent("bin", isDirectory: true)
    try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmp) }
    let log = tmp.appendingPathComponent("agy.log")
    try writeFakeAgy(in: binDir, log: log)
    let oldPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
    setenv("PATH", "\(binDir.path):\(oldPath)", 1)
    defer { setenv("PATH", oldPath, 1) }
    func takeLog() -> [String] {
        let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        try? "".write(to: log, atomically: true, encoding: .utf8)
        return text.split(separator: "\n").map(String.init)
    }
    var red: [String] = []
    func witness(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String) {
        print("WITNESS \(name): \(ok ? "PASS" : "FAIL — " + detail())")
        if !ok { red.append(name) }
    }

    // S1. A stop that lands before the spawn holds: no agy, no turn.
    let early = GeminiAgentRunner(config: .init(model: "gemini-4-hydrogen-low", cwd: tmp))
    early.stop()
    var earlyStopped = false
    do { try early.run(prompt: AgentPrompt("hello")) { _ in } } catch is AgentRunStopped { earlyStopped = true } catch {}
    early.stop()
    let earlyLog = takeLog()
    witness("S1 stop before spawn", earlyStopped && !earlyLog.contains { $0.hasPrefix("argv acp") },
            "stopped=\(earlyStopped), agy saw \(earlyLog)")

    // S1b. A stop that lands after agy is spawned and before the runner owns
    //      it: stop() finds no child to end, so the launch must end it. This
    //      agy ignores a closed stdin, so only being terminated ends it.
    setenv("AGY_FAKE_LINGER", "1", 1)
    let midSpawn = GeminiAgentRunner(config: .init(model: "gemini-4-hydrogen-low", cwd: tmp, handshakeTimeout: 3))
    let spawnedPid = PidBox()
    midSpawn.beforeChildInstallForChecks = { [weak midSpawn] in
        let deadline = Date().addingTimeInterval(10)
        while spawnedPid.value == nil, Date() < deadline {
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            // A whole line only: the fake may be mid-write.
            spawnedPid.value = text.components(separatedBy: "\n").dropLast()
                .first { $0.hasPrefix("pid ") }.flatMap { pid_t($0.dropFirst(4)) }
            usleep(10_000)
        }
        midSpawn?.stop()
    }
    let midSpawnEvents = EventBox()
    var midSpawnError: Error?
    do { try midSpawn.run(prompt: AgentPrompt("hello")) { midSpawnEvents.append($0) } } catch { midSpawnError = error }
    unsetenv("AGY_FAKE_LINGER")
    var childGone = false
    if let pid = spawnedPid.value {
        let deadline = Date().addingTimeInterval(5)
        repeat { childGone = kill(pid, 0) != 0; if !childGone { usleep(50_000) } } while !childGone && Date() < deadline
        if !childGone { kill(pid, SIGKILL) }
    }
    midSpawn.stop()
    _ = takeLog()
    witness("S1b stop during spawn",
            midSpawnError is AgentRunStopped && childGone && midSpawnEvents.all().isEmpty,
            "error=\(String(describing: midSpawnError)), agy pid=\(String(describing: spawnedPid.value)) gone=\(childGone), events=\(midSpawnEvents.all().count)")

    // S2. A resume that times out, or fails for another reason, fails the turn
    //     and keeps the session: no load, no new session, no new id.
    for (label, sessionId) in [("timeout", "slow-session"), ("other error", "busy-session"), ("then load timeout", "slow-load-session")] {
        let runner = GeminiAgentRunner(config: .init(model: "gemini-4-hydrogen-low", cwd: tmp, sessionId: sessionId,
                                                     handshakeTimeout: 2))
        let observed = ObservationBox()
        runner.observeRuntimeObservations { observed.append($0) }
        var failure: Error?
        do { try runner.run(prompt: AgentPrompt("again")) { _ in } } catch { failure = error }
        runner.stop()
        let methods = takeLog().filter { $0.hasPrefix("method session/") }
        let newIds = observed.all().filter { if case .providerSessionId = $0 { return true }; return false }
        witness("S2 resume \(label) keeps the session",
                failure != nil && !(failure is AgentRunStopped) && newIds.isEmpty
                    && !methods.contains { $0.hasPrefix("method session/new") || ($0.hasPrefix("method session/load") && sessionId != "slow-load-session") },
                "error=\(String(describing: failure)), new ids=\(newIds), agy saw \(methods)")
    }

    func turnEndings(_ prompt: String) throws -> [(TurnOutcome, String?)] {
        let runner = GeminiAgentRunner(config: .init(model: "gemini-4-hydrogen-low", cwd: tmp))
        let events = EventBox()
        try runner.run(prompt: AgentPrompt(prompt)) { events.append($0) }
        runner.stop()
        _ = takeLog()
        return events.all().compactMap { event in
            if case let .turnCompleted(_, _, outcome, message) = event { return (outcome, message) }
            return nil
        }
    }

    // S4. An output-capped turn (max_tokens) completes like Claude's and
    //     Codex's, and never reads as a full context.
    let endings = try turnEndings("MAXTOKENS")
    witness("S4 max_tokens completes", endings.count == 1 && endings[0].0 == .completed && endings[0].1 == nil,
            "turn ended \(endings)")

    // A refusal is a failed turn with a reason, as Claude and Codex show it.
    let refusals = try turnEndings("REFUSAL")
    witness("refusal fails with a reason",
            refusals.count == 1 && refusals[0].0 == .failed && refusals[0].1?.contains("declined") == true,
            "turn ended \(refusals)")

    // A cancel belongs to the turn it was taken for: used while the next turn
    // is live it writes nothing, and that turn's own cancel is written. The
    // last prompt makes agy read everything sent before it.
    let bound = GeminiAgentRunner(config: .init(model: "gemini-4-hydrogen-low", cwd: tmp))
    func pausedTurn(_ during: (@escaping () throws -> Void) throws -> Void) throws {
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            try? bound.run(prompt: AgentPrompt("PAUSE")) { _ in }
            finished.signal()
        }
        let deadline = Date().addingTimeInterval(10)
        var cancel = bound.liveTurnInterrupt()
        while cancel == nil, Date() < deadline { usleep(5_000); cancel = bound.liveTurnInterrupt() }
        if let cancel { try during(cancel) }
        _ = finished.wait(timeout: .now() + 10)
    }
    func cancelsSeen() throws -> Int {
        try bound.run(prompt: AgentPrompt("hello")) { _ in }
        return takeLog().filter { $0.hasPrefix("method session/cancel") }.count
    }
    var firstTurnCancel: (() throws -> Void)?
    try pausedTurn { firstTurnCancel = $0 }
    var lateUsed = false
    try pausedTurn { _ in if let firstTurnCancel { try firstTurnCancel(); lateUsed = true } }
    let late = try cancelsSeen()
    try pausedTurn { try $0() }
    let own = try cancelsSeen()
    bound.stop()
    _ = takeLog()
    witness("a cancel stays with its turn", lateUsed && late == 0 && own == 1,
            "late cancel used=\(lateUsed), written into the next turn=\(late), a turn's own cancel written=\(own)")

    // F1. agy dies with a cancel on its way: the write fails, so the turn ends
    //     as agy exiting, never as the user's interrupt.
    do {
        let dying = GeminiAgentRunner(config: .init(model: "gemini-4-hydrogen-low", cwd: tmp))
        let ended = ErrorBox()
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do { try dying.run(prompt: AgentPrompt("CLOSESTDIN")) { _ in } } catch { ended.set(error) }
            finished.signal()
        }
        var cancel: (() throws -> Void)?
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, cancel == nil || !((try? String(contentsOf: log, encoding: .utf8)) ?? "").contains("stdin closed") {
            usleep(5_000); cancel = cancel ?? dying.liveTurnInterrupt()
        }
        let cancelFailed = (try? cancel?()) == nil
        let done = finished.wait(timeout: .now() + 10) == .success
        dying.stop()
        _ = takeLog()
        var exited = false
        if case GeminiAgentRunner.RunError.exitedMidTurn? = ended.value { exited = true }
        witness("F1 a cancel agy never got is not an interrupt", cancel != nil && cancelFailed && done && exited,
                "cancel taken=\(cancel != nil), its write failed=\(cancelFailed), turn ended=\(done) with \(String(describing: ended.value))")
    }

    // F1b. agy gets the cancel and closes at once: a clean interrupt, not an exit.
    do {
        var bad: [String] = []
        for _ in 0..<20 {
            let closing = GeminiAgentRunner(config: .init(model: "gemini-4-hydrogen-low", cwd: tmp))
            let ended = ErrorBox()
            let finished = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                do { try closing.run(prompt: AgentPrompt("CANCELEXIT")) { _ in } } catch { ended.set(error) }
                finished.signal()
            }
            var cancel: (() throws -> Void)?
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline, cancel == nil { usleep(1_000); cancel = closing.liveTurnInterrupt() }
            let sent = cancel.map { (try? $0()) != nil } ?? false
            let done = finished.wait(timeout: .now() + 10) == .success
            closing.stop()
            if !sent || !done || ended.value != nil { bad.append("sent=\(sent) ended=\(done) \(String(describing: ended.value))") }
        }
        _ = takeLog()
        witness("F1b a cancel agy closes on is an interrupt", bad.isEmpty, "\(bad.count) of 20 wrong: \(bad.first ?? "")")
    }

    // F2. agy stops reading its stdin, so a cancel write blocks. The turn must
    //     still end when agy answers, not when the write gives up.
    do {
        let stuck = GeminiAgentRunner(config: .init(model: "gemini-4-hydrogen-low", cwd: tmp))
        let finished = DispatchSemaphore(value: 0)
        let started = Date()
        DispatchQueue.global().async {
            try? stuck.run(prompt: AgentPrompt("NOREAD")) { _ in }
            finished.signal()
        }
        var cancel: (() throws -> Void)?
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, cancel == nil { usleep(5_000); cancel = stuck.liveTurnInterrupt() }
        if let cancel {
            // Enough cancels to fill the pipe; the last one blocks.
            Thread { for _ in 0..<5_000 { if (try? cancel()) == nil { break } } }.start()
        }
        let done = finished.wait(timeout: .now() + 10) == .success
        let took = Date().timeIntervalSince(started)
        stuck.stop()
        _ = takeLog()
        witness("F2 a blocked cancel does not hold up the turn's end", cancel != nil && done && took < 2.5,
                "cancel taken=\(cancel != nil), turn ended=\(done) after \(String(format: "%.1f", took))s (agy answers at 1s, stops at 4s)")
    }

    // N3. A permission request with no options is cancelled, never answered
    //     with an option id agy did not offer.
    do {
        let asking = GeminiAgentRunner(config: .init(model: "gemini-4-hydrogen-low", cwd: tmp))
        try asking.run(prompt: AgentPrompt("ASKBARE")) { event in
            if case let .requestOpened(_, id, _) = event {
                DispatchQueue.global().async { try? asking.respond(requestID: id, decision: .accept) }
            }
        }
        asking.stop()
        let answers = takeLog().filter { $0.hasPrefix("answer ") }
        witness("N3 no offered option cancels", answers == [#"answer {"outcome": {"outcome": "cancelled"}}"#],
                "agy got \(answers)")
    }

    // N6. agy exits mid-turn: the turn fails as an exit, and the dead process
    //     is reaped rather than left a zombie.
    do {
        let crashing = GeminiAgentRunner(config: .init(model: "gemini-4-hydrogen-low", cwd: tmp))
        var failure: Error?
        do { try crashing.run(prompt: AgentPrompt("CRASH")) { _ in } } catch { failure = error }
        let pid = takeLog().first { $0.hasPrefix("pid ") }.flatMap { pid_t($0.dropFirst(4)) }
        var reaped = false
        if let pid {
            let deadline = Date().addingTimeInterval(5)
            repeat { reaped = kill(pid, 0) != 0 && errno == ESRCH; if !reaped { usleep(50_000) } } while !reaped && Date() < deadline
        }
        crashing.stop()
        var exited = false
        if case GeminiAgentRunner.RunError.exitedMidTurn? = failure { exited = true }
        witness("N6 a mid-turn exit is reaped", exited && reaped,
                "error=\(String(describing: failure)), agy pid=\(String(describing: pid)) reaped=\(reaped)")
    }

    // N1. A Gemini role is found where Array's spawn path looks for roles.
    do {
        let project = tmp.appendingPathComponent("roles", isDirectory: true)
        let directory = project.appendingPathComponent(RoleRegistry.directoryName(for: .gemini), isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try "---\nname: gemini-scout\nmodel: google/gemini-4-hydrogen-low\n---\nBody.\n"
            .write(to: directory.appendingPathComponent("gemini-scout.md"), atomically: true, encoding: .utf8)
        // `RoleRegistry(projectRoot:)` is the spawn path's own construction.
        witness("N1 Gemini roles are where spawns read them",
                RoleRegistry(projectRoot: project).role(id: "gemini-scout") != nil
                    && RoleRegistry(projectRoot: project, harness: .gemini).role(id: "gemini-scout") != nil,
                "\(RoleRegistry.directoryName(for: .gemini)) is not read by the spawn path")
    }

    // S5. A failed `agy models` that is not the signed-out answer reads as agy
    //     unavailable with its own words, never as signed out.
    let offlineFile = tmp.appendingPathComponent("offline")
    try "".write(to: offlineFile, atomically: true, encoding: .utf8)
    setenv("AGY_FAKE_OFFLINE_FILE", offlineFile.path, 1)
    let offline = AgentModelCatalog()
    offline.probeGeminiBackend(command: .init(executable: binDir.appendingPathComponent("agy").path, prefixArgs: []), timeout: 10)
    unsetenv("AGY_FAKE_OFFLINE_FILE")
    let offlineReadiness = offline.snapshot(for: .gemini).readiness
    if case let .unavailable(reason) = offlineReadiness {
        witness("S5 offline is unavailable, not signed out", reason.contains("network is unreachable"), "reason \(reason)")
    } else {
        witness("S5 offline is unavailable, not signed out", false, "readiness \(offlineReadiness)")
    }
    _ = takeLog()

    // B1. 20,000 streamed frames while another thread calls each entry point
    //     that asks the transport something. The runner and transport locks
    //     must never cross. `landed` counts calls that really got through and
    //     `streamed` the text events delivered, so a turn that failed, ended
    //     early or was never raced is red too.
    func race(_ name: String, prompt: String, _ call: @escaping @Sendable (GeminiAgentRunner, RequestBox) -> Bool) {
        let runner = GeminiAgentRunner(config: .init(model: "", cwd: tmp))
        let polling = PollFlag()
        let requests = RequestBox()
        let result = ErrorBox()
        let streamed = PollFlag()
        Thread { while polling.isOn { if call(runner, requests) { polling.bump() } } }.start()
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do {
                try runner.run(prompt: AgentPrompt(prompt)) { event in
                    if case let .requestOpened(_, id, _) = event { requests.add(id) }
                    if case .contentDelta(_, _, .assistant, "x") = event { streamed.bump() }
                }
            } catch { result.set(error) }
            finished.signal()
        }
        let completed = finished.wait(timeout: .now() + 60) == .success
        polling.off()
        witness("B1 streaming while \(name)", completed && result.value == nil && polling.count > 0 && streamed.count == 20_000,
                (completed ? "error=\(String(describing: result.value))" : "the turn hung for 60s: lock-order deadlock")
                    + ", landed=\(polling.count), streamed=\(streamed.count)")
        if completed { runner.stop() }
        _ = takeLog()
    }
    race("polled", prompt: "FLOOD") { runner, _ in
        let canRespond = runner.canRespondToRequests
        return runner.isSessionRunning && canRespond
    }
    race("interrupted", prompt: "FLOOD") { runner, _ in (try? runner.interrupt()) != nil }
    race("answering requests", prompt: "FLOODREQUESTS") { runner, requests in
        guard let id = requests.take() else { return false }
        return (try? runner.respond(requestID: id, decision: .accept)) != nil
    }

    if !red.isEmpty {
        fputs("FAIL: gemini review witnesses red: \(red.joined(separator: ", "))\n", stderr)
        Foundation.exit(1)
    }
}

private final class PidBox: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t?
    var value: pid_t? {
        get { lock.withLock { pid } }
        set { lock.withLock { pid = newValue } }
    }
}

private final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var error: Error?
    var value: Error? { lock.withLock { error } }
    func set(_ new: Error) { lock.withLock { error = new } }
}

private final class RequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String] = []
    func add(_ id: String) { lock.withLock { ids.append(id) } }
    func take() -> String? { lock.withLock { ids.popLast() } }
}

private final class PollFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = true
    private var polls = 0
    var isOn: Bool { lock.withLock { on } }
    var count: Int { lock.withLock { polls } }
    func bump() { lock.withLock { polls += 1 } }
    func off() { lock.withLock { on = false } }
}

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

/// Four real prompts through the production runner on Antigravity's `agy`,
/// behind `LiveCheckGate`: a plain answer, one file tool use, a resume in a
/// fresh process, and a cancel. Uses agy's own sign-in. The model is
/// `CONTINUUM_GEMINI_LIVE_MODEL` (a catalogue id) or else the first one agy
/// lists; the folder is `CONTINUUM_GEMINI_LIVE_DIR` or else a temp folder.
func runGeminiAgentLiveCheck() throws {
    let environment = ProcessInfo.processInfo.environment
    let command = GeminiAgentRunner.liveResolvedCommand()
    expect(command.prefixArgs.isEmpty, "gemini-live: agy must be on PATH")
    let catalog = AgentModelCatalog()
    catalog.probeGeminiBackend(command: command, timeout: 30)
    let snapshot = catalog.snapshot(for: .gemini)
    print("gemini-live: readiness \(snapshot.readiness); models \(snapshot.models)")
    let model = environment["CONTINUUM_GEMINI_LIVE_MODEL"] ?? snapshot.seedModel ?? ""
    expect(snapshot.models.contains(model), "gemini-live: agy does not list \(model)")

    let project: URL
    if let dir = environment["CONTINUUM_GEMINI_LIVE_DIR"], !dir.isEmpty {
        project = URL(fileURLWithPath: dir, isDirectory: true)
    } else {
        project = FileManager.default.temporaryDirectory.appendingPathComponent("gemini-live-\(UUID().uuidString)", isDirectory: true)
    }
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let word = "marigold-\(UInt16.random(in: 1000...9999))"
    try word.write(to: project.appendingPathComponent("word.txt"), atomically: true, encoding: .utf8)

    final class SessionBox: @unchecked Sendable {
        let lock = NSLock(); var id: String?
    }
    func makeRunner(sessionId: String?) -> (GeminiAgentRunner, SessionBox) {
        let runner = GeminiAgentRunner(config: .init(
            model: GeminiCLIBackend.modelArgument(forCatalogId: model), cwd: project,
            sessionId: sessionId, promptTimeout: 240))
        let box = SessionBox()
        runner.observeRuntimeObservations { observation in
            if case let .providerSessionId(id) = observation { box.lock.withLock { box.id = id } }
        }
        return (runner, box)
    }
    struct Turn { var text = ""; var deltas = 0; var tools = 0; var context: AgentContextWindowSnapshot?; var outcome: TurnOutcome? }
    func summarize(_ events: [AgentRuntimeEvent]) -> Turn {
        var turn = Turn()
        for event in events {
            switch event {
            case let .contentDelta(_, _, .assistant, delta): turn.text += delta; turn.deltas += 1
            case .itemStarted: turn.tools += 1
            case let .contextWindowUpdated(_, value): turn.context = value
            case let .turnCompleted(_, _, result, _): turn.outcome = result
            default: break
            }
        }
        return turn
    }
    func send(_ runner: GeminiAgentRunner, _ label: String, _ text: String) -> Turn {
        let events = EventBox()
        do {
            try runner.run(prompt: AgentPrompt(text)) { events.append($0) }
        } catch let error as GeminiAgentRunner.RunError {
            print("gemini-live: \(label) FAILED: \(error.userFacingDescription)")
            Foundation.exit(1)
        } catch {
            print("gemini-live: \(label) FAILED: \(error)")
            Foundation.exit(1)
        }
        let turn = summarize(events.all())
        print("gemini-live: \(label): \(turn.deltas) text deltas; \(turn.tools) tool items; context \(turn.context?.usedTokens ?? -1)/\(turn.context?.maxTokens ?? -1); outcome \(String(describing: turn.outcome)); text \(turn.text)")
        return turn
    }

    // 1. A plain answer.
    let (first, firstSession) = makeRunner(sessionId: nil)
    let plain = send(first, "plain", "Reply with only the word hydrogen, in lowercase.")
    expect(plain.outcome == .completed, "gemini-live: the plain turn did not complete")
    expect(plain.text.lowercased().contains("hydrogen"), "gemini-live: the plain answer is wrong")
    expect((plain.context?.usedTokens ?? 0) > 0 && (plain.context?.maxTokens ?? 0) > 0, "gemini-live: the context meter never filled")

    // 2. One tool use in the folder.
    let tool = send(first, "tool", "Read word.txt in the current folder with your file tool, then reply with only the word in it.")
    expect(tool.outcome == .completed, "gemini-live: the tool turn did not complete")
    expect(tool.tools > 0, "gemini-live: no tool call was reported")
    expect(tool.text.contains(word), "gemini-live: the reply must contain the word only the file holds")
    let sessionId = firstSession.lock.withLock { firstSession.id }
    expect(sessionId?.isEmpty == false, "gemini-live: no provider session id was reported")
    expect(first.isSessionRunning, "gemini-live: the session must stay open and idle after a turn")
    first.stop()
    expect(!first.isSessionRunning, "gemini-live: stop must close the session")

    // 3. Resume in a fresh agy process.
    let (second, secondSession) = makeRunner(sessionId: sessionId)
    defer { second.stop() }
    let resumed = send(second, "resume", "Without using any tools: what word did word.txt contain? Reply with only that word.")
    expect(secondSession.lock.withLock { secondSession.id } == sessionId, "gemini-live: the resume opened a different session")
    expect(resumed.outcome == .completed && resumed.text.contains(word), "gemini-live: the resumed session forgot the earlier turn")
    expect(resumed.tools == 0, "gemini-live: the resumed turn used a tool, so it does not prove the session was resumed")

    // 4. A cancel mid-turn.
    let events = EventBox()
    let done = DispatchSemaphore(value: 0)
    final class ErrorBox: @unchecked Sendable { var error: Error? }
    let failure = ErrorBox()
    DispatchQueue.global().async {
        do { try second.run(prompt: AgentPrompt("Count from 1 to 400, one number per line, and nothing else.")) { events.append($0) } }
        catch { failure.error = error }
        done.signal()
    }
    let deadline = Date().addingTimeInterval(60)
    while Date() < deadline, !events.all().contains(where: { if case .contentDelta = $0 { return true }; return false }) {
        Thread.sleep(forTimeInterval: 0.05)
    }
    try second.interrupt()
    let settled = done.wait(timeout: .now() + 30) == .success
    let cancelled = summarize(events.all())
    print("gemini-live: cancel: settled \(settled); error \(String(describing: failure.error)); \(cancelled.deltas) text deltas; outcome \(String(describing: cancelled.outcome)); text tail \(cancelled.text.suffix(40))")
    expect(settled && failure.error == nil, "gemini-live: the cancelled turn did not end cleanly")
    expect(cancelled.outcome == .cancelled || cancelled.outcome == .interrupted, "gemini-live: the cancel was not reported as a cancel")
    expect(!cancelled.text.contains("400"), "gemini-live: the turn ran to the end, so nothing was cancelled")
    expect(second.isSessionRunning, "gemini-live: the session must survive a cancel")
    print("gemini-live passed")
}
