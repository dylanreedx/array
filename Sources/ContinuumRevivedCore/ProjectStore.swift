import Foundation

public enum ProjectStoreError: Error, Equatable {
    case missingFile(path: String)
    case unknownFutureSchema(path: String, version: Int, supported: Int)
    /// The file exists, and neither it nor any backup decodes. Distinct from a
    /// missing file: an absent canvas is empty, an unreadable one is not, and
    /// must never be written over.
    case canvasUnreadable(path: String)
}

public struct ProjectStoreLayout: Sendable {
    public let projectRoot: URL

    public init(projectRoot: URL) {
        self.projectRoot = projectRoot
    }

    public var stateRoot: URL {
        projectRoot.appendingPathComponent(".array", isDirectory: true)
    }

    public var projectFile: URL {
        stateRoot.appendingPathComponent("project.json", isDirectory: false)
    }

    public var canvasFile: URL {
        stateRoot.appendingPathComponent("canvas.json", isDirectory: false)
    }

    public var sessionsDirectory: URL {
        stateRoot.appendingPathComponent("sessions", isDirectory: true)
    }

    public var managedSessionsDirectory: URL {
        stateRoot.appendingPathComponent("managed-sessions", isDirectory: true)
    }

    public var browserDirectory: URL {
        stateRoot.appendingPathComponent("browser", isDirectory: true)
    }

    public var browserFile: URL {
        browserDirectory.appendingPathComponent("tiles.json", isDirectory: false)
    }

    public var fileTreeDirectory: URL {
        stateRoot.appendingPathComponent("file-tree", isDirectory: true)
    }

    public var fileTreeIndexFile: URL {
        fileTreeDirectory.appendingPathComponent("index.json", isDirectory: false)
    }

    public var notesDirectory: URL {
        stateRoot.appendingPathComponent("notes", isDirectory: true)
    }

    public var notesIndexFile: URL {
        notesDirectory.appendingPathComponent("index.json", isDirectory: false)
    }

    public func noteFile(id: UUID) -> URL {
        notesDirectory.appendingPathComponent("\(id.uuidString).md", isDirectory: false)
    }

    // KB-01. Board data is a per-project DOCUMENT, deliberately not part of
    // `canvas.json`: a card move must not race the canvas geometry merge, must
    // not cross the world/zone-local frame boundary, and must not land on the
    // geometry undo stack. The tile carries only `TileMetadata.boardId`.
    public var boardsDirectory: URL {
        stateRoot.appendingPathComponent("boards", isDirectory: true)
    }

    public var boardsIndexFile: URL {
        boardsDirectory.appendingPathComponent("index.json", isDirectory: false)
    }

    public func boardFile(id: UUID) -> URL {
        boardsDirectory.appendingPathComponent("\(id.uuidString).json", isDirectory: false)
    }

    public var reviewsDirectory: URL {
        stateRoot.appendingPathComponent("reviews", isDirectory: true)
    }

    public func reviewFile(id: UUID) -> URL {
        reviewsDirectory.appendingPathComponent("\(id.uuidString).json", isDirectory: false)
    }

    public var backupsDirectory: URL {
        stateRoot.appendingPathComponent("backups", isDirectory: true)
    }

    public func sessionFile(id: UUID) -> URL {
        sessionsDirectory.appendingPathComponent("\(id.uuidString).json", isDirectory: false)
    }

    public func managedSessionFile(tileId: UUID) -> URL {
        managedSessionsDirectory.appendingPathComponent("\(tileId.uuidString).json", isDirectory: false)
    }
}

public struct ProjectStore: Sendable {
    public let layout: ProjectStoreLayout
    private let writer: AtomicWriter

    public init(projectRoot: URL, retainedBackups: Int = 3) {
        let layout = ProjectStoreLayout(projectRoot: projectRoot)
        self.layout = layout
        self.writer = AtomicWriter(
            backupsDirectory: layout.backupsDirectory,
            retainedBackups: retainedBackups,
            // `<root>/.array/backups` belongs to this project alone, so legacy
            // names cannot collide with another target's. Without this a
            // corrupted canvas.json could not recover from the backups already
            // on every installed copy.
            legacyBackupPolicy: .targetDedicated
        )
    }

