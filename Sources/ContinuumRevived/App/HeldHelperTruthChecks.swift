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
    static func message(_ b: Bench, _ helper: AgentID, _ text: String) async throws -> [String: Any] {
        try await tool(b, "array_message_agent", ["agentId": helper.rawValue.uuidString, "text": text, "idempotencyKey": UUID().uuidString])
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

        let sent = try await message(b, earlier, "PLAIN WRITER-HELD pick the review up again")
        try await Task.sleep(for: .milliseconds(300))
        try expect(!b.supervisor.isRunning(earlier), "setup: the earlier helper must wait while its sibling writes")
        let reason = sent["heldReason"] as? String ?? ""
        check(sent["delivery"] as? String == "held" && reason.contains(writer) && reason.contains("writing the same checkout"),
                   "a message that cannot start while \(writer) writes the checkout must be held and say so, got \(short(sent))")
        step("1a message says held behind \(writer)")

        let seen = try await inspect(b, earlier)
        let liveness = seen["liveness"] as? [String: Any] ?? [:]
        let held = seen["held"] as? [String: Any] ?? [:]
        check(liveness["state"] as? String == "held" && held["reason"] as? String == "checkoutWriter"
                   && (held["message"] as? String ?? "").contains(writer) && held["queued"] as? Int == 1,
                   "inspect must say held behind \(writer), never finished, got liveness \(short(liveness)) held \(short(held))")
        step("1b inspect says held, not finished")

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
