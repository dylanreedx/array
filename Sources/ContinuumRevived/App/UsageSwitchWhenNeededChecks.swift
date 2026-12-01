import AppKit
import ContinuumRevivedCore
import Foundation

/// `--usage-switch-when-needed-check`: while any account of a CLI has room,
/// usage-paused agents and new delegations go to it.
///
/// Seen on 0.7.64: Claude Work hit its 5-hour limit. Most helpers were moved to
/// Personal, but one that an earlier fallback had moved ONTO Work stayed paused
/// "Array does not resume a lead's helper by itself" although Personal had
/// room, and a new delegation was refused as exhausted, because fallback moved
/// single agents and never the account in use.
///
/// Production supervisor, runner (fake `claude`, exhausted per account folder),
/// resume clock and, for delegation, the workspace API's `agent.delegate`.
@MainActor
func runUsageSwitchWhenNeededChecks() async throws {
    struct Failure: Error, CustomStringConvertible { let description: String }
    func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        guard condition else { throw Failure(description: message()) }
    }
    func waitFor(_ message: @autoclosure () -> String, timeout: TimeInterval = 15, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure(description: message())
    }

    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("usage-switch-when-needed-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let originalPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
    defer { setenv("PATH", originalPath, 1) }

    /// One supervisor with Personal and Work, a lead and its helper.
    @MainActor final class Case {
        let claudeBin: URL
        let supervisor: AgentSupervisor
        let personal = AgentAccount.defaultAccount(for: .claudeCode)
        let work: AgentAccount
        let cwd: URL
        var now = Date()
        init(_ root: URL, path: String) throws {
            let fm = FileManager.default
            claudeBin = root.appendingPathComponent("claude-bin", isDirectory: true)
            _ = try AgentSteeringQAFakes.install(.claude, in: claudeBin)
            setenv("PATH", "\(claudeBin.path):\(path)", 1)
            let personalClaude = root.appendingPathComponent("personal-claude", isDirectory: true)
            try fm.createDirectory(at: personalClaude.appendingPathComponent("projects"), withIntermediateDirectories: true)
            cwd = root.appendingPathComponent("project", isDirectory: true)
            try fm.createDirectory(at: cwd, withIntermediateDirectories: true)
            supervisor = AgentSupervisor(
                store: AgentStore(applicationSupportDirectory: root.appendingPathComponent("support", isDirectory: true)),
                makeRunner: AgentSupervisor.productionRunner,
                submissionRecoveryStore: AgentComposerDraftStore(applicationSupportDirectory: root, debounceInterval: 0))
            supervisor.personalClaudeDirectory = personalClaude
            supervisor.personalCodexDirectory = root.appendingPathComponent("personal-codex", isDirectory: true)
            supervisor.accountUsageReader = { _ in nil }
            supervisor.helperCompletionEnabled = { _ in true }
            work = try supervisor.addAccount(harness: .claudeCode, label: "Work")
            // Weak: a late callback can outlive the case that owned the clock.
            supervisor.usagePauseNow = { [weak self] in self?.now ?? Date() }
            supervisor.helperCompletionNow = { [weak self] in self?.now ?? Date() }
            try "You've hit your 5-hour limit · resets 1:40am (America/Toronto)"
                .write(to: claudeBin.appendingPathComponent("limit-line.txt"), atomically: true, encoding: .utf8)
            // Fallback only picks a login the CLI has verified.
            for account in [personal, work] {
                supervisor.applyAccountUsageReading(.init(identity: identity(account), quota: nil), accountId: account.id)
            }
        }
        func identity(_ account: AgentAccount) -> AgentAccountIdentity {
            AgentAccountIdentity(harness: .claudeCode, email: "\(account.id)@example.com", organizationName: account.label,
                                 organizationId: "org-\(account.id)", plan: "max", observedAt: now)
        }
        func agent(parent: AgentID? = nil, in directory: URL? = nil) -> AgentID {
            supervisor.spawn(role: nil, prompt: nil, cwd: directory ?? cwd, harness: .claudeCode,
                             model: "anthropic/claude-haiku-4-5-20251001", thinking: "low", parentAgentID: parent)
        }
        func folder(_ a: AgentAccount) -> String { a.configDirectory ?? "<default>" }
        func exhaust(_ accounts: [AgentAccount]) throws {
            try accounts.map { folder($0) + "\n" }.joined()
                .write(to: claudeBin.appendingPathComponent("exhausted.txt"), atomically: true, encoding: .utf8)
        }
        func reading(_ account: AgentAccount, _ used: Double, resetIn: TimeInterval = 86_400) {
            supervisor.applyAccountUsageReading(
                .init(identity: identity(account),
                      quota: AgentAccountQuotaSnapshot(harness: .claudeCode,
                          windows: [AgentQuotaWindow(kind: .fiveHour, utilization: used, resetsAt: now.addingTimeInterval(resetIn))],
                          observedAt: now, source: .claudeUsageRequest, accountId: account.id)),
                accountId: account.id)
        }
        var active: AgentAccount { supervisor.activeAccount(for: .claudeCode) }
        func launches(_ id: AgentID) -> [String] {
            let session = AgentSupervisor.claudeSessionId(for: id)
            return AgentSteeringQAFakes.argvLog(in: claudeBin).filter { $0.argv.contains(session) }.map(\.configDir)
        }
        func frames(_ needle: String) -> Int {
            AgentSteeringQAFakes.receivedFrames(in: claudeBin).filter { frame in
                guard let data = try? JSONSerialization.data(withJSONObject: frame) else { return false }
                return String(decoding: data, as: UTF8.self).contains(needle)
            }.count
        }
        func finished(_ id: AgentID, on account: AgentAccount) -> Bool {
            !supervisor.isRunning(id) && supervisor.usagePause(for: id) == nil && launches(id).last == folder(account)
                && supervisor.records[id]?.latestTerminalEvent?.outcome == .succeeded
        }
        /// Time passing: with every turn settled, the clock moves past a
        /// stagger and the resume timer fires (a lead paused beside its helper
        /// resumes first, and the helper follows).
        func passTime(_ ids: [AgentID]) {
            guard !supervisor.records.keys.contains(where: { supervisor.isRunning($0) }),
                  ids.contains(where: { supervisor.usagePause(for: $0) != nil }) else { return }
            now.addTimeInterval(6)
            supervisor.runUsageResumeTick()
        }
        func paused(_ id: AgentID) -> Bool { !supervisor.isRunning(id) && supervisor.usagePause(for: id) != nil }
        func state(_ id: AgentID) -> String {
            "account=\(active.label) pause=\(supervisor.usagePause(for: id) != nil) running=\(supervisor.isRunning(id)) "
                + "launches=\(launches(id).map { $0 == folder(personal) ? "Personal" : "Work" }) "
                + "outcome=\(String(describing: supervisor.records[id]?.latestTerminalEvent?.outcome))"
        }
    }

    var failures: [String] = []
    var number = 0
    func run(_ name: String, _ body: (Case) async throws -> Void) async {
        number += 1
        do {
            let c = try Case(root.appendingPathComponent("case-\(number)", isDirectory: true), path: originalPath)
            defer {
                c.supervisor.stopAll()
                FakeCLILifecycleChecks.terminate(in: c.claudeBin)
            }
            try await body(c)
            print("usage-switch-when-needed-check: \(name): PASS")
        } catch {
            failures.append("\(name): \(error)")
            print("usage-switch-when-needed-check: \(name): FAIL \(error)")
        }
    }

    // 1. The incident: an idle helper that an earlier fallback took to Work.
    await run("1 a helper moved once moves again when that account runs out") { c in
        let helper = c.agent(parent: c.agent())
        try c.exhaust([c.personal])
        try require(c.supervisor.send("PLAIN first", to: helper), "send refused")
        try await waitFor("it moves to Work and finishes: \(c.state(helper))") { c.finished(helper, on: c.work) }
        c.now.addTimeInterval(7200)
        c.reading(c.personal, 0.20)
        try c.exhaust([c.work])
        try require(c.supervisor.send("PLAIN second", to: helper), "second send refused")
        try await waitFor("Work runs out: it goes to Personal and resumes by itself: \(c.state(helper))") {
            c.active.id == c.personal.id && c.finished(helper, on: c.personal)
        }
    }

    // 2. Mid-turn: one helper hits the limit mid-turn while another is still
    //    working on the same account. Nothing healthy is stopped.
    await run("2 a mid-turn stop moves the account and stops nothing else") { c in
        c.supervisor.switchAccount(to: c.work.id)
        c.supervisor.accountSwitchDeadline = 0.5
        let lead = c.agent()
        let elsewhere = c.cwd.appendingPathComponent("second", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let busy = c.agent(parent: lead, in: elsewhere), stopped = c.agent(parent: lead)
        try require(c.supervisor.send("STUCK long work", to: busy), "send refused")
        try await waitFor("the long turn runs: \(c.state(busy))") { c.supervisor.isRunning(busy) && c.frames("STUCK long work") == 1 }
        // The fake reads the exhausted list as it takes the turn: let it.
        try await Task.sleep(for: .milliseconds(300))
        try c.exhaust([c.work])
        try require(c.supervisor.send("PLAIN hits the limit", to: stopped), "send refused")
        try await waitFor("the stopped helper resumes on Personal: \(c.state(stopped))") { c.finished(stopped, on: c.personal) }
        try require(c.active.id == c.personal.id && c.supervisor.isRunning(busy), "the running turn is left alone: \(c.state(busy))")
        // Changed: an automatic move is the Settings switch, so a turn left on the
        // old account is shown as switching, with its deadline and Move now.
        try require(c.supervisor.agentsFinishingOnPreviousAccount(.claudeCode) == [busy], "the turn left behind is listed")
        try await waitFor("past the deadline Settings offers Move now") {
            c.supervisor.settingsAccountRows().contains { $0.primaryAction == .moveNow }
        }
        c.supervisor.stop(busy)
        try await waitFor("the long turn stops") { !c.supervisor.isRunning(busy) }
        try require(c.supervisor.send("PLAIN after", to: busy), "send after stop refused")
        try await waitFor("its next turn signs in as Personal: \(c.state(busy))") { c.finished(busy, on: c.personal) }
    }

    // 3. Idle, paused with every account spent; room appears elsewhere.
    for byReset in [false, true] {
        await run("\(byReset ? "3b" : "3a") an idle helper goes to an account that \(byReset ? "reset" : "reads as having room")") { c in
            c.supervisor.switchAccount(to: c.work.id)
            let helper = c.agent(parent: c.agent())
            c.reading(c.personal, 1.0, resetIn: 600)
            try c.exhaust([c.work, c.personal])
            try require(c.supervisor.send("PLAIN spend", to: helper), "send refused")
            try await waitFor("it pauses with every account spent: \(c.state(helper))") { c.paused(helper) }
            try await Task.sleep(for: .milliseconds(300))
            try require(c.paused(helper) && c.active.id == c.work.id && c.launches(helper).count == 1,
                        "nothing moves while no account has room: \(c.state(helper))")
            try c.exhaust([c.work])
            if byReset {
                c.now.addTimeInterval(700)
                c.supervisor.runUsageResumeTick()
            } else {
                c.now.addTimeInterval(120)
                c.reading(c.personal, 0.20)
                try await waitFor("the reading alone moves the account: \(c.state(helper))") { c.active.id == c.personal.id }
            }
            try await waitFor("it moves to Personal and resumes with nobody asking: \(c.state(helper))") {
                c.passTime([helper])
                return c.active.id == c.personal.id && c.finished(helper, on: c.personal)
            }
        }
    }

    // 4. A paused helper with messages held for it.
    await run("4 a helper with held messages resumes and gets them once") { c in
        c.supervisor.switchAccount(to: c.work.id)
        let lead = c.agent()
        let helper = c.agent(parent: lead)
        c.reading(c.personal, 1.0)
        try c.exhaust([c.work, c.personal])
        try require(c.supervisor.send("PLAIN spend", to: helper), "send refused")
        try await waitFor("it pauses: \(c.state(helper))") { c.paused(helper) }
        try require(c.supervisor.deliverAgentMessage("HELD-FIRST", from: lead, to: helper, hops: 1).delivery == .held
            && c.supervisor.deliverAgentMessage("HELD-SECOND", from: lead, to: helper, hops: 1).delivery == .held,
                    "with no room the messages are held")
        try c.exhaust([c.work])
        c.now.addTimeInterval(120)
        c.reading(c.personal, 0.20)
        try await waitFor("the reading alone moves the account: \(c.state(helper))") { c.active.id == c.personal.id }
        try await waitFor("it resumes on Personal with its queue empty: \(c.state(helper))") {
            c.passTime([helper])
            return c.finished(helper, on: c.personal) && c.supervisor.queuedMessages(for: helper).isEmpty
        }
        try await Task.sleep(for: .milliseconds(400))
        try require(c.frames("HELD-FIRST") == 1 && c.frames("HELD-SECOND") == 1,
                    "each held message arrives once: \(c.frames("HELD-FIRST")), \(c.frames("HELD-SECOND"))")
    }

    // 5. Both spent and nothing but stops to go by: each is tried, no ping-pong.
    await run("5 with both accounts spent nothing bounces between them") { c in
        let helper = c.agent(parent: c.agent())
        try c.exhaust([c.work, c.personal])
        try require(c.supervisor.send("PLAIN spend", to: helper), "send refused")
        try await waitFor("it tries the other account once and pauses: \(c.state(helper))") {
            c.paused(helper) && c.launches(helper).count == 2
        }
        for _ in 0..<4 {
            c.now.addTimeInterval(25)
            c.supervisor.runUsageResumeTick()
            try await Task.sleep(for: .milliseconds(300))
        }
        try require(c.paused(helper) && c.launches(helper).count == 2, "spent accounts were retried: \(c.state(helper))")
    }

    // 6. A lead's helper whose own account resets, with nowhere to move.
    await run("6 a helper whose own account resets resumes by itself") { c in
        c.supervisor.switchAccount(to: c.work.id)
        let helper = c.agent(parent: c.agent())
        c.reading(c.personal, 1.0, resetIn: 86_400 * 6)
        try c.exhaust([c.work, c.personal])
        try require(c.supervisor.send("PLAIN spend", to: helper), "send refused")
        try await waitFor("it pauses: \(c.state(helper))") { c.paused(helper) }
        guard let reset = c.supervisor.usagePause(for: helper)?.resetsAt else { throw Failure(description: "no reset stated") }
        try c.exhaust([c.personal])
        c.now = reset.addingTimeInterval(30)
        c.supervisor.runUsageResumeTick()
        try await waitFor("it resumes on Work with nobody asking: \(c.state(helper))") { c.finished(helper, on: c.work) }
    }

    // 7. Many paused agents and an account with room but not much of it.
    await run("7 every paused agent resumes, a few seconds apart") { c in
        c.supervisor.switchAccount(to: c.work.id)
        let lead = c.agent()
        let helpers = (0..<6).map { _ in c.agent(parent: lead) }
        c.reading(c.personal, 1.0)
        try c.exhaust([c.work, c.personal])
        for helper in helpers {
            try require(c.supervisor.send("PLAIN spend", to: helper), "send refused")
            try await waitFor("each pauses: \(c.state(helper))") { c.paused(helper) }
        }
        let before = c.supervisor.usageResumeLogForQA.count
        try c.exhaust([c.work])
        c.now.addTimeInterval(120)
        c.reading(c.personal, 0.80)
        try await waitFor("the first resumes") { c.supervisor.usageResumeLogForQA.count == before + 1 }
        try await Task.sleep(for: .milliseconds(300))
        try require(c.supervisor.usageResumeLogForQA.count == before + 1, "they do not all start at once")
        for step in 1..<helpers.count {
            try await waitFor("turns settle") { helpers.allSatisfy { !c.supervisor.isRunning($0) } }
            c.now.addTimeInterval(6)
            c.supervisor.runUsageResumeTick()
            try await waitFor("helper \(step + 1) of \(helpers.count) resumes 6 s later; \(c.supervisor.usagePauses.count) still paused") {
                c.supervisor.usageResumeLogForQA.count >= before + step + 1
            }
        }
        try await waitFor("every one finishes on Personal") { helpers.allSatisfy { c.finished($0, on: c.personal) } }
    }

    // 8. A resume refused for now (another agent is writing the checkout), due
    //    by its reset or by a reading that shows the account refilled early.
    for byReading in [false, true] {
        await run("\(byReading ? "8b a refill" : "8a a reset") resume refused for now is tried again, never abandoned") { c in
            c.supervisor.accountFallbackPreference = false
            c.supervisor.switchAccount(to: c.work.id)
            let lead = c.agent()
            let helper = c.agent(parent: lead), writer = c.agent(parent: lead)
            try c.exhaust([c.work])
            try require(c.supervisor.send("PLAIN spend", to: helper), "send refused")
            try await waitFor("it pauses: \(c.state(helper))") { c.paused(helper) }
            guard let reset = c.supervisor.usagePause(for: helper)?.resetsAt else { throw Failure(description: "no reset stated") }
            try c.exhaust([])
            try require(c.supervisor.send("STUCK writes", to: writer), "writer refused")
            try await waitFor("the writer runs") { c.supervisor.isRunning(writer) && c.launches(writer).count == 1 }
            if byReading {
                c.now.addTimeInterval(120)
                c.reading(c.work, 0.20)
            } else {
                c.now = reset.addingTimeInterval(30)
                c.supervisor.runUsageResumeTick()
            }
            try await Task.sleep(for: .milliseconds(400))
            try require(c.paused(helper) && c.supervisor.usagePause(for: helper)?.resumesAutomatically == true,
                        "refused for now, it stays automatic: \(c.state(helper))")
            c.supervisor.stop(writer)
            try await waitFor("the writer stops") { !c.supervisor.isRunning(writer) }
            c.now.addTimeInterval(31)
            c.supervisor.runUsageResumeTick()
            try await waitFor("it is tried again and resumes: \(c.state(helper))") { c.finished(helper, on: c.work) }
        }
    }

    // 10. An account the person picks although it reads used up stays picked.
    await run("10 a used-up account the person picked is kept until it has room") { c in
        var notices: [String] = []
        c.supervisor.onAccountFallbackNotice = { notices.append($0) }
        c.reading(c.work, 1.0, resetIn: 3_600)
        c.reading(c.personal, 0.20)
        c.supervisor.switchAccount(to: c.work.id)
        let helper = c.agent(parent: c.agent())
        try c.exhaust([c.work])
        try require(c.supervisor.send("PLAIN pinned", to: helper), "send refused")
        try await waitFor("it pauses on the picked account: \(c.state(helper))") { c.paused(helper) }
        for _ in 0..<3 {
            c.now.addTimeInterval(25)
            c.reading(c.personal, 0.15)
            c.supervisor.runUsageResumeTick()
            try await Task.sleep(for: .milliseconds(300))
        }
        try require(c.active.id == c.work.id && c.paused(helper) && c.launches(helper) == [c.folder(c.work)],
                    "the person's pick is not overridden: \(c.state(helper))")
        try require(c.supervisor.settingsAccountRows().first { $0.id == c.personal.id }?.primaryAction == .switchTo,
                    "Settings offers the switch")
        try require(notices.count == 1 && notices.first?.contains("Personal has room") == true,
                    "one notice offers the account with room, got \(notices)")
        try c.exhaust([])
        c.now.addTimeInterval(120)
        c.reading(c.work, 0.20)
        try await waitFor("with room back it resumes on the picked account: \(c.state(helper))") {
            c.passTime([helper])
            return c.finished(helper, on: c.work)
        }
        try c.exhaust([c.work])
        c.now.addTimeInterval(7_200)
        c.reading(c.personal, 0.20)
        try require(c.supervisor.send("PLAIN later", to: helper), "later send refused")
        try await waitFor("the pin ended with the room: fallback works again: \(c.state(helper))") {
            c.passTime([helper])
            return c.active.id == c.personal.id && c.finished(helper, on: c.personal)
        }
    }

    // 11. Both stop without naming a reset: nothing flips between them as time
    //     passes; only a fresh reading with room moves the account.
    await run("11 undated stops never flip between accounts") { c in
        var notices: [String] = []
        c.supervisor.onAccountFallbackNotice = { notices.append($0) }
        try "You've hit your 5-hour limit"
            .write(to: c.claudeBin.appendingPathComponent("limit-line.txt"), atomically: true, encoding: .utf8)
        let elsewhere = c.cwd.appendingPathComponent("second", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let lead = c.agent()
        let one = c.agent(parent: lead), two = c.agent(parent: lead, in: elsewhere)
        try c.exhaust([c.work, c.personal])
        try require(c.supervisor.send("PLAIN spend", to: one) && c.supervisor.send("PLAIN spend", to: two), "send refused")
        @MainActor func settle() async throws {
            for _ in 0..<4 {
                try await waitFor("turns settle") { !c.supervisor.isRunning(one) && !c.supervisor.isRunning(two) && !c.supervisor.isRunning(lead) }
                c.now.addTimeInterval(6)
                c.supervisor.runUsageResumeTick()
                try await Task.sleep(for: .milliseconds(300))
            }
        }
        try await waitFor("both stop") { c.paused(one) && c.paused(two) }
        try await settle()
        let launches = c.launches(one).count + c.launches(two).count
        let moves = notices.count, held = c.active.id
        for _ in 0..<5 {
            c.now.addTimeInterval(700)
            c.supervisor.runUsageResumeTick()
            try await settle()
        }
        try require(moves <= 1 && notices.count == moves && c.active.id == held,
                    "at most one automatic switch, then none: \(moves) then \(notices)")
        try require(c.launches(one).count + c.launches(two).count == launches,
                    "spent accounts were retried: \(launches) -> \(c.launches(one).count + c.launches(two).count)")
        let other = held == c.work.id ? c.personal : c.work
        try c.exhaust([held == c.work.id ? c.work : c.personal])
        c.now.addTimeInterval(120)
        c.reading(other, 0.20)
        try await waitFor("a fresh reading with room moves it once and both resume: \(c.state(one)) / \(c.state(two))") {
            c.passTime([one, two])
            return c.active.id == other.id && c.finished(one, on: other) && c.finished(two, on: other)
        }
        try require(notices.count == moves + 1, "one switch for the reading, got \(notices)")
    }

    // 9. A new delegation, through the workspace API a lead calls.
    number += 1
    do {
        try await runUsageSwitchDelegationCase()
        print("usage-switch-when-needed-check: 9 a new delegation goes to the account with room: PASS")
    } catch {
        failures.append("9: \(error)")
        print("usage-switch-when-needed-check: 9 a new delegation goes to the account with room: FAIL \(error)")
    }

    guard failures.isEmpty else { throw Failure(description: "\(failures.count) of \(number) cases failed") }
    print("usage-switch-when-needed-check: PASS (\(number) cases)")
}

@MainActor
private func runUsageSwitchDelegationCase() async throws {
    let bench = try WorkspaceAgentReportChecks.makeBench(label: "usage-delegate")
    defer { bench.tearDown() }
    typealias Failure = WorkspaceAgentReportChecks.Failure
    let supervisor = bench.supervisor, parent = bench.f.agentId
    bench.f.api.approvalHandler = { _ in .allowForSession }
    let claudeBin = bench.binDir
    _ = try AgentSteeringQAFakes.install(.claude, in: claudeBin)
    let model = "anthropic/claude-sonnet-4-5"
    AgentModelCatalog.shared.resetForQA(snapshot: .init(
        harness: .claudeCode, readiness: .ready, models: [model],
        displayNames: [model: "Sonnet"], contextWindows: [model: 200_000]))
    let accountRoot = claudeBin.appendingPathComponent("accounts", isDirectory: true)
    let personalClaude = accountRoot.appendingPathComponent("personal-claude", isDirectory: true)
    try FileManager.default.createDirectory(at: personalClaude.appendingPathComponent("projects"), withIntermediateDirectories: true)
    supervisor.qaUseAccountStore(under: accountRoot)
    supervisor.personalClaudeDirectory = personalClaude
    supervisor.personalCodexDirectory = accountRoot.appendingPathComponent("personal-codex", isDirectory: true)
    supervisor.accountUsageReader = { _ in nil }
    let personal = AgentAccount.defaultAccount(for: .claudeCode)
    let work = try supervisor.addAccount(harness: .claudeCode, label: "Work")
    func reading(_ account: AgentAccount, _ used: Double) {
        let now = Date()
        supervisor.applyAccountUsageReading(
            .init(identity: AgentAccountIdentity(harness: .claudeCode, email: "\(account.id)@example.com", organizationName: account.label,
                                                 organizationId: "org-\(account.id)", plan: "max", observedAt: now),
                  quota: AgentAccountQuotaSnapshot(harness: .claudeCode,
                      windows: [AgentQuotaWindow(kind: .fiveHour, utilization: used, resetsAt: now.addingTimeInterval(86_400))],
                      observedAt: now, source: .claudeUsageRequest, accountId: account.id)),
            accountId: account.id)
    }
    func delegate(_ marker: String) -> WorkspaceAPIService.Reply {
        bench.f.api.dispatch(agentId: parent, requestId: "usage-\(marker)", op: "agent.delegate",
                             payload: ["task": "PLAIN \(marker)", "title": marker, "harness": "Claude Code",
                                       "idempotencyKey": "usage-key-\(marker)"])
    }
    supervisor.switchAccount(to: work.id)
    reading(personal, 0.20)
    reading(work, 1.0)
    let reply = delegate("room-elsewhere")
    guard case let .result(result) = reply,
          let child = result["childAgentId"]?.string.flatMap(UUID.init(uuidString:)).map(AgentID.init(rawValue:)) else {
        throw Failure(description: "the delegation must go to Personal, got \(reply)")
    }
    guard supervisor.activeAccount(for: .claudeCode).id == personal.id else {
        throw Failure(description: "the account in use must be Personal, is \(supervisor.activeAccount(for: .claudeCode).label)")
    }
    let session = AgentSupervisor.claudeSessionId(for: child)
    let folder = personal.configDirectory ?? "<default>"
    let launched = await waitUntil(timeout: 15, pollInterval: 0.02) {
        AgentSteeringQAFakes.argvLog(in: claudeBin).contains { $0.argv.contains(session) && $0.configDir == folder }
    }
    guard launched else { throw Failure(description: "the child never launched signed in as Personal") }

    reading(personal, 1.0)
    guard case let .error(refused) = delegate("none-left"), refused.message.contains("no eligible signed-in account with usage left") else {
        throw Failure(description: "with every account spent the delegation is refused and says so")
    }
    supervisor.accountFallbackPreference = false
    reading(work, 0.20)
    guard case let .error(off) = delegate("fallback-off"), off.message.contains("Automatic account fallback is off") else {
        throw Failure(description: "with the setting off the refusal says so")
    }
    guard supervisor.activeAccount(for: .claudeCode).id == personal.id else {
        throw Failure(description: "with the setting off nothing moves")
    }
    // The person picks the used-up account: delegation says so and stays on it.
    supervisor.switchAccount(to: work.id)
    supervisor.switchAccount(to: personal.id)
    supervisor.accountFallbackPreference = true
    guard case let .error(pinned) = delegate("picked"), pinned.message.contains("you chose it in Settings"),
          pinned.message.contains("Work has room"), supervisor.activeAccount(for: .claudeCode).id == personal.id else {
        throw Failure(description: "a delegation must not move off an account the person picked")
    }
}