    // Every mutation goes through `StoreFileWriter`, the QA fault seam; with no
    // plan installed it is a direct call.
    private func gatedWrite<T: Codable>(_ value: T, to url: URL) throws {
        try StoreFileWriter.perform(.write, at: url) { try writer.write(value, to: url) }
    }

    private func gatedRemove(_ url: URL) throws {
        try StoreFileWriter.perform(.remove, at: url) { try FileManager.default.removeItem(at: url) }
    }

    // MARK: - Project

    public func saveProject(_ project: Project) throws {
        try gatedWrite(project, to: layout.projectFile)
    }

    public func loadProject() throws -> Project {
        let project: Project = try writer.read(at: layout.projectFile)
        try checkSchema(project.schemaVersion, supported: Project.currentSchemaVersion, at: layout.projectFile)
        return project
    }

    public func tryLoadProject() throws -> Project? {
        do { return try loadProject() }
        catch AtomicWriterError.noValidBackup { return nil }
    }

    // MARK: - Canvas

    /// Refuses to replace a canvas that exists and cannot be read (an unknown
    /// tile kind, a newer schema, corruption): this write would be the one that
    /// destroys it, and only three backups are kept. Every writer of the file
    /// passes through here, so this is the one place the rule can hold.
    public func saveCanvas(_ canvas: CanvasState) throws {
        _ = try tryLoadCanvas()
        try gatedWrite(canvas, to: layout.canvasFile)
    }

    /// `saveCanvas` for a caller whose `tryLoadCanvas` of this file, moments
    /// ago on the same thread, is what `canvas` was merged from. That read was
    /// the refusal gate: it threw for an unreadable file or a newer schema, and
    /// nothing wrote the file in between. Running the gate again decoded the
    /// same bytes a second time on every spawn and every layout commit.
    public func saveCanvasAfterVerifiedRead(_ canvas: CanvasState) throws {
        try gatedWrite(canvas, to: layout.canvasFile)
    }

    public func loadCanvas() throws -> CanvasState {
        StoreReadProbe.shared.record()
        let canvas: CanvasState = try writer.read(at: layout.canvasFile, decoder: JSONCodec.makeCanvasDecoder())
        try checkSchema(canvas.schemaVersion, supported: CanvasState.currentSchemaVersion, at: layout.canvasFile)
        return CanvasEngine.sanitizePersistedCanvas(canvas).canvas
    }

    public func loadCanvasWithSanitizationResult() throws -> CanvasEngine.CanvasSanitizationResult {
        let canvas: CanvasState = try writer.read(at: layout.canvasFile, decoder: JSONCodec.makeCanvasDecoder())
        try checkSchema(canvas.schemaVersion, supported: CanvasState.currentSchemaVersion, at: layout.canvasFile)
        return CanvasEngine.sanitizePersistedCanvas(canvas)
    }

    /// nil only when there is no canvas file at all. A file that exists but
    /// does not decode (nor does any backup) throws `.canvasUnreadable`; a newer
    /// schema throws `.unknownFutureSchema`. Neither is an empty canvas.
    public func tryLoadCanvas() throws -> CanvasState? {
        do { return try loadCanvas() }
        catch AtomicWriterError.noValidBackup { return try absentOrUnreadableCanvas() }
    }

    public func tryLoadCanvasWithSanitizationResult() throws -> CanvasEngine.CanvasSanitizationResult? {
        do { return try loadCanvasWithSanitizationResult() }
        catch AtomicWriterError.noValidBackup { return try absentOrUnreadableCanvas() }
    }

    private func absentOrUnreadableCanvas<T>() throws -> T? {
        guard FileManager.default.fileExists(atPath: layout.canvasFile.path) else { return nil }
        throw ProjectStoreError.canvasUnreadable(path: layout.canvasFile.path)
    }

    // MARK: - Sessions

    public func saveSession(_ descriptor: TerminalSessionDescriptor) throws {
        try gatedWrite(descriptor, to: layout.sessionFile(id: descriptor.id))
    }

