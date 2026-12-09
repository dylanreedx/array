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
        try ".array/\n.worktrees/\n.build/\n.env\nmanaged-argv.jsonl\nmanaged-release*\nThirdParty/\n.DS_Store\n.swiftpm/\n"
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
            // The fake CLI's own launch log, not the helper's work.
            try? fm.removeItem(at: checkout.appendingPathComponent("managed-argv.jsonl"))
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
        func sweep(closedAge: TimeInterval, settledAge: TimeInterval?) async {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                b.supervisor.sweepHelperCheckouts(closedAge: closedAge, settledAge: settledAge) { done.resume() }
            }
        }
        func message(_ id: AgentID, _ text: String) async throws -> WorkspaceAgentReportChecks.ToolReply {
            let sid = AgentSupervisor.claudeRunnerConfig(for: b.supervisor.records[id]!).sessionId
            try? fm.removeItem(at: b.binDir.appendingPathComponent("capture-\(sid).json"))
            return try await WorkspaceAgentReportChecks.call(b.configuration(for: b.f.agentId), "array_message_agent", [
                "agentId": id.rawValue.uuidString, "text": text, "idempotencyKey": UUID().uuidString])
        }
        func capturedCwd(_ id: AgentID) async -> URL? {
            (try? await H.capture(b, id)).flatMap { $0["cwd"] as? String }.map { URL(fileURLWithPath: $0) }
        }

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
        await sweep(closedAge: 0, settledAge: 0)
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
        await sweep(closedAge: AgentSupervisor.helperCheckoutSweepAge, settledAge: AgentSupervisor.helperCheckoutSweepAge)
        check(fm.fileExists(atPath: settled.root.path), "settled", "a helper settled moments ago lost its checkout")
        await sweep(closedAge: AgentSupervisor.helperCheckoutSweepAge, settledAge: 0)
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
        // Another worktree whose folder is missing right now (an unmounted
        // volume, a move before `git worktree repair`): its record must stay.
        let stray = b.binDir.appendingPathComponent("stray-worktree", isDirectory: true)
        try H.git(root, ["worktree", "add", "-q", "-b", "stray", stray.path])
        try fm.removeItem(at: stray)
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
            let registered = (try? H.git(root, ["worktree", "list", "--porcelain"])) ?? ""
            check(registered.contains(WorktreeManager.resolved(stray)) || registered.contains(stray.path), "prune-scope",
                  "recreating one checkout dropped another missing worktree's record")
            try await H.finish(b, manual.id)
        } else {
            check(false, "recreate-manual", "no turn started in a checkout removed by hand")
        }

        // 9 · Ignored files are work too: a `.env` and a nested clone with a
        // commit nowhere else keep the tree; only its .build goes.
        let ignoring = try await helper("ignored files helper")
        try "SECRET=1\n".write(to: ignoring.root.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        let clone = ignoring.root.appendingPathComponent(".worktrees/clone", isDirectory: true)
        try H.git(root, ["clone", "-q", root.path, clone.path])
        try "clone work\n".write(to: clone.appendingPathComponent("clone.txt"), atomically: true, encoding: .utf8)
        try H.git(clone, ["add", "clone.txt"])
        try H.git(clone, ["commit", "-qm", "test: commit only the clone has"])
        let cloneTip = try H.git(clone, ["rev-parse", "HEAD"])
        try expect(b.supervisor.requestClose(agentID: ignoring.id), "the ignored-files helper was not closed")
        await waitFor("ignored", "a closed helper holding ignored files never said its checkout was kept") {
            notice(ignoring.id).contains("ignored files")
        }
        check(fm.fileExists(atPath: ignoring.root.appendingPathComponent(".env").path), "ignored", "its ignored .env is gone")
        check((try? H.git(clone, ["rev-parse", "HEAD"])) == cloneTip, "ignored", "the nested clone's own commit is gone")
        check(!build(ignoring.root), "ignored", "its .build was kept")

        // 10 · A process working in the folder (a terminal, dev server, build)
        // keeps the tree and its .build.
        let worked = try await helper("worked in helper")
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sleep")
        shell.arguments = ["120"]
        shell.currentDirectoryURL = worked.root
        try shell.run()
        defer { shell.terminate() }
        try expect(b.supervisor.requestClose(agentID: worked.id), "the worked-in helper was not closed")
        await waitFor("process", "a closed helper with a process in its folder never said its checkout was kept") {
            notice(worked.id).contains("is working in it")
        }
        check(fm.fileExists(atPath: worked.root.path) && build(worked.root), "process", "the folder or its .build went from under a running process")
        shell.terminate()

        // 11 · A message sent while a sweep is removing the helper's checkout
        // waits for that removal, then runs in a recreated, valid checkout. The
        // pause sits just before `git worktree remove`, after the process scan
        // and the status check, so only the claim protects the turn.
        let raced = try await helper("raced helper")
        let claimed = DispatchSemaphore(value: 0)
        let racedPath = WorktreeManager.resolved(raced.root)
        WorktreeManager.beforeRemoveForQA = { path in
            guard WorktreeManager.resolved(path) == racedPath else { return }
            claimed.signal()
            Thread.sleep(forTimeInterval: 1.5)
        }
        let sweeping = Task { await sweep(closedAge: AgentSupervisor.helperCheckoutSweepAge, settledAge: 0) }
        let reached = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global().async { done.resume(returning: claimed.wait(timeout: .now() + 20) == .success) }
        }
        check(reached, "race", "the sweep never reached the helper")
        let racedSent = try await message(raced.id, "HOLD during the sweep")
        let racedCwd = await capturedCwd(raced.id)
        await sweeping.value
        WorktreeManager.beforeRemoveForQA = nil
        check(!racedSent.isError && racedCwd.map(WorktreeManager.resolved) == WorktreeManager.resolved(raced.root),
              "race", "the turn did not start in the helper's checkout: \(racedCwd?.path ?? "none")")
        check((try? H.git(raced.root, ["rev-parse", "--abbrev-ref", "HEAD"])) == raced.branch,
              "race", "the turn's folder is not a git checkout on its branch after the sweep")
        if racedCwd != nil { try await H.finish(b, raced.id) }

        // 12 · No removal runs on main: not a permanent delete's, not a
        // low-disk delegation's from a caller that answers at once.
        let deleted = try await helper("deleted helper")
        let gitOnMain = WorktreeManager.mainThreadGitRunsForQA
        b.supervisor.archive(deleted.id)
        b.supervisor.freeDiskBytes = { _ in 12 * gb }
        let syncSpawn = b.supervisor.handleSpawnRequest(SpawnRequest(role: nil, prompt: "low disk", isolated: true), from: b.f.agentId)
        b.supervisor.freeDiskBytes = { _ in 64 * gb }
        check(syncSpawn == nil, "main-thread", "a low-disk synchronous delegation was not refused")
        check(WorktreeManager.mainThreadGitRunsForQA == gitOnMain, "main-thread",
              "git ran on the main thread \(WorktreeManager.mainThreadGitRunsForQA - gitOnMain) times")
        await waitFor("main-thread", "a permanently deleted helper's checkout was not returned off main") {
            !fm.fileExists(atPath: deleted.root.path)
        }

        // 13 · The branch is gone and nothing recorded where it was: the
        // checkout comes back at the starting commit, and the record says so.
        let fallback = try await helper("fallback helper")
        try fm.removeItem(at: fallback.root)
        try H.git(root, ["worktree", "prune"])
        try H.git(root, ["update-ref", "-d", "refs/heads/\(fallback.branch)"])
        _ = try await message(fallback.id, "HOLD after branch loss")
        let fallbackCwd = await capturedCwd(fallback.id)
        check(fallbackCwd.map(WorktreeManager.resolved) == WorktreeManager.resolved(fallback.root), "recreate-fallback", "no turn ran in the recreated checkout")
        check(notice(fallback.id).contains("starting commit"), "recreate-fallback", "the record does not say it came back at its starting commit: \(notice(fallback.id))")
        if fallbackCwd != nil { try await H.finish(b, fallback.id) }

        // 14 · Recreating fails: the turn fails plainly and nothing launches.
        let stranded = try await helper("stranded helper")
        try fm.removeItem(at: stranded.root)
        try H.git(root, ["worktree", "prune"])
        try H.git(root, ["update-ref", "-d", "refs/heads/\(stranded.branch)"])
        let container = stranded.root.deletingLastPathComponent()
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: container.path)
        let failedBefore = b.supervisor.records[stranded.id]?.failedAt
        _ = try await message(stranded.id, "HOLD with no checkout")
        await waitFor("recreate-failure", "the turn did not fail when its checkout could not be recreated") {
            b.supervisor.records[stranded.id]?.failedAt != failedBefore && !b.supervisor.isRunning(stranded.id)
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: container.path)
        let strandedSid = AgentSupervisor.claudeRunnerConfig(for: b.supervisor.records[stranded.id]!).sessionId
        check(!fm.fileExists(atPath: b.binDir.appendingPathComponent("capture-\(strandedSid).json").path),
              "recreate-failure", "a CLI launched for a helper whose checkout could not be recreated")
        let strandedText = (b.supervisor.transcriptDocument(for: stranded.id)?.entries ?? [])
            .map { AgentTranscriptCopyController.plainText(for: $0.blocks) }.joined(separator: "\n")
        check(strandedText.contains("could not recreate it, so nothing ran"),
              "recreate-failure", "the turn's failure does not say the checkout could not be recreated")

        // 15 · Ignored output that comes back by itself does not keep a tree:
        // the GhosttyKit symlink nearly every checkout holds, .swiftpm and
        // .DS_Store. Checkout and branch go; the link's target stays.
        let linked = try await helper("symlinked helper")
        let linkTarget = b.binDir.appendingPathComponent("GhosttyKit.xcframework", isDirectory: true)
        try fm.createDirectory(at: linkTarget, withIntermediateDirectories: true)
        try fm.createDirectory(at: linked.root.appendingPathComponent("ThirdParty"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: linked.root.appendingPathComponent("ThirdParty/GhosttyKit.xcframework"), withDestinationURL: linkTarget)
        try fm.createDirectory(at: linked.root.appendingPathComponent(".swiftpm/xcode"), withIntermediateDirectories: true)
        try Data(count: 16).write(to: linked.root.appendingPathComponent(".swiftpm/xcode/package.xcworkspace"))
        try Data(count: 16).write(to: linked.root.appendingPathComponent(".DS_Store"))
        try expect(b.supervisor.requestClose(agentID: linked.id), "the symlinked helper was not closed")
        await waitFor("rebuildable", "a closed helper holding only a symlink, .swiftpm and .DS_Store never had its checkout returned") {
            notice(linked.id).contains("removed this helper's checkout")
        }
        check(!fm.fileExists(atPath: linked.root.path), "rebuildable", "its checkout is still on disk: \(notice(linked.id))")
        check(branchTip(linked.branch) == nil, "rebuildable", "its branch with no commits of its own was kept")
        check(fm.fileExists(atPath: linkTarget.path), "rebuildable", "removing the checkout removed the symlink's target")

        try expect(failures.isEmpty, failures.joined(separator: "; "))
        print("PASS helper checkout reclaim: a closed clean helper loses checkout and branch; one with commits loses the checkout and keeps the branch; a dirty one keeps its tree, loses .build and says so; a live agent's launch checkout is untouched; a low-space delegation sweeps first, then refuses plainly or goes ahead; a settled helper is swept past the age; a message recreates a returned checkout from its branch or recorded commit and runs the turn there, as it does for one removed by hand, without dropping another worktree's record; ignored files and a process in the folder keep a tree; a message mid-sweep waits and runs in a valid checkout; no removal runs on main; a starting-commit fallback is said; a failed recreate fails the turn plainly; a symlink, .swiftpm and .DS_Store do not keep a tree")
    }
}
