import ContinuumRevivedCore
import Foundation

@MainActor
func runStrictAgentHarnessChecks() throws {
    struct Failure: Error, CustomStringConvertible { let description: String }
    func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(description: message) }
    }
    func record(_ harness: AgentHarness, model: String) -> AgentRecord {
        AgentRecord(
            id: AgentID(rawValue: UUID()),
            displayName: "Harness check",
            harness: harness,
            model: model,
            thinking: "high",
            cwd: "/private/tmp",
            createdAt: Date(),
            lastActivityAt: Date())
    }

    func launch(_ record: AgentRecord, spawnDepth: Int = 0) -> AgentRunnerLaunch {
        AgentRunnerLaunch(record: record, spawnDepth: spawnDepth)
    }
    let claude = AgentSupervisor.productionRunner(for: launch(record(.claudeCode, model: "anthropic/claude-opus-5")))
    let codex = AgentSupervisor.productionRunner(for: launch(record(.codex, model: "openai-codex/gpt-5.6-sol")))
    let gemini = AgentSupervisor.productionRunner(for: launch(record(.gemini, model: "google/gemini-4-hydrogen-low")))
    let piRecord = record(.pi, model: "openai-codex/gpt-5.6-sol")
    let pi = AgentSupervisor.productionRunner(for: launch(piRecord))
    try expect(claude is ClaudeAgentRunner, "Claude Code did not construct ClaudeAgentRunner")
    try expect(codex is CodexAgentRunner, "Codex did not construct CodexAgentRunner")
    try expect(gemini is GeminiAgentRunner, "Gemini did not construct GeminiAgentRunner")
    try expect(pi is PiRpcAgentRunner, "Pi + OpenAI model did not construct PiRpcAgentRunner")
    let piConfig = AgentSupervisor.runnerConfig(for: piRecord, spawnDepth: 0)
    let piArgs = PiRpcAgentRunner.processArguments(
        model: piConfig.model, thinking: piConfig.thinking,
        sessionId: piConfig.sessionId, extraArgs: piConfig.extraArgs)
    try expect(piArgs == ["--mode", "rpc", "--model", "openai-codex/gpt-5.6-sol", "--session-id", AgentSupervisor.sessionId(for: piRecord.id)],
               "strict Pi argv changed: \(piArgs)")

    // C8: pi subagent spawning had four independent blockers; this is #3 —
    // whenever `PiAgentRunner.Config.extensionPaths` carries a path (its own
    // default resolves it from the real ~/.pi/agent/extensions at spawn
    // time — impure by design, so NOT re-asserted here against host state),
    // `run()` must forward it into pi's argv as `-e <path>`, or
    // continuum-spawn-agent.ts never loads no matter what the role allowlist
    // permits. This pins the pure plumbing with a fixture path; the impure
    // resolution (does the file actually exist on disk?) is covered
    // separately by PiExtensionInstallerChecks against an injected throwaway
    // root — never the real ~/.pi here.
    let fixtureExtensionPath = "/private/tmp/continuum-c8-fixture/continuum-spawn-agent.ts"
    let piArgsWithExtension = PiAgentRunner.processArguments(
        model: piConfig.model, thinking: piConfig.thinking, sessionId: piConfig.sessionId,
        extraArgs: piConfig.extraArgs, prompt: "PROMPT", extensionPaths: [fixtureExtensionPath])
    try expect(piArgsWithExtension == ["-p", "--mode", "json", "--model", "openai-codex/gpt-5.6-sol",
                                       "--session-id", AgentSupervisor.sessionId(for: piRecord.id),
                                       "-e", fixtureExtensionPath, "PROMPT"],
               "strict Pi argv's -e must sit right after the session flag, ahead of extras and the prompt, got \(piArgsWithExtension)")

    // T5 (2026-08-25). `toolsArguments(roleId:allowingSpawn:)` has said since C8
    // that "the caller passes `allowingSpawn: depth < maxSpawnDepth`". No
    // production caller ever did — both went through the convenience overload,
    // which hardcodes false — so Array's own pi spawn tool was denied to every
    // ROLED agent for as long as it shipped. Dylan: "delegate agent in Pi doesn't
    // work."
    //
    // This must use a ROLED record. A roleless pi agent sends no `--tools` at
    // all, and pi treats an absent allowlist as permit-everything, so it has had
    // both spawn verbs all along — a roleless witness would have passed while the
    // defect stood, which is the exact shape of a check that never runs.
    let roledRoot = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appendingPathComponent("continuum-t5-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
        at: roledRoot.appendingPathComponent(".pi/agents", isDirectory: true),
        withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: roledRoot) }
    try """
        ---
        name: scout
        description: Reads and greps.
        tools: read, grep
        ---
        Read things.
        """.write(
            to: roledRoot.appendingPathComponent(".pi/agents/scout.md"),
            atomically: true, encoding: .utf8)

    var roled = record(.pi, model: "openai-codex/gpt-5.6-sol")
    roled.role = "scout"
    roled.cwd = roledRoot.path
    roled.lastObservedWhere = roledRoot.path
    // `runnerConfig` builds the registry from `checkoutRoot`, which `init`
    // defaults from `cwd` — so assigning `cwd` after the fact is not enough, and
    // getting this wrong reads as "the role has no tools" rather than as a
    // mis-set fixture.
    roled.checkoutRoot = roledRoot.path
    // Below the cap, the model is OFFERED the spawn verbs, so it never proposes
    // what it cannot have — better than refusing after the fact.
    for depth in [0, 1] {
        let args = AgentSupervisor.runnerConfig(for: roled, spawnDepth: depth).extraArgs
        try expect(args == ["--tools", "read, grep, spawn_agent, delegate_agent, array_workspace_context, array_open_document, array_find_agent, array_inspect_agent, array_canvas_query, array_canvas_apply, array_board_query, array_board_apply, array_board_manage, array_delegate, array_reveal_agent, array_open_agent_tile, array_close_agent_tile, array_get_operation, array_message_agent, array_update_agent, array_device_list, array_device_open, array_device_observe, array_device_act, array_device_close, array_device_build_run, array_browser_open, array_browser_navigate, array_browser_snapshot, array_browser_click, array_browser_type, array_browser_press_key, array_browser_scroll, array_browser_wait_for, array_browser_take_screenshot, array_browser_evaluate, array_browser_console, array_browser_select, array_notify, array_report, array_status, array_schedule_agent, array_stop_agent"],
                   "a roled pi agent at depth \(depth) must be offered the complete delegation set "
                   + "(Array's spawn_agent, no wait_agents since Array delivers results, and the third-party delegate_agent) "
                   + "plus the CX-01 host bridge tools — got \(args)")
    }
    // At the cap, withheld — Array's own limit, enforced by omission.
    let cappedArgs = AgentSupervisor.runnerConfig(
        for: roled, spawnDepth: AgentSupervisor.maxSpawnDepth).extraArgs
    try expect(cappedArgs == ["--tools", "read, grep, array_workspace_context, array_open_document, array_find_agent, array_inspect_agent, array_canvas_query, array_canvas_apply, array_board_query, array_board_apply, array_board_manage, array_delegate, array_reveal_agent, array_open_agent_tile, array_close_agent_tile, array_get_operation, array_message_agent, array_update_agent, array_device_list, array_device_open, array_device_observe, array_device_act, array_device_close, array_device_build_run, array_browser_open, array_browser_navigate, array_browser_snapshot, array_browser_click, array_browser_type, array_browser_press_key, array_browser_scroll, array_browser_wait_for, array_browser_take_screenshot, array_browser_evaluate, array_browser_console, array_browser_select, array_notify, array_report, array_status, array_schedule_agent, array_stop_agent"],
               "a roled pi agent AT the spawn depth cap must not be offered a spawn verb (host bridge tools are not depth-gated), got \(cappedArgs)")

    // A roleless agent is unrestricted and must stay that way: passing --tools at
    // all would NARROW what it can do today.
    try expect(AgentSupervisor.runnerConfig(for: piRecord, spawnDepth: 0).extraArgs.isEmpty,
               "a roleless pi agent must still send no --tools, or this change narrows it")

    let catalog = AgentModelCatalog()
    catalog.resetForQA(snapshot: .init(harness: .claudeCode, readiness: .ready, models: ["anthropic/claude-opus-5"], displayNames: ["anthropic/claude-opus-5": "Claude Opus 5"], contextWindows: ["anthropic/claude-opus-5": 1]))
    catalog.resetForQA(snapshot: .init(harness: .codex, readiness: .loggedOut, models: ["openai-codex/gpt-5.6-sol"], displayNames: ["openai-codex/gpt-5.6-sol": "Codex"], contextWindows: ["openai-codex/gpt-5.6-sol": 2]))
    catalog.resetForQA(snapshot: .init(harness: .pi, readiness: .ready, models: ["google/gemini"], displayNames: ["google/gemini": "Gemini"], contextWindows: ["google/gemini": 3]))
    try expect(catalog.snapshot(for: .claudeCode).models == ["anthropic/claude-opus-5"], "Claude catalogue leaked")
    try expect(catalog.snapshot(for: .codex).readiness == .loggedOut, "Codex readiness leaked")
    try expect(catalog.snapshot(for: .pi).displayNames == ["google/gemini": "Gemini"], "Pi metadata leaked")

    let codexCache = Data(#"{"models":[{"slug":"gpt-6-astra","display_name":"GPT-6-Astra","visibility":"list","context_window":1050000},{"slug":"internal","display_name":"Internal","visibility":"hide"}]}"#.utf8)
    guard let liveCodex = AgentModelCatalog.parseCodexModelsCache(codexCache) else {
        throw Failure(description: "a valid Codex models cache did not parse")
    }
    try expect(liveCodex.models == ["openai-codex/gpt-6-astra"], "Codex live catalogue did not preserve its exact visible model id: \(liveCodex.models)")
    try expect(liveCodex.displayNames["openai-codex/gpt-6-astra"] == "GPT-6-Astra", "Codex live display name was lost")
    try expect(liveCodex.contextWindows["openai-codex/gpt-6-astra"] == 1_050_000, "Codex live context window was lost")
    try expect(AgentModelCatalog.parseCodexModelsCache(Data(#"{"models":[]}"#.utf8)) == nil, "an empty Codex cache replaced the fallback")
    let codexRPC: [String: Any] = ["data": [
        ["model": "gpt-6-astra", "displayName": "GPT-6 Astra", "hidden": false],
        ["model": "service-only", "displayName": "Service", "hidden": true],
    ]]
    try expect(AgentModelCatalog.parseCodexModelListResponse(codexRPC)?.models == ["openai-codex/gpt-6-astra"],
               "Codex app-server model/list did not remain the visible account-aware source")

    // The claude catalogue used to be SCRAPED out of `claude --help`: the quoted
    // words in its `--model` paragraph, prefixed with `anthropic/`. By
    // construction those are the aliases the paragraph itself calls "an alias for
    // the latest model" — a name that renames itself under the user, is not a key
    // in the context-window map, and can never select a previous model. The scrape
    // is gone; the harness serves the CLI's own `initialize` catalogue, keyed by
    // resolved id, and the probe no longer runs `--help` at all (see the launch
    // count below).
    for id in AgentModelCatalog().snapshot(for: .claudeCode).models {
        let argument = ClaudeCLIBackend.modelArgument(forCatalogId: id)
        try expect(argument.hasPrefix("claude-") && argument.contains(where: \.isNumber),
                   "the claude harness served the alias \(id) — only a model's full name may be offered")
    }

    try expect(LegacyAgentHarnessMigration.resolve(
        evidence: .init(hasCodexThread: false, hasClaudeConversation: true, hasPiSession: true),
        storedPreference: .claudeCode) == nil, "ambiguous Claude/Pi evidence guessed")

    // Every state that refuses a prompt must SAY why. All three are reachable in
    // ordinary use — a legacy record whose harness could not be inferred, the
    // seconds after launch while the catalogue probe is still out, and a model that
    // is not the harness's. Each was silent before: `send` returned false, the
    // caller returned, and the prompt simply did not go.
    let refusalCatalog = AgentModelCatalog()
    refusalCatalog.resetForQA(snapshot: .init(harness: .claudeCode, readiness: .ready, models: ["anthropic/claude-opus-5"]))
    refusalCatalog.resetForQA(snapshot: .init(harness: .codex, readiness: .checking, models: ["openai-codex/gpt-5.6-sol"]))
    refusalCatalog.resetForQA(snapshot: .init(harness: .pi, readiness: .loggedOut, models: ["google/gemini"]))

    var unresolved = record(.claudeCode, model: "anthropic/claude-opus-5")
    unresolved.harness = nil
    func refusal(_ probe: AgentRecord) -> String {
        AgentSupervisor.sendRefusal(record: probe, catalog: refusalCatalog) ?? "<accepted>"
    }
    try expect(refusal(unresolved).contains("harness ownership is unresolved"),
               "an unresolved harness refused without saying so: \(refusal(unresolved))")
    try expect(refusal(record(.codex, model: "openai-codex/gpt-5.6-sol")).contains("still starting up"),
               "a still-probing harness refused without saying so: \(refusal(record(.codex, model: "openai-codex/gpt-5.6-sol")))")
    // S3: signed out says so AND names the CLI's own login (non-negotiable 3).
    try expect(refusal(record(.pi, model: "google/gemini")).contains("signed out")
               && refusal(record(.pi, model: "google/gemini")).contains("/login <provider>"),
               "a logged-out harness refused without saying so: \(refusal(record(.pi, model: "google/gemini")))")
    try expect(refusal(record(.claudeCode, model: "openai-codex/gpt-5.6-sol")).contains("cannot run"),
               "a model the harness does not own refused without saying so: \(refusal(record(.claudeCode, model: "openai-codex/gpt-5.6-sol")))")
    try expect(AgentSupervisor.sendRefusal(record: record(.claudeCode, model: "anthropic/claude-opus-5"), catalog: refusalCatalog) == nil,
               "a ready harness holding its own model was refused")
    // 0.7.24: the claude and codex catalogues are the CLIs' own now, and each
    // drops older models from its list. An agent persisted on one keeps running:
    // those CLIs take the exact id and refuse a bad one themselves.
    try expect(AgentSupervisor.sendRefusal(record: record(.claudeCode, model: "anthropic/claude-opus-4-5"), catalog: refusalCatalog) == nil,
               "an existing claude agent was refused because claude's own list stopped naming its model: \(refusal(record(.claudeCode, model: "anthropic/claude-opus-4-5")))")
    // Pi keeps the strict rule: its `--model` fuzzy-matches, so an id it did not
    // list could silently run a different model.
    let piRefusalCatalog = AgentModelCatalog()
    piRefusalCatalog.resetForQA(snapshot: .init(harness: .pi, readiness: .ready, models: ["google/gemini"]))
    let unlistedPi = AgentSupervisor.sendRefusal(record: record(.pi, model: "google/gemini-old"), catalog: piRefusalCatalog) ?? "<accepted>"
    try expect(unlistedPi.contains("cannot run"),
               "a pi agent on a model pi does not list must still be refused, got \(unlistedPi)")

    let countable = AgentModelCatalog(probeExecutor: { _, arguments, _ in
        switch arguments {
        case ["--list-models"]: return "provider model context max-out thinking images\nopenai-codex gpt-test 1 1 yes no"
        case ["auth", "status", "--json"]: return #"{"loggedIn":true}"#
        case ["login", "status"]: return "Logged in using ChatGPT"
        case ["models"]: return AgentCatalogQAFixture.agyModelsListing
        default: return nil
        }
    })
    countable.enableLiveRefresh()
    try expect(!countable.requestRefresh(), "an in-flight catalogue refresh was not coalesced")
    for _ in 0..<100 where countable.refreshInFlightForQA { Thread.sleep(forTimeInterval: 0.01) }
    let completedProbeCount = countable.probeLaunchCountForQA
    try expect(completedProbeCount == 4, "one refresh did not run exactly the Pi list, Claude auth, Codex auth, and Gemini list probes: \(completedProbeCount)")
    try expect(!countable.requestRefresh(now: Date()), "the 15-second refresh throttle was bypassed")
    _ = countable.snapshot(for: .claudeCode)
    _ = countable.snapshot(for: .codex)
    _ = countable.snapshot(for: .gemini)
    _ = countable.snapshot(for: .pi)
    try expect(countable.probeLaunchCountForQA == completedProbeCount, "snapshot rendering spawned a probe")

    // agy titles its own session (`session_info_update`). A Gemini agent adopts
    // that title after its turn, as a Claude agent adopts claude's ai-title.
    let namingRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("strict-harness-gemini-title-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: namingRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: namingRoot) }
    func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }
    let titledRunner = ScriptedAgentRunner(
        script: [
            .turnStarted(threadId: "gemini-title", turnId: "gemini-title#1"),
            .contentDelta(threadId: "gemini-title", turnId: "gemini-title#1", streamKind: .assistant, delta: "Done."),
            .turnCompleted(threadId: "gemini-title", turnId: "gemini-title#1", outcome: .completed, errorMessage: nil),
        ],
        runtimeObservations: [.providerTitle("Check the config file")])
    let namingStore = AgentStore(applicationSupportDirectory: namingRoot)
    let namingSupervisor = AgentSupervisor(store: namingStore, makeRunner: { _ in titledRunner })
    let geminiAgent = namingSupervisor.spawn(
        role: nil, prompt: nil, cwd: namingRoot, harness: .gemini,
        model: AgentCatalogQAFixture.gemini.models.first ?? "", thinking: "high")
    try expect(namingSupervisor.send("Look at the config file", to: geminiAgent), "the Gemini agent refused a prompt")
    try expect(waitUntil { namingSupervisor.records[geminiAgent]?.displayNameSource == .harness },
               "a Gemini agent did not adopt agy's session title: name=\(String(describing: namingSupervisor.records[geminiAgent]?.displayName)) source=\(String(describing: namingSupervisor.records[geminiAgent]?.displayNameSource))")
    try expect(namingSupervisor.records[geminiAgent]?.displayName == "Check the config file"
               && (try? namingStore.load(id: geminiAgent))??.displayName == "Check the config file",
               "agy's title did not reach the record and the store")

    // Production Gemini launch config witness:
    // (a) With a loaded catalogue, a base Gemini id resolves to the exact
    //     suffixed agy model id (`gemini-4-neon-high`).
    // (b) With an empty/unloaded catalogue, the production launch path must
    //     NEVER send the bare base id (`gemini-4-neon`) to agy — it must refuse
    //     the launch with a plain reason instead.
    AgentModelCatalog.shared.resetForQA(snapshot: AgentCatalogQAFixture.gemini)
    defer { AgentModelCatalog.shared.resetForQA() }
    let loadedNeon = record(.gemini, model: "google/gemini-4-neon")
    let loadedConfig: GeminiAgentRunner.Config? = AgentSupervisor.geminiRunnerConfig(for: loadedNeon)
    try expect(loadedConfig?.model == "gemini-4-neon-high",
               "loaded catalogue must resolve google/gemini-4-neon + high -> gemini-4-neon-high, got \(String(describing: loadedConfig?.model))")
    let loadedRunner = AgentSupervisor.productionRunner(for: launch(loadedNeon))
    try expect(loadedRunner is GeminiAgentRunner,
               "loaded catalogue must construct GeminiAgentRunner")

    let emptySnapshot = AgentHarnessCatalogSnapshot(harness: .gemini, readiness: .checking, models: [])
    let emptyCatalogConfig: GeminiAgentRunner.Config? = AgentSupervisor.geminiRunnerConfig(for: loadedNeon, catalog: emptySnapshot)
    let emptyCatalogRunner = AgentSupervisor.geminiRunner(for: loadedNeon, catalog: emptySnapshot)
    try expect(emptyCatalogConfig == nil && !(emptyCatalogRunner is GeminiAgentRunner),
               "empty Gemini catalogue must refuse launch instead of sending bare base id (got config.model=\(String(describing: emptyCatalogConfig?.model)), runner=\(type(of: emptyCatalogRunner)))")

    // Legacy suffixed id still launches even before the catalogue loads.
    let legacySuffixed = record(.gemini, model: "google/gemini-4-hydrogen-low")
    let legacyConfig: GeminiAgentRunner.Config? = AgentSupervisor.geminiRunnerConfig(for: legacySuffixed, catalog: emptySnapshot)
    try expect(legacyConfig?.model == "gemini-4-hydrogen-low",
               "legacy suffixed Gemini id must still pass through verbatim, got \(String(describing: legacyConfig?.model))")

    // Unsupported effort on a Gemini model (e.g. xhigh on Carbon) must sync
    // the effective effort onto the record so the composer never hides what ran.
    AgentModelCatalog.shared.resetForQA(snapshot: AgentCatalogQAFixture.gemini)
    let effortRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("strict-harness-gemini-effort-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: effortRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: effortRoot) }
    let effortRunner = ScriptedAgentRunner(script: [
        .turnStarted(threadId: "gemini-effort", turnId: "gemini-effort#1"),
        .turnCompleted(threadId: "gemini-effort", turnId: "gemini-effort#1", outcome: .completed, errorMessage: nil),
    ])
    let effortStore = AgentStore(applicationSupportDirectory: effortRoot)
    let effortSupervisor = AgentSupervisor(store: effortStore, makeRunner: { _ in effortRunner })
    let carbonAgent = effortSupervisor.spawn(
        role: nil, prompt: nil, cwd: effortRoot, harness: .gemini,
        model: "google/gemini-4-carbon", thinking: "xhigh")
    try expect(effortSupervisor.send("Check effort sync", to: carbonAgent), "Carbon agent refused prompt")
    try expect(effortSupervisor.records[carbonAgent]?.thinking == "medium",
               "unsupported xhigh on Carbon must sync effective effort (medium) onto record, got \(String(describing: effortSupervisor.records[carbonAgent]?.thinking))")
}
