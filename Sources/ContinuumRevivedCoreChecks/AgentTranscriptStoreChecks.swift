import ContinuumRevivedAgentContent
import ContinuumRevivedCore
import Foundation

func runTranscriptSnapshotEncodingWorkChecks() async throws {
    struct Failure: Error, CustomStringConvertible { let description: String }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("array-transcript-encoding-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AgentTranscriptStore(root: root)
    let agents = (0..<12).map { _ in AgentID(rawValue: UUID()) }
    let date = Date(timeIntervalSince1970: 1_800_000_000.250)
    func entry(_ number: Int) -> AgentEntry {
        let block = AgentBlock(id: AgentNodeID(rawValue: "block-\(number)")!, kind: .paragraph,
            payload: .paragraph([.text(String(repeating: "Stored transcript paragraph. ", count: 8))]))
        return AgentEntry(id: AgentNodeID(rawValue: "entry-\(number)")!, role: .assistant,
            provenance: .localNotice(reason: "snapshot-work"), lifecycle: .finished, blocks: [block],
            createdAt: date, finishedAt: date.addingTimeInterval(1.625),
            turnTiming: .init(startedAt: date, completedAt: date.addingTimeInterval(2.125)))
    }
    let baseline = AgentDocument(version: 80, entries: (0..<80).map(entry))
    var generations: [UUID] = []
    for agent in agents {
        let generation = try await store.saveSnapshot(agentID: agent,
            sessionID: AgentTranscriptStore.canonicalSessionID(for: agent), document: baseline)
        generations.append(generation)
    }
    let initialPasses = await store.snapshotEncodingPassesForQA
    var next = baseline
    var busyMS: [Double] = []
    for round in 0..<3 {
        next.version += 1
        next.entries.append(entry(80 + round))
        let started = DispatchTime.now().uptimeNanoseconds
        for (index, agent) in agents.enumerated() {
            let session = AgentTranscriptStore.canonicalSessionID(for: agent)
            generations[index] = try await store.saveGuardedSnapshot(agentID: agent, sessionID: session,
                document: next, expectedVersion: next.version - 1, expectedGeneration: generations[index])
        }
        busyMS.append(Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
    }
    let busyPasses = await store.snapshotEncodingPassesForQA - initialPasses
    let expected = try JSONCodec.makeDecoder().decode(AgentDocument.self, from: JSONCodec.makeEncoder().encode(next))
    let idlePassesBefore = await store.snapshotEncodingPassesForQA
    var idleMS: [Double] = []
    for _ in 0..<3 {
        let started = DispatchTime.now().uptimeNanoseconds
        for (index, agent) in agents.enumerated() {
            let restored = try await store.loadReleased(agentID: agent, sessionID: AgentTranscriptStore.canonicalSessionID(for: agent),
                expectedVersion: next.version, expectedGeneration: generations[index])
            guard restored == expected else { throw Failure(description: "guarded snapshot changed the normalized transcript") }
        }
        idleMS.append(Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
    }
    let idlePasses = await store.snapshotEncodingPassesForQA - idlePassesBefore

    let first = agents[0]
    let session = AgentTranscriptStore.canonicalSessionID(for: first)
    var overwritten = next
    overwritten.entries[0].blocks[0].payload = .paragraph([.text("Unrelated replacement")])
    do {
        _ = try await store.saveGuardedSnapshot(agentID: first, sessionID: session, document: overwritten,
            expectedVersion: next.version, expectedGeneration: generations[0])
        throw Failure(description: "the guarded write replaced a previously saved finished row")
    } catch AgentTranscriptStoreError.unownedArchive {}
    let surviving = try await store.loadReleased(agentID: first, sessionID: session,
        expectedVersion: next.version, expectedGeneration: generations[0])
    guard surviving == expected else { throw Failure(description: "a refused write changed the durable snapshot") }

    print(String(format: "transcript-snapshot-encoding-work: 12 agents, 36 saves / %d encoding passes, %.3f ms median per busy round, idle reads / %d encodings, %.3f ms median per idle round",
                 busyPasses, busyMS.sorted()[1], idlePasses, idleMS.sorted()[1]))
    guard busyPasses == 36 && idlePasses == 0 else {
        throw Failure(description: "each guarded save must encode once, while idle reads must not encode")
    }
}

func runAgentTranscriptStoreChecks() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("array-transcript-store-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let agentID = AgentID(rawValue: UUID(uuidString: "A2000000-0000-4000-8000-000000000001")!)
    let sessionID = "provider/session with unsafe path separators"
    let store = AgentTranscriptStore(root: root, compactionMutationCount: 3)
    try await store.saveSnapshot(agentID: agentID, sessionID: sessionID, document: AgentDocument())

    let entryID = AgentNodeID(rawValue: "entry.persisted")!
    let blockID = AgentNodeID(rawValue: "block.persisted")!
    _ = try await store.append(
        .beginEntry(id: entryID, role: .assistant, provenance: .localNotice(reason: "store-check")),
        agentID: agentID,
        sessionID: sessionID
    )
    _ = try await store.append(
        .upsertStructured(entryID: entryID, block: AgentBlock(
            id: blockID,
            kind: .paragraph,
            payload: .paragraph([.text("durable transcript")])
        )),
        agentID: agentID,
        sessionID: sessionID
    )
    _ = try await store.append(.finishEntry(id: entryID), agentID: agentID, sessionID: sessionID)

    let restored = try await store.load(agentID: agentID, sessionID: sessionID)
    expect(restored?.entries.count == 1 && restored?.entries.first?.id == entryID,
           "transcript store must restore a compacted semantic entry")
    if case .paragraph([.text("durable transcript")])? = restored?.entries.first?.blocks.first?.payload {
        // Exact portable body recovered.
    } else {
        expect(false, "transcript store lost the semantic body during journal compaction")
    }

    let unexpectedSessionPath = root.appendingPathComponent(agentID.rawValue.uuidString)
        .appendingPathComponent(sessionID)
    expect(!FileManager.default.fileExists(atPath: unexpectedSessionPath.path),
           "provider session IDs must not be used as filesystem paths")

    try await store.remove(agentID: agentID, sessionID: sessionID)
    let removed = try await store.load(agentID: agentID, sessionID: sessionID)
    expect(removed == nil,
           "transcript removal must remove snapshot and journal")
    print("Agent transcript store checks passed: atomic snapshot, journal replay/compaction, safe session path, and removal")

    try await runAgentTranscriptKeyMigrationChecks()
}

/// C3 — the transcript key is the AGENT's, and existing history moves to it.
///
/// The writer used to be the TILE's thread id (`"managed-<tileId>"`) and the only
/// reader asked for the literal `"thread-main"`, so nothing ever loaded. Worse,
/// revealing an existing agent mints a fresh tile id, so each reveal orphaned the
/// previous directory. Fixing the reader to match the writer would not have been
/// enough: the key itself was unstable.
///
/// Every assertion below drives the production store. Migration MOVES history; it
/// never wipes, and it is idempotent.
func runAgentTranscriptKeyMigrationChecks() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("array-transcript-migrate-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AgentTranscriptStore(root: root, compactionMutationCount: 3)

    // `savedAt` is stamped EXPLICITLY rather than left to wall-clock ordering.
    // The store re-snapshots on journal compaction with `Date()`, so a seed's
    // final timestamp depended on whether compaction happened to fire — which
    // made "newest wins" a race against the check's own I/O speed. A witness for
    // an ordering rule must not itself depend on ordering luck.
    func seed(
        _ agentID: AgentID, sessionID: String, text: String, savedAt: Date
    ) async throws {
        let entryID = AgentNodeID(rawValue: "entry.\(text)")!
        try await store.saveSnapshot(agentID: agentID, sessionID: sessionID, document: AgentDocument())
        _ = try await store.append(
            .beginEntry(id: entryID, role: .assistant, provenance: .localNotice(reason: "migration-check")),
            agentID: agentID, sessionID: sessionID)
        _ = try await store.append(
            .upsertStructured(entryID: entryID, block: AgentBlock(
                id: AgentNodeID(rawValue: "block.\(text)")!,
                kind: .paragraph,
                payload: .paragraph([.text(text)])
            )), agentID: agentID, sessionID: sessionID)
        let settled = try await store.append(
            .finishEntry(id: entryID), agentID: agentID, sessionID: sessionID)
        try await store.saveSnapshot(
            agentID: agentID, sessionID: sessionID, document: settled, at: savedAt)
    }

    func bodyText(_ document: AgentDocument?) -> String? {
        guard case let .paragraph(spans)? = document?.entries.first?.blocks.first?.payload,
              case let .text(value)? = spans.first else { return nil }
        return value
    }

    // 1. One legacy per-tile directory is ADOPTED, with its journal replayed.
    let solo = AgentID(rawValue: UUID(uuidString: "A3000000-0000-4000-8000-000000000001")!)
    let soloLegacy = "managed-\(UUID().uuidString)"
    let epoch = Date(timeIntervalSince1970: 1_700_000_000)
    try await seed(solo, sessionID: soloLegacy, text: "solo history", savedAt: epoch)
    let canonical = AgentTranscriptStore.canonicalSessionID(for: solo)
    let beforeMigration = try await store.load(agentID: solo, sessionID: canonical)
    expect(beforeMigration == nil,
           "C3 precondition: nothing is stored under the canonical key before migrating")

    // 2. Two legacy directories: the NEWEST conversation wins, the other is
    //    quarantined rather than deleted. A transcript is the user's own record.
    let duplicated = AgentID(rawValue: UUID(uuidString: "A3000000-0000-4000-8000-000000000002")!)
    try await seed(
        duplicated, sessionID: "managed-\(UUID().uuidString)", text: "older reveal",
        savedAt: epoch)
    try await seed(
        duplicated, sessionID: "managed-\(UUID().uuidString)", text: "newest reveal",
        savedAt: epoch.addingTimeInterval(3600))

    let report = try await store.migrateLegacySessionDirectories()

    expect(report.adopted.contains(solo) && report.adopted.contains(duplicated),
           "C3: both legacy agents must be adopted under the canonical key")
    let adoptedSolo = try await store.load(agentID: solo, sessionID: canonical)
    expect(bodyText(adoptedSolo) == "solo history",
           "C3: an adopted transcript must load under the canonical key with its body intact")
    let adoptedDuplicated = try await store.load(
        agentID: duplicated,
        sessionID: AgentTranscriptStore.canonicalSessionID(for: duplicated))
    expect(bodyText(adoptedDuplicated) == "newest reveal",
           "C3: the newest legacy transcript wins when a reveal orphaned earlier ones, got \(String(describing: bodyText(adoptedDuplicated)))")
    expect(report.quarantined[duplicated] == 1,
           "C3: a losing legacy transcript is quarantined, never deleted")

    let quarantined = (try? FileManager.default.contentsOfDirectory(
        atPath: root.appendingPathComponent(duplicated.rawValue.uuidString).path)) ?? []
    expect(quarantined.contains { $0.hasPrefix("quarantine-") },
           "C3: the quarantined directory must still exist on disk")

    // 3. Idempotent: a second run moves nothing and loses nothing.
    let second = try await store.migrateLegacySessionDirectories()
    expect(second.adopted.isEmpty,
           "C3: migration must be idempotent — a second run adopts nothing")
    expect(second.alreadyCanonical.contains(solo),
           "C3: a migrated agent reports as already canonical on the second run")
    let afterSecondRun = try await store.load(agentID: solo, sessionID: canonical)
    expect(bodyText(afterSecondRun) == "solo history",
           "C3: a second migration run must not disturb an adopted transcript")

    print("Agent transcript key migration checks passed: adoption with journal replay, newest-wins with quarantine, and idempotence")
}
