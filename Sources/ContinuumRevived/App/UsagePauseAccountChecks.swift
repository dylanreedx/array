import AppKit
import ContinuumRevivedCore
import Foundation

/// 2026-11-20 incident: three Claude helpers held the Work account when it hit
/// its 5-hour limit (resets 06:40Z) while Array had already moved to Personal
/// (21%). The pause belonged to Work, so the Work-keyed clears (a success or a
/// reading on Work, or its reset) could not fire for 3 hours, though every
/// agent's next launch signs in as the account in use.
///
/// Drives the production supervisor, runner (fake `claude`, exhausted per
/// account folder) and resume clock with two real accounts:
/// 1. a pause on Work ends when the account in use becomes Personal: the SAME
///    session resumes, signed in as Personal, with a continuation turn;
/// 2. a pause on the account still in use waits for its reset;
/// 3. after switching to another spent account, its latest reported reset
///    controls resume even if an earlier stop gave a later deadline.
@MainActor
func runUsagePauseAccountSwitchChecks() async throws {
    struct Failure: Error, CustomStringConvertible { let description: String }
    func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        guard condition else { throw Failure(description: message()) }
    }
    func waitFor(_ message: @autoclosure () -> String, timeout: TimeInterval = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure(description: message())
    }
    final class Logins: @unchecked Sendable {
        private let lock = NSLock()
        private var byAccount: [String: AgentAccountIdentity] = [:]
        func set(_ id: String, _ identity: AgentAccountIdentity) { lock.withLock { byAccount[id] = identity } }
        func read(_ account: AgentAccount) -> AgentAccountUsageProbe.Reading? {
            .init(identity: lock.withLock { byAccount[account.id] }, quota: nil)
        }
    }

    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("usage-account-switch-\(UUID().uuidString)", isDirectory: true)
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

    let logins = Logins()
    let supervisor = AgentSupervisor(
        store: AgentStore(applicationSupportDirectory: root.appendingPathComponent("support", isDirectory: true)),
        makeRunner: AgentSupervisor.productionRunner,
        submissionRecoveryStore: AgentComposerDraftStore(applicationSupportDirectory: root, debounceInterval: 0))
    supervisor.personalClaudeDirectory = personalClaude
    supervisor.personalCodexDirectory = root.appendingPathComponent("personal-codex", isDirectory: true)
    supervisor.accountUsageReader = { logins.read($0) }
    // This leg witnesses the account-in-use rule alone; automatic fallback is witnessed apart.
    supervisor.accountFallbackPreference = false
    var now = Date()
    supervisor.usagePauseNow = { now }
    supervisor.usageResumeStagger = 20
    defer { supervisor.stopAll() }

    let personal = AgentAccount.defaultAccount(for: .claudeCode)
    let work = try supervisor.addAccount(harness: .claudeCode, label: "Work")
    logins.set(personal.id, AgentAccountIdentity(harness: .claudeCode, email: "me@example.com", organizationName: "Me",
                                                 organizationId: "org-me", plan: "max", observedAt: now))
    logins.set(work.id, AgentAccountIdentity(harness: .claudeCode, email: "me@example.com", organizationName: "Team",
                                             organizationId: "org-team", plan: "team", observedAt: now))
    supervisor.refreshAccountUsage(harness: .claudeCode, minimumInterval: 0)
    try await waitFor("both logins must be read") {
        supervisor.accountIdentity(accountId: personal.id) != nil && supervisor.accountIdentity(accountId: work.id) != nil
    }
    let personalFolder = personal.configDirectory ?? "<default>"
    let workFolder = work.configDirectory ?? "<default>"
    func exhaust(_ folders: [String]) throws {
        try folders.map { $0 + "\n" }.joined().write(to: claudeBin.appendingPathComponent("exhausted.txt"), atomically: true, encoding: .utf8)
    }
    try "You've hit your 5-hour limit"
        .write(to: claudeBin.appendingPathComponent("limit-line.txt"), atomically: true, encoding: .utf8)
    func setLimitReset(_ reset: Date) throws {
        try String(Int(reset.timeIntervalSince1970)).write(
            to: claudeBin.appendingPathComponent("limit-reset.txt"), atomically: true, encoding: .utf8)
    }
    let olderPersonalReset = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down) + 3600)
    try setLimitReset(olderPersonalReset)

    let model = "anthropic/claude-haiku-4-5-20251001"
    let helper = supervisor.spawn(role: nil, prompt: nil, cwd: cwd, harness: .claudeCode, model: model, thinking: "low",
                                  displayName: "Helper")

    // 1. The pause is on Work; the account in use then becomes Personal.
    try require(supervisor.switchAccount(to: work.id) == .switched(finishingTurns: 0), "switch to Work")
    try exhaust([workFolder])
    try require(supervisor.send("PLAIN on work", to: helper), "send refused: \(supervisor.sendRefusal(for: helper) ?? "?")")
    try await waitFor("the helper must pause on Work's usage") { !supervisor.isRunning(helper) && supervisor.usagePause(for: helper) != nil }
    try require(supervisor.usagePause(for: helper)?.accountId == work.id,
                "the pause names Work, got \(String(describing: supervisor.usagePause(for: helper)?.accountId))")
    let before = supervisor.usageResumeLogForQA.count
    now.addTimeInterval(60)
    supervisor.runUsageResumeTick()
    try await Task.sleep(for: .milliseconds(300))
    try require(supervisor.usageResumeLogForQA.count == before && supervisor.usagePause(for: helper) != nil,
                "while Work is still the account in use, its pause waits for the reset")
    try require(supervisor.switchAccount(to: personal.id) == .switched(finishingTurns: 0), "switch back to Personal")
    try await waitFor("switching to an account with room must resume the pause on the new account") {
        supervisor.usageResumeLogForQA.dropFirst(before).contains(helper)
    }
    try await waitFor("the continuation finishes") { !supervisor.isRunning(helper) }
    try require(supervisor.usagePause(for: helper) == nil && supervisor.records[helper]?.latestTerminalEvent?.outcome == .succeeded,
                "the resumed helper finishes, got \(String(describing: supervisor.records[helper]?.latestTerminalEvent?.outcome))")
    let session = AgentSupervisor.claudeSessionId(for: helper)
    let log = AgentSteeringQAFakes.argvLog(in: claudeBin).filter { $0.argv.contains(session) }
    guard let last = log.last else { throw Failure(description: "the CLI never saw the helper's session") }
    try require(last.configDir == personalFolder, "the resume signs in as the account now in use (\(personalFolder)), got \(last.configDir)")
    try require(last.argv.contains("--resume"), "the resume continues the same conversation, got \(last.argv)")

    // 2. A pause on the account STILL in use never resumes early.
    try exhaust([personalFolder, workFolder])
    try require(supervisor.send("PLAIN on personal", to: helper), "second send refused")
    try await waitFor("the helper pauses on Personal") { !supervisor.isRunning(helper) && supervisor.usagePause(for: helper) != nil }
    try require(supervisor.usagePause(for: helper)?.resetsAt == olderPersonalReset,
                "Personal's stop must record the original reset")
    let atSecond = supervisor.usageResumeLogForQA.count
    now.addTimeInterval(60)
    supervisor.runUsageResumeTick()
    try await Task.sleep(for: .milliseconds(300))
    try require(supervisor.usageResumeLogForQA.count == atSecond && supervisor.usagePause(for: helper) != nil,
                "a pause on the account in use waits for its reset, never loops")

    // 3. Work's reset leaves the chosen Personal account exhausted.
    supervisor.stop(helper)
    try require(supervisor.switchAccount(to: work.id) == .switched(finishingTurns: 0), "switch to Work for the reset test")
    let workResetEpoch = Int(now.timeIntervalSince1970) + 300
    let workReset = Date(timeIntervalSince1970: Double(workResetEpoch))
    let personalReset = workReset.addingTimeInterval(600)
    try require(personalReset < olderPersonalReset, "the newer Personal reading must have an earlier reset")
    try setLimitReset(workReset)
    try require(supervisor.send("PLAIN wait for the chosen account reset", to: helper), "Work send refused")
    try await waitFor("the helper pauses on Work again") {
        !supervisor.isRunning(helper) && supervisor.usagePause(for: helper)?.accountId == work.id
    }
    try require(supervisor.usagePause(for: helper)?.resetsAt == workReset, "Work pause must record the fixture reset")
    guard let personalIdentity = supervisor.accountIdentity(accountId: personal.id) else {
        throw Failure(description: "Personal's signed-in fixture identity disappeared")
    }
    func readPersonalLimit(_ window: AgentQuotaWindowKind, reset: Date) {
        supervisor.applyAccountUsageReading(.init(
            identity: personalIdentity,
            quota: .init(harness: .claudeCode,
                         windows: [.init(kind: window, utilization: 1, resetsAt: reset)],
                         observedAt: now, source: .claudeUsageRequest, accountId: personal.id)),
            accountId: personal.id)
    }
    let personalWeeklyReset = workReset.addingTimeInterval(120)
    readPersonalLimit(.sevenDay, reset: personalWeeklyReset)
    let beforeWorkReset = supervisor.usageResumeLogForQA.count
    let launchesBeforeWorkReset = AgentSteeringQAFakes.argvLog(in: claudeBin).filter { $0.argv.contains(session) }.count
    try require(supervisor.switchAccount(to: personal.id) == .switched(finishingTurns: 0), "switch to the spent Personal account")
    now = workReset.addingTimeInterval(1)
    supervisor.runUsageResumeTick()
    try await Task.sleep(for: .milliseconds(300))
    try require(supervisor.usageResumeLogForQA.count == beforeWorkReset
                    && supervisor.usagePause(for: helper)?.accountId == work.id
                    && AgentSteeringQAFakes.argvLog(in: claudeBin).filter { $0.argv.contains(session) }.count == launchesBeforeWorkReset,
                "Work's reset must leave the helper paused while its next launch account, Personal, is exhausted")

    now = personalWeeklyReset.addingTimeInterval(1)
    supervisor.runUsageResumeTick()
    try await Task.sleep(for: .milliseconds(300))
    try require(supervisor.usageResumeLogForQA.count == beforeWorkReset && supervisor.usagePause(for: helper) != nil,
                "Personal's weekly reset must leave its earlier five-hour stop in force")

    readPersonalLimit(.fiveHour, reset: personalReset)
    try exhaust([workFolder])
    now = personalReset.addingTimeInterval(1)
    supervisor.runUsageResumeTick()
    try await waitFor("Personal's reset must resume the helper once") {
        supervisor.usageResumeLogForQA.count == beforeWorkReset + 1 && !supervisor.isRunning(helper)
    }
    let resetLaunches = AgentSteeringQAFakes.argvLog(in: claudeBin)
        .filter { $0.argv.contains(session) }.dropFirst(launchesBeforeWorkReset)
    try require(supervisor.usagePause(for: helper) == nil
                    && supervisor.records[helper]?.latestTerminalEvent?.outcome == .succeeded
                    && resetLaunches.count == 1 && resetLaunches.first?.configDir == personalFolder
                    && resetLaunches.first?.argv.contains("--resume") == true,
                "the chosen account's reset must resume the same session exactly once on Personal")
    print("usage-pause-account-switch-check: PASS")
}

