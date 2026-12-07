import Foundation
import ContinuumRevivedCore

private struct LedgerWriteCostFailure: Error, CustomStringConvertible { let description: String }
private func writeCostExpect(_ condition: Bool, _ message: String) throws {
    if !condition { throw LedgerWriteCostFailure(description: message) }
}

/// Live-usage profile, 2026-11-11 (.plans/110-native-refresh-inventory/MORNING.md):
/// every agent turn start and finish rewrote the whole phone-task ledger on the
/// main thread — encode, write, decode to verify — and the ledger in Dylan's app
/// was 4.5 MB (2,821 tasks, 6,945 runs). A turn event changes one run.
///
/// The witness seeds a ledger of that size, drives turn events through the
/// public API production calls, and asserts the base file is not rewritten while
/// every change still survives a reopen, including a torn journal tail.
func runCompanionTaskLedgerWriteCostChecks() throws -> String {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("array-task-ledger-cost-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appendingPathComponent("companion-tasks", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let base = directory.appendingPathComponent("ledger.json")
    try seededLedger(tasks: 2_800, runsPerTask: 2).write(to: base)
    let seededBytes = try Data(contentsOf: base).count

    let ledger = try CompanionTaskLedger(applicationSupportDirectory: root)
    let before = try Data(contentsOf: base)
    let agents = (0..<10).map { _ in UUID() }
    var changes = 0
    let started = Date()
    for (index, agent) in agents.enumerated() {
        let run = try ledger.begin(agentID: agent)
        try ledger.observe(.turnStarted(threadId: "t", turnId: "turn-\(index)"), run: run)
        try ledger.observe(.turnCompleted(threadId: "t", turnId: "turn-\(index)", outcome: .completed, errorMessage: nil), run: run)
        changes += 3
    }
    let perChange = Date().timeIntervalSince(started) * 1_000 / Double(changes)
    let after = try Data(contentsOf: base)
    try writeCostExpect(after == before,
        "\(changes) turn changes rewrote the \(seededBytes / 1024) KB ledger (\(String(format: "%.1f", perChange)) ms per change) — a turn event must commit only what it changed")

    // Durability: a reopen sees exactly what the live ledger publishes.
    let live = try ledger.snapshot()
    let reopened = try CompanionTaskLedger(applicationSupportDirectory: root).snapshot()
    try writeCostExpect(reopened == live, "a reopened ledger lost journaled turn changes")
    try writeCostExpect(live.tasks.contains { task in task.members.contains { $0.agentID == agents[9] && $0.state == .succeeded } },
        "the last journaled completion is missing from the published batch")

    // A torn tail (a crash mid-append) is a change that never committed.
    let second = try CompanionTaskLedger(applicationSupportDirectory: root)
    let survivor = try second.begin(agentID: UUID())
    try second.observe(.turnStarted(threadId: "t", turnId: "survivor"), run: survivor)
    // Settled, because a reopen rightly turns a still-running run into unknown.
    try second.observe(.turnCompleted(threadId: "t", turnId: "survivor", outcome: .completed, errorMessage: nil), run: survivor)
    let expected = try second.snapshot()
    let journal = directory.appendingPathComponent("ledger.journal")
    let handle = try FileHandle(forWritingTo: journal)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("{\"revision\":99999999,\"publisherID\":\"".utf8))
    try handle.close()
    let afterTear = try CompanionTaskLedger(applicationSupportDirectory: root).snapshot()
    try writeCostExpect(afterTear == expected, "a torn journal tail changed the restored ledger")

    return String(format: "CompanionTaskLedgerWriteCostChecks passed: %d turn changes on a %d KB ledger left the base file untouched (%.2f ms per change); reopen and torn-tail restore match the live batch",
                  changes, seededBytes / 1024, perChange)
}

