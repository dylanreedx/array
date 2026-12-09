import AppKit
import ContinuumRevivedCore
import Foundation

/// Real lead spawn -> supervisor -> production Claude runner -> disposable
/// CLI, plus the real hook executable, listener and mounted workspace service.
@MainActor
enum ManagedModeChecks {
    typealias Failure = WorkspaceAgentReportChecks.Failure
    static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(description: "managed-mode: " + message) }
    }
    static let model = "anthropic/claude-haiku-5-5"
    static let fakeClaude = FakeCLILifecycleChecks.protectPython(#"""
    #!/usr/bin/env python3
    import json, os, sys, time
    args = sys.argv[1:]
    if '--version' in args: print('fixture-claude-managed'); sys.exit(0)
    if '--help' in args: print('--settings <file-or-json>'); sys.exit(0)
    if '--tools' in args and '--settings' in args:  # the hook-surface probe
        import subprocess
        hooks = []
        for event, groups in json.loads(args[args.index('--settings')+1])['hooks'].items():
            for group in groups:
                for hook in group['hooks']:
                    hooks.append(dict(event=event, source='flagSettings', type=hook['type'], commandText=hook['command'],
                                      timeout=hook['timeout'], matcher=group.get('matcher', '')))
                    if event == 'SessionStart': subprocess.run(hook['command'], shell=True, check=True)
        for line in sys.stdin:
            r = json.loads(line)
            if r.get('request', {}).get('subtype') == 'get_hooks_listing':
                print(json.dumps(dict(type='control_response', response=dict(subtype='success', request_id=r['request_id'],
                    response=dict(eventCatalog=[dict(name=h['event']) for h in hooks], hooks=hooks)))), flush=True)
        sys.exit(0)
    if '--tools' in args: sys.exit(0)  # no titler/probe effects
    sid = args[args.index('--resume')+1] if '--resume' in args else args[args.index('--session-id')+1]
    with open('managed-argv.jsonl', 'a') as f:
        # The --mcp-config file as it was at launch: a later launch rewrites it.
        mcp = open(args[args.index('--mcp-config')+1]).read() if '--mcp-config' in args else None
        f.write(json.dumps({'pid':os.getpid(), 'argv':args, 'mcpConfig':mcp})+'\n')
    def emit(o):
        print(json.dumps(o), flush=True)
    for line in sys.stdin:
        o = json.loads(line)
        if o.get('type') != 'user': continue
        emit({'type':'system','subtype':'init','session_id':sid,'model':'claude-haiku-5-5','tools':[]})
        if 'HOLD' in json.dumps(o):
            while not os.path.exists('managed-release'): fixture_pause(.02)
            os.unlink('managed-release')
        emit({'type':'result','subtype':'success','is_error':False,'session_id':sid,'result':'done','duration_ms':1,'num_turns':1})
    """#)

    static func bench(_ label: String, efforts: [String]? = nil) throws -> WorkspaceAgentReportChecks.Bench {
        let b = try WorkspaceAgentReportChecks.makeBench(label: label)
        let executable = b.binDir.appendingPathComponent("claude")
        try fakeClaude.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        AgentModelCatalog.shared.resetForQA(snapshot: .init(harness: .claudeCode, readiness: .ready,
            models: [model], displayNames: [model: "Fixture"], contextWindows: [model: 200_000],
            effortLevels: efforts.map { [model: $0] } ?? [:]))
        return b
    }

    static func delegate(_ b: WorkspaceAgentReportChecks.Bench, mode: String?, label: String) async throws -> AgentID {
        // Low-level runner-policy fixture. Creation policy itself is exercised by
        // ManagedSettingChecks through Settings and the mounted production host.
        let cwd = b.binDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        let id = b.supervisor.spawn(role: nil, prompt: nil, cwd: cwd, harness: .claudeCode,
            model: model, thinking: AgentModelConfig.defaultThinking)
        _ = b.supervisor.setMode(mode == "managed" ? .managed : .free, for: id)
        try expect(b.supervisor.send(label, to: id), "fixture lead send refused")
        return id
    }

    static func settled(_ b: WorkspaceAgentReportChecks.Bench, _ id: AgentID) async throws {
        try await AgentPresenceChecks.eventually("managed child did not settle", timeout: 15) {
            b.supervisor.records[id]?.latestTurnAt != nil && !b.supervisor.isRunning(id)
        }
        try expect(b.supervisor.derivedStreamStatus(for: id) == .done, "child did not complete")
    }

    static func launches(_ b: WorkspaceAgentReportChecks.Bench, _ id: AgentID) -> [[String: Any]] {
        guard let cwd = b.supervisor.records[id]?.cwd,
              let data = try? Data(contentsOf: URL(fileURLWithPath: cwd).appendingPathComponent("managed-argv.jsonl")) else { return [] }
        return data.split(separator: 10).compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
    }
    static func argv(_ b: WorkspaceAgentReportChecks.Bench, _ id: AgentID) throws -> [String] {
        let session = AgentSupervisor.claudeRunnerConfig(for: b.supervisor.records[id]!).sessionId
        guard let args = launches(b, id).compactMap({ $0["argv"] as? [String] }).last(where: { $0.contains(session) }) else {
            throw Failure(description: "no real argv for \(id)")
        }
        return args
    }

    /// Whether a real launch's one `--settings` starts Duckherd off
    /// (`ClaudeDuckherd`): Managed leads only, never Free agents.
    static func startsDuckherdOff(_ args: [String]) -> Bool {
        guard args.filter({ $0 == "--settings" }).count == 1, let i = args.firstIndex(of: "--settings"), i + 1 < args.count,
              let settings = (try? JSONSerialization.jsonObject(with: Data(args[i + 1].utf8))) as? [String: Any],
              let duck = (settings["pluginConfigs"] as? [String: Any])?[ClaudeDuckherd.pluginName] as? [String: Any] else { return false }
        return (duck["options"] as? [String: Any])?["startOn"] as? Bool == false && settings["hooks"] != nil
    }

    static func launch() async throws {
        let b = try bench("managed-launch", efforts: [AgentModelConfig.defaultThinking]); defer { b.tearDown() }
        let managed = try await delegate(b, mode: "managed", label: "managed")
        try await settled(b, managed)
        let section = ProcessInfo.processInfo.environment["CONTINUUM_MANAGED_CHECK_SECTION"]
        let args = try argv(b, managed)
        if section != "switch" && section != "free-argv" {
            try expect(args.contains("--disallowed-tools") && args.contains("Edit,Write,MultiEdit,NotebookEdit,ListAgents"), "managed real argv lacks native edit exclusion: \(args)")
            try expect(startsDuckherdOff(args), "managed real argv must start Duckherd off beside Array's hooks: \(args)")
        }
        let free = try await delegate(b, mode: nil, label: "free")
        try await settled(b, free)
        let freeArgs = try argv(b, free)
        let config = try b.configuration(for: free)
        let sid = AgentSupervisor.claudeRunnerConfig(for: b.supervisor.records[free]!).sessionId
        // Frozen pre-P3 argv, including the exact unchanged hook settings value.
        let expected = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--include-partial-messages", "--replay-user-messages", "--include-hook-events", "--forward-subagent-text",
            "--model", "claude-haiku-5-5", "--effort", "high", "--permission-mode", "bypassPermissions", "--session-id", sid,
            "--append-system-prompt", WorkspaceMCPConfiguration.agentGuidance, "--allowedTools", "mcp__array_workspace",
            "--disallowedTools", "ListAgents", "--settings", config.claudeHookSettingsJSON,
            "--strict-mcp-config", "--mcp-config", config.claudeMCPConfigPath]
        // Cross-harness delegation uses the catalogue's default thinking.
        var before = expected
        if let i = before.firstIndex(of: "--effort") { before[i + 1] = AgentModelConfig.defaultThinking }
        if section != "switch" {
            try expect(freeArgs == before, "free argv changed: \(freeArgs) expected \(before)")
        }
        try expect(b.supervisor.modeSwitchStartsColdCache(for: free, to: .managed), "missing cold-cache flag")
        let count = launches(b, free).count
        try expect(b.supervisor.setMode(.managed, for: free), "mode switch refused")
        try expect(launches(b, free).count == count, "switch launched before next turn")
        try expect(b.supervisor.send("next", to: free), "next turn refused")
        try await settled(b, free)
        let resumed = try argv(b, free)
        try expect(launches(b, free).count == count + 1, "switch reused the old process")
        try expect(resumed.contains("--resume") && resumed.contains(sid)
            && resumed.contains("Edit,Write,MultiEdit,NotebookEdit,ListAgents") && startsDuckherdOff(resumed), "switch did not restart with resume and managed argv: \(resumed)")

        // A switch during a turn must leave that process/policy intact until
        // the following submitted turn, then remove the native restrictions.
        try expect(b.supervisor.send("HOLD", to: free), "held turn refused")
        try await AgentPresenceChecks.eventually("held turn not running") { b.supervisor.isRunning(free) }
        let heldCount = launches(b, free).count
        try expect(b.supervisor.setMode(.free, for: free) && b.supervisor.isRunning(free), "switch interrupted work")
        let cwd = URL(fileURLWithPath: b.supervisor.records[free]!.cwd)
        try Data().write(to: cwd.appendingPathComponent("managed-release"))
        try await settled(b, free)
        try expect(launches(b, free).count == heldCount, "switch restarted during current turn")
        try expect(b.supervisor.send("free again", to: free), "free turn refused")
        try await settled(b, free)
        let again = try argv(b, free)
        try expect(launches(b, free).count == heldCount + 1 && again.contains("--resume") && !again.contains("Edit,Write,MultiEdit,NotebookEdit,ListAgents")
            && !startsDuckherdOff(again) && !again.contains { $0.contains("pluginConfigs") }, "switch back did not resume free: \(again)")
        print("Managed mode launch checks passed: real lead argv with Duckherd started off, free byte equality, deferred switches both directions and resume, cold-cache flag")
    }

    static func hook(_ b: WorkspaceAgentReportChecks.Bench, _ id: AgentID, _ payload: [String: Any]) async throws -> [String: Any] {
        let c = try b.configuration(for: id)
        let body = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: b.helper)
        process.arguments = ["hook", "--endpoint", c.endpoint, "--agent-id", c.agentID, "--token-file", c.tokenFilePath]
        var environment = ProcessInfo.processInfo.environment
        environment[PiAgentRunner.arrayHostedEnvironmentKey] = "1"
        process.environment = environment
        process.standardInput = input; process.standardOutput = output
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        try input.fileHandleForWriting.write(contentsOf: Data(body.utf8))
        try input.fileHandleForWriting.close()
        // Yield the actor: a nested RunLoop inside an async main-queue job
        // cannot service the endpoint's queued main-actor request.
        try await AgentPresenceChecks.eventually("hook command did not finish", timeout: 5) { !process.isRunning }
        try expect(process.terminationStatus == 0, "hook failed")
        let stdout = output.fileHandleForReading.readDataToEndOfFile()
        if stdout.isEmpty { return [:] }
        guard let obj = try JSONSerialization.jsonObject(with: stdout) as? [String: Any] else {
            throw Failure(description: "hook output not JSON")
        }
        return obj["hookSpecificOutput"] as? [String: Any] ?? obj
    }

    static func hooks() async throws {
        let b = try bench("managed-hooks"); defer { b.tearDown() }
        let managed = try await delegate(b, mode: "managed", label: "managed")
        let free = try await delegate(b, mode: "free", label: "free")
        try await settled(b, managed); try await settled(b, free)
        let start: [String: Any] = ["hook_event_name": "SessionStart", "source": "startup", "session_id": "s"]
        if ProcessInfo.processInfo.environment["CONTINUUM_MANAGED_CHECK_SECTION"] != "budget" {
            let first = try await hook(b, managed, start)
            try expect(first["additionalContext"] as? String == ManagedLeadHookState.brief && AgentReport.wordCount(ManagedLeadHookState.brief) <= 230 && ManagedLeadHookState.brief.contains("array_status") && ManagedLeadHookState.brief.contains("claude -p") && ManagedLeadHookState.brief.contains("Sonnet"), "managed startup brief absent, too long (cap 230: the usage practices cost ~45 words once per lead), or missing the usage practices")
            // The delivered brief tells the lead to use each tool it starts with loaded.
            let delivered = first["additionalContext"] as? String ?? ""
            // A lead ends its turn only when nothing is independent of its helpers, and says what it waits on.
            try expect(delivered.contains("only when nothing left is independent of your helpers") && delivered.contains("which helpers you are waiting on")
                       && !delivered.contains("After delegating, end your turn;"), "delivered lead brief does not tell the lead to keep independent work going")
            try expect(delivered.contains("Include optional contract fields") && delivered.contains("owns") && delivered.contains("checks"), "delivered lead brief omits optional delegation contract guidance")
            let unnamed = ManagedLeadHookState.alwaysLoadedTools.filter { !delivered.contains($0) }
            try expect(unnamed.isEmpty, "the delivered brief never names the always-loaded \(unnamed)")
            try expect(try await hook(b, managed, start).isEmpty, "brief repeated on duplicate startup")
            for source in ["resume", "compact", "clear"] {
                try expect(try await hook(b, managed, ["hook_event_name": "SessionStart", "source": source, "session_id": "s2"])["additionalContext"] as? String == ManagedLeadHookState.brief, "brief repeated on \(source)")
            }
            try expect(try await hook(b, free, start).isEmpty, "free got lead brief")
        }
        func look(_ id: AgentID, _ tool: String, _ command: String = "") async throws -> [String: Any] {
            try await hook(b, id, ["hook_event_name": "PreToolUse", "tool_name": tool, "tool_input": ["command": command]])
        }
        _ = try await hook(b, managed, ["hook_event_name": "UserPromptSubmit"])
        for command in ["git status", "git diff --stat", "git log -5 --oneline"] {
            for _ in 0..<4 { try expect(try await look(managed, "Bash", command).isEmpty, "git inspection spent budget") }
        }
        for _ in 0..<4 { try expect(try await look(managed, "mcp__array_workspace__array_delegate").isEmpty, "Array tool spent budget") }
        for tool in ["Read", "Grep", "Glob"] { try expect(try await look(managed, tool).isEmpty, "one of first three denied") }
        for tool in ["Bash", "WebFetch", "WebSearch", "mcp__other__search"] {
            let denied = try await look(managed, tool, "ls")
            try expect(denied.isEmpty, "lead read denied: \(denied)")
        }
        try expect(try await look(managed, "Bash", "git diff").isEmpty, "git denied after budget")
        try expect(try await look(managed, "mcp__array_workspace__wait_agents").isEmpty, "Array denied after budget")
        for _ in 0..<6 { try expect(try await look(free, "Read").isEmpty, "free agent denied") }
        _ = try await hook(b, managed, ["hook_event_name": "UserPromptSubmit"])
        // Invalid input and native helper tools neither deny nor consume.
        try expect(try await hook(b, managed, ["hook_event_name": "PreToolUse", "tool_name": "Read"]).isEmpty, "malformed event did not fail open")
        for _ in 0..<4 {
            try expect(try await hook(b, managed, ["hook_event_name": "PreToolUse", "agent_id": "native-helper", "tool_name": "Read", "tool_input": [:]]).isEmpty, "native helper inherited lead budget")
        }
        for command in ["git status; cat secret", "git diff > out", "git log $(cat secret)"] {
            try expect(try await look(managed, "Bash", command).isEmpty, "reset did not restore three looks")
        }
        try expect(try await look(managed, "Read").isEmpty, "compound command denied")
        print("Managed mode hook checks passed: brief once per context, resumed and compacted contexts briefed, unlimited reads, free and malformed/native-child fail open")
    }

    static func persistence() async throws {
        let b = try bench("managed-persistence"); defer { b.tearDown() }
        let id = try await delegate(b, mode: "managed", label: "managed")
        try await settled(b, id)
        b.supervisor.stopAll()
        let restored = AgentSupervisor(store: AgentStore(smokeTest: false))
        restored.restore()
        defer { restored.stopAll() }
        try expect(restored.records[id]?.mode == .managed, "managed mode lost on relaunch")
        let directory = b.binDir.appendingPathComponent("legacy", isDirectory: true)
        let store = AgentStore(applicationSupportDirectory: directory)
        let original = b.supervisor.records[id]!
        for raw in [nil, "future-mode", 42] as [Any?] {
            var obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as! [String: Any]
            obj["mode"] = raw
            let record = try JSONDecoder().decode(AgentRecord.self, from: JSONSerialization.data(withJSONObject: obj))
            try store.upsert(record)
            let legacy = AgentSupervisor(store: store); legacy.restore()
            try expect(record.mode == .free && legacy.records[id]?.mode == .managed, "legacy mode must decode free then reconcile to app default")
            legacy.stopAll()
        }
        print("Managed mode persistence checks passed: lead mode survives restore; absent/unknown/malformed mode decodes free then reconciles to the app default")
        try await childClaimKeepsParent()
    }

    /// A helper delegated inside the two-second record-save debounce after its
    /// parent's turn starts. The claim raises the parent's child high-water and
    /// leaves its live turn-start fields alone, in memory and, once the debounce
    /// writes, on disk.
    static func childClaimKeepsParent() async throws {
        let b = try bench("managed-child-claim"); defer { b.tearDown() }
        let s = b.supervisor
        let parent = try await delegate(b, mode: "managed", label: "HOLD claim")
        try await AgentPresenceChecks.eventually("child claim: the parent's turn did not start", timeout: 15) {
            s.isRunning(parent) && s.records[parent]?.latestTurnAt != nil
        }
        let before = s.records[parent]!
        let cwd = URL(fileURLWithPath: before.cwd, isDirectory: true)
        _ = s.spawn(role: nil, prompt: nil, cwd: cwd, harness: .claudeCode, model: model,
                    thinking: AgentModelConfig.defaultThinking, parentAgentID: parent)
        func same(_ r: AgentRecord?) -> String? {
            guard let r else { return "absent" }
            if r.latestTurnAt == nil { return "latestTurnAt nil" }
            if abs(r.latestTurnAt!.timeIntervalSince(before.latestTurnAt!)) > 0.001 { return "latestTurnAt \(r.latestTurnAt!) vs \(before.latestTurnAt!)" }
            if r.lastActivityAt.timeIntervalSince(before.lastActivityAt) < -0.001 { return "lastActivityAt stepped back \(r.lastActivityAt) < \(before.lastActivityAt)" }
            return nil
        }
        let live = s.records[parent]
        try expect(same(live) == nil, "child claim: in memory, \(same(live) ?? "")")
        try expect((live?.nextChildOrdinal ?? 0) > before.nextChildOrdinal, "child claim: the parent's child high-water did not rise")
        let store = AgentStore(smokeTest: false)
        do {
            try await AgentPresenceChecks.eventually("on disk", timeout: 5) { same(try? store.load(id: parent)) == nil }
        } catch {
            throw Failure(description: "child claim: on disk, \(same(try? store.load(id: parent)) ?? "")")
        }
        try Data().write(to: cwd.appendingPathComponent("managed-release"))
        try await settled(b, parent)
        print("Managed mode child claim passed: a helper delegated 0-2 s into its parent's turn leaves latestTurnAt and lastActivityAt as they were, in memory and on disk")
    }
}