    public func loadSession(id: UUID) throws -> TerminalSessionDescriptor {
        let descriptor: TerminalSessionDescriptor = try writer.read(at: layout.sessionFile(id: id))
        try checkSchema(
            descriptor.schemaVersion,
            supported: TerminalSessionDescriptor.currentSchemaVersion,
            at: layout.sessionFile(id: id)
        )
        return descriptor.restoredForBoot()
    }

    public func deleteSession(id: UUID) throws {
        let url = layout.sessionFile(id: id)
        if FileManager.default.fileExists(atPath: url.path) {
            try gatedRemove(url)
        }
    }

    public func browserStateFileExists() -> Bool {
        FileManager.default.fileExists(atPath: layout.browserFile.path)
    }

    public func fileTreeStateFileExists() -> Bool {
        FileManager.default.fileExists(atPath: layout.fileTreeIndexFile.path)
    }

    public func deleteNoteBody(id: UUID, keeping exportedFile: URL?) throws {
        let source = layout.noteFile(id: id)
        guard FileManager.default.fileExists(atPath: source.path) else { return }
        if let exportedFile, try Self.refersToSameFile(source, exportedFile) { return }
        try gatedRemove(source)
    }

    private static func refersToSameFile(_ source: URL, _ destination: URL) throws -> Bool {
        let source = source.standardizedFileURL.resolvingSymlinksInPath()
        let destination = destination.standardizedFileURL.resolvingSymlinksInPath()
        if source.path == destination.path { return true }

        // The atomic export separates a destination previously backed by a hard
        // link. Query the file identifiers afterward to detect case aliases.
        let identifiers: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        let sourceIdentity = try source.resourceValues(forKeys: identifiers).fileResourceIdentifier
        let destinationIdentity = try destination.resourceValues(forKeys: identifiers).fileResourceIdentifier
        if let sourceIdentity, let destinationIdentity {
            return sourceIdentity.isEqual(destinationIdentity)
        }
        return source.path.caseInsensitiveCompare(destination.path) == .orderedSame
    }

    public func deleteReviewCommentState(reviewId: UUID) throws {
        let url = layout.reviewFile(id: reviewId)
        if FileManager.default.fileExists(atPath: url.path) {
            try gatedRemove(url)
        }
    }

    public func listSessions() throws -> [TerminalSessionDescriptor] {
        StoreReadProbe.shared.record()
        let dir = layout.sessionsDirectory
        guard FileManager.default.fileExists(atPath: dir.path) else { return [] }
        let entries = try FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        var sessions: [TerminalSessionDescriptor] = []
        for entry in entries where entry.pathExtension == "json" {
            do {
                let descriptor: TerminalSessionDescriptor = try writer.read(at: entry)
                try checkSchema(
                    descriptor.schemaVersion,
                    supported: TerminalSessionDescriptor.currentSchemaVersion,
                    at: entry
                )
                sessions.append(descriptor.restoredForBoot())
            } catch {
                // Skip unreadable session files; surface higher-level recovery
                // through the project's UI when we wire that up.
                continue
            }
        }
        return sessions
    }

    // MARK: - Browser

    public func saveBrowserState(_ state: BrowserState) throws {
        try gatedWrite(state, to: layout.browserFile)
    }

    public func loadBrowserState() throws -> BrowserState {
        let state: BrowserState = try writer.read(at: layout.browserFile)
        try checkSchema(state.schemaVersion, supported: BrowserState.currentSchemaVersion, at: layout.browserFile)
        return state
    }

    public func tryLoadBrowserState() throws -> BrowserState? {
        do { return try loadBrowserState() }
        catch AtomicWriterError.noValidBackup { return nil }
    }

    // MARK: - File Tree

    public func saveFileTreeState(_ state: FileTreeState) throws {
        try gatedWrite(state, to: layout.fileTreeIndexFile)
    }

    public func loadFileTreeState() throws -> FileTreeState {
        let state: FileTreeState = try writer.read(at: layout.fileTreeIndexFile)
        try checkSchema(state.schemaVersion, supported: FileTreeState.currentSchemaVersion, at: layout.fileTreeIndexFile)
        return state
    }

    public func tryLoadFileTreeState() throws -> FileTreeState? {
        do { return try loadFileTreeState() }
        catch AtomicWriterError.noValidBackup { return nil }
    }

    // MARK: - Boards (KB-01)

