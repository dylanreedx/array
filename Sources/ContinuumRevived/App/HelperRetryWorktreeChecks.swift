import AppKit
import ContinuumRevivedCore

/// Real MCP -> delegation -> supervisor -> Claude runner argv/stdin/cwd. Git
/// repositories and scripted CLIs are disposable; no model or network is used.
@MainActor
enum HelperRetryWorktreeChecks {
    typealias Bench = WorkspaceAgentReportChecks.Bench
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        try WorkspaceAgentReportChecks.expect(condition(), "helper-retry-worktree: " + message)
    }

    static func bench(_ name: String, efforts: [String]? = nil) throws -> Bench {
        let b = try ManagedModeChecks.bench(name, efforts: efforts)
        let capture = b.binDir.appendingPathComponent("capture-").path
        var script = ManagedModeChecks.fakeClaude
        script = script.replacingOccurrences(of: "        if 'HOLD' in json.dumps(o):", with: "        if 'HOLD' in json.dumps(o) and 'Retry context' not in json.dumps(o):")
        script = script.replacingOccurrences(of: "'managed-release'", with: "'managed-release-'+sid")
        // Multiline Swift literals strip indentation, so match without it.
        script = script.replacingOccurrences(of: "if 'HOLD' in json.dumps(o):", with: "if 'HOLD' in json.dumps(o) and 'Retry context' not in json.dumps(o):")
        script = script.replacingOccurrences(of: "    emit({'type':'system'", with: "    with open(\(String(reflecting: capture))+sid+'.json', 'w') as f: json.dump({'cwd':os.getcwd(), 'prompt':o, 'argv':args}, f)\n    emit({'type':'system'")
        script = script.replacingOccurrences(of: "'subtype':'success','is_error':False", with: "'subtype':('error_during_execution' if 'PRIOR-BRIEF' in json.dumps(o) and 'Retry context' not in json.dumps(o) else 'success'),'is_error':('PRIOR-BRIEF' in json.dumps(o) and 'Retry context' not in json.dumps(o))")
        try script.write(to: b.binDir.appendingPathComponent("claude"), atomically: true, encoding: .utf8)
        return b
    }

    @discardableResult
    static func git(_ root: URL, _ args: [String]) throws -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git"); p.arguments = args
        p.currentDirectoryURL = root; p.standardOutput = out; p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        try expect(p.terminationStatus == 0, "git \(args) exited \(p.terminationStatus)")
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func repository(_ root: URL) throws {
        try git(root, ["init", "-q"])
        try ".array/\n.worktrees/\nmanaged-argv.jsonl\nmanaged-release*\n".write(to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "initial\n".write(to: root.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        try git(root, ["add", ".gitignore", "tracked.txt"])
        try git(root, ["commit", "-qm", "test: seed disposable helper repository"])
    }

    static func request(_ b: Bench, parent: AgentID? = nil, task: String, title: String = "fix ledger", retry: AgentID? = nil, effort: String? = nil, key: String = UUID().uuidString) async throws -> WorkspaceAgentReportChecks.ToolReply {
        var payload: [String: Any] = ["task": task, "title": title, "harness": "Claude Code", "model": ManagedModeChecks.model, "idempotencyKey": key]
        if let retry { payload["retryOf"] = retry.rawValue.uuidString }
        if let effort { payload["effort"] = effort }
        return try await WorkspaceAgentReportChecks.call(b.configuration(for: parent ?? b.f.agentId), "array_delegate", payload)
    }

    static func child(_ reply: WorkspaceAgentReportChecks.ToolReply) throws -> AgentID {
        guard !reply.isError, let result = reply.reply["result"] as? [String: Any],
              let raw = result["childAgentId"] as? String, let uuid = UUID(uuidString: raw) else {
            throw WorkspaceAgentReportChecks.Failure(description: "delegate failed: \(reply.reply)")
        }
        return AgentID(rawValue: uuid)
    }

    private static func captureFile(_ b: Bench, _ id: AgentID) -> URL {
        let sid = AgentSupervisor.claudeRunnerConfig(for: b.supervisor.records[id]!).sessionId
        return b.binDir.appendingPathComponent("capture-\(sid).json")
    }

    static func capture(_ b: Bench, _ id: AgentID, timeout: TimeInterval = 15) async throws -> [String: Any] {
        let file = captureFile(b, id)
        try await AgentPresenceChecks.eventually("Claude fixture did not receive a prompt", timeout: timeout) {
            (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) } != nil
        }
        return try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
    }

    static func finish(_ b: Bench, _ id: AgentID) async throws {
        let sid = AgentSupervisor.claudeRunnerConfig(for: b.supervisor.records[id]!).sessionId
        try Data().write(to: URL(fileURLWithPath: b.supervisor.records[id]!.cwd).appendingPathComponent("managed-release-" + sid))
        try await AgentPresenceChecks.eventually("helper did not settle", timeout: 15) {
            !b.supervisor.isRunning(id) && b.supervisor.records[id]?.latestTerminalEvent != nil
        }
    }

    static func worktreeCount(_ root: URL) throws -> Int {
        try git(root, ["worktree", "list", "--porcelain"]).split(separator: "\n").filter { $0.hasPrefix("worktree ") }.count
    }

    /// A Claude Managed lead on a fresh disposable repository.
    static func managedRepository(_ b: Bench) throws -> URL {
        let root = URL(fileURLWithPath: b.supervisor.records[b.f.agentId]!.checkoutRoot)
        try repository(root)
        try expect(b.supervisor.setProviderSettings(agentID: b.f.agentId, harness: .claudeCode, model: ManagedModeChecks.model), "lead harness refused")
        try expect(b.supervisor.setMode(.managed, for: b.f.agentId), "lead mode refused")
        return root
    }

    static func firstHelperIsolation() async throws {
        let b = try bench("first-helper-isolation", efforts: [AgentModelConfig.defaultThinking, "high"]); defer { b.tearDown() }
        let root = try managedRepository(b)
        b.settings.set(true, forKey: "agents.managedMode.isolateEveryHelper")
        b.supervisor.configureManagedMode(defaults: b.settings)
        try "lead draft".write(to: root.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        let reply = try await request(b, task: "HOLD isolated first helper")
        let first = try child(reply)
        let captured = try await capture(b, first)
        try expect(b.supervisor.records[first]?.delegationContext?.createdWorktree == true,
                   "first isolated helper did not record ownership of its worktree")
        let childRoot = URL(fileURLWithPath: captured["cwd"] as! String)
        try expect(WorktreeManager.resolved(childRoot) != WorktreeManager.resolved(root),
                   "first helper shares its Managed lead's writable checkout")
        let initialHelperText = try String(contentsOf: childRoot.appendingPathComponent("tracked.txt"), encoding: .utf8)
        try expect(initialHelperText == "initial\n", "helper did not start from committed HEAD")
        let notice = (reply.reply["result"] as? [String: Any])?["checkoutNotice"] as? String
        try expect(notice?.contains("uncommitted lead changes are absent") == true, "HEAD-only limitation was not disclosed")
        try "helper only".write(to: childRoot.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        let leadText = try String(contentsOf: root.appendingPathComponent("tracked.txt"), encoding: .utf8)
        try expect(leadText == "lead draft",
                   "helper write reached the lead checkout")
        // Two simultaneous API requests must each own another checkout.
        final class Replies { var values: [String: WorkspaceAgentReportChecks.ToolReply] = [:] }
        let replies = Replies()
        let calls = ["one", "two"].map { name in
            Task { @MainActor in replies.values[name] = try? await request(b, task: "HOLD isolated concurrent \(name)") }
        }
        for call in calls { await call.value }
        guard let oneReply = replies.values["one"], let twoReply = replies.values["two"] else {
            throw WorkspaceAgentReportChecks.Failure(description: "isolation concurrent API request failed")
        }
        let one = try child(oneReply), two = try child(twoReply)
        let oneCapture = try await capture(b, one), twoCapture = try await capture(b, two)
        let oneRoot = URL(fileURLWithPath: oneCapture["cwd"] as! String)
        let twoRoot = URL(fileURLWithPath: twoCapture["cwd"] as! String)
        try expect(Set([root, childRoot, oneRoot, twoRoot].map { WorktreeManager.resolved($0) }).count == 4,
                   "simultaneous helpers shared a writable checkout")
        // Nested delegation starts at the nested lead's own advanced HEAD,
        // beside the lead's worktree, rather than inside it or at main HEAD.
        try git(childRoot, ["add", "tracked.txt"])
        try git(childRoot, ["commit", "-qm", "test: advance isolated helper head"])
        let nestedHead = try git(childRoot, ["rev-parse", "HEAD"])
        try expect(b.supervisor.setMode(.managed, for: first), "nested lead mode refused")
        let nested = try child(await request(b, parent: first, task: "HOLD isolated nested helper"))
        let nestedCapture = try await capture(b, nested)
        let nestedRoot = URL(fileURLWithPath: nestedCapture["cwd"] as! String)
        try expect(nestedRoot != childRoot && nestedRoot.deletingLastPathComponent() == childRoot.deletingLastPathComponent(),
                   "nested helper did not get a sibling checkout")
        let actualNestedHead = try git(nestedRoot, ["rev-parse", "HEAD"])
        try expect(actualNestedHead == nestedHead, "nested helper ignored its lead's HEAD")
        // A resumed helper retains its own dirty checkout while siblings work.
        try "private".write(to: oneRoot.appendingPathComponent("resume-private.txt"), atomically: true, encoding: .utf8)
        try await finish(b, one)
        let countBeforeResume = try worktreeCount(root)
        try FileManager.default.removeItem(at: captureFile(b, one))
        let resumed = try await WorkspaceAgentReportChecks.call(b.configuration(for: b.f.agentId), "array_message_agent", [
            "agentId": one.rawValue.uuidString, "text": "HOLD resumed isolated helper", "idempotencyKey": UUID().uuidString])
        try expect(!resumed.isError, "isolated helper resume refused while siblings work")
        let resumedCapture = try await capture(b, one)
        try expect(resumedCapture["cwd"] as? String == oneRoot.path, "resumed helper changed checkout")
        let countAfterResume = try worktreeCount(root)
        let retained = try String(contentsOf: oneRoot.appendingPathComponent("resume-private.txt"), encoding: .utf8)
        try expect(countAfterResume == countBeforeResume && retained == "private", "resume minted a checkout or lost dirty helper files")
        // A plain retry of a stopped Claude helper continues THAT agent: same id,
        // same dirty checkout, no new worktree (65eb10496).
        b.supervisor.stop(one)
        let countBeforeContinue = try worktreeCount(root)
        try FileManager.default.removeItem(at: captureFile(b, one))
        let continuedReply = try await request(b, task: "HOLD continue isolated helper", retry: one)
        let continuedChild = try child(continuedReply)
        try expect(continuedChild == one, "a plain retry of a stopped helper spawned another agent instead of continuing it")
        let continuedCapture = try await capture(b, one)
        try expect(continuedCapture["cwd"] as? String == oneRoot.path, "a continued retry changed checkout")
        let countAfterContinue = try worktreeCount(root)
        try expect(countAfterContinue == countBeforeContinue, "a continued retry minted a checkout")
        let continuedPrivate = try String(contentsOf: oneRoot.appendingPathComponent("resume-private.txt"), encoding: .utf8)
        try expect(continuedPrivate == "private", "a continued retry lost the helper's dirty state")
        // Naming another effort is a real replacement: it keeps the old dirty
        // checkout and launches a distinct child in its own checkout.
        b.supervisor.stop(one)
        let retryReply = try await request(b, task: "HOLD retry isolated helper", retry: one, effort: "high")
        let retried = try child(retryReply)
        try expect(retried != one, "a retry naming another effort continued the old agent")
        let retryCapture = try await capture(b, retried)
        let retryRoot = URL(fileURLWithPath: retryCapture["cwd"] as! String)
        try expect(![root, childRoot, oneRoot, twoRoot, nestedRoot].contains(retryRoot), "retry reused a writable checkout")
        try expect(b.supervisor.records[retried]?.delegationContext?.retryOf == one, "retry lost its original helper identity")
        let oldPrivate = try String(contentsOf: oneRoot.appendingPathComponent("resume-private.txt"), encoding: .utf8)
        try expect(oldPrivate == "private", "retry discarded the old helper's dirty state")
        // The experimental preference must not alter Free delegation policy.
        try expect(b.supervisor.setMode(.free, for: b.f.agentId), "Free mode refused")
        let free = try child(await request(b, task: "HOLD Free policy with isolation preference"))
        let freeCapture = try await capture(b, free)
        try expect(WorktreeManager.resolved(URL(fileURLWithPath: freeCapture["cwd"] as! String)) == WorktreeManager.resolved(root),
                   "isolation preference changed Free checkout policy")
        let n = try bench("first-helper-nongit"); defer { n.tearDown() }
        try expect(n.supervisor.setProviderSettings(agentID: n.f.agentId, harness: .claudeCode, model: ManagedModeChecks.model), "non-git harness refused")
        try expect(n.supervisor.setMode(.managed, for: n.f.agentId), "non-git mode refused")
        n.settings.set(true, forKey: "agents.managedMode.isolateEveryHelper")
        n.supervisor.configureManagedMode(defaults: n.settings)
        let count = n.supervisor.records.count
        let refused = try await request(n, task: "non-git must refuse")
        try expect(WorkspaceAgentReportChecks.errorCode(refused) == "unsupported" && n.supervisor.records.count == count,
                   "non-git isolation silently shared or created a child")
        print("PASS first helper isolation: production MCP cwd, dirty HEAD disclosure, concurrent/nested/resumed/retried ownership, Free compatibility and non-git refusal")
    }

    static func retry() async throws {
        let b = try bench("helper-retry", efforts: [AgentModelConfig.defaultThinking, "high"]); defer { b.tearDown() }
        let root = URL(fileURLWithPath: b.supervisor.records[b.f.agentId]!.checkoutRoot)
        try repository(root)
        let brief = "HOLD PRIOR-BRIEF repair the ledger " + Array(repeating: "earlier", count: 600).joined(separator: " ")
        let old = try child(await request(b, task: brief))
        _ = try await capture(b, old)
        let refused = try await request(b, task: "retry running", retry: old)
        try expect(WorkspaceAgentReportChecks.errorCode(refused) == "invalid_request", "running retry was accepted")
        // Includes staged, unstaged, untracked and committed changes since spawn.
        try "changed\n".write(to: root.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        try git(root, ["add", "tracked.txt"])
        try git(root, ["commit", "-qm", "test: retain helper progress"])
        for i in 0..<20 { try "work".write(to: root.appendingPathComponent(String(format: "new-%02d.txt", i)), atomically: true, encoding: .utf8) }
        try "staged".write(to: root.appendingPathComponent("a-staged.txt"), atomically: true, encoding: .utf8)
        try git(root, ["add", "a-staged.txt"])
        try "unstaged".write(to: root.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        let filed = try await WorkspaceAgentReportChecks.call(b.configuration(for: old), "array_report", [
            "summary": "REPORT-SUMMARY retained ledger work", "checks": [["what": "FAILED-CHECK swift test", "result": "fail"]],
            "findings": [["level": "issue", "text": "FINDING ledger mismatch"]], "next": "NEXT repair the balance"])
        try expect(!filed.isError, "report refused")
        try await finish(b, old)
        try expect(b.supervisor.records[old]?.latestTerminalEvent?.outcome == .failed, "scripted failure did not become a failed helper")
        let foreign = try child(await request(b, task: "foreign parent"))
        _ = try await capture(b, foreign)
        let foreignReply = try await request(b, parent: foreign, task: "steal retry", retry: old)
        try expect(WorkspaceAgentReportChecks.errorCode(foreignReply) == "invalid_request", "foreign retry was accepted")
        try await AgentPresenceChecks.eventually("successful helper did not settle") { !b.supervisor.isRunning(foreign) }
        let successfulReply = try await request(b, task: "retry success", retry: foreign)
        try expect(WorkspaceAgentReportChecks.errorCode(successfulReply) == "invalid_request", "successful retry was accepted")
        let key = UUID().uuidString
        let retried = try child(await request(b, task: "Continue repair", retry: old, effort: "high", key: key))
        let replayed = try child(await request(b, task: "Continue repair", retry: old, effort: "high", key: key))
        try expect(retried == replayed, "transport replay created another retry")
        let seen = try await capture(b, retried)
        let prompt = String(decoding: try JSONSerialization.data(withJSONObject: seen["prompt"]!), as: UTF8.self)
        for marker in ["PRIOR-BRIEF", "a-staged.txt", "new-00.txt", "REPORT-SUMMARY", "FAILED-CHECK", "FINDING", "NEXT", old.rawValue.uuidString, "more omitted"] {
            try expect(prompt.contains(marker), "retry prompt lost \(marker)")
        }
        let stored = try AgentStore(smokeTest: false).load(id: retried)
        try expect(stored?.delegationContext?.retryOf == old && stored?.delegationContext?.brief == "Continue repair", "retry provenance not persisted")
        let files = try WorktreeManager().changedFiles(repo: root, since: b.supervisor.records[old]?.delegationContext?.baseHead)
        try expect(files.contains("tracked.txt") && files.contains("a-staged.txt"), "git baseline lost committed/staged/unstaged names")
        let handoff = AgentDelegationContext.handoff(from: b.supervisor.records[old]!, changedFiles: files)
        try expect(handoff.split(whereSeparator: \.isWhitespace).count <= 300 && handoff.count <= 4800, "handoff cap exceeded")
        // The ACTUAL runner prompt must carry the bounded text, once.
        let encodedHandoff = String(decoding: try JSONEncoder().encode(handoff), as: UTF8.self).dropFirst().dropLast()
        try expect(prompt.contains(String(encodedHandoff)), "runner did not receive the exact bounded handoff")
        try expect(b.supervisor.records[old]?.lastReport != nil && FileManager.default.fileExists(atPath: root.appendingPathComponent("new-00.txt").path), "retry removed earlier work")
        // An old helper that resumes while the retry's git step runs off main is
        // no longer retryable: the retry must create nothing (2026-11-13 review).
        let resumed = try child(await request(b, task: "HOLD resumed in the gap"))
        _ = try await capture(b, resumed)
        b.supervisor.stop(resumed)
        try expect(b.supervisor.mayRetry(resumed, from: b.f.agentId), "stopped helper not eligible before the gap")
        b.supervisor._spawnCheckoutResolvedHookForQA = {
            b.supervisor._spawnCheckoutResolvedHookForQA = nil
            _ = b.supervisor.send("HOLD resume the old helper", to: resumed)
        }
        let countBeforeGap = b.supervisor.records.count
        let gapRetry = try await request(b, task: "retry across the gap", retry: resumed, effort: "high")
        try expect(b.supervisor._spawnCheckoutResolvedHookForQA == nil, "the retry never reached the gap after its git step")
        try expect(!b.supervisor.mayRetry(resumed, from: b.f.agentId), "the old helper did not resume in the gap")
        try expect(WorkspaceAgentReportChecks.errorCode(gapRetry) == "invalid_request" && b.supervisor.records.count == countBeforeGap,
                   "a retry committed after its old helper resumed during the git step: \(gapRetry.reply)")
        b.supervisor.stop(resumed)
        let held = try child(await request(b, task: "HOLD stopped helper"))
        _ = try await capture(b, held)
        b.supervisor.stop(held)
        try expect(b.supervisor.mayRetry(held, from: b.f.agentId), "stopped helper not eligible")
        let stoppedRetry = try child(await request(b, task: "Continue stopped work", retry: held, effort: "high"))
        _ = try await capture(b, stoppedRetry)
        print("Helper retry checks passed: real first prompt, git names/report/caps, running and foreign refusals, stopped retry, idempotency and persistence")
    }

    static func worktrees() async throws {
        let b = try bench("helper-worktrees"); defer { b.tearDown() }
        let root = URL(fileURLWithPath: b.supervisor.records[b.f.agentId]!.checkoutRoot)
        try repository(root)
        // A real Managed lead is Claude or Codex; a Pi lead always stays Free.
        try expect(b.supervisor.setProviderSettings(agentID: b.f.agentId, harness: .claudeCode, model: ManagedModeChecks.model), "lead harness refused")
        try expect(b.supervisor.setMode(.managed, for: b.f.agentId), "lead mode refused")
        let first = try child(await request(b, task: "HOLD first helper"))
        let firstCapture = try await capture(b, first)
        // A Managed lead's helper is told to file array_report; a Free one is not.
        func promptText(_ capture: [String: Any]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: capture["prompt"]!), as: UTF8.self)
        }
        let managedPrompt = try promptText(firstCapture)
        try expect(managedPrompt.contains(ManagedLeadHookState.helperReportLine), "managed helper's first prompt lacks the report line")
        // The common case stays fast: the first helper shares the lead's
        // checkout and no worktree is made, so it never starts a cold build.
        try expect(WorktreeManager.resolved(URL(fileURLWithPath: firstCapture["cwd"] as! String)) == WorktreeManager.resolved(root), "first helper left shared checkout")
        let worktreesAfterFirst = try worktreeCount(root)
        try expect(worktreesAfterFirst == 1, "the first helper's delegation created a worktree")
        let head = try git(root, ["rev-parse", "HEAD"])
        let secondReply = try await request(b, task: "HOLD second helper", title: "Fix ledger totals")
        let second = try child(secondReply), secondCapture = try await capture(b, second)
        let secondRoot = URL(fileURLWithPath: secondCapture["cwd"] as! String)
        try expect(secondRoot != root && secondRoot.deletingLastPathComponent().lastPathComponent == ".worktrees", "concurrent managed helper did not get a worktree")
        try expect(secondRoot.lastPathComponent.hasPrefix("fix-ledger-totals-"), "slug did not use the task title")
        let secondHead = try git(secondRoot, ["rev-parse", "HEAD"])
        try expect(secondHead == head, "worktree did not start from lead HEAD")
        try expect((secondReply.reply["result"] as? [String: Any])?["checkoutRoot"] as? String == b.supervisor.records[second]?.checkoutRoot, "result omitted actual checkout")
        let third = try child(await request(b, task: "HOLD third helper", title: "Fix ledger totals"))
        let thirdCapture = try await capture(b, third)
        try expect(thirdCapture["cwd"] as? String != secondCapture["cwd"] as? String, "same title reused a checkout")
        // A managed lead IN a worktree cuts from its HEAD, not the main HEAD,
        // and puts children beside its own tree rather than nesting containers.
        try expect(b.supervisor.setMode(.managed, for: second), "nested lead mode refused")
        try "branch-only".write(to: secondRoot.appendingPathComponent("branch-only.txt"), atomically: true, encoding: .utf8)
        try git(secondRoot, ["add", "branch-only.txt"])
        try git(secondRoot, ["commit", "-qm", "test: advance isolated lead head"])
        let nestedHead = try git(secondRoot, ["rev-parse", "HEAD"])
        let nestedFirst = try child(await request(b, parent: second, task: "HOLD nested first"))
        _ = try await capture(b, nestedFirst)
        let nestedSecond = try child(await request(b, parent: second, task: "HOLD nested second"))
        let nestedCapture = try await capture(b, nestedSecond)
        let nestedRoot = URL(fileURLWithPath: nestedCapture["cwd"] as! String)
        try expect(nestedRoot.deletingLastPathComponent() == secondRoot.deletingLastPathComponent(), "nested worktree container")
        let actualNestedHead = try git(nestedRoot, ["rev-parse", "HEAD"])
        try expect(actualNestedHead == nestedHead && nestedHead != head, "isolated lead HEAD was ignored")
        try "retained".write(to: secondRoot.appendingPathComponent("dirty.txt"), atomically: true, encoding: .utf8)
        try await finish(b, second)
        try expect(FileManager.default.fileExists(atPath: secondRoot.appendingPathComponent("dirty.txt").path), "completion deleted dirty worktree")
        let thirdRoot = URL(fileURLWithPath: b.supervisor.records[third]!.checkoutRoot)
        try "retained".write(to: thirdRoot.appendingPathComponent("dirty.txt"), atomically: true, encoding: .utf8)
        b.supervisor.stop(third)
        let archive = b.supervisor.archive(third)
        try expect(archive.worktreeRemoved == nil && archive.worktreeRetained != nil
            && FileManager.default.fileExists(atPath: thirdRoot.appendingPathComponent("dirty.txt").path), "archive deleted helper worktree")
        try expect(b.supervisor.setMode(.free, for: b.f.agentId), "free mode refused")
        let free = try child(await request(b, task: "HOLD free helper"))
        let freeCapture = try await capture(b, free)
        let freePrompt = try promptText(freeCapture)
        try expect(!freePrompt.contains(ManagedLeadHookState.helperReportLine), "free lead's helper got the managed report line")
        try expect(WorktreeManager.resolved(URL(fileURLWithPath: freeCapture["cwd"] as! String)) == WorktreeManager.resolved(root), "free delegation changed checkout")
        print("Helper worktree checks passed: real runner cwd, first shared with no worktree, concurrent distinct/title slugs, nested lead HEAD, dirty retention and free unchanged")
        b.supervisor.stopAll()

        // Two delegations in one moment: one checkout each.
        let c = try bench("helper-concurrent"); defer { c.tearDown() }
        let cRoot = try managedRepository(c)
        final class Replies { var byTask: [String: WorkspaceAgentReportChecks.ToolReply] = [:] }
        let replies = Replies()
        let calls = ["one", "two"].map { name in
            Task { @MainActor in replies.byTask[name] = try? await request(c, task: "HOLD concurrent \(name)") }
        }
        for call in calls { await call.value }
        guard let oneReply = replies.byTask["one"], let twoReply = replies.byTask["two"] else {
            throw WorkspaceAgentReportChecks.Failure(description: "helper-retry-worktree: a concurrent delegation failed")
        }
        let oneCwd = try await capture(c, child(oneReply))["cwd"] as? String
        let twoCwd = try await capture(c, child(twoReply))["cwd"] as? String
        try expect(oneCwd != nil && oneCwd.map { WorktreeManager.resolved(URL(fileURLWithPath: $0)) }
                   != twoCwd.map { WorktreeManager.resolved(URL(fileURLWithPath: $0)) },
                   "two delegations in one moment shared a writable checkout: \(String(describing: oneCwd))")
        _ = cRoot
        c.supervisor.stopAll()

        // A finished helper re-messaged while a newer helper writes the same
        // checkout: the message is refused, so only one of them writes.
        let r = try bench("helper-remessage"); defer { r.tearDown() }
        let rRoot = try managedRepository(r)
        let earlier = try child(await request(r, task: "HOLD earlier helper"))
        _ = try await capture(r, earlier)
        try await finish(r, earlier)
        let earlierCapture = captureFile(r, earlier)
        try FileManager.default.removeItem(at: earlierCapture)
        let later = try child(await request(r, task: "HOLD later helper"))
        let laterCapture = try await capture(r, later)
        try expect(WorktreeManager.resolved(URL(fileURLWithPath: laterCapture["cwd"] as! String)) == WorktreeManager.resolved(rRoot)
                   && WorktreeManager.resolved(URL(fileURLWithPath: r.supervisor.records[earlier]!.checkoutRoot)) == WorktreeManager.resolved(rRoot),
                   "a helper after a finished one did not share the checkout, as today")
        func message(_ text: String) async throws -> WorkspaceAgentReportChecks.ToolReply {
            try await WorkspaceAgentReportChecks.call(r.configuration(for: r.f.agentId), "array_message_agent", [
                "agentId": earlier.rawValue.uuidString, "text": text, "idempotencyKey": UUID().uuidString])
        }
        let queuedText = "PLAIN pick the work up again"
        let queued = try await message(queuedText)
        try await Task.sleep(nanoseconds: 300_000_000)
        // Never refused: queued, and not run while another helper writes the checkout.
        try expect(!queued.isError && !r.supervisor.isRunning(earlier) && r.supervisor.isRunning(later)
                   && !FileManager.default.fileExists(atPath: earlierCapture.path),
                   "a re-messaged helper was refused, or started writing the checkout another helper is writing: \(queued.reply)")
        // Held, not "queued": it waits for the sibling, and says so (2026-12-08).
        let admitted = queued.reply["result"] as? [String: Any]
        try expect(admitted?["delivery"] as? String == AgentMessageDelivery.held.rawValue
                   && (admitted?["heldReason"] as? String)?.contains("writing the same checkout") == true,
                   "the message was not reported held behind the writer: \(queued.reply)")
        try await finish(r, later)
        // This bench runs Claude. Its per-session capture records the actual
        // stdin message, including turns on an existing runner.
        let resumedCapture = try await capture(r, earlier, timeout: 20)
        let resumedPrompt = try promptText(resumedCapture)
        try expect(resumedPrompt.contains(queuedText), "the queued message did not reach the earlier helper once the writer finished")
        // The rule itself: sharing a checkout handle is not writing the same directory.
        var apart = r.supervisor.records[earlier]!
        apart.cwd = rRoot.appendingPathComponent(".worktrees/elsewhere").path
        try expect(!AgentSupervisor.sharesWritableCheckout(apart, r.supervisor.records[later]!)
                   && AgentSupervisor.sharesWritableCheckout(r.supervisor.records[earlier]!, r.supervisor.records[later]!),
                   "helpers with their own worktree directory were treated as sharing one")
        r.supervisor.stopAll()
        print("Helper checkout writers passed: the first helper shares with no worktree made; two delegations in one moment get one checkout each; a finished helper re-messaged while another writes the checkout is held with the writer named, never refused, and runs once it finishes")

        // A native spawn that lands while a delegation's git step runs off main
        // takes the shared checkout first. The delegation must then get its own
        // worktree rather than commit into the same checkout (2026-11-13 review).
        let g = try bench("helper-overlap-gap"); defer { g.tearDown() }
        let gRoot = URL(fileURLWithPath: g.supervisor.records[g.f.agentId]!.checkoutRoot)
        try repository(gRoot)
        try expect(g.supervisor.setProviderSettings(agentID: g.f.agentId, harness: .claudeCode, model: ManagedModeChecks.model), "gap lead harness refused")
        try expect(g.supervisor.setMode(.managed, for: g.f.agentId), "gap lead mode refused")
        var native: AgentID?
        g.supervisor._spawnCheckoutResolvedHookForQA = {
            g.supervisor._spawnCheckoutResolvedHookForQA = nil
            native = g.supervisor.handleSpawnRequest(
                SpawnRequest(role: nil, prompt: "HOLD native spawn in the gap", isolated: false),
                from: g.f.agentId)
        }
        let delegated = try child(await request(g, task: "HOLD delegated across the gap"))
        try expect(g.supervisor._spawnCheckoutResolvedHookForQA == nil, "the delegation never reached the gap after its git step")
        guard let native else { throw WorkspaceAgentReportChecks.Failure(description: "the native spawn in the gap was refused") }
        let nativeRoot = URL(fileURLWithPath: g.supervisor.records[native]!.checkoutRoot)
        let delegatedRoot = URL(fileURLWithPath: g.supervisor.records[delegated]!.checkoutRoot)
        try expect(WorktreeManager.resolved(nativeRoot) == WorktreeManager.resolved(gRoot), "the native spawn did not take the shared checkout")
        try expect(WorktreeManager.resolved(delegatedRoot) != WorktreeManager.resolved(gRoot)
                   && delegatedRoot.deletingLastPathComponent().lastPathComponent == ".worktrees",
                   "two helpers on one checkout: the delegation committed into the checkout a native spawn took during its git step")
        print("Helper overlap gap check passed: a native spawn during the git step keeps the shared checkout; the delegation gets its own worktree")
        g.supervisor.stopAll()

        let n = try bench("helper-nongit"); defer { n.tearDown() }
        try expect(n.supervisor.setMode(.managed, for: n.f.agentId), "non-git lead mode refused")
        let n1 = try child(await request(n, task: "HOLD first non-git")); _ = try await capture(n, n1)
        let n2Reply = try await request(n, task: "HOLD second non-git")
        let n2 = try child(n2Reply); _ = try await capture(n, n2)
        try expect(n.supervisor.records[n1]?.checkoutRoot == n.supervisor.records[n2]?.checkoutRoot, "non-git did not share")
        try expect(((n2Reply.reply["result"] as? [String: Any])?["checkoutNotice"] as? String)?.contains("not a git repository") == true, "non-git fallback was silent")
        let nRoot = URL(fileURLWithPath: n.supervisor.records[n1]!.checkoutRoot)
        try git(nRoot, ["init", "-q"])
        let count = n.supervisor.records.count
        let unborn = try await request(n, task: "no HEAD must not silently share")
        try expect(WorkspaceAgentReportChecks.errorCode(unborn) == "unsupported" && n.supervisor.records.count == count,
                   "git failure silently fell back to shared checkout")
        print("Helper non-git fallback checks passed: shared runner cwd with explicit result notice; unborn git HEAD refuses")
    }
}
