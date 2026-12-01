import ContinuumRevivedAgentContent
import CryptoKit
import Darwin
import Foundation

public enum AgentComposerAttachmentStoreError: Error, Equatable, CustomStringConvertible {
    // Associated strings are bounded identifiers/reasons only; never absolute
    // URLs or filesystem paths cross this UI-facing error boundary.
    case nonFileURL(String)
    case unreadableSource(String)
    case unsafeRelativePath(String)
    case ownershipMismatch(id: AgentImageAttachmentID, expected: AgentID, actual: AgentID?)
    case manifestIdentityMismatch(expected: AgentImageAttachmentID, actual: AgentImageAttachmentID)
    case draftMetadataMismatch(id: AgentImageAttachmentID)
    case missingAttachment(AgentImageAttachmentID)
    case unreadableManagedFile(id: AgentImageAttachmentID, path: String)
    case cleanupDeletionFailed([String])
    case importRollbackFailed(manifestError: String, objectPath: String, rollbackError: String)
    case transferRollbackFailed(transferError: String, rollbackFailures: [String], journalPath: String)
    case transferRecoveryFailed(journalPath: String, failures: [String])
    case imageInputNotValidated(String)
    case atomicWriteFailed(String)
    case storageReadFailed(String)

    /// Keep diagnostics bounded and opaque even when a future caller constructs
    /// one of the associated-string cases with an accidental local path.
    public var description: String {
        switch self {
        case .nonFileURL: return "attachment source is not a local file"
        case .unreadableSource: return "attachment source is unavailable"
        case .unsafeRelativePath: return "managed attachment path is invalid"
        case .ownershipMismatch: return "managed attachment ownership mismatch"
        case .manifestIdentityMismatch: return "managed attachment manifest identity mismatch"
        case .draftMetadataMismatch: return "managed attachment metadata mismatch"
        case .missingAttachment: return "managed attachment is missing"
        case .unreadableManagedFile: return "managed attachment file is unavailable"
        case .cleanupDeletionFailed: return "managed attachment cleanup failed"
        case .importRollbackFailed: return "managed attachment import rollback failed"
        case .transferRollbackFailed: return "managed attachment transfer rollback failed"
        case .transferRecoveryFailed: return "managed attachment recovery failed"
        case .imageInputNotValidated: return "attachment image validation failed"
        case .atomicWriteFailed: return "managed attachment write failed"
        case .storageReadFailed: return "managed attachment storage read failed"
        }
    }
}

/// Platform-neutral proof supplied by the AppKit/import boundary after it has
/// decoded or otherwise validated that the bytes are an image. Core intentionally
/// does not import AppKit/ImageIO; it only requires callers to cross this typed
/// seam before managed storage accepts image bytes.
public struct AgentComposerImageValidation: Equatable, Sendable {
    public var contentType: String
    public var pixelWidth: UInt?
    public var pixelHeight: UInt?
    public var byteCount: UInt64?

    public init(
        validatedContentType contentType: String,
        pixelWidth: UInt? = nil,
        pixelHeight: UInt? = nil,
        byteCount: UInt64? = nil
    ) throws {
        let normalized = contentType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized.hasPrefix("image/"), normalized.count > "image/".count else {
            throw AgentComposerAttachmentStoreError.imageInputNotValidated("caller validation must identify an image/* content type")
        }
        if let pixelWidth, pixelWidth == 0 {
            throw AgentComposerAttachmentStoreError.imageInputNotValidated("validated pixel width must be positive when present")
        }
        if let pixelHeight, pixelHeight == 0 {
            throw AgentComposerAttachmentStoreError.imageInputNotValidated("validated pixel height must be positive when present")
        }
        self.contentType = normalized
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.byteCount = byteCount
    }
}

public struct AgentComposerAttachmentStoreLayout: Sendable {
    public let applicationSupportDirectory: URL

    public init(applicationSupportDirectory: URL) {
        self.applicationSupportDirectory = applicationSupportDirectory
    }

    public var attachmentsDirectory: URL {
        applicationSupportDirectory.appendingPathComponent("agent-composer-attachments", isDirectory: true)
    }

    public var objectsDirectory: URL {
        attachmentsDirectory.appendingPathComponent("objects", isDirectory: true)
    }

    public var manifestsDirectory: URL {
        attachmentsDirectory.appendingPathComponent("manifests", isDirectory: true)
    }

    public var ownershipTransactionsDirectory: URL {
        attachmentsDirectory.appendingPathComponent("ownership-transactions", isDirectory: true)
    }

    public var importCleanupDirectory: URL {
        attachmentsDirectory.appendingPathComponent("import-cleanup", isDirectory: true)
    }

    public func objectRelativePath(for id: AgentImageAttachmentID) -> String {
        "objects/\(Self.storageKey(for: id)).bin"
    }

