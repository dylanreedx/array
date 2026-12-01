import AppKit
import ContinuumRevivedCore
import Foundation

/// A queued message owns its images. Each section drives the PRODUCTION path:
/// the real composer (paste import, ⌥↩ queue, chip removal, draft store), the
/// supervisor's queue and drain, and a store reload; the witness is the bytes
/// the runner's received prompt carries and the ownership state on disk.
@MainActor
func runQueuedAttachmentChecks() async throws {
    struct Failure: Error, CustomStringConvertible { let description: String }
    func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        guard condition else { throw Failure(description: message()) }
    }
    func require2<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw Failure(description: message) }
        return value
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
        private var steerAttempts = 0
        var threadId = ""
        private let gate = DispatchSemaphore(value: 0)
        var runs: Int { lock.withLock { started } }
        var steers: Int { lock.withLock { steerAttempts } }
        private var seen: [(text: String, images: [Data])] = []
        var received: [(text: String, images: [Data])] { lock.withLock { seen } }
        var blocks = true
        var rejectsSteer = false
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
        func steer(_ prompt: AgentPrompt, id: UUID) throws {
            lock.withLock { steerAttempts += 1 }
            if rejectsSteer { throw NSError(domain: "QA", code: 1) }
        }
        func interrupt() throws { lock.withLock { stopped = true }; gate.signal() }
        func stop() { lock.withLock { stopped = true }; gate.signal() }
        func observeSpawnRequests(_ handler: @escaping @Sendable (SpawnRequest) -> Void) {}
        func observeRuntimeObservations(_ handler: @escaping @Sendable (AgentRuntimeObservation) -> Void) {}
        func observeSteerDispositions(_ handler: @escaping @Sendable (UUID, AgentSteerDisposition) -> Void) {}
    }

    /// Lets a check age the 60-second grace the composer's cleanup uses.
    final class OffsetClock: ContinuumRevivedCore.Clock, @unchecked Sendable {
        private let lock = NSLock()
        private var offset: TimeInterval = 0
        func now() -> Date { Date().addingTimeInterval(lock.withLock { offset }) }
        func advance(_ seconds: TimeInterval) { lock.withLock { offset += seconds } }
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
        var drafts: AgentComposerDraftStore
        var clock: OffsetClock
        var warnings: Warnings
        var id: AgentID
    }
    func makeRig(_ name: String, id: AgentID? = nil, blocks: Bool = true,
                 duringRepair: (() async -> Void)? = nil) throws -> Rig {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        let store = AgentStore(applicationSupportDirectory: dir.appendingPathComponent("agents"))
        let id = id ?? AgentID(rawValue: UUID())
        if ((try? store.load(id: id)) ?? nil) == nil {
            try store.upsert(.init(id: id, displayName: "Agent", harness: .pi, model: model, thinking: "medium",
                cwd: root.path, createdAt: Date(), lastActivityAt: Date()))
        }
        let clock = OffsetClock()
        let attachments = AgentComposerAttachmentStore(applicationSupportDirectory: dir.appendingPathComponent("attach"), clock: clock)
        // Wired as the app wires it: the draft store confirms sends against the
        // attachment store, which is what a stray send journal would trip over.
        let drafts = AgentComposerDraftStore(applicationSupportDirectory: dir.appendingPathComponent("drafts"), debounceInterval: 0,
            attachmentStore: attachments)
        let provider = Provider()
        provider.blocks = blocks
        provider.threadId = AgentSupervisor.threadId(for: id)
        let warnings = Warnings()
        let supervisor = AgentSupervisor(store: store, makeRunner: { _ in provider }, warn: { warnings.add($0) },
            nameTitlerCommand: { _ in nil }, attachmentStore: attachments, submissionRecoveryStore: drafts)
        supervisor.qaAfterRestoreQueueSnapshot = duringRepair
        _ = supervisor.restore()
        return Rig(supervisor: supervisor, provider: provider, attachments: attachments, drafts: drafts,
                   clock: clock, warnings: warnings, id: id)
    }
    func makeComposer(_ rig: Rig) async throws -> AgentComposerView {
        let composer = AgentComposerView(frame: NSRect(x: 0, y: 0, width: 600, height: 200))
        composer.bindAttachmentStore(rig.attachments, agentID: rig.id)
        // Sink first, as the tile does: a later sink bind would cancel the restore.
        composer.bindActionSink(rig.supervisor, agentID: rig.id,
            snapshot: try require2(rig.supervisor.turnSnapshot(for: rig.id), "turn snapshot"))
        composer.bindDraftStore(rig.drafts, agentID: rig.id)
        await composer.qaAwaitDraftRestore()
        return composer
    }
    /// One ⌥↩ in the real composer.
    func composerQueue(_ rig: Rig, _ composer: AgentComposerView) async throws {
        try await awaitBusy(rig)
        composer.updateTurnSnapshot(try require2(rig.supervisor.turnSnapshot(for: rig.id), "snapshot"))
        composer.composerRequestedSend(composer.textView, modifier: .queue)
        try await waitFor("one press queued the message and cleared the composer; warnings \(rig.warnings.all)") {
            !rig.supervisor.queuedMessages(for: rig.id).isEmpty && composer.qaImageAttachmentCount == 0
        }
        await composer.qaAwaitAcceptedDraftClear()
    }
    func state(_ rig: Rig, _ image: AgentPromptImageAttachment) async -> AgentComposerAttachmentOwnership.State? {
        (try? await rig.attachments.manifest(for: image.metadata.id))?.ownership.state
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
    func awaitBusy(_ rig: Rig) async throws {
        try await waitFor("the turn accepts queued and held input") {
            let snapshot = rig.supervisor.turnSnapshot(for: rig.id)
            return snapshot?.executionState == .working && snapshot?.capabilities.canQueue == true
                && snapshot?.capabilities.canSteer == true
        }
    }
    func queue(_ rig: Rig, _ prompt: AgentPrompt) async throws {
        try await awaitBusy(rig)
        let result = await rig.supervisor.accept(.queue(prompt), for: rig.id)
        try require(result == .accepted, "message queues, got \(result)")
    }
    let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + (0..<64).map { UInt8($0) })
    let png2 = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + (0..<64).map { UInt8(200 - $0) })

    // MARK: 1. Real composer: paste, ⌥↩ queue, remove ANOTHER chip a minute later, drain.
    do {
        let rig = try makeRig("s1")
        try await startBusyTurn(rig)
        let composer = try await makeComposer(rig)
        try await composer.qaImportImageForChecks(png, name: "Screenshot A")
        try await composerQueue(rig, composer)
        try require(!(await rig.drafts.hasSubmissionRecovery(for: rig.id)),
            "queueing must leave no send-confirmation journal behind")
        // A minute passes; the person pastes another image and removes it.
        rig.clock.advance(120)
        let scratch = try await composer.qaImportImageForChecks(png2, name: "Scratch")
        let queuedImage = try require2(rig.supervisor.queuedMessages(for: rig.id).first?.imageAttachments.first, "queued image")
        // Age the scratch chip too, so the removal's own sweep reaps it.
        rig.clock.advance(120)
        composer.qaRemoveImageAttachment(at: 0)
        try await waitFor("the composer's sweep ran") {
            ((try? await rig.attachments.manifest(for: scratch)) ?? nil) == nil
        }
        let ownership = try await rig.attachments.manifest(for: queuedImage.attachmentID)?.ownership.state
        try require(ownership == .queued, "the queued image is still queue-owned after the sweep, was \(String(describing: ownership))")
        rig.provider.release()
        try await waitFor("queued image-only message reached the runner") { rig.provider.runs == 2 }
        let got = rig.provider.received[1]
        try require(got.images == [png], "the drained prompt carries the image bytes (got \(got.images.count) image(s))")
    }

    // MARK: 2. Queue, then a FRESH draft, then relaunch: the fresh draft survives; the image still arrives.
    do {
        let rig = try makeRig("s2")
        try await startBusyTurn(rig)
        let composer = try await makeComposer(rig)
        try await composer.qaImportImageForChecks(png, name: "Screenshot B")
        try await composerQueue(rig, composer)
        composer.qaTypeForChecks("fresh draft")
        try await waitFor("the fresh draft is saved") { await rig.drafts.load(for: rig.id)?.text == "fresh draft" }
        try await rig.drafts.flushReportingFailure(agentID: rig.id)
        // The old process goes away with the message still queued and the queue held.
        _ = await rig.supervisor.accept(.stop, for: rig.id)
        try await waitFor("the old turn ended") { rig.supervisor.turnSnapshot(for: rig.id)?.executionState != .working }
        let reloaded = try makeRig("s2", id: rig.id, blocks: false)
        let relaunched = try await makeComposer(reloaded)
        try require(relaunched.qaDraftText == "fresh draft",
            "the fresh draft survives the relaunch, got \"\(relaunched.qaDraftText)\"")
        try require(!(await reloaded.drafts.hasSubmissionRecovery(for: rig.id)), "no stale send journal after relaunch")
        // The next attachment Send must be able to take its lease.
        try await waitFor("the reloaded supervisor hydrated the queue") { !reloaded.supervisor.queuedMessages(for: rig.id).isEmpty }
        reloaded.clock.advance(120)
        try await relaunched.qaImportImageForChecks(png2, name: "Another")
        relaunched.qaRemoveImageAttachment(at: 0)
        try await waitFor("the relaunched sweep ran") { relaunched.qaImageAttachmentCount == 0 }
        reloaded.supervisor.resumeQueue(for: rig.id)
        try await waitFor("queued image drained after a relaunch") {
            reloaded.provider.received.contains { $0.images == [png] }
        }
    }

    // MARK: 3. Image-only message whose image is gone: stays queued, never sent empty, retryable.
    do {
        let rig = try makeRig("s3")
        let image = try await importImage(rig, bytes: png, name: "Vanished shot")
        try await startBusyTurn(rig)
        try await queue(rig, AgentPrompt(text: "", imageAttachments: [image]))
        try fm.removeItem(at: image.fileURL)
        rig.provider.release()
        try await waitFor("the failed message is back in the queue, marked") {
            rig.supervisor.queuedMessages(for: rig.id).first?.deliveryFailure != nil
        }
        try await waitFor("the queue holds instead of spinning") { rig.supervisor.isQueuePaused(for: rig.id) }
        try require(rig.provider.runs == 1, "nothing was sent for a message whose only image is gone (runs \(rig.provider.runs))")
        try require(rig.supervisor.queuedMessages(for: rig.id).count == 1, "the message is still queued")
        try Data(png).write(to: image.fileURL)   // the file comes back; Resume retries
        rig.supervisor.resumeQueue(for: rig.id)
        try await waitFor("Retry delivered it") { rig.provider.received.contains { $0.images == [png] } }
    }

    // MARK: 4. Upgrade: a queue written with images still draft-owned is claimed at launch.
    do {
        let dir = root.appendingPathComponent("s4", isDirectory: true)
        let id = AgentID(rawValue: UUID())
        let oldAttachments = AgentComposerAttachmentStore(applicationSupportDirectory: dir.appendingPathComponent("attach"))
        let oldDrafts = AgentComposerDraftStore(applicationSupportDirectory: dir.appendingPathComponent("drafts"), debounceInterval: 0)
        let validation = try AgentComposerImageValidation(validatedContentType: "image/png", byteCount: UInt64(png.count))
        let stored = try await oldAttachments.importValidatedPastedImage(png, displayName: "Old queued", validation: validation, forDraftOf: id)
        _ = await oldDrafts.enqueueMessage(text: "queued by the old build",
            imageAttachments: [stored.draftAttachment], for: id)
        try require(stored.manifest.ownership.state == .draft, "fixture starts draft-owned like the old build")
        let rig = try makeRig("s4", id: id, blocks: false)
        try await waitFor("launch hydration claims the queued image") {
            (try? await rig.attachments.manifest(for: stored.manifest.id))?.ownership.state == .queued
        }
        rig.clock.advance(120)
        let reaped = try await rig.attachments.cleanupUnreferencedDraftAttachments(retaining: [], graceInterval: 60, ownedBy: id)
        try require(reaped.isEmpty, "cleanup leaves the claimed image alone")
    }

    // MARK: 5. A rejected image steer keeps its image owned; Edit and Cancel each define the next owner.
    for verb in ["edit", "cancel"] {
        let rig = try makeRig("s5-\(verb)")
        rig.provider.rejectsSteer = true
        let image = try await importImage(rig, bytes: png, name: "Steer \(verb)")
        try await startBusyTurn(rig)
        try await awaitBusy(rig)
        let result = await rig.supervisor.accept(.steer(AgentPrompt(text: "steer me", imageAttachments: [image])), for: rig.id)
        try require(result == .accepted, "steer accepted, got \(result)")
        // Send now hands a held steer over without waiting for a tool boundary.
        let steerID = try require2(rig.supervisor.queuedMessages(for: rig.id).first?.id, "the steer is held")
        _ = await rig.supervisor.sendQueuedItemNow(steerID, for: rig.id)
        try await waitFor("the provider rejected the steer") { rig.provider.steers >= 1 }
        try await waitFor("the rejected steer is back in the queue") {
            await rig.drafts.queuedMessages(for: rig.id).first?.steerInFlight == false
                && !rig.supervisor.queuedMessages(for: rig.id).isEmpty
        }
        let held = try require2(rig.supervisor.queuedMessages(for: rig.id).first, "held steer")
        let afterReject = await state(rig, image)
        try require(afterReject == .queued, "a rejected steer's image is still queue-owned, was \(String(describing: afterReject))")
        if verb == "edit" {
            _ = await rig.supervisor.takeQueuedItemForEditing(held.id, for: rig.id)
        } else {
            rig.supervisor.cancelQueuedMessage(held.id, for: rig.id)
        }
        try await waitFor("\(verb) returns the image to draft rules") { await state(rig, image) == .draft }
    }
    // MARK: 6. A message queued while launch repair is between its queue read and its writes.
    do {
        final class Gate: @unchecked Sendable {
            private let lock = NSLock()
            private var reached = false, open = false
            var isReached: Bool { lock.withLock { reached } }
            var isOpen: Bool { lock.withLock { open } }
            func arrive() { lock.withLock { reached = true } }
            func release() { lock.withLock { open = true } }
        }
        let gate = Gate()
        // Launch repair only runs for an agent that already has a queue on disk.
        let id = AgentID(rawValue: UUID())
        let seeded = AgentComposerDraftStore(
            applicationSupportDirectory: root.appendingPathComponent("s6/drafts"), debounceInterval: 0)
        _ = await seeded.enqueueMessage(text: "held from the last launch", for: id)
        let rig = try makeRig("s6", id: id, duringRepair: {
            gate.arrive()
            while !gate.isOpen { await Task.yield() }
        })
        try await waitFor("launch repair read the queue") { gate.isReached }
        try await startBusyTurn(rig)
        let image = try await importImage(rig, bytes: png, name: "Raced")
        try await queue(rig, AgentPrompt(text: "", imageAttachments: [image]))
        gate.release()
        try await waitFor("launch repair finished") { rig.supervisor.qaQueueHydrated(rig.id) }
        let raced = await state(rig, image)
        try require(raced == .queued, "repair must not undo a claim made during it, state \(String(describing: raced))")
        try require(rig.supervisor.queuedMessages(for: rig.id).contains { !$0.imageAttachments.isEmpty },
            "the queue still shows the raced message")
    }
    print("QueuedAttachment: through the real composer, an image-only queued message survives chip removal a minute later, leaves no send journal so a fresh draft survives a relaunch, and arrives byte-for-byte; a message whose only image is gone stays queued, is never sent empty, and Retry delivers it; an old draft-owned queued image is claimed at launch; a rejected image steer stays owned until Edit or Cancel returns it to the draft")
}
