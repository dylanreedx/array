import AppKit
import ContinuumRevivedCore
import Foundation

/// A queued message's images used to be draft-owned, so the composer's draft
/// cleanup (any attachment removal, 60s after import) deleted them while the
/// message still waited, and the drain then dropped the whole message. Each
/// section drives the PRODUCTION supervisor: composer-shaped `accept(.queue)`,
/// the composer's own cleanup call, a store reload, and the queue drain; the
/// witness is the bytes the runner's received prompt carries.
@MainActor
func runQueuedAttachmentChecks() async throws {
    struct Failure: Error, CustomStringConvertible { let description: String }
    func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        guard condition else { throw Failure(description: message()) }
    }
    func waitFor(_ message: @autoclosure () -> String, timeout: TimeInterval = 15, _ condition: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure(description: message())
    }

    final class Provider: AgentSteeringRunning, @unchecked Sendable {
        private let lock = NSLock()
        private var started = 0
        private var stopped = false
        var threadId = ""
        private let gate = DispatchSemaphore(value: 0)
        var runs: Int { lock.withLock { started } }
        private var seen: [(text: String, images: [Data])] = []
        var received: [(text: String, images: [Data])] { lock.withLock { seen } }
        var blocks = true
        func release() { gate.signal() }
        var acceptsSteerNow: Bool { true }
        var hasBackgroundWork: Bool { false }
        func run(prompt: AgentPrompt, onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) throws {
            let images = prompt.imageAttachments.compactMap { try? Data(contentsOf: $0.fileURL) }
            let n = lock.withLock { started += 1; seen.append((prompt.text, images)); return started }
            onEvent(.turnStarted(threadId: threadId, turnId: "turn-\(n)"))
            if blocks && n == 1 { gate.wait() }
            let wasStopped = lock.withLock { stopped }
            onEvent(.turnCompleted(threadId: threadId, turnId: "turn-\(n)",
                outcome: wasStopped ? .interrupted : .completed, errorMessage: nil))
        }
        func steer(_ prompt: AgentPrompt, id: UUID) throws {}
        func interrupt() throws { lock.withLock { stopped = true }; gate.signal() }
        func stop() { lock.withLock { stopped = true }; gate.signal() }
        func observeSpawnRequests(_ handler: @escaping @Sendable (SpawnRequest) -> Void) {}
        func observeRuntimeObservations(_ handler: @escaping @Sendable (AgentRuntimeObservation) -> Void) {}
        func observeSteerDispositions(_ handler: @escaping @Sendable (UUID, AgentSteerDisposition) -> Void) {}
    }

    final class Warnings: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ line: String) { lock.withLock { lines.append(line) } }
        var all: [String] { lock.withLock { lines } }
    }

    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("queued-attachment-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let model = AgentCatalogQAFixture.pi[0]
    let previous = AgentModelCatalog.shared.snapshot(for: .pi)
    defer { AgentModelCatalog.shared.resetForQA(snapshot: previous) }
    AgentModelCatalog.shared.resetForQA(snapshot: .init(harness: .pi, readiness: .ready,
        models: [model], displayNames: [:], refreshedAt: Date()))

    struct Rig {
        var supervisor: AgentSupervisor
        var provider: Provider
        var attachments: AgentComposerAttachmentStore
        var warnings: Warnings
        var id: AgentID
    }
    func makeRig(_ name: String, id: AgentID? = nil, blocks: Bool = true) throws -> Rig {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        let store = AgentStore(applicationSupportDirectory: dir.appendingPathComponent("agents"))
        let id = id ?? AgentID(rawValue: UUID())
        if (try? store.load(id: id)) ?? nil == nil {
            try store.upsert(.init(id: id, displayName: "Agent", harness: .pi, model: model, thinking: "medium",
                cwd: root.path, createdAt: Date(), lastActivityAt: Date()))
        }
        let drafts = AgentComposerDraftStore(applicationSupportDirectory: dir.appendingPathComponent("drafts"), debounceInterval: 0)
        let attachments = AgentComposerAttachmentStore(applicationSupportDirectory: dir.appendingPathComponent("attach"))
        let provider = Provider()
        provider.blocks = blocks
        provider.threadId = AgentSupervisor.threadId(for: id)
        let warnings = Warnings()
        let supervisor = AgentSupervisor(store: store, makeRunner: { _ in provider }, warn: { warnings.add($0) },
            nameTitlerCommand: { _ in nil }, attachmentStore: attachments, submissionRecoveryStore: drafts)
        _ = supervisor.restore()
        return Rig(supervisor: supervisor, provider: provider, attachments: attachments, warnings: warnings, id: id)
    }
    func importImage(_ rig: Rig, bytes: Data, name: String) async throws -> AgentPromptImageAttachment {
        let validation = try AgentComposerImageValidation(validatedContentType: "image/png", byteCount: UInt64(bytes.count))
        return try await rig.attachments.importValidatedPastedImage(
            bytes, displayName: name, validation: validation, forDraftOf: rig.id).promptAttachment
    }
    func startBusyTurn(_ rig: Rig) async throws {
        try require(await rig.supervisor.accept(.sendPrompt(.init("first turn")), for: rig.id) == .accepted, "first turn starts")
        try await waitFor("first turn running") { rig.provider.runs == 1 }
    }
    func queue(_ rig: Rig, _ prompt: AgentPrompt) async throws {
        var result = await rig.supervisor.accept(.queue(prompt), for: rig.id)
        for _ in 0..<150 where result != .accepted {
            try await Task.sleep(for: .milliseconds(20))
            result = await rig.supervisor.accept(.queue(prompt), for: rig.id)
        }
        try require(result == .accepted, "message queues, got \(result)")
    }
    /// What AgentComposerView.removeAttachment runs, after the 60s grace elapsed.
    func composerCleanup(_ rig: Rig) async throws {
        _ = try await rig.attachments.cleanupUnreferencedDraftAttachments(retaining: [], graceInterval: 0)
    }
    let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + (0..<64).map { UInt8($0) })
    let png2 = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + (0..<64).map { UInt8(200 - $0) })

    // MARK: 1. Image-only message; the composer's draft cleanup runs; it drains.
    do {
        let rig = try makeRig("s1")
        let image = try await importImage(rig, bytes: png, name: "Screenshot A")
        try await startBusyTurn(rig)
        try await queue(rig, AgentPrompt(text: "", imageAttachments: [image]))
        // The person pastes and removes another image: the composer sweeps drafts.
        let other = try await importImage(rig, bytes: png2, name: "Scratch")
        _ = other
        try await composerCleanup(rig)
        rig.provider.release()
        try await waitFor("queued image-only message reached the runner") { rig.provider.runs == 2 }
        let got = rig.provider.received[1]
        try require(got.images == [png], "the drained prompt carries the image bytes (got \(got.images.count) image(s))")
        try require(!rig.warnings.all.contains { $0.contains("lost") }, "nothing reported lost: \(rig.warnings.all)")
    }

    // MARK: 2. Queue, restart (every store reloaded), cleanup, drain.
    do {
        let rig = try makeRig("s2")
        let image = try await importImage(rig, bytes: png, name: "Screenshot B")
        try await startBusyTurn(rig)
        try await queue(rig, AgentPrompt(text: "see attached", imageAttachments: [image]))
        rig.provider.stop() // the old process goes away with the message still queued
        try await Task.sleep(for: .milliseconds(300))
        let reloaded = try makeRig("s2", id: rig.id, blocks: false)
        try await composerCleanup(reloaded)
        try await waitFor("the reloaded supervisor hydrated the queue") { !reloaded.supervisor.queuedMessages(for: rig.id).isEmpty }
        reloaded.supervisor.resumeQueue(for: rig.id)
        try await waitFor("queued message drained after a restart; warnings \(reloaded.warnings.all)", timeout: 15) {
            reloaded.provider.received.contains { $0.text == "see attached" }
        }
        let got = reloaded.provider.received.first { $0.text == "see attached" }!
        try require(got.text == "see attached", "text survives the restart, got \(got.text)")
        try require(got.images == [png], "the image survives restart + cleanup (got \(got.images.count) image(s))")
    }

    // MARK: 3. A file that is truly gone never drops the message.
    do {
        let rig = try makeRig("s3")
        let image = try await importImage(rig, bytes: png, name: "Vanished shot")
        try await startBusyTurn(rig)
        try await queue(rig, AgentPrompt(text: "text must still arrive", imageAttachments: [image]))
        try fm.removeItem(at: image.fileURL)
        rig.provider.release()
        try await waitFor("message with a vanished image still reached the runner") { rig.provider.runs == 2 }
        try require(rig.provider.received[1].text == "text must still arrive", "text delivered")
        try require(rig.warnings.all.contains { $0.contains("lost 1 image") }, "the loss is reported: \(rig.warnings.all)")
    }

    // MARK: 4. Removing the queued message releases its images to draft rules.
    do {
        let rig = try makeRig("s4")
        let image = try await importImage(rig, bytes: png, name: "Removed")
        try await startBusyTurn(rig)
        try await queue(rig, AgentPrompt(text: "", imageAttachments: [image]))
        let state1 = try await rig.attachments.manifest(for: image.metadata.id)?.ownership.state
        try require(state1 == .queued, "a queued message owns its image, state \(String(describing: state1))")
        let itemID = try require2(rig.supervisor.queuedMessages(for: rig.id).first?.id, "one queued item")
        rig.supervisor.cancelQueuedMessage(itemID, for: rig.id)
        try await waitFor("removal returns the image to draft rules") {
            (try? await rig.attachments.manifest(for: image.metadata.id))?.ownership.state == .draft
        }
    }
    print("QueuedAttachment: an image-only queued message survives the composer's draft cleanup and a full store reload and reaches the runner byte-for-byte; a vanished image never drops the message and is reported; removing the message releases its images")

    func require2<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw Failure(description: message) }
        return value
    }
}
