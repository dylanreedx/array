import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore
import Foundation

/// `--helper-retry-retire-check` — a helper replaced by `retryOf` never runs
/// again.
///
/// On 2026-12-01 a lead moved a usage-paused Claude helper to Codex. The pause
/// was dropped, but its Claude process stayed alive; 31 minutes later that
/// process fired its own scheduled wakeup, hit the limit again and re-armed the
/// automatic resume, beside a replacement working the same checkout.
///
/// Production mount, supervisor and runners (scripted `claude` and `codex` on
/// PATH), and the production `agent.delegate` dispatch for the retry.
@MainActor
func runHelperRetryRetireChecks() async throws {
    struct Failure: Error, CustomStringConvertible { let description: String }
    guard let support = ProcessInfo.processInfo.environment["CONTINUUM_APP_SUPPORT"] else {
        throw Failure(description: "refusing to run without CONTINUUM_APP_SUPPORT")
    }
    // Unbuffered, so a hung run still shows how far it got.
    setvbuf(stdout, nil, _IONBF, 0)
    func step(_ name: String) { print("step \(name)") }
    var failures: [String] = []
    func report(_ ok: Bool, _ message: @autoclosure () -> String) {
        let text = message()
        print("\(ok ? "ok  " : "FAIL") \(text)")
        if !ok { failures.append(text) }
    }
    func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        guard condition else { throw Failure(description: "precondition: " + message()) }
    }
    func waitFor(_ message: String, timeout: TimeInterval = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure(description: "precondition timed out: \(message)")
    }

    let fm = FileManager.default
    let f = try WorkspaceAPIChecks.makeFixture()
    let bin = f.tempRoot.appendingPathComponent("provider-bin", isDirectory: true)
    _ = try AgentSteeringQAFakes.install(.claude, in: bin)
    _ = try AgentSteeringQAFakes.install(.codex, in: bin)
    let originalPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
    setenv("PATH", "\(bin.path):\(originalPath)", 1)
    defer { setenv("PATH", originalPath, 1) }
    AgentModelCatalog.shared.resetForQA(snapshot: AgentCatalogQAFixture.claude)
    AgentModelCatalog.shared.resetForQA(snapshot: AgentCatalogQAFixture.codex)
    let delegate = f.delegate
    let supervisor = delegate.qaAgentSupervisor
    let personal = f.tempRoot.appendingPathComponent("personal-claude", isDirectory: true)
    try fm.createDirectory(at: personal.appendingPathComponent("projects"), withIntermediateDirectories: true)
    supervisor.personalClaudeDirectory = personal
    supervisor.personalCodexDirectory = f.tempRoot.appendingPathComponent("personal-codex", isDirectory: true)
    supervisor.accountUsageReader = { _ in nil }
    var now = Date()
    supervisor.usagePauseNow = { now }
    defer { supervisor.stopAll() }
    _ = support

    func received(_ needle: String) -> Int {
        AgentSteeringQAFakes.receivedFrames(in: bin).filter { frame in
            guard let data = try? JSONSerialization.data(withJSONObject: frame) else { return false }
            return String(decoding: data, as: UTF8.self).contains(needle)
        }.count
    }

    step("fixture")
    // The lead, on its tile, with workspace tools — what `array_delegate` needs.
    let model = AgentModelCatalog.shared.snapshot(for: .claudeCode).seedModel!
    let lead = supervisor.spawn(role: nil, prompt: nil, cwd: f.pbRoot, harness: .claudeCode, model: model,
                                thinking: "low", projectId: f.projectPb, projectRoot: f.pbRoot)
    _ = supervisor.setWorkspaceToolsEnabled(agentID: lead, true)
    let scope = CreationScope(projectId: f.projectPb, projectRoot: f.pbRoot.path, homeRelativePath: nil, source: .zone, zoneId: f.zoneB)
    guard case let .spawned(tile) = try f.runtime.ensureSpawner(forProjectId: f.projectPb)
        .spawnManagedAgentForExistingAgent(lead, supervisor: supervisor, creationScope: scope) else {
        throw Failure(description: "precondition: the lead must have a tile")
    }
    supervisor.attach(agentID: lead, to: tile)
    delegate.wireManagedAgentTile(tile, agentID: lead)

    // Delegation asks the person first; unanswered, the real alert blocks here.
    f.api.approvalHandler = { _ in .allowForSession }
    var calls = 0
    func dispatch(_ op: String, _ fields: [String: Any]) async throws -> WorkspaceAPIService.Reply {
        calls += 1
        var payload = fields
        payload["idempotencyKey"] = "retire-\(calls)"
        step("dispatch \(op) \(calls)")
        var reply: WorkspaceAPIService.Reply?
        f.api.dispatchAsync(agentId: lead, requestId: "retire-\(calls)", op: op, payload: payload) { reply = $0 }
        try await waitFor("\(op) answers") { reply != nil }
        step("answered \(op) \(calls)")
        return reply!
    }
    func child(_ reply: WorkspaceAPIService.Reply, _ what: String) throws -> AgentID {
        guard case let .result(object) = reply, let raw = object["childAgentId"]?.string, let uuid = UUID(uuidString: raw) else {
            throw Failure(description: "precondition: \(what): expected a helper, got \(reply)")
        }
        return AgentID(rawValue: uuid)
    }

    step("delegate the Claude helper")
    // A Claude helper that stops on a used-up window and is left paused.
    let oldReply = try await dispatch("agent.delegate", ["task": "PLAIN first", "harness": "Claude Code",
                                                    "presentation": ["camera": "preserve"]])
    let old = try child(oldReply, "delegate")
    step("helper spawned")
    try await waitFor("the helper's first turn") {
        !supervisor.isRunning(old) && supervisor.records[old]?.latestTerminalEvent?.outcome == .succeeded
    }
    step("pause it on usage")
    let account = supervisor.activeAccount(for: .claudeCode)
    let folder = account.configDirectory ?? "<default>"
    func exhaust(_ on: Bool) throws {
        try (on ? folder + "\n" : "").write(to: bin.appendingPathComponent("exhausted.txt"), atomically: true, encoding: .utf8)
    }
    try "You've hit your 5-hour limit · resets 4:10am (America/Toronto)"
        .write(to: bin.appendingPathComponent("limit-line.txt"), atomically: true, encoding: .utf8)
    try exhaust(true)
    try require(supervisor.send("PLAIN second", to: old), "the second turn was refused")
    try await waitFor("the helper pauses on usage") { !supervisor.isRunning(old) && supervisor.usagePause(for: old) != nil }
    try require(supervisor.qaHasIdleSession(old), "the paused helper's CLI session must still be alive, as it was")
    _ = try await dispatch("agent.message", ["agentId": old.rawValue.uuidString, "text": "HELD-FOR-THE-OLD-HELPER"])
    try await waitFor("the message waits behind the pause") { !supervisor.queuedMessages(for: old).isEmpty }
    // What a person typed and a helper's result, waiting in the same queue.
    let drafts = delegate.qaAgentComposerDraftStore
    _ = await drafts.enqueueMessage(text: "TYPED-FOR-THE-OLD", for: old)
    try await drafts.enqueueScheduledMessage(
        id: UUID(), text: supervisor.agentMessageText("CHILD-RESULT-FOR-THE-OLD", from: lead), for: old, asHelperSteer: true)
    try await waitFor("the helper may be retried") { supervisor.mayRetry(old, from: lead) }

    // An Array schedule of its own, due after the retry.
    _ = supervisor.setWorkspaceToolsEnabled(agentID: old, true)
    _ = try supervisor.wakeupRequest(["op": "create", "idempotencyKey": "retire-wake",
                                      "prompt": "SCHEDULED-FOR-THE-OLD", "intervalSeconds": 60], for: old)
    try require(supervisor.canDeliverScheduledWakeup(to: old), "the schedule must be deliverable before the retry")

    step("retry onto Codex")
    // THE RETRY, onto another harness, through the delegation service.
    let newReply = try await dispatch("agent.delegate", ["task": "PLAIN take over", "harness": "Codex", "retryOf": old.rawValue.uuidString,
                                                    "presentation": ["camera": "preserve"]])
    let new = try child(newReply, "retryOf")
    try require(new != old && supervisor.records[new]?.harness == .codex, "a Codex replacement")
    try await Task.sleep(for: .milliseconds(500))
    let terminalAfterRetry = supervisor.records[old]?.latestTerminalEvent
    let sentToClaude = AgentSteeringQAFakes.receivedFrames(in: bin).count
    report(supervisor.records[old]?.supersededBy == new, "the original names its replacement")
    report(supervisor.usagePause(for: old) == nil, "its pending auto-resume is cancelled")
    report(supervisor.queuedMessages(for: old).isEmpty && received("HELD-FOR-THE-OLD-HELPER") == 0,
           "the held message is dropped and never reaches the original")
    report(!supervisor.qaHasIdleSession(old), "its live CLI session is ended")
    let rows = SidebarTruth.replacingRetries(in: delegate.agentInboxRowsForQA()).map(\.id)
    report(rows.contains(new.rawValue) && !rows.contains(old.rawValue), "the sidebar shows the replacement in the original's place")

    step("scheduled wakeup")
    // The lead, still its parent, asks to retry the original again.
    let records = supervisor.records.count
    let again = try await dispatch("agent.delegate", ["task": "PLAIN a second replacement", "harness": "Codex",
                                                  "retryOf": old.rawValue.uuidString, "presentation": ["camera": "preserve"]])
    var refusal = ""
    if case let .error(error) = again { refusal = error.message }
    report(refusal.contains(new.rawValue.uuidString) && supervisor.records.count == records,
           "a second retry is refused naming the replacement, and adds no helper (got \(again))")

    for text in ["TYPED-FOR-THE-OLD", "CHILD-RESULT-FOR-THE-OLD"] {
        let arrived = (try? await waitFor("\(text) reaches the replacement") { received(text) > 0 }) != nil
        report(arrived && AgentSteeringQAFakes.receivedFrames(in: bin).contains {
            let frame = String(describing: $0)
            return frame.contains(text) && frame.contains("Forwarded from")
        }, "\(text) is forwarded to the replacement with a note")
    }
    let left = await drafts.queuedWorkItems(for: old)
    report(left.isEmpty && !supervisor.qaQueueIsPaused(old), "the original's queue is empty and closed (\(left.count) left)")

    // The original's own scheduled wakeup comes due.
    let session = AgentSupervisor.claudeSessionId(for: old)
    try Data().write(to: bin.appendingPathComponent("wake-\(session)"))
    try await Task.sleep(for: .seconds(2))
    let woke = (try? String(contentsOf: bin.appendingPathComponent("woke.log"), encoding: .utf8))?.contains(session) ?? false
    report(!woke, "its own scheduled wakeup cannot fire")
    report(supervisor.usagePause(for: old) == nil, "no new pause (and so no new auto-resume) appears")

    step("usage returns")
    // Usage returns, which resumes a paused helper by itself. (Changed: no
    // detaching from the lead is needed, since no helper waits for one.)
    try exhaust(false)
    now.addTimeInterval(24 * 3600)
    for _ in 0..<3 {
        supervisor.runUsageResumeTick()
        try await Task.sleep(for: .milliseconds(600))
        now.addTimeInterval(supervisor.usageResumeStagger + 1)
    }
    report(!supervisor.usageResumeLogForQA.contains(old), "usage returning resumes nothing on the original")

    step("other ways to start it")
    // Nothing else may start it either.
    report(!supervisor.send("PLAIN typed afterwards", to: old), "a direct prompt is refused")
    _ = try await dispatch("agent.message", ["agentId": old.rawValue.uuidString, "text": "MESSAGE-AFTERWARDS"])
    try await Task.sleep(for: .seconds(1))
    try await supervisor.qaTickWakeups(now: Date().addingTimeInterval(120))
    try await Task.sleep(for: .seconds(1))
    report(supervisor.queuedMessages(for: old).isEmpty && received("SCHEDULED-FOR-THE-OLD") == 0,
           "its due Array schedule is neither queued nor run")
    report(supervisor.prewarmSession(for: old) == false, "no new session is started for it")
    report(!supervisor.isRunning(old) && !supervisor.qaHasIdleSession(old)
            && supervisor.records[old]?.latestTerminalEvent == terminalAfterRetry
            && AgentSteeringQAFakes.receivedFrames(in: bin).filter { String(describing: $0).contains("MESSAGE-AFTERWARDS") || String(describing: $0).contains("typed afterwards") }.isEmpty,
           "the original ran no turn after the retry (claude frames at retry \(sentToClaude), terminal \(String(describing: supervisor.records[old]?.latestTerminalEvent?.outcome)))")
    report(!supervisor.mayRetry(old, from: lead), "it cannot be retried again; the replacement is the one to retry")

    step("relaunch")
    // A helper of the original that finishes now reports to the replacement.
    // An agent that can have helpers holds workspace tools; so does its heir.
    _ = supervisor.setWorkspaceToolsEnabled(agentID: new, true)
    _ = supervisor.spawn(role: nil, prompt: "PLAIN late work", cwd: f.pbRoot, harness: .claudeCode, model: model,
                         thinking: "low", parentAgentID: old, displayName: "GRANDCHILD-LATE")
    let late = (try? await waitFor("the late result reaches the replacement", timeout: 40) {
        AgentSteeringQAFakes.receivedFrames(in: bin).contains {
            let frame = String(describing: $0)
            return frame.contains("GRANDCHILD-LATE") && frame.contains("Forwarded from")
        }
    }) != nil
    let after = await drafts.queuedWorkItems(for: old)
    report(late && after.isEmpty, "a result arriving later goes to the replacement, not the closed queue")

    // After a relaunch it is still retired.
    let relaunched = AgentSupervisor(store: AgentStore(smokeTest: false), makeRunner: AgentSupervisor.productionRunner)
    relaunched.personalClaudeDirectory = personal
    relaunched.accountUsageReader = { _ in nil }
    defer { relaunched.stopAll() }
    _ = relaunched.restore()
    report(relaunched.records[old]?.supersededBy == new && !relaunched.send("PLAIN after relaunch", to: old)
            && relaunched.usagePause(for: old) == nil, "after a relaunch it is still retired")

    guard failures.isEmpty else { throw Failure(description: "\(failures.count) failed: " + failures.joined(separator: " | ")) }
    print("helper-retry-retire-check: PASS")
}