    public func saveBoardState(_ state: BoardState) throws {
        try FileManager.default.createDirectory(
            at: layout.boardsDirectory,
            withIntermediateDirectories: true,
            attributes: nil)
        try gatedWrite(state, to: layout.boardsIndexFile)
    }

    public func loadBoardState() throws -> BoardState {
        let state: BoardState = try writer.read(at: layout.boardsIndexFile)
        try checkSchema(
            state.schemaVersion,
            supported: BoardState.currentSchemaVersion,
            at: layout.boardsIndexFile)
        return state
    }

    public func tryLoadBoardState() throws -> BoardState? {
        do { return try loadBoardState() }
        catch AtomicWriterError.noValidBackup { return nil }
    }

    public func saveBoard(_ board: Board) throws {
        try FileManager.default.createDirectory(
            at: layout.boardsDirectory,
            withIntermediateDirectories: true,
            attributes: nil)
        try gatedWrite(board, to: layout.boardFile(id: board.id))
    }

    public func loadBoard(id: UUID) throws -> Board {
        let board: Board = try writer.read(at: layout.boardFile(id: id))
        try checkSchema(
            board.schemaVersion,
            supported: Board.currentSchemaVersion,
            at: layout.boardFile(id: id))
        return board
    }

    public func tryLoadBoard(id: UUID) throws -> Board? {
        do { return try loadBoard(id: id) }
        catch AtomicWriterError.noValidBackup { return nil }
    }

    public func deleteBoard(id: UUID) throws {
        let url = layout.boardFile(id: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try gatedRemove(url)
    }

    // MARK: - Notes

    public func saveNoteState(_ state: NoteState) throws {
        try FileManager.default.createDirectory(
            at: layout.notesDirectory,
            withIntermediateDirectories: true,
            attributes: nil)
        try gatedWrite(state, to: layout.notesIndexFile)
    }

    public func loadNoteState() throws -> NoteState {
        let state: NoteState = try writer.read(at: layout.notesIndexFile)
        try checkSchema(
            state.schemaVersion,
            supported: NoteState.currentSchemaVersion,
            at: layout.notesIndexFile)
        return state
    }

    public func tryLoadNoteState() throws -> NoteState? {
        do { return try loadNoteState() }
        catch AtomicWriterError.noValidBackup { return nil }
    }

    public func saveNoteBody(id: UUID, text: String) throws {
        try FileManager.default.createDirectory(
            at: layout.notesDirectory,
            withIntermediateDirectories: true,
            attributes: nil)
        guard let data = text.data(using: .utf8) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        let url = layout.noteFile(id: id)
        try StoreFileWriter.perform(.write, at: url) { try data.write(to: url, options: .atomic) }
    }

    public func loadNoteBody(id: UUID) throws -> String {
        let data = try Data(contentsOf: layout.noteFile(id: id))
        guard let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return text
    }

    public func tryLoadNoteBody(id: UUID) -> String? {
        guard let data = try? Data(contentsOf: layout.noteFile(id: id)) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Review Comments

    public func saveReviewCommentState(_ state: ReviewCommentState) throws {
        try FileManager.default.createDirectory(
            at: layout.reviewsDirectory,
            withIntermediateDirectories: true,
            attributes: nil)
        try gatedWrite(state, to: layout.reviewFile(id: state.reviewId))
    }

    public func loadReviewCommentState(reviewId: UUID) throws -> ReviewCommentState {
        let state: ReviewCommentState = try writer.read(at: layout.reviewFile(id: reviewId))
        try checkSchema(
            state.schemaVersion,
            supported: ReviewCommentState.currentSchemaVersion,
            at: layout.reviewFile(id: reviewId))
        return state
    }

    public func tryLoadReviewCommentState(reviewId: UUID) throws -> ReviewCommentState? {
        do { return try loadReviewCommentState(reviewId: reviewId) }
        catch AtomicWriterError.noValidBackup { return nil }
    }

    // MARK: - Schema gate

    private func checkSchema(_ version: Int, supported: Int, at url: URL) throws {
        if version > supported {
            throw ProjectStoreError.unknownFutureSchema(
                path: url.path,
                version: version,
                supported: supported
            )
        }
    }
}

extension ProjectStore: ProjectStoring {}
