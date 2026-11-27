import ContinuumRevivedCore
import Foundation

/// Calls array_delegate over the mounted workspace MCP host. A real runner
/// usage stop from the offline Claude fixture changes the Settings pick, and
/// the next helper starts its first Claude process on that account.
@MainActor
func runDelegationAccountChecks() async throws {
    typealias Checks = WorkspaceAgentReportChecks
    let bench = try Checks.makeBench(label: "delegation-account")
    defer { bench.tearDown() }
    try AgentSteeringQAFakes.install(.claude, in: bench.binDir)
    let model = ManagedModeChecks.model
    AgentModelCatalog.shared.resetForQA(snapshot: .init(harness: .claudeCode, readiness: .ready, models: [model]))

    let supervisor = bench.supervisor
    var now = Date()
    let workReset = now.addingTimeInterval(3_600)
    let personalReset = now.addingTimeInterval(10_800)
    supervisor.personalClaudeDirectory = bench.binDir.appendingPathComponent("personal-claude")
    try FileManager.default.createDirectory(
        at: supervisor.personalClaudeDirectory.appendingPathComponent("projects"), withIntermediateDirectories: true)
    supervisor.accountUsageReader = { _ in nil }
    supervisor.accountFallbackPreference = true
    supervisor.usagePauseNow = { now }
    let oldChooser = ProcessInfo.processInfo.environment[ManagedChooser.environmentKey]
    setenv(ManagedChooser.environmentKey, "0", 1)
    defer {
        if let oldChooser { setenv(ManagedChooser.environmentKey, oldChooser, 1) }
        else { unsetenv(ManagedChooser.environmentKey) }
    }

    let personal = AgentAccount.defaultAccount(for: .claudeCode)
    let work = try supervisor.addAccount(harness: .claudeCode, label: "Work")
    func reading(_ account: AgentAccount, _ fraction: Double, resetsAt: Date) {
        supervisor.applyAccountUsageReading(
            .init(identity: .init(harness: .claudeCode, email: "\(account.id)@example.com", organizationName: account.label,
                                  organizationId: "org-\(account.id)", plan: "max", observedAt: now),
                  quota: .init(harness: .claudeCode,
                               windows: [.init(kind: .fiveHour, utilization: fraction, resetsAt: resetsAt)],
                               observedAt: now, source: .claudeUsageRequest, accountId: account.id)),
            accountId: account.id)
    }
    func folder(_ account: AgentAccount) -> String { account.configDirectory ?? "<default>" }
    func exhaust(_ accounts: [AgentAccount], until reset: Date) throws {
        try accounts.map(folder).joined(separator: "\n").write(
            to: bench.binDir.appendingPathComponent("exhausted.txt"), atomically: true, encoding: .utf8)
        try String(Int(reset.timeIntervalSince1970)).write(
            to: bench.binDir.appendingPathComponent("limit-reset.txt"), atomically: true, encoding: .utf8)
    }
    try "You've hit your 5-hour limit".write(
        to: bench.binDir.appendingPathComponent("limit-line.txt"), atomically: true, encoding: .utf8)
    reading(personal, 0.69, resetsAt: personalReset)
    reading(work, 0.80, resetsAt: workReset)
    try Checks.expect(supervisor.switchAccount(to: work.id) == .switched(finishingTurns: 0), "fixture must start on Work")
    let lead = supervisor.spawn(role: nil, prompt: nil, cwd: bench.f.pbRoot, harness: .claudeCode,
                                model: model, thinking: AgentModelConfig.defaultThinking,
                                projectId: bench.f.projectPb, projectRoot: bench.f.pbRoot, displayName: "Lead")
    let mcp = try bench.collectConfiguration(for: lead)
    func delegate(_ task: String) async throws -> Checks.ToolReply {
        try await Checks.call(mcp, "array_delegate", ["task": task, "idempotencyKey": task])
    }
    func launches(_ id: AgentID) -> [(argv: [String], configDir: String)] {
        let session = AgentSupervisor.claudeSessionId(for: id)
        return AgentSteeringQAFakes.argvLog(in: bench.binDir).filter { $0.argv.contains(session) }
    }
    func expectHelper(_ task: String, on account: AgentAccount) async throws {
        let reply = try await delegate(task)
        guard !reply.isError, let result = reply.reply["result"] as? [String: Any],
              let raw = result["childAgentId"] as? String, let uuid = UUID(uuidString: raw) else {
            throw Checks.Failure(description: "\(task): delegation was refused: \(reply.reply)")
        }
        let child = AgentID(rawValue: uuid)
        try Checks.expect(supervisor.records[child]?.parentAgentID == lead, "\(task): helper must belong to the lead")
        try await AgentPresenceChecks.eventually("\(task): helper did not finish", timeout: 15) {
            !supervisor.isRunning(child) && supervisor.records[child]?.latestTerminalEvent != nil
        }
        let directories = launches(child).map(\.configDir)
        try Checks.expect(directories == [folder(account)],
                          "\(task): helper must launch once, on \(account.label). Got \(directories)")
        try Checks.expect(supervisor.records[child]?.latestTerminalEvent?.outcome == .succeeded,
                          "\(task): helper's first turn must succeed")
    }

    func expectRefusal(_ task: String, including expected: [String], excluding ineligible: [String]) async throws {
        let childrenBefore = supervisor.children(of: lead)
        let launchCountBefore = AgentSteeringQAFakes.argvLog(in: bench.binDir).count
        let reply = try await delegate(task)
        let reason = (reply.reply["error"] as? [String: Any])?["message"] as? String ?? ""
        try Checks.expect(
            reply.isError && Checks.errorCode(reply) == "unsupported"
                && expected.allSatisfy { reason.contains($0) } && !ineligible.contains { reason.contains($0) }
                && supervisor.children(of: lead) == childrenBefore
                && AgentSteeringQAFakes.argvLog(in: bench.binDir).count == launchCountBefore,
            "\(task) must refuse with \(expected) and omit \(ineligible), without creating a helper. Got \(reply.reply)")
    }

    func expectSettingsPick(_ account: AgentAccount) throws {
        let saved = supervisor.accountStore.load().active[AgentHarness.claudeCode.rawValue] ?? personal.id
        let firstRow = supervisor.settingsAccountRows().first { $0.harness == .claudeCode }
        try Checks.expect(supervisor.activeAccount(for: .claudeCode).id == account.id
                          && saved == account.id && firstRow?.id == account.id && firstRow?.isActive == true,
                          "Settings must select and persist \(account.label). Saved \(saved)")
    }

    try await expectHelper("Healthy active account", on: work)
    try expectSettingsPick(work)
    print("delegation-account-check: healthy active account starts the helper on Work")

    let spare = try supervisor.addAccount(harness: .claudeCode, label: "Spare")
    reading(spare, 0.10, resetsAt: personalReset)
    supervisor.applyAccountUsageReading(.init(identity: nil, quota: nil, signedOut: true), accountId: spare.id)
    supervisor.accountFallbackPreference = false
    reading(work, 1, resetsAt: workReset)
    try await expectRefusal("Automatic fallback is off", including: [work.label], excluding: [spare.label])
    try expectSettingsPick(work)
    reading(work, 0.80, resetsAt: workReset)
    supervisor.accountFallbackPreference = true

    let otherLead = supervisor.spawn(role: nil, prompt: nil, cwd: bench.f.pbRoot, harness: .claudeCode,
                                     model: model, thinking: AgentModelConfig.defaultThinking,
                                     projectId: bench.f.projectPb, projectRoot: bench.f.pbRoot, displayName: "Other lead")

    // Drive a Work limit through the runner. Delegate as soon as the switch
    // is observable, while the lead's own continuation can still be running.
    try exhaust([work], until: workReset)
    try Checks.expect(supervisor.send("PLAIN witness the Work limit", to: lead), "fixture lead's send was refused")
    try await AgentPresenceChecks.eventually("the Work usage stop did not arrive", timeout: 15) {
        supervisor.usagePause(for: lead)?.accountId == work.id
            || supervisor.usageResumeLogForQA.contains(lead)
    }
    try expectSettingsPick(personal)
    let switchNotice = "Switched Claude to \(personal.label): \(work.label) is at its limit until \(AgentUsagePause.clock(workReset, now: now))"
    try Checks.expect(bench.f.delegate.qaWorkspaceManagementMessage == switchNotice,
                      "the global switch must show its account and reset. Got \(bench.f.delegate.qaWorkspaceManagementMessage ?? "no notice")")
    try await expectHelper("Helper after the account switch", on: personal)
    try await AgentPresenceChecks.eventually("lead did not resume on Personal", timeout: 15) {
        launches(lead).last?.configDir == folder(personal) && !supervisor.isRunning(lead)
            && supervisor.records[lead]?.latestTerminalEvent?.outcome == .succeeded
    }
    try Checks.expect(launches(lead).first?.configDir == folder(work)
                      && launches(lead).last?.argv.contains("--resume") == true,
                      "the lead must resume its Work session on Personal")
    print("delegation-account-check: Work's limit switched the Settings pick to Personal, and the next helper started there")

    try Checks.expect(supervisor.send("PLAIN unrelated lead after the switch", to: otherLead), "unrelated lead refused its turn")
    try await AgentPresenceChecks.eventually("the unrelated lead did not finish", timeout: 15) {
        !supervisor.isRunning(otherLead) && supervisor.records[otherLead]?.latestTerminalEvent != nil
    }
    try Checks.expect(launches(otherLead).map(\.configDir) == [folder(personal)]
                      && supervisor.records[otherLead]?.latestTerminalEvent?.outcome == .succeeded,
                      "an unrelated lead's next launch must use the same Personal pick")

    reading(work, 1, resetsAt: workReset)
    reading(personal, 1, resetsAt: personalReset)
    let namedResets = [work.label, personal.label, AgentUsagePause.clock(workReset, now: now),
                       AgentUsagePause.clock(personalReset, now: now)]
    try await expectRefusal("Every signed-in account is spent", including: namedResets, excluding: [spare.label])
    try expectSettingsPick(personal)
    print("delegation-account-check: all spent accounts are named with their reset times")

    now = workReset.addingTimeInterval(1)
    reading(work, 0.10, resetsAt: workReset.addingTimeInterval(3_600))
    supervisor.runUsageResumeTick()
    try expectSettingsPick(personal)
    print("delegation-account-check: Work's reset leaves Personal selected")
    print("delegation-account-check: PASS")
}