/// Live sample, 2026-11-18: a quarter of Dylan's main thread was the phone
/// publish's `reconcileQueued`, run for every agent with queued work on every
/// publish. It re-wrote each queued run's state with the value it already held,
/// which un-shares the run table: a copy and a full comparison of all 27,956
/// runs per agent per publish. Unchanged queued work must cost nothing that
/// grows with the ledger, and a real change must still commit.
func runCompanionTaskLedgerReconcileCostChecks() throws -> String {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("array-task-ledger-reconcile-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appendingPathComponent("companion-tasks", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try seededLedger(tasks: 14_000, runsPerTask: 2).write(to: directory.appendingPathComponent("ledger.json"))
    let ledger = try CompanionTaskLedger(applicationSupportDirectory: root)
    let queued = try (0..<10).map { _ -> (UUID, [UUID]) in
        let agent = UUID(), items = [UUID(), UUID()]
        for item in items { _ = try ledger.reserveQueued(agentID: agent, itemID: item) }
        return (agent, items)
    }
    let revision = ledger.revision
    // One publish: every agent with queued work, as `companionTaskSnapshot` does.
    var publishes: [Double] = []
    for _ in 0..<5 {
        let started = DispatchTime.now().uptimeNanoseconds
        for (agent, items) in queued { try ledger.reconcileQueued(agentID: agent, itemIDs: items) }
        publishes.append(Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
    }
    let median = publishes.sorted()[publishes.count / 2]
    try writeCostExpect(ledger.revision == revision, "reconciling unchanged queued work committed a change")
    try writeCostExpect(median < 2,
        String(format: "reconciling 10 agents' unchanged queued work took %.1f ms per publish on a 28,000-run ledger (limit 2 ms): each call copied and compared the whole run table", median))
    // A real change still lands: an item the ledger has never seen.
    let fresh = UUID()
    try ledger.reconcileQueued(agentID: queued[0].0, itemIDs: queued[0].1 + [fresh])
    try writeCostExpect(ledger.revision == revision + 1, "a newly queued item did not commit")
    try writeCostExpect(try ledger.snapshot().tasks.contains { $0.members.contains { $0.runID == fresh && $0.state == .queued } },
        "a newly queued item is missing from the published batch")
    return String(format: "CompanionTaskLedgerReconcileCostChecks passed: 10 agents' unchanged queued work reconciled in %.2f ms per publish on a 28,000-run ledger with no commit; a new item still commits", median)
}

func runCompanionTaskSnapshotWorkChecks() throws -> String {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("array-task-snapshot-work-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appendingPathComponent("companion-tasks", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try seededLedger(tasks: 2_800, runsPerTask: 2).write(to: directory.appendingPathComponent("ledger.json"))
    let clock = FakeClock(start: Date())
    let ledger = try CompanionTaskLedger(applicationSupportDirectory: root, clock: { clock.now() })

    let agents = (0..<12).map { _ in UUID() }
    let runs = try agents.enumerated().map { index, id in
        let run = try ledger.begin(agentID: id)
        try ledger.observe(.turnStarted(threadId: "t", turnId: "turn-\(index)"), run: run)
        return run
    }
    func reads(_ expected: CompanionTaskSnapshotBatch, phase: String) throws -> (builds: Int, medianMS: Double) {
        let initialBuilds = ledger.snapshotBuildsForQA
        var measurements: [Double] = []
        for _ in 0..<9 {
            let started = DispatchTime.now().uptimeNanoseconds
            let batch = try ledger.snapshot()
            measurements.append(Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
            try writeCostExpect(batch == expected, "\(phase) read changed the published task facts")
        }
        return (ledger.snapshotBuildsForQA - initialBuilds, measurements.sorted()[measurements.count / 2])
    }
    let busy = try ledger.snapshot()
    try writeCostExpect(Set(busy.tasks.flatMap(\.members).map(\.agentID)) == Set(agents)
        && busy.tasks.flatMap(\.members).allSatisfy { $0.state == .running }, "twelve fixture agents must publish as running")
    let busyWork = try reads(busy, phase: "running")
    for (index, run) in runs.enumerated() {
        try ledger.observe(.turnCompleted(threadId: "t", turnId: "turn-\(index)", outcome: .completed, errorMessage: nil), run: run)
    }
    let idle = try ledger.snapshot()
    try writeCostExpect(idle.tasks.count == agents.count && idle.revision > busy.revision
        && idle.tasks.flatMap(\.members).allSatisfy { $0.state == .succeeded }, "real completions must replace the cached running facts")
    let idleWork = try reads(idle, phase: "idle")

    clock.advance(by: CompanionTaskLedger.quietTaskWindow)
    let expired = try ledger.snapshot()
    try writeCostExpect(expired.tasks.isEmpty && expired.revision == idle.revision,
        "the quiet window must expire published history without a ledger write")
    clock.advance(by: -1)
    try writeCostExpect(try ledger.snapshot() == idle, "a backward clock adjustment must restore newly eligible history")
    let recovered = try ledger.snapshot(revisionFloor: idle.revision + 10)
    try writeCostExpect(recovered.revision == idle.revision + 11 && recovered.tasks.count == agents.count
        && recovered.tasks.allSatisfy { !$0.membershipComplete },
        "a server revision floor must rebuild restored facts")
    var inBatch: Result<(CompanionTaskRunHandle, CompanionTaskSnapshotBatch), Error>?
    try ledger.batch {
        inBatch = Result {
            let newRun = try ledger.begin(agentID: agents[0])
            return (newRun, try ledger.snapshot())
        }
    }
    guard let inBatch else { throw LedgerWriteCostFailure(description: "batch body did not run") }
    let (newRun, uncommitted) = try inBatch.get()
    let committed = try ledger.snapshot()
    try writeCostExpect(uncommitted.revision == recovered.revision
        && uncommitted.tasks.contains { $0.rootRunID == newRun.runID }
        && committed.revision > uncommitted.revision && committed.tasks == uncommitted.tasks,
        "a read inside a batch must see the new run before the revision changes")

    let summary = String(format: "companion-task-snapshot-work: 12 agents, 9 reruns per phase, running %d builds / %.3f ms median, idle %d builds / %.3f ms median",
                         busyWork.builds, busyWork.medianMS, idleWork.builds, idleWork.medianMS)
    print(summary)
    try writeCostExpect(busyWork.builds == 0 && idleWork.builds == 0, "unchanged publications must reuse the built snapshot")
    return "Companion task snapshot work passed, including completion, expiry, clock rollback, revision-floor recovery and batch reads"
}

/// A settled history in the ledger's own on-disk shape (UUID-keyed dictionaries
/// encode as alternating key/value arrays).
private func seededLedger(tasks: Int, runsPerTask: Int) throws -> Data {
    var taskEntries: [Any] = []
    var runEntries: [Any] = []
    var current: [Any] = []
    let touched = Date().timeIntervalSince1970 - 2 * 24 * 3600
    for index in 0..<tasks {
        let task = UUID(), agent = UUID()
        var root: UUID?
        for runIndex in 0..<runsPerTask {
            let run = UUID()
            if root == nil { root = run }
            runEntries.append(run.uuidString)
            runEntries.append([
                "task": task.uuidString,
                "member": ["agentID": agent.uuidString, "runID": run.uuidString, "state": "succeeded"],
                "providerTurn": "\(agent.uuidString.lowercased())#\(runIndex)-t1",
                "pendingRequests": [String: String](),
                "observed": false, "queued": false, "appliedToParent": false,
            ] as [String: Any])
            if runIndex == runsPerTask - 1 { current.append(agent.uuidString); current.append(run.uuidString) }
        }
        taskEntries.append(task.uuidString)
        taskEntries.append([
            "root": root!.uuidString, "complete": true, "createdRevision": index,
            "admissions": [String](), "unknownBackground": [String](), "unknownProviderRuns": [String](),
            "touchedAt": touched,
        ] as [String: Any])
    }
    let file: [String: Any] = [
        "version": 1, "publisherID": UUID().uuidString, "revision": tasks * 3,
        "tasks": taskEntries, "runs": runEntries, "current": current, "observations": [String: String](),
    ]
    return try JSONSerialization.data(withJSONObject: file, options: [.prettyPrinted])
}