/// Automatic account fallback and the truth told to leads (2026-11-20: the perf
/// lead read ONE account's limit as global and restarted three helpers while
/// the lead itself and other helpers were fine on another account).
///
/// Production supervisor, runner (fake `claude`, exhausted per account folder),
/// helper-completion courier and resume clock, with four QA accounts and fake
/// usage readings (Personal 50%, Spare 20%, Alt 96%, Work the spent one):
/// 1. a stop on Work switches the saved Settings pick to the account with the
///    most headroom. Each pause on Work can resume on its own session using
///    that pick, including pauses that opened while the setting was off.
/// 2. the lead hears whose limit it was and which account the helper will use.
///    Work's reset leaves the Settings pick on Spare.
/// 3. When all accounts are spent, the pick and pause stay in place. The lead
///    hears that every account is out of room.
/// 4. With fallback off, the pick stays in place, and the lead hears which
///    other account has room.
@MainActor
func runUsageAccountFallbackChecks() async throws {
    struct Failure: Error, CustomStringConvertible { let description: String }
    func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        guard condition else { throw Failure(description: message()) }
    }
    func waitFor(_ message: @autoclosure () -> String, timeout: TimeInterval = 25, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure(description: message())
    }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("usage-account-fallback-\(UUID().uuidString)", isDirectory: true)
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
    supervisor.helperCompletionEnabled = { _ in true }
    var now = Date()
    supervisor.usagePauseNow = { now }
    supervisor.helperCompletionNow = { now }
    supervisor.usageResumeStagger = 20
    defer { supervisor.stopAll() }

    let personal = AgentAccount.defaultAccount(for: .claudeCode)
    let work = try supervisor.addAccount(harness: .claudeCode, label: "Work")
    let spare = try supervisor.addAccount(harness: .claudeCode, label: "Spare")
    let alt = try supervisor.addAccount(harness: .claudeCode, label: "Alt")
    func folder(_ a: AgentAccount) -> String { a.configDirectory ?? "<default>" }
    func exhaust(_ folders: [String]) throws {
        try folders.map { $0 + "\n" }.joined().write(to: claudeBin.appendingPathComponent("exhausted.txt"), atomically: true, encoding: .utf8)
    }
    try "You've hit your 5-hour limit"
        .write(to: claudeBin.appendingPathComponent("limit-line.txt"), atomically: true, encoding: .utf8)
    func setLimitReset(_ reset: Date) throws {
        try String(Int(reset.timeIntervalSince1970)).write(
            to: claudeBin.appendingPathComponent("limit-reset.txt"), atomically: true, encoding: .utf8)
    }
    func reading(_ account: AgentAccount, _ used: Double) {
        supervisor.applyAccountUsageReading(
            .init(identity: AgentAccountIdentity(harness: .claudeCode, email: "\(account.id)@example.com", organizationName: account.label,
                                                 organizationId: "org-\(account.id)", plan: "max", observedAt: now),
                  quota: AgentAccountQuotaSnapshot(harness: .claudeCode,
                      windows: [AgentQuotaWindow(kind: .fiveHour, utilization: used, resetsAt: now.addingTimeInterval(86_400))],
                      observedAt: now, source: .claudeUsageRequest, accountId: account.id)),
            accountId: account.id)
    }
    reading(personal, 0.50)
    reading(work, 0.80)
    reading(spare, 0.20)
    reading(alt, 0.96)
    let workReset = Date(timeIntervalSince1970: Double(Int(now.timeIntervalSince1970) + 600))
    try setLimitReset(workReset)

    func received(_ needle: String) -> Bool {
        AgentSteeringQAFakes.receivedFrames(in: claudeBin).contains { frame in
            guard let data = try? JSONSerialization.data(withJSONObject: frame) else { return false }
            return String(decoding: data, as: UTF8.self).contains(needle)
        }
    }
    func leadHeard(_ lead: AgentID, _ needle: String) -> Bool {
        received(needle) || supervisor.queuedMessages(for: lead).contains { $0.text.contains(needle) }
    }
    let model = "anthropic/claude-haiku-4-5-20251001"
    let lead = supervisor.spawn(role: nil, prompt: nil, cwd: cwd, harness: .claudeCode, model: model, thinking: "low")
    let helpers = (0..<3).map { i in
        supervisor.spawn(role: nil, prompt: nil, cwd: cwd, harness: .claudeCode, model: model, thinking: "low",
                         parentAgentID: lead, displayName: "Helper \(i)")
    }
    var switchNotices: [String] = []
    supervisor.onAccountFallbackNotice = { switchNotices.append($0) }
    try require(supervisor.switchAccount(to: work.id) == .switched(finishingTurns: 0), "Work is the account in use")
    try exhaust([folder(work)])

    // 4 first: setting off, a stop moves nothing and the lead is told who has room.
    supervisor.accountFallbackPreference = false
    for helper in helpers.prefix(2) {
        try require(supervisor.send("PLAIN off \(helper.rawValue.uuidString.prefix(4))", to: helper), "send refused")
        try await waitFor("helper pauses on Work") { !supervisor.isRunning(helper) && supervisor.usagePause(for: helper) != nil }
        now.addTimeInterval(1)
    }
    try require(supervisor.activeAccount(for: .claudeCode).id == work.id,
                "with the setting off, the Settings pick stays on Work")
    try require(switchNotices.isEmpty, "with the setting off, there is no automatic switch notice")
    now.addTimeInterval(30)
    await supervisor.flushHelperCompletions()
    try await waitFor("the lead must hear it was Work's limit and that Spare has room") {
        leadHeard(lead, "That is account Work's limit only: Spare has room")
    }

    // 1. A later stop switches the Settings pick and releases the pauses on Work.
    supervisor.accountFallbackPreference = nil
    let before = supervisor.usageResumeLogForQA.count
    try require(supervisor.send("PLAIN on", to: helpers[2]), "send refused")
    try await waitFor("the third helper's stop selects Spare, the account with the most headroom") {
        supervisor.activeAccount(for: .claudeCode).id == spare.id
    }
    try require(supervisor.accountStore.load().active[AgentHarness.claudeCode.rawValue] == spare.id,
                "automatic fallback must persist the Settings pick")
    let expectedNotice = "Switched Claude to Spare: Work is at its limit until \(AgentUsagePause.clock(workReset, now: now))"
    try require(switchNotices == [expectedNotice], "one app-wide notice names both accounts and Work's reset, got \(switchNotices)")
    try await waitFor("the first move resumes") { supervisor.usageResumeLogForQA.count > before }
    // The lead's own turn on Work moves and resumes too, taking a slot: tick
    // until every helper has had its resume, never more rounds than agents.
    for round in 1...(helpers.count + 1) where !helpers.allSatisfy({ supervisor.usageResumeLogForQA.dropFirst(before).contains($0) }) {
        try await waitFor("each resume settles") { (helpers + [lead]).allSatisfy { !supervisor.isRunning($0) } }
        now.addTimeInterval(supervisor.usageResumeStagger + 1)
        // Past the first two resumes of an opening, the next needs a fresh
        // reading with room (`--usage-resume-herd-check`); production probes.
        reading(spare, 0.20)
        supervisor.runUsageResumeTick()
        try await waitFor("resume \(round + 1) starts") { supervisor.usageResumeLogForQA.count >= before + round + 1 }
    }
    try await waitFor("every resumed turn settles; state \(helpers.map { "\(supervisor.records[$0]?.latestTerminalEvent.map { "\($0.outcome)" } ?? "none")/pause=\(supervisor.usagePause(for: $0) != nil)/running=\(supervisor.isRunning($0))/queue=\(supervisor.queuedMessages(for: $0).count)/dir=\(AgentSteeringQAFakes.argvLog(in: claudeBin).filter { [s = AgentSupervisor.claudeSessionId(for: $0)] in $0.argv.contains(s) }.map { $0.configDir == folder(spare) ? "spare" : $0.configDir == folder(work) ? "work" : "other" })" }) log=\(supervisor.usageResumeLogForQA.dropFirst(before).map { helpers.firstIndex(of: $0).map(String.init) ?? "?" })") {
        helpers.allSatisfy { !supervisor.isRunning($0) && supervisor.records[$0]?.latestTerminalEvent?.outcome == .succeeded }
    }
    for helper in helpers {
        try require(supervisor.usagePause(for: helper) == nil && supervisor.records[helper]?.latestTerminalEvent?.outcome == .succeeded,
                    "a moved helper finishes its continuation, got \(String(describing: supervisor.records[helper]?.latestTerminalEvent?.outcome))")
        let session = AgentSupervisor.claudeSessionId(for: helper)
        let mine = AgentSteeringQAFakes.argvLog(in: claudeBin).filter { $0.argv.contains(session) }
        try require(mine.last?.configDir == folder(spare) && mine.last?.argv.contains("--resume") == true,
                    "the move resumes the same session signed in as Spare, got \(String(describing: mine.last))")
    }

    // 2. The helper's completion tells the lead about the shared switch.
    now.addTimeInterval(30)
    await supervisor.flushHelperCompletions()
    try require(leadHeard(lead, "account Work")
                    && leadHeard(lead, "Array switched Claude to Spare and is resuming it there on the same session"),
                "the lead must hear Work's limit and that the helper resumes its session on Spare")
    now = workReset.addingTimeInterval(1)
    reading(work, 0.1)
    supervisor.runUsageResumeTick()
    try require(supervisor.activeAccount(for: .claudeCode).id == spare.id
                    && supervisor.accountStore.load().active[AgentHarness.claudeCode.rawValue] == spare.id,
                "Work's reset leaves the persisted pick on Spare")

    // 3. Every account spent: the pick stays in place and the pause waits.
    reading(personal, 1.0)
    reading(spare, 1.0)
    reading(work, 1.0)
    reading(alt, 1.0)
    try await waitFor("the lead settles before the person switches") { !supervisor.isRunning(lead) }
    try require(supervisor.switchAccount(to: personal.id) == .switched(finishingTurns: 0), "the person selects Personal")
    try setLimitReset(now.addingTimeInterval(600))
    try exhaust([folder(work), folder(personal), folder(spare), folder(alt)])
    let helper = helpers[0]
    let atAll = supervisor.usageResumeLogForQA.count
    try require(supervisor.send("PLAIN all spent", to: helper), "send refused")
    try await waitFor("the helper pauses with every account spent") { !supervisor.isRunning(helper) && supervisor.usagePause(for: helper) != nil }
    now.addTimeInterval(60)
    supervisor.runUsageResumeTick()
    try await Task.sleep(for: .milliseconds(300))
    try require(supervisor.activeAccount(for: .claudeCode).id == personal.id
                    && supervisor.usageResumeLogForQA.count == atAll && supervisor.usagePause(for: helper)?.accountId == personal.id,
                "with every account spent, the pick stays on Personal and its pause stays until the reset")
    try require(switchNotices == [expectedNotice], "a refused fallback and a person's switch post no automatic switch notice")
    await supervisor.flushHelperCompletions()
    now.addTimeInterval(30)
    await supervisor.flushHelperCompletions()
    try await waitFor("the lead hears no other account has room") { leadHeard(lead, "no other Claude account has room") }
    print("usage-account-fallback-check: PASS")
}


