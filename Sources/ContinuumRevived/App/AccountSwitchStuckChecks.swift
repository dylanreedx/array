import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore
import Foundation

/// 0.7.64: Dylan switched accounts with both subscriptions nearly spent.
/// Settings said "Switching…" until Array was restarted.
///
/// Drives the production supervisor and the real Settings wiring
/// (`SettingsModel.bindAccountSwitching`, `performAccountAction`: what the
/// button runs), with the production Claude runner over a fake `claude`, plus
/// runners that never exit. Every case runs; all failures are reported.
///
/// The rule under test: a switch never kills a turn that is making progress.
/// It waits; after a deadline Settings says what is left and offers Move now,
/// and the old account stays switchable.
@MainActor
func runAccountSwitchStuckChecks() async throws {
    struct Failure: Error, CustomStringConvertible { let description: String }

    /// A turn that emits a script and then never returns, even when stopped.
    final class Deaf: AgentRunning, @unchecked Sendable {
        let script: [AgentRuntimeEvent]
        private let lock = NSLock()
        private var stops = 0
        private var emit: (@Sendable (AgentRuntimeEvent) -> Void)?
        var stopCount: Int { lock.withLock { stops } }
        init(_ script: [AgentRuntimeEvent]) { self.script = script }
        func run(prompt: AgentPrompt, onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) throws {
            lock.withLock { emit = onEvent }
            script.forEach(onEvent)
            DispatchSemaphore(value: 0).wait()
        }
        func send(_ event: AgentRuntimeEvent) { lock.withLock { emit }?(event) }
        func stop() { lock.withLock { stops += 1 } }
        func observeSpawnRequests(_ handler: @escaping @Sendable (SpawnRequest) -> Void) {}
        func observeRuntimeObservations(_ handler: @escaping @Sendable (AgentRuntimeObservation) -> Void) {}
        var commandCapabilities: AgentSessionCommandCapabilities { .init(interpretsLeadingSlash: false, canDelegateCommands: false) }
    }
    /// The replacement launch: records every prompt it is given, answers it.
    final class Answers: AgentRunning, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [AgentPrompt] = []
        var prompts: [AgentPrompt] { lock.withLock { seen } }
        func run(prompt: AgentPrompt, onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) throws {
            lock.withLock { seen.append(prompt) }
            onEvent(.turnStarted(threadId: "t", turnId: "next"))
            onEvent(.turnCompleted(threadId: "t", turnId: "next", outcome: .completed, errorMessage: nil))
        }
        func stop() {}
        func observeSpawnRequests(_ handler: @escaping @Sendable (SpawnRequest) -> Void) {}
        func observeRuntimeObservations(_ handler: @escaping @Sendable (AgentRuntimeObservation) -> Void) {}
        var commandCapabilities: AgentSessionCommandCapabilities { .init(interpretsLeadingSlash: false, canDelegateCommands: false) }
    }
    /// A turn that opens a question and ends only when told to.
    final class Asks: AgentRunning, @unchecked Sendable {
        private let gate = DispatchSemaphore(value: 0)
        func run(prompt: AgentPrompt, onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) throws {
            onEvent(.turnStarted(threadId: "t", turnId: "ask"))
            onEvent(.requestOpened(threadId: "t", requestId: "r1", kind: .commandExecutionApproval))
            gate.wait()
            onEvent(.requestResolved(threadId: "t", requestId: "r1", decision: "accept"))
            onEvent(.turnCompleted(threadId: "t", turnId: "ask", outcome: .completed, errorMessage: nil))
        }
        func answer() { gate.signal() }
        func stop() { gate.signal() }
        func observeSpawnRequests(_ handler: @escaping @Sendable (SpawnRequest) -> Void) {}
        func observeRuntimeObservations(_ handler: @escaping @Sendable (AgentRuntimeObservation) -> Void) {}
        var commandCapabilities: AgentSessionCommandCapabilities { .init(interpretsLeadingSlash: false, canDelegateCommands: false) }
    }
    /// Per agent: the deaf runner its first launch gets, the answering runner
    /// every later launch gets, and every launch's folder.
    final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var deaf: [AgentID: AgentRunning] = [:]
        private var answers: [AgentID: Answers] = [:]
        private var used: Set<AgentID> = []
        private var folders: [AgentID: [String]] = [:]
        func set(_ id: AgentID, _ runner: AgentRunning) { lock.withLock { deaf[id] = runner } }
        func folders(_ id: AgentID) -> [String] { lock.withLock { folders[id] ?? [] } }
        func answered(_ id: AgentID) -> [AgentPrompt] { lock.withLock { answers[id] }?.prompts ?? [] }
        func make(_ launch: AgentRunnerLaunch) -> AgentRunning {
            lock.withLock {
                let id = launch.record.id
                folders[id, default: []].append(launch.accountConfigDirectory ?? "<default>")
                guard let runner = deaf[id] else { return AgentSupervisor.productionRunner(for: launch) }
                if used.insert(id).inserted { return runner }
                let next = Answers()
                answers[id] = next
                return next
            }
        }
    }

    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("account-switch-stuck-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let claudeBin = root.appendingPathComponent("claude-bin", isDirectory: true)
    _ = try AgentSteeringQAFakes.install(.claude, in: claudeBin)
    defer { FakeCLILifecycleChecks.terminate(in: claudeBin) }
    let originalPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
    setenv("PATH", "\(claudeBin.path):\(originalPath)", 1)
    defer { setenv("PATH", originalPath, 1) }

    var failures: [String] = []
    var caseNumber = 0

    /// One case on its own supervisor, so a stuck switch never leaks into the next.
    struct Bench {
        let supervisor: AgentSupervisor
        let settings: SettingsModel
        let script: Script
        let personal: AgentAccount
        let work: AgentAccount
        let cwd: URL
        @MainActor func spawn() -> AgentID {
            supervisor.spawn(role: nil, prompt: nil, cwd: cwd, harness: .claudeCode,
                             model: "anthropic/claude-haiku-4-5-20251001", thinking: "low")
        }
        func folder(_ a: AgentAccount) -> String { a.configDirectory ?? "<default>" }
        /// The rows Settings draws, through the model's own binding.
        @MainActor func rows() -> [SettingsAccountRow] { (settings.accountRows?() ?? []).filter { $0.harness == .claudeCode } }
        @MainActor func row(_ a: AgentAccount) -> SettingsAccountRow? { rows().first { $0.id == a.id } }
        @MainActor func switching() -> Bool { rows().contains { $0.switchingDetail != nil } }
        /// Press an account's button, exactly as the view does.
        @MainActor func press(_ a: AgentAccount) { if let row = row(a) { settings.performAccountAction(row) } }
        @MainActor func state() -> String {
            rows().map { "\($0.title) active=\($0.isActive) action=\(String(describing: $0.primaryAction)) stalled=\($0.switchStalled) [\($0.switchingDetail ?? "-")]" }.joined(separator: " | ")
        }
        /// Prompt texts the fake claude received, in order.
        func received() -> [String] {
            AgentSteeringQAFakes.receivedFrames(in: claudeBinURL).compactMap { frame in
                ((frame["message"] as? [String: Any])?["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined()
                    ?? (frame["message"] as? [String: Any])?["content"] as? String
            }
        }
        let claudeBinURL: URL
    }
    func waitFor(_ message: @autoclosure () -> String, timeout: TimeInterval = 8, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure(description: message())
    }
    func run(_ name: String, deadline: TimeInterval = 1, _ body: (Bench) async throws -> Void) async {
        caseNumber += 1
        do {
            let dir = root.appendingPathComponent("case-\(caseNumber)", isDirectory: true)
            let personalClaude = dir.appendingPathComponent("personal-claude", isDirectory: true)
            try fm.createDirectory(at: personalClaude.appendingPathComponent("projects"), withIntermediateDirectories: true)
            let cwd = dir.appendingPathComponent("project", isDirectory: true)
            try fm.createDirectory(at: cwd, withIntermediateDirectories: true)
            try? fm.removeItem(at: claudeBin.appendingPathComponent("exhausted.txt"))
            try? fm.removeItem(at: claudeBin.appendingPathComponent("stdin.jsonl"))
            let script = Script()
            let supervisor = AgentSupervisor(
                store: AgentStore(applicationSupportDirectory: dir.appendingPathComponent("support", isDirectory: true)),
                makeRunner: { script.make($0) },
                submissionRecoveryStore: AgentComposerDraftStore(applicationSupportDirectory: dir, debounceInterval: 0))
            supervisor.personalClaudeDirectory = personalClaude
            supervisor.personalCodexDirectory = dir.appendingPathComponent("personal-codex", isDirectory: true)
            supervisor.accountUsageReader = { _ in nil }
            supervisor.accountFallbackPreference = false
            supervisor.accountSwitchDeadline = deadline
            defer { supervisor.stopAll() }
            let defaults = UserDefaults(suiteName: "account-switch-stuck-\(UUID().uuidString)")!
            let settings = SettingsModel(defaults: defaults, navKeymap: .default)
            settings.bindAccountSwitching(to: supervisor) { reason in fputs("switch refused: \(reason)\n", stderr) }
            let work = try supervisor.addAccount(harness: .claudeCode, label: "Work")
            try await body(Bench(supervisor: supervisor, settings: settings, script: script,
                                 personal: AgentAccount.defaultAccount(for: .claudeCode), work: work, cwd: cwd,
                                 claudeBinURL: claudeBin))
            print("account-switch-stuck-check: \(name): PASS")
        } catch {
            failures.append("\(name): \(error)")
            fputs("account-switch-stuck-check: \(name): FAIL: \(error)\n", stderr)
        }
    }
    func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        guard condition else { throw Failure(description: message()) }
    }
    let continuation = AgentSupervisor.usageContinuationPrompt

    // 1. The real Settings wiring: pressing Switch draws Switching…, the turn's
    //    end redraws it, with no reopening of Settings.
    await run("1 the switch's end redraws Settings", deadline: 60) { b in
        let agent = b.spawn()
        try require(b.supervisor.send("PLAIN first", to: agent), "send refused")
        try await waitFor("the turn runs") { b.supervisor.isRunning(agent) && b.script.folders(agent).count == 1 }
        let before = b.settings.revision
        try require(b.row(b.work)?.primaryAction == .switchTo, "Work offers Switch: \(b.state())")
        b.press(b.work)
        try await waitFor("pressing Switch must redraw Settings: \(b.state())") { b.settings.revision > before }
        try require(b.switching() && b.row(b.personal)?.primaryAction == .switchTo, "Switching…, with the way back offered: \(b.state())")
        let drawn = b.settings.revision
        try await waitFor("the turn finishes") { !b.supervisor.isRunning(agent) }
        try await waitFor("Settings was not redrawn after the turn ended: \(b.state())") { b.settings.revision > drawn && !b.switching() }
        try require(b.row(b.work)?.isActive == true && b.row(b.personal)?.isActive == false, "Work is now the one in use: \(b.state())")
    }

    // 2. A retry that recovers is still a turn making progress: it is not
    //    stopped, it finishes on the old account, and only then does the
    //    account move.
    await run("2 a recoverable retry is left to finish", deadline: 60) { b in
        let agent = b.spawn()
        try require(b.supervisor.send("RETRY then recover", to: agent), "send refused")
        try await waitFor("the turn is retrying") { b.supervisor.turnPresence(for: agent)?.retry != nil }
        b.press(b.work)
        try require(b.switching(), "a retrying turn is still finishing: \(b.state())")
        try await waitFor("it finishes") { !b.supervisor.isRunning(agent) && b.supervisor.records[agent]?.latestTerminalEvent != nil }
        try require(b.script.folders(agent) == [b.folder(b.personal)] && b.supervisor.records[agent]?.latestTerminalEvent?.outcome == .succeeded,
                    "the turn was neither stopped nor relaunched: \(b.script.folders(agent)) \(String(describing: b.supervisor.records[agent]?.latestTerminalEvent?.outcome))")
        try await waitFor("the switch ends with the turn: \(b.state())") { !b.switching() }
        try require(b.supervisor.send("PLAIN next", to: agent), "next send refused")
        try await waitFor("the next turn runs on Work") { b.script.folders(agent).last == b.folder(b.work) }
    }

    // 3. A turn that cannot recover (retrying for ten minutes): the row says so
    //    after its deadline; the button moves it, and the SAME session continues
    //    on Work with the continuation prompt.
    await run("3 a stuck retry is moved by Move now") { b in
        let agent = b.spawn()
        try require(b.supervisor.send("RETRYSTUCK work", to: agent), "send refused")
        try await waitFor("the turn is retrying") { b.supervisor.turnPresence(for: agent)?.retry != nil }
        b.press(b.work)
        try require(b.row(b.work)?.primaryAction != .moveNow, "before the deadline there is no Move now")
        try await waitFor("past its deadline the row must offer Move now: \(b.state())", timeout: 4) { b.row(b.work)?.primaryAction == .moveNow }
        try require(b.supervisor.isRunning(agent), "the deadline alone stops nothing")
        let fixture = SettingsFixtureWindow(model: b.settings, size: NSSize(width: 1_000, height: 900),
                                            appearance: NSAppearance(named: .aqua))
        fixture.show(paneID: "agents")
        fixture.settle(0.3)
        let drawnRow = b.settings.renderedTexts["account.\(b.work.id)"] ?? "not drawn"
        fixture.tearDown()
        try require(drawnRow.contains(": Waiting ·"), "past its deadline the row reads Waiting, got \(drawnRow)")
        b.press(b.work)
        try await waitFor("the turn continues on Work, got \(b.script.folders(agent))") {
            b.script.folders(agent).last == b.folder(b.work) && !b.supervisor.isRunning(agent)
        }
        try require(!b.switching(), "the switch is over: \(b.state())")
        let session = AgentSupervisor.claudeSessionId(for: agent)
        let last = AgentSteeringQAFakes.argvLog(in: claudeBin).last { $0.argv.contains(session) }
        try require(last?.argv.contains("--resume") == true && last?.configDir == b.folder(b.work),
                    "the same session resumes on Work, got \(String(describing: last))")
        try require(b.received().contains { $0.contains(continuation) }, "the new process was told to continue: \(b.received())")
    }

    // 4. Reversal, through to the turn's end: switching back keeps the running
    //    process; completing the turn does not retire it.
    await run("4 a switch reversed before the turn ends keeps the session", deadline: 60) { b in
        let agent = b.spawn()
        let spawnsBefore = AgentSteeringQAFakes.spawnCount(in: claudeBin)
        try require(b.supervisor.send("PLAIN reverse", to: agent), "send refused")
        try await waitFor("the turn runs") { b.supervisor.isRunning(agent) && b.script.folders(agent).count == 1 }
        b.press(b.work)
        try require(b.switching(), "switching: \(b.state())")
        b.press(b.personal)
        try require(!b.switching(), "switching back ends the switch: \(b.state())")
        try await waitFor("the turn finishes") { !b.supervisor.isRunning(agent) }
        try require(b.supervisor.qaHasIdleSession(agent), "the restored session must stay pooled, not be retired by the first switch")
        try require(AgentSteeringQAFakes.spawnCount(in: claudeBin) == spawnsBefore + 1, "no relaunch happened")
    }

    // 5. A process that never exits cannot hold Move now: the old runner is
    //    stopped the way Stop stops it, and the same prompt context continues.
    await run("5 a process that never exits does not hold Move now") { b in
        let agent = b.spawn()
        let deaf = Deaf([.turnStarted(threadId: "t", turnId: "stuck")])
        b.script.set(agent, deaf)
        try require(b.supervisor.send("work", to: agent), "send refused")
        try await waitFor("the turn runs") { b.supervisor.isRunning(agent) && b.supervisor.turnPresence(for: agent)?.isLive == true }
        b.press(b.work)
        try await waitFor("Move now is offered: \(b.state())", timeout: 4) { b.row(b.work)?.primaryAction == .moveNow }
        b.press(b.work)
        try await waitFor("the next turn runs on Work: \(b.state())") {
            b.script.folders(agent).last == b.folder(b.work) && !b.supervisor.isRunning(agent)
        }
        try require(deaf.stopCount > 0 && !b.switching(), "the old process was stopped and the switch ended: \(b.state())")
        try require(b.script.answered(agent).first?.text == continuation, "it continues, it does not restart: \(b.script.answered(agent).map(\.text))")
    }

    // 5b. A first launch the provider never accepted starts again as ITSELF:
    //     its prompt and its attachments, not the generic continuation.
    await run("5b a first launch moves with its own prompt and attachments") { b in
        let agent = b.spawn()
        let deaf = Deaf([])
        b.script.set(agent, deaf)
        let file = b.cwd.appendingPathComponent("brief.txt")
        try "brief".write(to: file, atomically: true, encoding: .utf8)
        let reference = AgentPromptFileReference(displayName: "brief.txt", contentType: "public.plain-text", fileURL: file)
        let prompt = AgentPrompt(text: "ORIGINAL TASK", imageAttachments: [], fileReferences: [reference])
        try require(b.supervisor.send(prompt, to: agent), "send refused")
        try await waitFor("the launch is waiting on the provider") { b.supervisor.isRunning(agent) }
        b.press(b.work)
        try await waitFor("Move now is offered: \(b.state())", timeout: 4) { b.row(b.work)?.primaryAction == .moveNow }
        b.press(b.work)
        try await waitFor("the launch runs again on Work") { b.script.answered(agent).count == 1 }
        let again = b.script.answered(agent)[0]
        try require(again.text == "ORIGINAL TASK" && again.fileReferences == [reference],
                    "the original prompt and attachments, got \(again)")
        try require(b.script.folders(agent).last == b.folder(b.work), "on Work")
    }

    // 6. A usage-paused agent never holds the switch, and resumes on Work.
    await run("6 a usage-paused agent resumes on the new account", deadline: 60) { b in
        let agent = b.spawn()
        try (b.folder(b.personal) + "\n").write(to: claudeBin.appendingPathComponent("exhausted.txt"), atomically: true, encoding: .utf8)
        try "You've hit your 5-hour limit · resets 1:40am (America/Toronto)"
            .write(to: claudeBin.appendingPathComponent("limit-line.txt"), atomically: true, encoding: .utf8)
        try require(b.supervisor.send("PLAIN spend", to: agent), "send refused")
        try await waitFor("the agent pauses for usage") { b.supervisor.usagePause(for: agent) != nil && !b.supervisor.isRunning(agent) }
        b.press(b.work)
        try require(!b.switching(), "a paused agent holds nothing up: \(b.state())")
        try await waitFor("the pause resumes on Work, got \(b.script.folders(agent))") {
            b.supervisor.usagePause(for: agent) == nil && b.script.folders(agent).last == b.folder(b.work)
        }
        try await waitFor("the continuation reaches the CLI") { b.received().contains { $0.contains(continuation) } }
    }

    // 7. A turn waiting on a person: not counted, not stopped. Once the person
    //    answers it is finishing again, and the deadline covers that state too.
    await run("7 a question holds nothing, and its answer re-arms the deadline") { b in
        let agent = b.spawn()
        let deaf = Deaf([
            .turnStarted(threadId: "t", turnId: "ask"),
            .requestOpened(threadId: "t", requestId: "r1", kind: .commandExecutionApproval),
        ])
        b.script.set(agent, deaf)
        try require(b.supervisor.send("work", to: agent), "send refused")
        try await waitFor("the request is open") { b.supervisor.turnSnapshot(for: agent).map { "\($0.state)".contains("needsAction") } == true }
        b.press(b.work)
        try require(!b.switching() && deaf.stopCount == 0, "a question holds nothing and is not stopped: \(b.state())")
        deaf.send(.requestResolved(threadId: "t", requestId: "r1", decision: "accept"))
        try await waitFor("answered, it is finishing: \(b.state())") { b.switching() }
        try await waitFor("and Switching… has a deadline: \(b.state())", timeout: 4) { b.row(b.work)?.switchStalled == true }
    }

    // 8. A fallback move on a still-bound runner is automatic: Settings never
    //    draws it as a switch (so it cannot show a Switching… nobody started).
    await run("8 a fallback move on a bound runner is not drawn as a switch") { b in
        let agent = b.spawn()
        try require(b.supervisor.send("STUCK work", to: agent), "send refused")
        try await waitFor("the turn runs") { b.supervisor.isRunning(agent) && b.script.folders(agent).count == 1 }
        b.supervisor.qaSetAccountOverride(b.work.id, for: agent)
        try await Task.sleep(for: .milliseconds(1500))
        try require(!b.switching() && b.row(b.work)?.primaryAction == .switchTo, "no switch is shown: \(b.state())")
    }
    await run("8b an automatic fallback is not left as a switch") { b in
        b.press(b.work)
        b.supervisor.accountFallbackPreference = true
        try (b.folder(b.work) + "\n").write(to: claudeBin.appendingPathComponent("exhausted.txt"), atomically: true, encoding: .utf8)
        let agent = b.spawn()
        try require(b.supervisor.send("PLAIN spend work", to: agent), "send refused")
        try await waitFor("the agent moves to Personal and finishes") {
            b.script.folders(agent).last == b.folder(b.personal) && !b.supervisor.isRunning(agent)
                && b.supervisor.records[agent]?.latestTerminalEvent?.outcome == .succeeded
        }
        try await waitFor("nothing is left switching: \(b.state())") { !b.switching() }
        try require(b.row(b.personal)?.primaryAction == .switchTo, "Personal stays switchable: \(b.state())")
    }

    // 9. Both subscriptions spent: the switch ends, nothing is looped on, not
    //    even by a relaunch the 20 s stagger would delay.
    await run("9 both accounts spent", deadline: 60) { b in
        var now = Date()
        b.supervisor.usagePauseNow = { now }
        b.supervisor.usageResumeStagger = 20
        b.supervisor.accountFallbackPreference = true
        try (b.folder(b.personal) + "\n" + b.folder(b.work) + "\n")
            .write(to: claudeBin.appendingPathComponent("exhausted.txt"), atomically: true, encoding: .utf8)
        try "You've hit your 5-hour limit · resets 1:40am (America/Toronto)"
            .write(to: claudeBin.appendingPathComponent("limit-line.txt"), atomically: true, encoding: .utf8)
        let one = b.spawn(), two = b.spawn()
        try require(b.supervisor.send("PLAIN spend", to: one), "send refused")
        try require(b.supervisor.send("PLAIN spend", to: two), "send refused")
        try await waitFor("both pause for usage") { b.supervisor.usagePause(for: one) != nil && b.supervisor.usagePause(for: two) != nil }
        b.press(b.work)
        try await waitFor("the switch ends: \(b.state())") { !b.switching() }
        func launches() -> Int { b.script.folders(one).count + b.script.folders(two).count }
        try await Task.sleep(for: .seconds(1))
        let settled = launches()
        for _ in 0..<3 {
            now.addTimeInterval(25)
            b.supervisor.runUsageResumeTick()
            try await Task.sleep(for: .milliseconds(400))
        }
        try require(launches() == settled, "spent accounts were relaunched after the stagger: \(settled) -> \(launches())")
        try require(!b.switching() && b.row(b.personal)?.primaryAction == .switchTo, "Personal stays switchable: \(b.state())")
        b.press(b.personal)
        try await waitFor("switching back ends: \(b.state())") { !b.switching() }
    }

    // 10. A shared agent cannot be admitted a replacement turn: Move now stops
    //     NOTHING, the agent stays on its account, and the row says why.
    await run("10 a shared agent is not stopped without an admitted replacement") { b in
        let agent = b.spawn()
        let deaf = Deaf([.turnStarted(threadId: "t", turnId: "shared")])
        b.script.set(agent, deaf)
        try require(b.supervisor.send("work", to: agent), "send refused")
        try await waitFor("the turn runs") { b.supervisor.isRunning(agent) && b.supervisor.turnPresence(for: agent)?.isLive == true }
        b.supervisor.installSharedAgentControlGate(for: agent, scope: "witness", gate: .init(
            validate: { _ in true }, rememberQueued: { _, _ in }, queuedCommand: { _ in nil }))
        b.press(b.work)
        try await waitFor("Move now is offered: \(b.state())", timeout: 4) { b.row(b.work)?.primaryAction == .moveNow }
        b.press(b.work)
        try require(deaf.stopCount == 0 && b.supervisor.isRunning(agent), "nothing was stopped")
        try require(b.row(b.work)?.switchingDetail?.contains("can't be moved") == true, "the row says why: \(b.state())")
    }

    // 11. A process that holds nothing up (it was asking a question) ends on
    //     the old account with no switch armed: Settings and the tile's account
    //     chip are told the agent has moved.
    await run("11 a move with no switch waiting still redraws", deadline: 60) { b in
        for (account, org) in [(b.personal, "Org Alpha"), (b.work, "Org Beta")] {
            b.supervisor.applyAccountUsageReading(
                .init(identity: AgentAccountIdentity(harness: .claudeCode, email: "\(account.label)@example.com", organizationName: org,
                                                     organizationId: "org-\(account.id)", plan: "team", observedAt: Date()),
                      quota: nil),
                accountId: account.id)
        }
        let agent = b.spawn()
        let asks = Asks()
        b.script.set(agent, asks)
        let tile = AgentContextCompactionTileFixture.makeAttachedTile(
            supervisor: b.supervisor, id: agent, tileID: UUID(), scratch: b.cwd.appendingPathComponent("tile"))
        defer { tile.window.orderOut(nil); tile.tile.detach() }
        @MainActor func chip() -> String { String(describing: tile.tile.qaCompactStatusRow.qaAccountPresentation) }
        try require(b.supervisor.send("work", to: agent), "send refused")
        try await waitFor("the request is open") { b.supervisor.turnSnapshot(for: agent).map { "\($0.state)".contains("needsAction") } == true }
        b.press(b.work)
        try require(!b.switching(), "a question holds nothing up: \(b.state())")
        try await waitFor("the chip names the account the turn is using: \(chip())") { chip().contains("Personal@example.com") }
        final class Told: @unchecked Sendable { var accounts: [String?] = [] }
        let told = Told()
        let observer = NotificationCenter.default.addObserver(
            forName: AgentSupervisor.accountUsageDidChangeNotification, object: b.supervisor, queue: nil
        ) { _ in MainActor.assumeIsolated { told.accounts.append(b.supervisor.account(forAgent: agent)?.id) } }
        defer { NotificationCenter.default.removeObserver(observer) }
        asks.answer()
        try await waitFor("the turn finishes") { !b.supervisor.isRunning(agent) }
        try await waitFor("nobody was told the agent moved to Work: \(told.accounts)", timeout: 3) { told.accounts.last == b.work.id }
        try await waitFor("the chip still names the old account: \(chip())", timeout: 3) { chip().contains("Work@example.com") }
    }

    // Review stills: the real Settings pane (Agents, Accounts) in light and dark,
    // for each state the switch can show. Only when asked for.
    if let capture = ProcessInfo.processInfo.environment["CONTINUUM_ACCOUNT_SWITCH_CAPTURE_DIR"], !capture.isEmpty {
        await run("capture review stills", deadline: 600) { b in
            let directory = URL(fileURLWithPath: capture, isDirectory: true)
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            for (account, email, org, plan) in [(b.personal, "personal@example.com", "Personal", "max"),
                                                (b.work, "me@example.com", "Team", "team")] {
                b.supervisor.applyAccountUsageReading(
                    .init(identity: AgentAccountIdentity(harness: .claudeCode, email: email, organizationName: org,
                                                         organizationId: "org-\(account.id)", plan: plan, observedAt: Date()),
                          quota: nil),
                    accountId: account.id)
            }
            let agent = b.spawn()
            b.script.set(agent, Deaf([.turnStarted(threadId: "t", turnId: "long")]))
            try require(b.supervisor.send("a long build", to: agent), "send refused")
            try await waitFor("the turn runs") { b.supervisor.turnPresence(for: agent)?.isLive == true }

            @MainActor func still(_ name: String) throws {
                for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                    let fixture = SettingsFixtureWindow(model: b.settings, size: NSSize(width: 1_000, height: 900),
                                                        appearance: NSAppearance(named: appearance))
                    defer { fixture.tearDown() }
                    fixture.show(paneID: "agents")
                    fixture.settle(0.3)
                    fixture.settle(0.3)
                    // The pane is taller than the window: one still per page, top to bottom.
                    let scroll = fixture.descendants(NSScrollView.self).max {
                        ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
                    let total = scroll?.documentView?.frame.height ?? 0
                    let viewport = scroll?.contentView.bounds.height ?? 0
                    let page = max(200, viewport - 80)
                    var offset: CGFloat = 0
                    var index = 1
                    while true {
                        if let scroll, let document = scroll.documentView {
                            let y = document.isFlipped ? offset : max(0, total - viewport - offset)
                            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                            scroll.reflectScrolledClipView(scroll.contentView)
                        }
                        fixture.settle(0.3)
                        if let rep = fixture.snapshot() {
                            try rep.representation(using: .png, properties: [:])?.write(
                                to: directory.appendingPathComponent(
                                    "\(name)-\(appearance == .darkAqua ? "dark" : "light")-\(index).png"))
                        }
                        if scroll == nil || offset + viewport >= total { break }
                        offset += page
                        index += 1
                    }
                }
            }

            b.press(b.work)
            try still("1-switching")
            b.supervisor.accountSwitchDeadline = 0.01
            try await waitFor("stalled: \(b.state())", timeout: 4) { b.row(b.work)?.primaryAction == .moveNow }
            try still("2-stalled-move-now")
            b.supervisor.installSharedAgentControlGate(for: agent, scope: "witness", gate: .init(
                validate: { _ in true }, rememberQueued: { _, _ in }, queuedCommand: { _ in nil }))
            b.press(b.work)
            try still("3-cannot-move")
        }
    }

    guard failures.isEmpty else {
        throw Failure(description: "\(failures.count) of \(caseNumber) cases failed:\n  " + failures.joined(separator: "\n  "))
    }
    print("account-switch-stuck-check: PASS (\(caseNumber) cases)")
}