    public func manifestFile(for id: AgentImageAttachmentID) -> URL {
        manifestsDirectory.appendingPathComponent("\(Self.storageKey(for: id)).json", isDirectory: false)
    }

    fileprivate static func storageKey(for id: AgentImageAttachmentID) -> String {
        let digest = SHA256.hash(data: Data(id.rawValue.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

public struct AgentComposerAttachmentOwnership: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        case draft
        /// Owned by a queued follow-up. Draft cleanup never touches it: the
        /// composer's reference set cannot know what the queue still holds.
        case queued
        case sent
    }

    public var state: State
    public var agentID: AgentID
    public var updatedAt: Date
    public var sentAt: Date?

    public init(state: State, agentID: AgentID, updatedAt: Date, sentAt: Date? = nil) {
        self.state = state
        self.agentID = agentID
        self.updatedAt = updatedAt
        self.sentAt = sentAt
    }

    public static func draft(agentID: AgentID, at date: Date) -> Self {
        Self(state: .draft, agentID: agentID, updatedAt: date, sentAt: nil)
    }

    public static func queued(agentID: AgentID, at date: Date) -> Self {
        Self(state: .queued, agentID: agentID, updatedAt: date, sentAt: nil)
    }

    public static func sent(agentID: AgentID, at date: Date) -> Self {
        Self(state: .sent, agentID: agentID, updatedAt: date, sentAt: date)
    }
}

public struct AgentComposerAttachmentManifest: Codable, Equatable, Sendable {
    public var id: AgentImageAttachmentID
    public var metadata: AgentImageAttachmentMetadata
    /// Relative to `AgentComposerAttachmentStoreLayout.attachmentsDirectory`.
    /// This is a store-internal path, not a source/original path.
    public var relativePath: String
    public var ownership: AgentComposerAttachmentOwnership
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: AgentImageAttachmentID,
        metadata: AgentImageAttachmentMetadata,
        relativePath: String,
        ownership: AgentComposerAttachmentOwnership,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.metadata = metadata
        self.relativePath = relativePath
        self.ownership = ownership
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var draftAttachment: AgentComposerDraftImageAttachment {
        AgentComposerDraftImageAttachment(metadata: metadata)
    }
}

public struct AgentComposerStoredAttachment: Equatable, Sendable {
    public var manifest: AgentComposerAttachmentManifest
    public var fileURL: URL

    public init(manifest: AgentComposerAttachmentManifest, fileURL: URL) {
        precondition(fileURL.isFileURL, "AgentComposerStoredAttachment requires a local file URL")
        self.manifest = manifest
        self.fileURL = fileURL
    }

    public var draftAttachment: AgentComposerDraftImageAttachment { manifest.draftAttachment }

    public var promptAttachment: AgentPromptImageAttachment {
        AgentPromptImageAttachment(metadata: manifest.metadata, fileURL: fileURL)
    }
}

public struct AgentComposerImportCleanupJournal: Codable, Sendable {
    public var attachmentID: AgentImageAttachmentID
    public var objectRelativePath: String
    public var createdAt: Date

    public init(attachmentID: AgentImageAttachmentID, objectRelativePath: String, createdAt: Date) {
        self.attachmentID = attachmentID
        self.objectRelativePath = objectRelativePath
        self.createdAt = createdAt
    }
}

private struct AgentComposerOwnershipTransferJournal: Codable, Sendable {
    enum State: String, Codable, Sendable {
        case pending
        case committed
    }

    var id: UUID
    var state: State
    var originals: [AgentComposerAttachmentManifest]
    var sent: [AgentComposerAttachmentManifest]
    var updatedAt: Date
}

/// Array-managed host-local storage for composer image originals. It imports
/// caller-validated image bytes/files into Application Support, persists only
/// opaque ids plus path-free metadata in drafts/transcripts, and resolves ids
/// back to local file capabilities for provider adapters on this host.
public actor AgentComposerAttachmentStore {
    public let layout: AgentComposerAttachmentStoreLayout

    private let reader = AtomicWriter(backupsDirectory: nil, retainedBackups: 0)
    private let clock: any Clock
    private let warn: @Sendable (String) -> Void
    private let writeManifest: @Sendable (AgentComposerAttachmentManifest, URL) throws -> Void
    private let writeImportCleanupJournal: @Sendable (AgentComposerImportCleanupJournal, URL) throws -> Void
    private let removeItem: @Sendable (URL) throws -> Void
    private var unpublishedBrowserImages: [AgentImageAttachmentID: AgentID] = [:]
    /// Images claimed for the queue by this process. A claim lands before its
    /// queue row is written, so launch repair must never undo one of these.
    private var claimedThisSession: Set<AgentImageAttachmentID> = []

    public init(
        applicationSupportDirectory: URL? = nil,
        clock: any Clock = SystemClock(),
        warn: @escaping @Sendable (String) -> Void = { fputs($0 + "\n", stderr) },
        manifestWriter: (@Sendable (AgentComposerAttachmentManifest, URL) throws -> Void)? = nil,
        importCleanupJournalWriter: (@Sendable (AgentComposerImportCleanupJournal, URL) throws -> Void)? = nil,
        removeItem: (@Sendable (URL) throws -> Void)? = nil
    ) {
        let root = applicationSupportDirectory
            ?? AgentStore.resolveApplicationSupportDirectory(smokeTest: false)
            ?? RegistryStore.defaultApplicationSupportDirectory()
        self.layout = AgentComposerAttachmentStoreLayout(applicationSupportDirectory: root)
        self.clock = clock
        self.warn = warn
        self.writeManifest = manifestWriter ?? Self.defaultPersistManifest
        self.writeImportCleanupJournal = importCleanupJournalWriter ?? { journal, url in
            try AtomicWriter(backupsDirectory: nil, retainedBackups: 0).write(journal, to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        self.removeItem = removeItem ?? { try FileManager.default.removeItem(at: $0) }
    }

    public func importValidatedPastedImage(
        _ data: Data,
        displayName: String? = nil,
        validation: AgentComposerImageValidation,
        forDraftOf agentID: AgentID
    ) throws -> AgentComposerStoredAttachment {
        try recoverPendingImportCleanups()
        return try importManagedBytes(
            data,
            displayName: displayName,
            validation: validation,
            forDraftOf: agentID
        )
    }

    public func importValidatedLocalImageFile(
        _ sourceURL: URL,
        displayName: String? = nil,
        validation: AgentComposerImageValidation,
        forDraftOf agentID: AgentID
    ) throws -> AgentComposerStoredAttachment {
        try recoverPendingImportCleanups()
        guard sourceURL.isFileURL else {
            throw AgentComposerAttachmentStoreError.nonFileURL("source is not a local file")
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
        guard (attributes[.type] as? FileAttributeType) == .typeRegular else {
            throw AgentComposerAttachmentStoreError.unreadableSource("source is unavailable")
        }
        guard FileManager.default.isReadableFile(atPath: sourceURL.path) else {
            throw AgentComposerAttachmentStoreError.unreadableSource("source is unavailable")
        }
        let data = try Data(contentsOf: sourceURL)
        return try importManagedBytes(
            data,
            displayName: displayName ?? sourceURL.lastPathComponent,
            validation: validation,
            forDraftOf: agentID
        )
    }

    public func storedAttachment(for id: AgentImageAttachmentID) throws -> AgentComposerStoredAttachment? {
        guard let manifest = try loadManifest(for: id) else { return nil }
        let url = try fileURL(for: manifest)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return AgentComposerStoredAttachment(manifest: manifest, fileURL: url)
    }

    /// Stage a screenshot until the caller has rechecked control and published it.
    public func stageBrowserScreenshot(_ data: Data, for agentID: AgentID) throws -> AgentComposerStoredAttachment {
        let validation = try AgentComposerImageValidation(validatedContentType: "image/png", byteCount: UInt64(data.count))
        let stored = try importValidatedPastedImage(data, displayName: "Browser screenshot", validation: validation, forDraftOf: agentID)
        let id = stored.manifest.id
        unpublishedBrowserImages[id] = agentID
        do {
            try transferDraftAttachmentsToSent(for: agentID, attachmentIDs: [id])
            guard let sent = try storedAttachment(for: id) else { throw AgentComposerAttachmentStoreError.missingAttachment(id) }
            return sent
        } catch {
            try discardBrowserScreenshot(id, for: agentID)
            throw error
        }
    }

    public func commitBrowserScreenshot(_ id: AgentImageAttachmentID, for agentID: AgentID) {
        if unpublishedBrowserImages[id] == agentID { unpublishedBrowserImages[id] = nil }
    }

    public func discardBrowserScreenshot(_ id: AgentImageAttachmentID, for agentID: AgentID) throws {
        guard unpublishedBrowserImages[id] == agentID else { return }
        guard let manifest = try loadManifest(for: id), manifest.ownership.agentID == agentID else {
            throw AgentComposerAttachmentStoreError.missingAttachment(id)
        }
        let object = try fileURL(for: manifest)
        if FileManager.default.fileExists(atPath: object.path) { try removeItem(object) }
        try removeItem(layout.manifestFile(for: id))
        unpublishedBrowserImages[id] = nil
    }

    public func fileURL(for id: AgentImageAttachmentID) throws -> URL? {
        guard let manifest = try loadManifest(for: id) else { return nil }
        let url = try fileURL(for: manifest)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    /// All-or-nothing transport preparation for the expected agent. Every draft
    /// reference is validated before any prompt is returned: manifest storage key
    /// and decoded ids must match, path-free draft metadata must match the
    /// manifest, ownership must still be draft-owned by `agentID`, the managed
    /// object must remain canonically under the attachment root (including
    /// symlink resolution), and the object must be a readable regular file.
    public func preparePromptAttachments(
        for agentID: AgentID,
        draftAttachments: [AgentComposerDraftImageAttachment]
    ) throws -> [AgentPromptImageAttachment] {
        try preparedDraftManifests(for: agentID, draftAttachments: draftAttachments)
            .map { AgentComposerStoredAttachment(manifest: $0.manifest, fileURL: $0.fileURL).promptAttachment }
    }

    /// A message entering the queue takes ownership of its attachments. From
    /// here draft cleanup cannot delete them; they leave this state only when
    /// the message is delivered (`markQueuedAttachmentsDelivered`) or the
    /// person removes it (`releaseQueuedAttachments`).
    public func claimDraftAttachmentsForQueue(
        for agentID: AgentID,
        draftAttachments: [AgentComposerDraftImageAttachment]
    ) throws {
        try recoverPendingOwnershipTransfers()
        let prepared = try preparedDraftManifests(for: agentID, draftAttachments: draftAttachments, allowing: [.draft, .queued, .sent])
        try transferPreparedDraftManifestsToSent(
            prepared.map(\.manifest).filter { $0.ownership.state == .draft },
            sentAt: clock.now(), to: .queued)
        claimedThisSession.formUnion(draftAttachments.map(\.attachmentID))
    }

    /// Queue-drain preparation. Accepts every state a queued message's image
    /// can legitimately be in (claimed, still-draft from before the claim
    /// existed, or already handed over and being retried).
    public func prepareQueuedPromptAttachments(
        for agentID: AgentID,
        draftAttachments: [AgentComposerDraftImageAttachment]
    ) throws -> [AgentPromptImageAttachment] {
        try preparedDraftManifests(for: agentID, draftAttachments: draftAttachments, allowing: [.draft, .queued, .sent])
            .map { AgentComposerStoredAttachment(manifest: $0.manifest, fileURL: $0.fileURL).promptAttachment }
    }

    /// The queued message reached the runner: its images become sent, like any
    /// other delivered prompt's, and are kept for the transcript.
    public func markQueuedAttachmentsDelivered(
        for agentID: AgentID,
        draftAttachments: [AgentComposerDraftImageAttachment]
    ) throws {
        try recoverPendingOwnershipTransfers()
        let prepared = try preparedDraftManifests(for: agentID, draftAttachments: draftAttachments, allowing: [.draft, .queued, .sent])
        try transferPreparedDraftManifestsToSent(
            prepared.map(\.manifest).filter { $0.ownership.state == .queued }, sentAt: clock.now())
    }

    /// The person removed the message (or pulled it back to edit): its images
    /// go back to draft rules. Missing ones are skipped; nothing throws for a
    /// file that is already gone.
    public func releaseQueuedAttachments(
        for agentID: AgentID,
        draftAttachments: [AgentComposerDraftImageAttachment]
    ) throws {
        try recoverPendingOwnershipTransfers()
        var held: [AgentComposerAttachmentManifest] = []
        for attachment in draftAttachments {
            if let manifest = try loadManifest(for: attachment.attachmentID),
               manifest.ownership.state == .queued, manifest.ownership.agentID == agentID { held.append(manifest) }
        }
        try transferPreparedDraftManifestsToSent(held, sentAt: clock.now(), to: .draft)
    }

    /// Launch-time repair. A crash between claiming images and writing the
    /// queue, or a queue the person removed while the app was away, can leave
    /// queued manifests nothing refers to. They go back to draft rules.
    public func reconcileQueuedAttachments(
        for agentID: AgentID,
        referenced: Set<AgentImageAttachmentID>
    ) throws {
        try recoverPendingOwnershipTransfers()
        guard FileManager.default.fileExists(atPath: layout.manifestsDirectory.path) else { return }
        var stranded: [AgentComposerAttachmentManifest] = []
        for url in try FileManager.default.contentsOfDirectory(
            at: layout.manifestsDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        where url.pathExtension == "json" {
            guard let manifest: AgentComposerAttachmentManifest = try? reader.read(at: url),
                  manifest.ownership.state == .queued, manifest.ownership.agentID == agentID,
                  !referenced.contains(manifest.id), !claimedThisSession.contains(manifest.id) else { continue }
            stranded.append(manifest)
        }
        try transferPreparedDraftManifestsToSent(stranded, sentAt: clock.now(), to: .draft)
    }

    public func manifest(for id: AgentImageAttachmentID) throws -> AgentComposerAttachmentManifest? {
        try loadManifest(for: id)
    }

    public func transferDraftAttachmentsToSent(
        for agentID: AgentID,
        draftAttachments: [AgentComposerDraftImageAttachment],
        sentAt explicitSentAt: Date? = nil
    ) throws {
        try recoverPendingOwnershipTransfers()
        let prepared = try preparedDraftManifests(for: agentID, draftAttachments: draftAttachments)
        try transferPreparedDraftManifestsToSent(prepared.map(\.manifest), sentAt: explicitSentAt ?? clock.now())
    }

    public func transferDraftAttachmentsToSent(
        for agentID: AgentID,
        attachmentIDs: [AgentImageAttachmentID],
        sentAt explicitSentAt: Date? = nil
    ) throws {
        try recoverPendingOwnershipTransfers()
        let manifests = try attachmentIDs.map { id -> AgentComposerAttachmentManifest in
            guard let manifest = try loadManifest(for: id) else {
                throw AgentComposerAttachmentStoreError.missingAttachment(id)
            }
            guard manifest.ownership.state == .draft, manifest.ownership.agentID == agentID else {
                throw AgentComposerAttachmentStoreError.ownershipMismatch(
                    id: id,
                    expected: agentID,
                    actual: manifest.ownership.agentID
                )
            }
            _ = try validatedManagedFileURL(for: manifest)
            return manifest
        }
        try transferPreparedDraftManifestsToSent(manifests, sentAt: explicitSentAt ?? clock.now())
    }

    /// Conservative cleanup seam. Callers supply the current draft references;
    /// only stale draft-owned attachments outside that set are removed. Sent
    /// attachments are never removed here because transcripts may still refer to
    /// their path-free metadata. Any object/manifest deletion failure is surfaced
    /// as a thrown error instead of being reported as a successful cleanup.
    @discardableResult
    public func cleanupUnreferencedDraftAttachments(
        retaining referencedIDs: Set<AgentImageAttachmentID>,
        graceInterval: TimeInterval,
        ownedBy owner: AgentID? = nil,
        includingQueued: Bool = false
    ) throws -> [AgentImageAttachmentID] {
        guard FileManager.default.fileExists(atPath: layout.manifestsDirectory.path) else { return [] }
        let cutoff = clock.now().addingTimeInterval(-max(0, graceInterval))
        let manifestURLs = try FileManager.default.contentsOfDirectory(
            at: layout.manifestsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        var removed: [AgentImageAttachmentID] = []
        var deletionFailures: [String] = []
        for manifestURL in manifestURLs where manifestURL.pathExtension == "json" {
            do {
                let manifest: AgentComposerAttachmentManifest = try reader.read(at: manifestURL)
                guard manifest.id == manifest.metadata.id else {
                    throw AgentComposerAttachmentStoreError.manifestIdentityMismatch(
                        expected: manifest.id,
                        actual: manifest.metadata.id
                    )
                }
                guard manifest.ownership.state == .draft || (includingQueued && manifest.ownership.state == .queued) else { continue }
                // A composer knows only its own agent's chips; another agent's
                // unsent draft images are not its to reap.
                if let owner, manifest.ownership.agentID != owner { continue }
                guard !referencedIDs.contains(manifest.id) else { continue }
                guard manifest.updatedAt <= cutoff else { continue }
                let objectURL = try fileURL(for: manifest)
                var objectDeleted = true
                if FileManager.default.fileExists(atPath: objectURL.path) {
                    do { try removeItem(objectURL) }
                    catch {
                        objectDeleted = false
                        deletionFailures.append("object \(manifest.id.rawValue): deletion failed")
                    }
                }
                guard objectDeleted else { continue }
                do {
                    try removeItem(manifestURL)
                    removed.append(manifest.id)
                } catch {
                    deletionFailures.append("manifest \(manifest.id.rawValue): deletion failed")
                }
            } catch {
                warn("AgentComposerAttachmentStore.cleanup: skipped unreadable manifest (opaque local attachment state)")
                continue
            }
        }
        if !deletionFailures.isEmpty {
            throw AgentComposerAttachmentStoreError.cleanupDeletionFailed(deletionFailures)
        }
        return removed
    }

    private struct PreparedDraftManifest {
        var manifest: AgentComposerAttachmentManifest
        var fileURL: URL
    }

    private func preparedDraftManifests(
        for agentID: AgentID,
        draftAttachments: [AgentComposerDraftImageAttachment],
        allowing states: Set<AgentComposerAttachmentOwnership.State> = [.draft]
    ) throws -> [PreparedDraftManifest] {
        var prepared: [PreparedDraftManifest] = []
        prepared.reserveCapacity(draftAttachments.count)
        for draftAttachment in draftAttachments {
            let id = draftAttachment.attachmentID
            guard let manifest = try loadManifest(for: id) else {
                throw AgentComposerAttachmentStoreError.missingAttachment(id)
            }
            guard manifest.draftAttachment == draftAttachment else {
                throw AgentComposerAttachmentStoreError.draftMetadataMismatch(id: id)
            }
            guard states.contains(manifest.ownership.state), manifest.ownership.agentID == agentID else {
                throw AgentComposerAttachmentStoreError.ownershipMismatch(
                    id: id,
                    expected: agentID,
                    actual: manifest.ownership.agentID
                )
            }
            let url = try validatedManagedFileURL(for: manifest)
            prepared.append(PreparedDraftManifest(manifest: manifest, fileURL: url))
        }
        return prepared
    }

    public func recoverPendingImportCleanups() throws {
        guard FileManager.default.fileExists(atPath: layout.importCleanupDirectory.path) else { return }
        let journalURLs = try FileManager.default.contentsOfDirectory(
            at: layout.importCleanupDirectory, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ).filter { $0.pathExtension == "json" }
        var failures: [String] = []
        for journalURL in journalURLs {
            do {
                let journal: AgentComposerImportCleanupJournal = try reader.read(at: journalURL)
                let objectURL = try Self.safeLocalURL(root: layout.attachmentsDirectory, relativePath: journal.objectRelativePath)
                let manifestURL = layout.manifestFile(for: journal.attachmentID)
                // A manifest proves the import became durable. This also makes
                // journal-removal failure safe: recovery must not delete a
                // successfully imported object merely because its cleanup record
                // survived a crash.
                if !FileManager.default.fileExists(atPath: manifestURL.path),
                   FileManager.default.fileExists(atPath: objectURL.path) {
                    try removeItem(objectURL)
                }
                try removeDurably(journalURL)
            } catch {
                failures.append("opaque import cleanup journal: recovery failed")
            }
        }
        if !failures.isEmpty {
            throw AgentComposerAttachmentStoreError.cleanupDeletionFailed(failures)
        }
    }

    public func recoverPendingOwnershipTransfers() throws {
        try recoverPendingImportCleanups()
        guard FileManager.default.fileExists(atPath: layout.ownershipTransactionsDirectory.path) else { return }
        let journalURLs = try FileManager.default.contentsOfDirectory(
            at: layout.ownershipTransactionsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ).filter { $0.pathExtension == "json" }
        for journalURL in journalURLs {
            let journal: AgentComposerOwnershipTransferJournal
            do {
                journal = try reader.read(at: journalURL)
            } catch {
                // AtomicWriter's local URL is an implementation detail. Replace
                // every journal read failure before it can reach a caller/UI.
                throw AgentComposerAttachmentStoreError.storageReadFailed(
                    "ownership recovery journal unavailable"
                )
            }
            let manifests = journal.state == .pending ? journal.originals : journal.sent
            var failures: [String] = []
            for manifest in manifests {
                do { try persist(manifest) }
                catch { failures.append("manifest \(manifest.id.rawValue): recovery failed") }
            }
            guard failures.isEmpty else {
                throw AgentComposerAttachmentStoreError.transferRecoveryFailed(
                    journalPath: journalURL.lastPathComponent,
                    failures: failures.map { _ in "manifest recovery failed" }
                )
            }
            try removeDurably(journalURL)
        }
    }

    private func transferPreparedDraftManifestsToSent(
        _ manifests: [AgentComposerAttachmentManifest], sentAt: Date,
        to target: AgentComposerAttachmentOwnership.State = .sent
    ) throws {
        guard !manifests.isEmpty else { return }
        let sentManifests = manifests.map { original -> AgentComposerAttachmentManifest in
            var manifest = original
            switch target {
            case .draft: manifest.ownership = .draft(agentID: original.ownership.agentID, at: sentAt)
            case .queued: manifest.ownership = .queued(agentID: original.ownership.agentID, at: sentAt)
            case .sent: manifest.ownership = .sent(agentID: original.ownership.agentID, at: sentAt)
            }
            manifest.updatedAt = sentAt
            return manifest
        }
        let journalURL = layout.ownershipTransactionsDirectory
            .appendingPathComponent("transfer-\(UUID().uuidString).json", isDirectory: false)
        var journal = AgentComposerOwnershipTransferJournal(
            id: UUID(),
            state: .pending,
            originals: manifests,
            sent: sentManifests,
            updatedAt: sentAt
        )
        try persistTransferJournal(journal, at: journalURL)
        var persistedOriginals: [AgentComposerAttachmentManifest] = []
        do {
            for manifest in sentManifests {
                try persist(manifest)
                if let original = manifests.first(where: { $0.id == manifest.id }) {
                    persistedOriginals.append(original)
                }
            }
            journal.state = .committed
            journal.updatedAt = sentAt
            try persistTransferJournal(journal, at: journalURL)
        } catch {
            var rollbackFailures: [String] = []
            for original in persistedOriginals.reversed() {
                do { try persist(original) }
                catch { rollbackFailures.append("manifest rollback failed") }
            }
            if rollbackFailures.isEmpty {
                do {
                    try removeDurably(journalURL)
                } catch {
                    throw AgentComposerAttachmentStoreError.transferRecoveryFailed(
                        journalPath: journalURL.lastPathComponent,
                        failures: ["rollback journal cleanup failed"]
                    )
                }
                throw error
            }
            throw AgentComposerAttachmentStoreError.transferRollbackFailed(
                transferError: Self.safeDiagnostic(error),
                rollbackFailures: rollbackFailures.isEmpty
                    ? ["manifest rollback failed"]
                    : manifests.map { "manifest \($0.id.rawValue): rollback failed" },
                journalPath: journalURL.lastPathComponent
            )
        }
        do {
            try removeDurably(journalURL)
        } catch {
            throw AgentComposerAttachmentStoreError.transferRecoveryFailed(
                journalPath: journalURL.lastPathComponent,
                failures: ["committed journal removal failed"]
            )
        }
    }

    private func importManagedBytes(
        _ data: Data,
        displayName: String?,
        validation: AgentComposerImageValidation,
        forDraftOf agentID: AgentID
    ) throws -> AgentComposerStoredAttachment {
        let now = clock.now()
        let id = try Self.makeOpaqueID()
        let metadata = AgentImageAttachmentMetadata(
            id: id,
            displayName: Self.safeDisplayName(displayName),
            contentType: validation.contentType,
            byteCount: validation.byteCount ?? UInt64(data.count),
            pixelWidth: validation.pixelWidth,
            pixelHeight: validation.pixelHeight
        )
        let relativePath = layout.objectRelativePath(for: id)
        let manifest = AgentComposerAttachmentManifest(
            id: id,
            metadata: metadata,
            relativePath: relativePath,
            ownership: .draft(agentID: agentID, at: now),
            createdAt: now,
            updatedAt: now
        )
        let fileURL = try fileURL(for: manifest)
        try prepareDirectories()
        // Discoverability is durable before object placement. A later manifest
        // write or rollback failure therefore leaves a journal that a relaunch
        // can recover; no best-effort journal write is allowed here.
        let journalURL = layout.importCleanupDirectory
            .appendingPathComponent("cleanup-\(UUID().uuidString).json", isDirectory: false)
        let journal = AgentComposerImportCleanupJournal(
            attachmentID: id, objectRelativePath: relativePath, createdAt: now
        )
        try writeImportCleanupJournal(journal, journalURL)
        try Self.atomicRestrictedWrite(data, to: fileURL)
        do {
            try persist(manifest)
        } catch let manifestError {
            do {
                try removeItem(fileURL)
            } catch let rollbackError {
                throw AgentComposerAttachmentStoreError.importRollbackFailed(
                    manifestError: Self.safeDiagnostic(manifestError),
                    objectPath: relativePath,
                    rollbackError: Self.safeDiagnostic(rollbackError)
                )
            }
            // The journal remains until its durable removal succeeds.
            try removeDurably(journalURL)
            throw manifestError
        }
        do {
            try removeDurably(journalURL)
        } catch {
            // The manifest is durable. Recovery sees it and removes only the
            // stale journal, preserving the imported object. The failed cleanup
            // is observable through the next recovery pass without replacing a
            // successful import with a misleading user-facing failure.
            warn("AgentComposerAttachmentStore.import: stale cleanup journal retained")
        }
        return AgentComposerStoredAttachment(manifest: manifest, fileURL: fileURL)
    }

    private func prepareDirectories() throws {
        for directory in [layout.attachmentsDirectory, layout.objectsDirectory, layout.manifestsDirectory, layout.ownershipTransactionsDirectory, layout.importCleanupDirectory] {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: directory.path
            )
        }
    }

    private func persist(_ manifest: AgentComposerAttachmentManifest) throws {
        try prepareDirectories()
        let manifestFile = layout.manifestFile(for: manifest.id)
        try writeManifest(manifest, manifestFile)
    }

    private func persistTransferJournal(_ journal: AgentComposerOwnershipTransferJournal, at url: URL) throws {
        try prepareDirectories()
        try AtomicWriter(backupsDirectory: nil, retainedBackups: 0).write(journal, to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func removeDurably(_ url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try removeItem(url)
            try Self.fsyncDirectory(url.deletingLastPathComponent())
        }
    }

    private static func fsyncDirectory(_ directory: URL) throws {
        let fd = open(directory.path, O_RDONLY)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if fsync(fd) != 0 {
            let err = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        if close(fd) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func defaultPersistManifest(_ manifest: AgentComposerAttachmentManifest, to manifestFile: URL) throws {
        try AtomicWriter(backupsDirectory: nil, retainedBackups: 0).write(manifest, to: manifestFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifestFile.path)
    }

    private func loadManifest(for id: AgentImageAttachmentID) throws -> AgentComposerAttachmentManifest? {
        let manifestFile = layout.manifestFile(for: id)
        guard FileManager.default.fileExists(atPath: manifestFile.path) else { return nil }
        let manifest: AgentComposerAttachmentManifest
        do {
            manifest = try reader.read(at: manifestFile)
        } catch {
            // Do not propagate AtomicWriterError.noValidBackup(path:) or a
            // decoder's file context beyond this storage boundary.
            throw AgentComposerAttachmentStoreError.storageReadFailed("attachment manifest unavailable")
        }
        guard manifest.id == id else {
            throw AgentComposerAttachmentStoreError.manifestIdentityMismatch(expected: id, actual: manifest.id)
        }
        guard manifest.metadata.id == id else {
            throw AgentComposerAttachmentStoreError.manifestIdentityMismatch(expected: id, actual: manifest.metadata.id)
        }
        return manifest
    }

    private func fileURL(for manifest: AgentComposerAttachmentManifest) throws -> URL {
        try Self.safeLocalURL(root: layout.attachmentsDirectory, relativePath: manifest.relativePath)
    }

    private func validatedManagedFileURL(for manifest: AgentComposerAttachmentManifest) throws -> URL {
        let url = try fileURL(for: manifest)
        var statBuffer = stat()
        guard lstat(url.path, &statBuffer) == 0 else {
            throw AgentComposerAttachmentStoreError.missingAttachment(manifest.id)
        }
        let fileKind = statBuffer.st_mode & S_IFMT
        guard fileKind == S_IFREG, FileManager.default.isReadableFile(atPath: url.path) else {
            throw AgentComposerAttachmentStoreError.unreadableManagedFile(id: manifest.id, path: "managed attachment unavailable")
        }
        _ = try Self.safeLocalURL(root: layout.attachmentsDirectory, relativePath: manifest.relativePath)
        return url
    }

    private static func safeDiagnostic(_ error: Error) -> String {
        // Preserve a short root-cause label for local debugging while replacing
        // path-bearing tokens and bounding all user-facing diagnostics.
        let description = String(describing: error)
        let redacted = description
            .split(whereSeparator: { $0.isWhitespace })
            .map { token in token.contains("/") ? "[LOCAL]" : String(token) }
            .joined(separator: " ")
        return String(redacted.prefix(160))
    }

    private static func makeOpaqueID() throws -> AgentImageAttachmentID {
        guard let id = AgentImageAttachmentID(rawValue: "local-image-\(UUID().uuidString.lowercased())") else {
            throw AgentComposerAttachmentStoreError.atomicWriteFailed("could not create opaque attachment id")
        }
        return id
    }

    private static func safeDisplayName(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(fileURLWithPath: trimmed).lastPathComponent
    }

    private static func safeLocalURL(root: URL, relativePath: String) throws -> URL {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/") else {
            throw AgentComposerAttachmentStoreError.unsafeRelativePath("managed path is invalid")
        }
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw AgentComposerAttachmentStoreError.unsafeRelativePath("managed path is invalid")
        }
        let rootURL = root.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = root.appendingPathComponent(relativePath, isDirectory: false).standardizedFileURL
        let canonicalCandidate = candidate.resolvingSymlinksInPath()
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        guard canonicalCandidate.path.hasPrefix(rootPrefix) else {
            throw AgentComposerAttachmentStoreError.unsafeRelativePath("managed path is outside storage")
        }
        return candidate
    }

    private static func atomicRestrictedWrite(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else {
            throw AgentComposerAttachmentStoreError.atomicWriteFailed("managed write failed")
        }
        var closeNeeded = true
        do {
            try data.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) throws in
                var remaining = rawBuffer.count
                var pointer = rawBuffer.baseAddress
                while remaining > 0 {
                    let written = Darwin.write(fd, pointer, remaining)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    remaining -= written
                    pointer = pointer?.advanced(by: written)
                }
            }
            if fsync(fd) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if close(fd) != 0 {
                closeNeeded = false
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            closeNeeded = false
            if rename(tmp.path, url.path) != 0 {
                let err = errno
                try? FileManager.default.removeItem(at: tmp)
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
            }
            let dfd = open(dir.path, O_RDONLY)
            guard dfd >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if fsync(dfd) != 0 {
                let err = errno
                close(dfd)
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
            }
            if close(dfd) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            if closeNeeded { close(fd) }
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
    }
}
