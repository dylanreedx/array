import AppKit
import ContinuumRevivedCore

/// Finished helpers return the checkouts Array made for them. On 2026-12-08,
/// 241 helper worktrees (196 GB, mostly `.build`) filled the disk and the Mac
/// restarted. Real MCP delegation, real git, the production close path; every
/// repository is disposable.
@MainActor
enum HelperCheckoutReclaimChecks {
    typealias H = HelperRetryWorktreeChecks
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        try WorkspaceAgentReportChecks.expect(condition(), "helper-checkout-reclaim: " + message)
    }

    static func run() async throws {
        let b = try H.bench("helper-checkout-reclaim"); defer { b.tearDown() }
        let root = try H.managedRepository(b)
        // A real checkout's build output is ignored, as in this repository.
        try ".array/\n.worktrees/\n.build/\nmanaged-argv.jsonl\nmanaged-release*\n"
            .write(to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try H.git(root, ["add", ".gitignore"])
        try H.git(root, ["commit", "-qm", "test: ignore build output"])
        let head = try H.git(root, ["rev-parse", "HEAD"])
        b.settings.set(true, forKey: "agents.managedMode.isolateEveryHelper")
        b.supervisor.configureManagedMode(defaults: b.settings)
        let fm = FileManager.default

        /// A finished helper in a checkout Array made, holding a `.build`.
        func helper(_ title: String) async throws -> (id: AgentID, root: URL, branch: String) {
            let id = try H.child(await H.request(b, task: "HOLD \(title)", title: title))
            let checkout = URL(fileURLWithPath: try await H.capture(b, id)["cwd"] as! String)
            try expect(b.supervisor.records[id]?.delegationContext?.createdWorktree == true,
                       "\(title): the record does not say Array made its checkout")
            try fm.createDirectory(at: checkout.appendingPathComponent(".build/debug"), withIntermediateDirectories: true)
            try Data(count: 4096).write(to: checkout.appendingPathComponent(".build/debug/Array"))
            try await H.finish(b, id)
            guard let branch = b.supervisor.records[id]?.worktreeBranch else {
                throw WorkspaceAgentReportChecks.Failure(description: "\(title): no branch on the record")
            }
            return (id, checkout, branch)
        }
        func notice(_ id: AgentID) -> String { b.supervisor.records[id]?.delegationContext?.checkoutNotice ?? "" }
        func branchTip(_ branch: String) -> String? {
            try? H.git(root, ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"])
        }
        func build(_ checkout: URL) -> Bool { fm.fileExists(atPath: checkout.appendingPathComponent(".build").path) }

        // Every witness runs and reports, so one red cannot hide another.
        var failures: [String] = []
        func check(_ ok: Bool, _ witness: String, _ message: String) {
            if !ok { failures.append("\(witness): \(message)") }
        }
        func waitFor(_ witness: String, _ message: String, _ condition: @escaping @MainActor () -> Bool) async {
            do { try await AgentPresenceChecks.eventually(message, timeout: 20, condition) }
            catch { check(false, witness, message) }
        }

        // 1 · Clean, no commits of its own: closing it returns checkout and branch.
        let clean = try await helper("clean helper")
        try expect(b.supervisor.requestClose(agentID: clean.id), "the finished clean helper was not closed")
        await waitFor("clean", "a closed clean helper's record never said its checkout was returned") {
            notice(clean.id).contains("removed this helper's checkout")
        }
        check(!fm.fileExists(atPath: clean.root.path), "clean", "its checkout is still on disk")
        check(branchTip(clean.branch) == nil, "clean", "a branch with no commits of its own was kept")

        // 2 · Commits only it has: the directory goes, the branch keeps them.
        let committed = try await helper("committed helper")
        try "helper work\n".write(to: committed.root.appendingPathComponent("work.txt"), atomically: true, encoding: .utf8)
        try H.git(committed.root, ["add", "work.txt"])
        try H.git(committed.root, ["commit", "-qm", "test: helper work"])
        let tip = try H.git(committed.root, ["rev-parse", "HEAD"])
        try expect(b.supervisor.requestClose(agentID: committed.id), "the committed helper was not closed")
        await waitFor("commits", "a closed helper with commits never said its checkout was returned") {
            notice(committed.id).contains("Its branch keeps the commits")
        }
        check(!fm.fileExists(atPath: committed.root.path), "commits", "its checkout is still on disk")
        check(branchTip(committed.branch) == tip, "commits", "its commit is no longer on its branch")

        // 3 · Uncommitted work: the tree stays, its .build goes, the record says so.
        let dirty = try await helper("dirty helper")
        try "draft\n".write(to: dirty.root.appendingPathComponent("draft.txt"), atomically: true, encoding: .utf8)
        try expect(b.supervisor.requestClose(agentID: dirty.id), "the dirty helper was not closed")
        await waitFor("dirty", "a closed dirty helper's record never said its checkout was kept") {
            notice(dirty.id).contains("uncommitted changes")
        }
        check(fm.fileExists(atPath: dirty.root.appendingPathComponent("draft.txt").path), "dirty", "its uncommitted file is gone")
        check(!build(dirty.root), "dirty", "its .build was kept")
        check(notice(dirty.id).contains(".build"), "dirty", "the record does not say the .build was removed: \(notice(dirty.id))")
        check(branchTip(dirty.branch) != nil, "dirty", "its branch was deleted")

        // 4 · A live agent launches in the checkout: nothing is touched, by the
        // close or by a sweep that ignores age.
        let held = try await helper("held helper")
        let live = b.supervisor.spawn(role: nil, prompt: nil, cwd: held.root, harness: .claudeCode,
                                      model: ManagedModeChecks.model, thinking: AgentModelConfig.defaultThinking)
        try expect(b.supervisor.requestClose(agentID: held.id), "the held helper was not closed")
        // Serial behind the close's own sweep.
        b.supervisor.sweepHelperCheckouts(closedAge: 0, settledAge: 0, synchronous: true)
        check(fm.fileExists(atPath: held.root.path) && build(held.root), "live", "a checkout a live agent launches in was touched")
        check(!notice(held.id).contains("Array "), "live", "the record claims a reclaim: \(notice(held.id))")

        // 5 · Low disk space: finished helpers' checkouts go first, then the lead
        // is told plainly rather than a new checkout filling the disk.
        try expect(b.supervisor.close(agentID: live), "the live agent could not be closed")
        let gb: Int64 = 1024 * 1024 * 1024
        b.supervisor.freeDiskBytes = { _ in 12 * gb }
        let refused = try await H.request(b, task: "HOLD low space helper", title: "low space helper")
        let refusal = String(describing: refused.reply)
        check(refused.isError && refusal.contains("12 GB free"), "low-space", "a helper checkout on a nearly full disk was not refused plainly: \(refusal)")
        check(!fm.fileExists(atPath: held.root.path), "low-space", "the sweep did not return the finished helper's checkout first")
        var reads = 0
        b.supervisor.freeDiskBytes = { _ in reads += 1; return reads == 1 ? 12 * gb : 64 * gb }
        let freed = try H.child(await H.request(b, task: "HOLD helper after sweep", title: "helper after sweep"))
        check(reads >= 2, "low-space", "space was not read again after the sweep")
        try await H.finish(b, freed)

        // 6 · Settled, never closed: the daily sweep's age holds it back, past
        // that age it is returned like a closed one.
        let settled = try await helper("settled helper")
        b.supervisor.sweepHelperCheckouts(closedAge: AgentSupervisor.helperCheckoutSweepAge,
                                          settledAge: AgentSupervisor.helperCheckoutSweepAge, synchronous: true)
        check(fm.fileExists(atPath: settled.root.path), "settled", "a helper settled moments ago lost its checkout")
        b.supervisor.sweepHelperCheckouts(closedAge: AgentSupervisor.helperCheckoutSweepAge, settledAge: 0, synchronous: true)
        check(!fm.fileExists(atPath: settled.root.path), "settled", "a settled helper past the sweep age kept its checkout")
        check(notice(settled.id).contains("removed this helper's checkout"), "settled", "the record does not say so: \(notice(settled.id))")

        // 7 · A message to a helper whose checkout went back recreates it, at the
        // same path on the same branch, and the turn runs there: from its kept
        // branch, and from the recorded commit when the branch was deleted.
        for (name, gone, expectedHead) in [("recreate-branch", committed, tip), ("recreate-tip", settled, head)] {
            let sid = AgentSupervisor.claudeRunnerConfig(for: b.supervisor.records[gone.id]!).sessionId
            try? fm.removeItem(at: b.binDir.appendingPathComponent("capture-\(sid).json"))
            let sent = try await WorkspaceAgentReportChecks.call(b.configuration(for: b.f.agentId), "array_message_agent", [
                "agentId": gone.id.rawValue.uuidString, "text": "HOLD after return", "idempotencyKey": UUID().uuidString])
            guard !sent.isError else { check(false, name, "the message was refused: \(sent.reply)"); continue }
            guard let captured = try? await H.capture(b, gone.id) else { check(false, name, "no turn started"); continue }
            check(WorktreeManager.resolved(URL(fileURLWithPath: captured["cwd"] as? String ?? "")) == WorktreeManager.resolved(gone.root),
                  name, "the turn ran in \(captured["cwd"] ?? "nothing"), not the recreated checkout")
            check((try? H.git(gone.root, ["rev-parse", "--abbrev-ref", "HEAD"])) == gone.branch, name, "the checkout is not on its branch")
            check((try? H.git(gone.root, ["rev-parse", "HEAD"])) == expectedHead, name, "the checkout is not at the commit it had")
            try await H.finish(b, gone.id)
        }

        // 8 · Removed by hand, not by Array (a reviewer's checkout deleted in a
        // manual cleanup failed its next turn): the message still recreates it.
        let manual = try await helper("manually removed helper")
        try fm.removeItem(at: manual.root)
        let manualSid = AgentSupervisor.claudeRunnerConfig(for: b.supervisor.records[manual.id]!).sessionId
        try? fm.removeItem(at: b.binDir.appendingPathComponent("capture-\(manualSid).json"))
        let manualSent = try await WorkspaceAgentReportChecks.call(b.configuration(for: b.f.agentId), "array_message_agent", [
            "agentId": manual.id.rawValue.uuidString, "text": "HOLD after manual removal", "idempotencyKey": UUID().uuidString])
        if manualSent.isError {
            check(false, "recreate-manual", "the message was refused: \(manualSent.reply)")
        } else if let captured = try? await H.capture(b, manual.id) {
            check(WorktreeManager.resolved(URL(fileURLWithPath: captured["cwd"] as? String ?? "")) == WorktreeManager.resolved(manual.root),
                  "recreate-manual", "the turn ran in \(captured["cwd"] ?? "nothing"), not the recreated checkout")
            check((try? H.git(manual.root, ["rev-parse", "--abbrev-ref", "HEAD"])) == manual.branch, "recreate-manual", "the checkout is not on its branch")
            try await H.finish(b, manual.id)
        } else {
            check(false, "recreate-manual", "no turn started in a checkout removed by hand")
        }

        try expect(failures.isEmpty, failures.joined(separator: "; "))
        print("PASS helper checkout reclaim: a closed clean helper loses checkout and branch; one with commits loses the checkout and keeps the branch; a dirty one keeps its tree, loses .build and says so; a live agent's launch checkout is untouched; a low-space delegation sweeps first, then refuses plainly or goes ahead; a settled helper is swept past the age; a message recreates a returned checkout from its branch or recorded commit and runs the turn there, as it does for one removed by hand")
    }
}