/// 2026-11-20: a lead's turn hit a usage stop and its queue was held like a
/// person's Stop ("is paused after a Stop"), so every message its helpers sent
/// waited all night for a Resume nobody was there to press.
///
/// Production supervisor, runner (fake `claude`, exhausted per account folder)
/// and resume clock:
/// 1. a usage stop holds the queue for USAGE, in words that say so, never as a
///    Stop; a helper's message is held, not run into the spent account;
/// 2. when usage returns the lead resumes by itself and the held message is
///    delivered, with no Resume press;
/// 3. a message to a usage-paused helper re-asks whether usage is back: the
///    account its next launch uses got room (a reading arrived with nothing to
///    wake the pause), so it resumes and runs the message.
@MainActor
func runUsageStopQueueChecks() async throws {
    struct Failure: Error, CustomStringConvertible { let description: String }
    func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        guard condition else { throw Failure(description: message()) }
    }
    func waitFor(_ message: @autoclosure () -> String, timeout: TimeInterval = 25, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure(description: message())
    }
    final class Logins: @unchecked Sendable {
        private let lock = NSLock()
        private var byAccount: [String: AgentAccountIdentity] = [:]
        func set(_ id: String, _ identity: AgentAccountIdentity) { lock.withLock { byAccount[id] = identity } }
        func read(_ account: AgentAccount) -> AgentAccountUsageProbe.Reading? {
            .init(identity: lock.withLock { byAccount[account.id] }, quota: nil)
        }
    }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("usage-stop-queue-\(UUID().uuidString)", isDirectory: true)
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
    let logins = Logins()
    let supervisor = AgentSupervisor(
        store: AgentStore(applicationSupportDirectory: root.appendingPathComponent("support", isDirectory: true)),
        makeRunner: AgentSupervisor.productionRunner,
        submissionRecoveryStore: AgentComposerDraftStore(applicationSupportDirectory: root, debounceInterval: 0))
    supervisor.personalClaudeDirectory = personalClaude
    supervisor.personalCodexDirectory = root.appendingPathComponent("personal-codex", isDirectory: true)
    supervisor.accountUsageReader = { logins.read($0) }
    supervisor.accountFallbackPreference = false
    var now = Date()
    supervisor.usagePauseNow = { now }
    supervisor.usageResumeStagger = 20
    defer { supervisor.stopAll() }
    let personal = AgentAccount.defaultAccount(for: .claudeCode)
    let work = try supervisor.addAccount(harness: .claudeCode, label: "Work")
    logins.set(personal.id, AgentAccountIdentity(harness: .claudeCode, email: "me@example.com", organizationName: "Me",
                                                 organizationId: "org-me", plan: "max", observedAt: now))
    logins.set(work.id, AgentAccountIdentity(harness: .claudeCode, email: "me@example.com", organizationName: "Team",
                                             organizationId: "org-team", plan: "team", observedAt: now))
    supervisor.refreshAccountUsage(harness: .claudeCode, minimumInterval: 0)
    try await waitFor("both logins must be read") {
        supervisor.accountIdentity(accountId: personal.id) != nil && supervisor.accountIdentity(accountId: work.id) != nil
    }
    func folder(_ a: AgentAccount) -> String { a.configDirectory ?? "<default>" }
    func exhaust(_ folders: [String]) throws {
        try folders.map { $0 + "\n" }.joined().write(to: claudeBin.appendingPathComponent("exhausted.txt"), atomically: true, encoding: .utf8)
    }
    try "You've hit your 5-hour limit · resets 1:40am (America/Toronto)"
        .write(to: claudeBin.appendingPathComponent("limit-line.txt"), atomically: true, encoding: .utf8)
    func received(_ needle: String) -> Bool {
        AgentSteeringQAFakes.receivedFrames(in: claudeBin).contains { frame in
            guard let data = try? JSONSerialization.data(withJSONObject: frame) else { return false }
            return String(decoding: data, as: UTF8.self).contains(needle)
        }
    }
    let model = "anthropic/claude-haiku-4-5-20251001"
    let lead = supervisor.spawn(role: nil, prompt: nil, cwd: cwd, harness: .claudeCode, model: model, thinking: "low")
    let helper = supervisor.spawn(role: nil, prompt: nil, cwd: cwd, harness: .claudeCode, model: model, thinking: "low",
                                  parentAgentID: lead, displayName: "Helper")

    // 1 + 2. The lead's usage stop holds its queue for usage; the reset releases it.
    try exhaust([folder(personal)])
    try require(supervisor.send("PLAIN lead task", to: lead), "lead send refused")
    try await waitFor("the lead pauses on usage") { !supervisor.isRunning(lead) && supervisor.usagePause(for: lead) != nil }
    try require(supervisor.sendAgentMessage("REPORT-FROM-HELPER", from: helper, to: lead), "the helper's message to the lead was refused")
    try await waitFor("the message is held behind the usage pause") { supervisor.queuedMessages(for: lead).count == 1 }
    let hold = supervisor.agentMessageHoldReason(for: lead, sender: helper) ?? "<not held>"
    try require(hold.contains("usage limit") && !hold.contains("Stop") && hold.contains("nobody needs to press Resume"),
                "the hold must say usage, not Stop, got: \(hold)")
    try require(!received("REPORT-FROM-HELPER"), "a held message must not run into the spent account")
    try exhaust([])
    guard let reset = supervisor.usagePause(for: lead)?.resetsAt else { throw Failure(description: "no reset on the lead's pause") }
    now = reset.addingTimeInterval(5)
    supervisor.runUsageResumeTick()
    try await waitFor("at the reset the lead resumes and the held message is delivered, no Resume press") { received("REPORT-FROM-HELPER") }
    try await waitFor("the lead settles with its queue empty") {
        !supervisor.isRunning(lead) && supervisor.queuedMessages(for: lead).isEmpty && supervisor.usagePause(for: lead) == nil
    }

    // 3. A message to a usage-paused helper re-evaluates the pause.
    try require(supervisor.switchAccount(to: work.id) == .switched(finishingTurns: 0), "Work is the account in use")
    try exhaust([folder(work)])
    try require(supervisor.send("PLAIN helper task", to: helper), "helper send refused")
    try await waitFor("the helper pauses on Work") { !supervisor.isRunning(helper) && supervisor.usagePause(for: helper) != nil }
    // Personal is the account in use for nobody yet; make Work the only one with a reading that
    // says it is spent, then refill Personal and move to it WITHOUT anything waking the pause.
    try exhaust([])
    let atB = supervisor.usageResumeLogForQA.count
    let reading = AgentAccountUsageProbe.Reading(
        identity: AgentAccountIdentity(harness: .claudeCode, email: "me@example.com", organizationName: "Work",
                                       organizationId: "org-team", plan: "team", observedAt: now),
        quota: AgentAccountQuotaSnapshot(harness: .claudeCode,
            windows: [AgentQuotaWindow(kind: .fiveHour, utilization: 0.30, resetsAt: now.addingTimeInterval(86_400))],
            observedAt: now.addingTimeInterval(300), source: .claudeUsageRequest, accountId: work.id))
    now = now.addingTimeInterval(120)
    try require(supervisor.usagePause(for: helper) != nil, "the helper is paused before the message")
    supervisor.applyAccountUsageReading(reading, accountId: work.id)
    // The reading frees Work's own pauses by itself; the message path must
    // also cope when it arrived earlier than the stop settled: ask again.
    try require(supervisor.sendAgentMessage("REPORT-TO-HELPER", from: lead, to: helper), "the lead's message to the helper was refused")
    try await waitFor("the lead's message re-evaluates the pause, resumes the helper and runs the message") {
        received("REPORT-TO-HELPER") && supervisor.usageResumeLogForQA.count > atB
    }
    print("usage-stop-queue-check: PASS")
}
