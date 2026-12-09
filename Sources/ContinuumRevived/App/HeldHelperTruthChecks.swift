import AppKit
import ContinuumRevivedCore
import Foundation

/// 2026-12-08: a lead messaged three helpers and each message came back
/// "queued" with childRunning false. No turn started for hours. Meanwhile
/// array_inspect_agent said liveness "finished", status "restored", and
/// array_stop_agent said "alreadyIdle". Each helper shared the lead's checkout,
/// and its queue waited for whichever sibling was writing it. Nothing said so.
/// The lead started replacement helpers, and one ran a second release.
///
/// Everything goes through the production MCP tools (array_message_agent,
/// array_inspect_agent, array_stop_agent), the production delegation, the
/// supervisor and a scripted `claude`:
/// 1. a sibling writes the checkout: the message is held, says who holds it,
///    inspect says held, never finished; stop withdraws it, and the sibling
///    finishing starts nothing;
/// 2. a usage limit on every account: the message is held, inspect names the
///    account and the reset time; when another account gets room, the held
///    message runs there, on the same session;
/// 3. stop on a usage-held helper withdraws its message and ends the pause,
///    so the reset starts no surprise turn.
@MainActor
enum HeldHelperTruthChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }
    static func expect(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) throws {
        guard condition() else { throw Failure(description: "held-helper-truth: " + message()) }
    }
    /// Outcome assertions record and go on, so one run reports every broken
    /// promise; setup assertions (`expect`) stop the run.
    static var failures: [String] = []
    static func check(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) {
        if !condition() { let line = "held-helper-truth: " + message(); failures.append(line); print("FAIL-CASE: " + line) }
    }
    static var reported = 0
    static func step(_ name: String) {
        print("held-helper-truth-check: \(name): \(failures.count == reported ? "PASS" : "FAIL")")
        reported = failures.count
    }
    static func waitFor(_ message: @autoclosure () -> String, timeout: TimeInterval = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw Failure(description: "held-helper-truth: " + message())
    }

    typealias Bench = WorkspaceAgentReportChecks.Bench
    static func tool(_ b: Bench, _ name: String, _ arguments: [String: Any]) async throws -> [String: Any] {
        let reply = try await WorkspaceAgentReportChecks.call(b.configuration(for: b.f.agentId), name, arguments)
        try expect(!reply.isError, "\(name) failed: \(reply.reply)")
        return reply.reply["result"] as? [String: Any] ?? [:]
    }
    static func message(_ b: Bench, _ helper: AgentID, _ text: String, key: String = UUID().uuidString) async throws -> [String: Any] {
        try await tool(b, "array_message_agent", ["agentId": helper.rawValue.uuidString, "text": text, "idempotencyKey": key])
    }
    /// Polls without throwing: an outcome, not a setup step.
    static func eventually(timeout: TimeInterval = 15, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }
    /// The anti-polling rule refuses a second inspect inside 5 minutes; its clock moves on.
    static var pollOffset: TimeInterval = 0
    static func inspect(_ b: Bench, _ helper: AgentID) async throws -> [String: Any] {
        pollOffset += 400
        let offset = pollOffset
        b.f.api.pollNow = { Date().addingTimeInterval(offset) }
        return try await tool(b, "array_inspect_agent", ["agentId": helper.rawValue.uuidString, "maxEvents": 2])
    }
    static func stop(_ b: Bench, _ helper: AgentID) async throws -> [String: Any] {
        try await tool(b, "array_stop_agent", ["agentId": helper.rawValue.uuidString])
    }
    static func ids(_ list: Any?) -> [String] {
        (list as? [[String: Any]] ?? []).compactMap { $0["agentId"] as? String }
    }
    static func short(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(String(decoding: data, as: UTF8.self).prefix(900))
    }

    static func run() async throws {
        try await siblingWriterHold()
        try await stopRacesDrain()
        try await usageHold()
        guard failures.isEmpty else {
            throw Failure(description: "\(failures.count) held-helper-truth case(s) failed:\n" + failures.joined(separator: "\n"))
        }
        print("held-helper-truth-check: PASS")
    }

    // MARK: 1. A sibling writes the shared checkout.

    static func siblingWriterHold() async throws {
        let b = try HelperRetryWorktreeChecks.bench("held-writer"); defer { b.tearDown() }
        let root = try HelperRetryWorktreeChecks.managedRepository(b)
        func captureFile(_ id: AgentID) -> URL {
            b.binDir.appendingPathComponent("capture-\(AgentSupervisor.claudeRunnerConfig(for: b.supervisor.records[id]!).sessionId).json")
        }
        let earlier = try HelperRetryWorktreeChecks.child(await HelperRetryWorktreeChecks.request(b, task: "HOLD earlier helper", title: "Review status strip"))
        _ = try await HelperRetryWorktreeChecks.capture(b, earlier)
        try await HelperRetryWorktreeChecks.finish(b, earlier)
        try FileManager.default.removeItem(at: captureFile(earlier))
        let later = try HelperRetryWorktreeChecks.child(await HelperRetryWorktreeChecks.request(b, task: "HOLD later helper", title: "Sort the matrix"))
        _ = try await HelperRetryWorktreeChecks.capture(b, later)
        let writer = b.supervisor.records[later]!.humanDisplayName
        try expect(WorktreeManager.resolved(URL(fileURLWithPath: b.supervisor.records[earlier]!.cwd)) == WorktreeManager.resolved(root)
                   && WorktreeManager.resolved(URL(fileURLWithPath: b.supervisor.records[later]!.cwd)) == WorktreeManager.resolved(root)
                   && b.supervisor.isRunning(later), "setup: both helpers share the lead's checkout and the later one writes it")

        let key = UUID().uuidString
        let sent = try await message(b, earlier, "PLAIN WRITER-HELD pick the review up again", key: key)
        try await Task.sleep(for: .milliseconds(300))
        try expect(!b.supervisor.isRunning(earlier), "setup: the earlier helper must wait while its sibling writes")
        let reason = sent["heldReason"] as? String ?? ""
        check(sent["delivery"] as? String == "held" && reason.contains(writer) && reason.contains("writing the same checkout"),
                   "a message that cannot start while \(writer) writes the checkout must be held and say so, got \(short(sent))")
        step("1a message says held behind \(writer)")

        // Review item 3: the same key again replays the first answer, held, with its reason.
        let replay = try await message(b, earlier, "PLAIN WRITER-HELD pick the review up again", key: key)
        check(replay["delivery"] as? String == "held" && replay["heldReason"] as? String == sent["heldReason"] as? String
              && replay["operationId"] as? String == sent["operationId"] as? String,
              "a same-key replay of a held message must say held with the same reason, got \(short(replay))")
        step("1a2 a same-key replay stays held with the same reason")

        let seen = try await inspect(b, earlier)
        let liveness = seen["liveness"] as? [String: Any] ?? [:]
        let held = seen["held"] as? [String: Any] ?? [:]
        check(liveness["state"] as? String == "held" && held["reason"] as? String == "checkoutWriter"
                   && (held["message"] as? String ?? "").contains(writer) && held["queued"] as? Int == 1,
                   "inspect must say held behind \(writer), never finished, got liveness \(short(liveness)) held \(short(held))")
        step("1b inspect says held, not finished")

        // Review item 4: one reason. The liveness map, inspect and the reply agree.
        await b.supervisor.sweepHelperWatchdog()
        let mapped = b.supervisor.helperLiveness[earlier]
        let heldMessage = held["message"] as? String ?? "<none>"
        check(mapped?.state.rawValue == "held" && mapped?.detail == heldMessage && reason.contains(heldMessage),
              "the liveness map, inspect and the message reply must give one reason, got map \(String(describing: mapped)) inspect \(heldMessage) reply \(reason)")
        step("1b2 the liveness map and the reply say what inspect says")

        let stopped = try await stop(b, earlier)
        let entry = (stopped["stopped"] as? [[String: Any]] ?? []).first { $0["agentId"] as? String == earlier.rawValue.uuidString } ?? [:]
        check(!ids(stopped["alreadyIdle"]).contains(earlier.rawValue.uuidString) && entry["withdrawnMessages"] as? Int == 1
                   && (entry["was"] as? String ?? "").contains(writer),
                   "stop on the held helper must withdraw its message and say what held it, not alreadyIdle, got \(short(stopped))")
        try await HelperRetryWorktreeChecks.finish(b, later)
        try await Task.sleep(for: .milliseconds(1500))
        check(!b.supervisor.isRunning(earlier) && !FileManager.default.fileExists(atPath: captureFile(earlier).path),
                   "after stop, the sibling finishing must not start the stopped helper")
        let after = try await inspect(b, earlier)
        check(after["held"] == nil && (after["liveness"] as? [String: Any])?["state"] as? String != "held",
                   "once withdrawn, nothing is held: \(short(after))")
        step("1c stop withdraws, no late turn")

        func prompt(_ id: AgentID) -> String { (try? String(contentsOf: captureFile(id), encoding: .utf8)) ?? "" }
        /// The later helper writes the checkout again, in a new held turn.
        func rearmWriter(_ label: String) async throws {
            let sid = AgentSupervisor.claudeRunnerConfig(for: b.supervisor.records[later]!).sessionId
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: b.supervisor.records[later]!.cwd).appendingPathComponent("managed-release-" + sid))
            _ = try await message(b, later, "HOLD \(label)")
            try await waitFor("setup: \(writer) writes the checkout again") { b.supervisor.isRunning(later) }
        }

        // 1d. Review blocker 1: a result from the helper's own helper survives a stop.
        try await rearmWriter("second write")
        _ = try await message(b, earlier, "PLAIN STOPPED-WORK must never run")
        let result = UUID()
        try await b.supervisor.stageScheduledWakeup(result, text: b.supervisor.agentMessageText("CHILD-RESULT for the review", from: later),
                                                    for: earlier, helperSteer: true)
        b.supervisor.finishScheduledAdmission(result)
        let stoppedWithResult = try await stop(b, earlier)
        let withResult = (stoppedWithResult["stopped"] as? [[String: Any]] ?? []).first { $0["agentId"] as? String == earlier.rawValue.uuidString } ?? [:]
        let left = (stoppedWithResult["stillQueued"] as? [[String: Any]] ?? []).first ?? [:]
        check(withResult["withdrawnMessages"] as? Int == 1 && left["queued"] as? Int == 1
              && (left["note"] as? String ?? "").contains("still delivered"),
              "stop must withdraw the lead's message, keep the helper result and say it will be delivered, got \(short(stoppedWithResult))")
        try await HelperRetryWorktreeChecks.finish(b, later)
        let delivered = await eventually { prompt(earlier).contains("CHILD-RESULT") }
        check(delivered && !prompt(earlier).contains("STOPPED-WORK") && !b.supervisor.isQueuePaused(for: earlier),
              "after stop, the queued helper result must still be delivered, and the stopped message never run (paused \(b.supervisor.isQueuePaused(for: earlier)), prompt \(prompt(earlier).prefix(300)))")
        if delivered { try await waitFor("setup: the result turn settles") { !b.supervisor.isRunning(earlier) } }
        let again = try await message(b, earlier, "PLAIN AFTER-STOP-AGAIN start again")
        let restarted = await eventually { prompt(earlier).contains("AFTER-STOP-AGAIN") }
        check(again["delivery"] as? String != "held" && restarted,
              "a message after the stop must start the helper again, not wait for a person, got \(short(again))")
        step("1d stop keeps sub-helper results and leaves the queue running")
        if b.supervisor.isRunning(earlier) { try await HelperRetryWorktreeChecks.finish(b, earlier) }

    }

    // MARK: 1e. Review item 2: stop lands while a drain has already picked the next item.
    // An agent's message was already safe here (sendPrepared refuses one whose
    // outbox entry stop cancelled); a person's follow-up has no outbox entry, so
    // only stop blocking new turns before it cancels keeps it from running.

    static func stopRacesDrain() async throws {
        let b = try HelperRetryWorktreeChecks.bench("held-race"); defer { b.tearDown() }
        _ = try HelperRetryWorktreeChecks.managedRepository(b)
        func prompt(_ id: AgentID) -> String {
            let file = b.binDir.appendingPathComponent("capture-\(AgentSupervisor.claudeRunnerConfig(for: b.supervisor.records[id]!).sessionId).json")
            return (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        }
        let helper = try HelperRetryWorktreeChecks.child(await HelperRetryWorktreeChecks.request(b, task: "HOLD first turn", title: "Review status strip"))
        _ = try await HelperRetryWorktreeChecks.capture(b, helper)
        try expect(b.supervisor.isRunning(helper), "setup: the helper is in its first turn")
        let typed = await b.supervisor.accept(.queue(AgentPrompt("PLAIN RACE-TYPED must never run")), for: helper)
        try expect(typed == .accepted, "setup: a person queues a follow-up, got \(typed)")
        final class Box { var reply: [String: Any]?; var armed = true }
        let race = Box()
        b.supervisor.qaAfterDrainSelect = { id in
            guard id == helper, race.armed else { return }
            race.armed = false
            race.reply = (try? await stop(b, helper)) ?? [:]
        }
        defer { b.supervisor.qaAfterDrainSelect = nil }
        try await HelperRetryWorktreeChecks.finish(b, helper)
        try await waitFor("setup: the drain picks the follow-up and the stop lands") { race.reply != nil }
        try await Task.sleep(for: .milliseconds(1500))
        let raced = (race.reply?["stopped"] as? [[String: Any]] ?? []).first ?? [:]
        check(raced["withdrawnMessages"] as? Int == 1 && !prompt(helper).contains("RACE-TYPED") && !b.supervisor.isRunning(helper),
              "a drain already in flight must not start a follow-up stop withdrew (stop \(short(race.reply ?? [:])), running \(b.supervisor.isRunning(helper)), follow-up ran \(prompt(helper).contains("RACE-TYPED")))")
        step("1e stop blocks a drain already in flight")
    }

    // MARK: 2-3. A usage limit.

    static func usageHold() async throws {
        let b = try ManagedModeChecks.bench("held-usage"); defer { b.tearDown() }
        let supervisor = b.supervisor
        // The scripted claude that runs out per account folder.
        _ = try AgentSteeringQAFakes.install(.claude, in: b.binDir)
        let personalClaude = b.binDir.appendingPathComponent("personal-claude", isDirectory: true)
        try FileManager.default.createDirectory(at: personalClaude.appendingPathComponent("projects"), withIntermediateDirectories: true)
        supervisor.personalClaudeDirectory = personalClaude
        supervisor.accountUsageReader = { _ in nil }
        var now = Date()
        supervisor.usagePauseNow = { now }
        supervisor.usageResumeStagger = 0
        let personal = AgentAccount.defaultAccount(for: .claudeCode)
        let work = try supervisor.addAccount(harness: .claudeCode, label: "Work")
        func folder(_ a: AgentAccount) -> String { a.configDirectory ?? "<default>" }
        func exhaust(_ accounts: [AgentAccount]) throws {
            try accounts.map { folder($0) + "\n" }.joined()
                .write(to: b.binDir.appendingPathComponent("exhausted.txt"), atomically: true, encoding: .utf8)
        }
        try "You've hit your 5-hour limit".write(to: b.binDir.appendingPathComponent("limit-line.txt"), atomically: true, encoding: .utf8)
        func setLimitReset() throws {
            try String(Int(now.timeIntervalSince1970) + 600).write(
                to: b.binDir.appendingPathComponent("limit-reset.txt"), atomically: true, encoding: .utf8)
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
        func frames(_ needle: String) -> [String] {
            AgentSteeringQAFakes.receivedFrames(in: b.binDir).compactMap { frame in
                guard let data = try? JSONSerialization.data(withJSONObject: frame) else { return nil }
                let text = String(decoding: data, as: UTF8.self)
                return text.contains(needle) ? text : nil
            }
        }
        // In the lead's own project, as a delegated helper is.
        let cwd = URL(fileURLWithPath: supervisor.records[b.f.agentId]!.cwd, isDirectory: true)
        let helper = supervisor.spawn(role: nil, prompt: nil, cwd: cwd, harness: .claudeCode, model: ManagedModeChecks.model,
                                      thinking: "low", parentAgentID: b.f.agentId, displayName: "Usage helper")
        func state() -> String {
            "pause=\(supervisor.usagePause(for: helper) != nil) running=\(supervisor.isRunning(helper)) pick=\(supervisor.activeAccount(for: .claudeCode).id) queue=\(supervisor.queuedMessages(for: helper).count)"
        }

        // 2. Every account spent: held, with the account and the reset.
        // Work is picked while it has room (picking a spent account pins it), then runs out.
        reading(personal, 1.0)
        reading(work, 0.8)
        try expect(supervisor.switchAccount(to: work.id) == .switched(finishingTurns: 0), "setup: Work is the account in use")
        reading(work, 1.0)
        try exhaust([work, personal])
        try setLimitReset()
        try expect(supervisor.send("PLAIN first task", to: helper), "setup: helper send refused")
        try await waitFor("setup: the helper pauses on usage; \(state())") {
            !supervisor.isRunning(helper) && supervisor.usagePause(for: helper) != nil
        }
        guard let reset = supervisor.usagePause(for: helper)?.resetsAt else { throw Failure(description: "setup: the pause has no reset") }
        let clock = AgentUsagePause.clock(reset, now: now)
        let sent = try await message(b, helper, "PLAIN USAGE-HELD continue the review")
        check(sent["delivery"] as? String == "held" && (sent["heldReason"] as? String ?? "").contains("usage limit"),
                   "a message to a usage-held helper must be held and say why, got \(short(sent))")
        let seen = try await inspect(b, helper)
        let held = seen["held"] as? [String: Any] ?? [:]
        let heldText = held["message"] as? String ?? ""
        check((seen["liveness"] as? [String: Any])?["state"] as? String == "held" && held["reason"] as? String == "usageLimit"
                   && heldText.contains("usage limit on Work until \(clock)") && held["resumesAt"] != nil,
                   "inspect must say held: usage limit on Work until \(clock), never finished, got \(short(seen))")
        step("2a message and inspect say held: \(heldText)")

        // Personal gets room: the held turn runs there now, on the same session.
        try exhaust([work])
        reading(personal, 0.2)
        try await waitFor("the held message runs on Personal once it has room; \(state())") { !frames("USAGE-HELD").isEmpty }
        let mine = AgentSteeringQAFakes.argvLog(in: b.binDir).filter { $0.argv.contains(AgentSupervisor.claudeSessionId(for: helper)) }
        check(mine.last?.configDir == folder(personal) && mine.last?.argv.contains("--resume") == true,
                   "it must resume the same session signed in as Personal, got \(String(describing: mine.last))")
        try await waitFor("it settles; \(state())") { !supervisor.isRunning(helper) && supervisor.usagePause(for: helper) == nil }
        step("2b the held turn resumes on the account with room")

        // 3. Stop on a usage-held helper: nothing runs at the reset.
        reading(personal, 1.0)
        try exhaust([work, personal])
        try setLimitReset()
        try expect(supervisor.send("PLAIN second task", to: helper), "setup: helper send refused")
        try await waitFor("setup: the helper pauses again; \(state())") {
            !supervisor.isRunning(helper) && supervisor.usagePause(for: helper) != nil
        }
        let again = try await message(b, helper, "PLAIN AFTER-STOP must never run")
        try expect(again["delivery"] as? String == "held", "setup: the second message is held, got \(short(again))")
        let continuations = frames("account usage limit paused").count
        let stopped = try await stop(b, helper)
        let entry = (stopped["stopped"] as? [[String: Any]] ?? []).first { $0["agentId"] as? String == helper.rawValue.uuidString } ?? [:]
        check(!ids(stopped["alreadyIdle"]).contains(helper.rawValue.uuidString) && entry["withdrawnMessages"] as? Int == 1
                   && entry["usagePauseEnded"] as? Bool == true && (entry["was"] as? String ?? "").contains("usage limit"),
                   "stop on a usage-held helper must withdraw its message and end the pause, got \(short(stopped))")
        try exhaust([])
        reading(personal, 0.2)
        reading(work, 0.2)
        now = reset.addingTimeInterval(1200)
        supervisor.runUsageResumeTick()
        try await Task.sleep(for: .milliseconds(1500))
        check(!supervisor.isRunning(helper) && frames("AFTER-STOP").isEmpty
                   && frames("account usage limit paused").count == continuations,
                   "after stop, usage returning must start no turn; \(state())")
        let after = try await inspect(b, helper)
        check(after["held"] == nil, "a stopped helper holds nothing: \(short(after))")
        step("3 stop on a usage-held helper, no surprise turn")
    }
}
