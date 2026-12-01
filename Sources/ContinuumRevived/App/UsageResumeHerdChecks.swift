import AppKit
import ContinuumRevivedCore
import Foundation

/// 2026-11-20 hotfix: one successful turn freed every usage-paused agent, ~16
/// cold-cache resumes in 3 minutes. Drives the production supervisor, runner
/// (fake `claude`) and resume clock with 4 leads and 12 helpers paused on one
/// account, then opens the window:
/// 1. one agent resumes at once, and however many ticks pass nobody else does
///    until the stagger (a few seconds) has passed;
/// 2. then one more per stagger, leads before helpers, until EVERY agent has
///    resumed exactly once: nothing caps it, a reading at 70% included, and a
///    lead's helper resumes by itself.
@MainActor
func runUsageResumeHerdChecks() async throws {
    struct Failure: Error, CustomStringConvertible { let description: String }
    func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        guard condition else { throw Failure(description: message()) }
    }
    func waitFor(_ message: @autoclosure () -> String, timeout: TimeInterval = 30, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure(description: message())
    }

    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("usage-herd-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let claudeBin = root.appendingPathComponent("claude-bin", isDirectory: true)
    _ = try AgentSteeringQAFakes.install(.claude, in: claudeBin)
    let originalPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
    setenv("PATH", "\(claudeBin.path):\(originalPath)", 1)
    defer { setenv("PATH", originalPath, 1) }
    let personalClaude = root.appendingPathComponent("personal-claude", isDirectory: true)
    try fm.createDirectory(at: personalClaude.appendingPathComponent("projects"), withIntermediateDirectories: true)
    let cwd = root.appendingPathComponent("project", isDirectory: true)
    try fm.createDirectory(at: cwd, withIntermediateDirectories: true)

    let supervisor = AgentSupervisor(
        store: AgentStore(applicationSupportDirectory: root.appendingPathComponent("support", isDirectory: true)),
        makeRunner: AgentSupervisor.productionRunner,
        submissionRecoveryStore: AgentComposerDraftStore(applicationSupportDirectory: root, debounceInterval: 0))
    supervisor.personalClaudeDirectory = personalClaude
    supervisor.personalCodexDirectory = root.appendingPathComponent("personal-codex", isDirectory: true)
    supervisor.accountUsageReader = { _ in nil }
    supervisor.accountFallbackPreference = false
    supervisor.helperCompletionEnabled = { _ in true }
    var now = Date()
    supervisor.usagePauseNow = { now }
    supervisor.helperCompletionNow = { now }
    try require((1...10).contains(supervisor.usageResumeStagger),
                "resumes are a few seconds apart, got \(supervisor.usageResumeStagger) s")
    defer { supervisor.stopAll() }

    let account = supervisor.activeAccount(for: .claudeCode)
    let folder = account.configDirectory ?? "<default>"
    func exhaust(_ on: Bool) throws {
        try (on ? folder + "\n" : "").write(to: claudeBin.appendingPathComponent("exhausted.txt"), atomically: true, encoding: .utf8)
    }
    try "You've hit your 5-hour limit · resets 1:40am (America/Toronto)"
        .write(to: claudeBin.appendingPathComponent("limit-line.txt"), atomically: true, encoding: .utf8)

    let model = "anthropic/claude-haiku-4-5-20251001"
    let leads = (0..<4).map { i in
        supervisor.spawn(role: nil, prompt: nil, cwd: cwd, harness: .claudeCode, model: model, thinking: "low", displayName: "Lead \(i)")
    }
    var helpers: [AgentID] = []
    for (i, lead) in leads.enumerated() {
        for j in 0..<3 {
            helpers.append(supervisor.spawn(role: nil, prompt: nil, cwd: cwd, harness: .claudeCode, model: model, thinking: "low",
                                            parentAgentID: lead, displayName: "Helper \(i).\(j)"))
        }
    }
    let other = supervisor.spawn(role: nil, prompt: nil, cwd: cwd, harness: .claudeCode, model: model, thinking: "low")

    try exhaust(true)
    for id in helpers + leads {
        try require(supervisor.send("PLAIN task", to: id), "send refused: \(supervisor.sendRefusal(for: id) ?? "?")")
        try await waitFor("every agent pauses on usage") { !supervisor.isRunning(id) && supervisor.usagePause(for: id) != nil }
        now.addTimeInterval(1)
    }
    now.addTimeInterval(30)
    await supervisor.flushHelperCompletions()

    // The window opens: one agent on the account succeeds, and the account
    // reads 70% used, which is room.
    try exhaust(false)
    let before = supervisor.usageResumeLogForQA.count
    try require(supervisor.send("PLAIN open", to: other), "the unrelated agent refused")
    try await waitFor("the window opening resumes a lead") { supervisor.usageResumeLogForQA.count > before }
    supervisor.applyAccountUsageReading(
        .init(identity: AgentAccountIdentity(harness: .claudeCode, email: "me@example.com", organizationName: "Me",
                                             organizationId: "org-me", plan: "max", observedAt: now),
              quota: AgentAccountQuotaSnapshot(harness: .claudeCode,
                  windows: [AgentQuotaWindow(kind: .fiveHour, utilization: 0.70, resetsAt: now.addingTimeInterval(3 * 3600))],
                  observedAt: now.addingTimeInterval(120), source: .claudeUsageRequest, accountId: account.id)),
        accountId: account.id)
    for _ in 0..<5 { supervisor.runUsageResumeTick() }
    try await Task.sleep(for: .milliseconds(400))
    try require(supervisor.usageResumeLogForQA.count == before + 1,
                "inside the stagger only one resumes, got \(supervisor.usageResumeLogForQA.count - before)")
    let everyone = leads + helpers
    for step in 1..<everyone.count {
        try await waitFor("resumed turns settle") { (everyone + [other]).allSatisfy { !supervisor.isRunning($0) } }
        now.addTimeInterval(supervisor.usageResumeStagger + 1)
        supervisor.runUsageResumeTick()
        try await waitFor("resume \(step + 1) of \(everyone.count) starts; \(supervisor.usagePauses.count) still paused") {
            supervisor.usageResumeLogForQA.count >= before + step + 1
        }
        try require(supervisor.usageResumeLogForQA.count == before + step + 1, "one per stagger")
    }
    let resumed = Array(supervisor.usageResumeLogForQA.dropFirst(before))
    try require(resumed.count == everyone.count && Set(resumed) == Set(everyone) && Set(resumed.prefix(4)) == Set(leads),
                "every agent resumes once, leads first")
    try await waitFor("everything settles") { everyone.allSatisfy { !supervisor.isRunning($0) } }
    try require(supervisor.usagePauses.isEmpty, "nothing stays paused, got \(supervisor.usagePauses.count)")
    print("usage-resume-herd-check: PASS")
}
