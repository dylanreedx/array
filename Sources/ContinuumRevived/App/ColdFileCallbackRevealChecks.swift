import AppKit
import ContinuumRevivedCore
import ContinuumRevivedFileTree

/// The canvas drop and file tree each have an open route when the spawner has
/// no app-level override. Both must present the persisted occurrence.
@MainActor
enum ColdFileCallbackRevealChecks {
    private typealias Fixture = WorkspaceInvariantsFixture

    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private enum Route: String, CaseIterable {
        case canvasDrop = "canvas drop"
        case fileTree = "file-tree Return"
    }

    private final class FixtureWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
        override var isKeyWindow: Bool { true }
    }

    static func run() throws {
        guard ProcessInfo.processInfo.environment["CONTINUUM_APP_SUPPORT"] != nil else {
            throw Failure(description: "cold file callback reveal requires isolated CONTINUUM_APP_SUPPORT")
        }
        var failures: [String] = []
        for route in Route.allCases {
            do {
                try check(route)
                print("cold-file-callback-reveal: \(route.rawValue) hydrated and presented the original file tile")
            } catch {
                failures.append("\(route.rawValue): \(error)")
            }
        }
        if !failures.isEmpty {
            throw Failure(description: failures.joined(separator: "; "))
        }
    }

    private static func check(_ route: Route) throws {
        let fixture = try Fixture(label: "cold-file-callback-reveal")
        defer { fixture.dispose() }
        guard let root = fixture.projectRoots[Fixture.projectA1] else {
            throw Failure(description: "fixture project root is missing")
        }
        let projectStore = ProjectStore(projectRoot: root)
        let workspaceStore = WorkspaceStore(workspaceId: Fixture.workspaceA, applicationSupportDirectory: fixture.appSupport)
        let coldZone = UUID()
        let origin = ZonePoint(x: 90_000, y: 80_000)
        var document = try workspaceStore.load()
        document.zones.append(ZonePlacement(
            zoneId: coldZone, projectId: Fixture.projectA1, origin: origin,
            size: ZoneSize(width: 1_200, height: 850), color: "blue",
            collapsed: false, hydrationPolicy: .automatic))
        try workspaceStore.save(document)
        let frame = TileFrame(x: origin.x + 50, y: origin.y + 90, width: 640, height: 480)
        var state = try projectStore.loadCanvas()
        guard let fileIndex = state.tiles.firstIndex(where: { $0.id == Fixture.fileA1 }) else {
            throw Failure(description: "fixture file tile is missing")
        }
        state.tiles[fileIndex].zoneId = coldZone
        state.tiles[fileIndex].frame = frame
        let treeId = UUID()
        if route == .fileTree {
            let tree = Tile(id: treeId, kind: .fileTree, title: "Files",
                            frame: TileFrame(x: 1190, y: 510, width: 260, height: 300),
                            zPosition: .fromLegacyRank(12), zoneId: Fixture.zoneA1,
                            runtimeRef: nil, metadata: TileMetadata(filePath: root.path))
            state.tiles.append(tree)
            try projectStore.saveFileTreeState(FileTreeState(tiles: [
                FileTreeTile(tileId: treeId, rootPath: root.path, expandedPaths: [], selectedPath: nil,
                             searchQuery: "", ignoredNames: [".array"], gitBadges: .off)
            ]))
        }
        try projectStore.saveCanvas(state)

        try fixture.mount()
        let mounted = try fixture.requireMounted("cold file callback reveal")
        let canvas = mounted.canvas
        let window = FixtureWindow(contentRect: canvas.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = canvas
        window.orderFrontOffscreenForChecks()
        window.makeKey()
        mounted.delegate.qaAttachWindowForOfflineCheck(window)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        canvas.layoutSubtreeIfNeeded()
        try expect(canvas.tileView(for: Fixture.fileA1) == nil && !canvas.installedZoneLayerIds.contains(coldZone),
                   "fixture file's zone was already loaded")
        // Exercise the exact callbacks with the optional app override absent.
        // The mounted spawners and their workspace document lookup are live.
        mounted.spawner.fileOpenHandler = nil
        for id in Set(document.zones.compactMap(\.projectId)) {
            mounted.runtime.controller(for: id)?.tileSpawner?.fileOpenHandler = nil
        }

        let path = root.appendingPathComponent(Fixture.fileA1Name).standardizedFileURL.resolvingSymlinksInPath().path
        switch route {
        case .canvasDrop:
            guard let drop = canvas.onFileURLDrop else {
                throw Failure(description: "production canvas file-drop callback was missing")
            }
            drop(path, CGPoint(x: 820, y: 600))
        case .fileTree:
            guard let tree = canvas.tileView(for: treeId) as? FileTreeTileNSView, !tree.isRecoverableError else {
                throw Failure(description: "production mount did not create the seeded file tree")
            }
            let deadline = Date().addingTimeInterval(4)
            var outline: NSOutlineView?
            while Date() < deadline {
                tree.promoteForIncomingFocus()
                outline = fileOutline(in: tree)
                if let outline, row(for: Fixture.fileA1Name, in: outline) != nil { break }
                fixture.drain(0.02)
            }
            guard let outline, let row = row(for: Fixture.fileA1Name, in: outline),
                  window.makeFirstResponder(outline), window.firstResponder === outline,
                  let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                    isARepeat: false, keyCode: 36) else {
                throw Failure(description: "could not select the file and send Return to the mounted outline")
            }
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            NSApp.sendEvent(event)
        }

        let saved = try projectStore.loadCanvas().tiles.filter {
            $0.kind == .file && ($0.metadata.documentLocation?.path ?? $0.metadata.filePath) == path
        }
        try expect(saved.map(\.id) == [Fixture.fileA1], "opening the document changed the number or identity of its saved tiles")
        try expect(canvas.tileView(for: Fixture.fileA1) is FileTileNSView && canvas.installedZoneLayerIds.contains(coldZone),
                   "original tile remained unloaded")
        try expect(canvas.navigationTileSnapshot(for: Fixture.fileA1)?.worldFrame == frame,
                   "opening the document changed the original tile's position")
        try expect(mounted.delegate.qaFocusBroker.activeSurface == .tile(Fixture.fileA1),
                   "opening the document did not focus the original tile")
        func isOnScreen() -> Bool {
            canvas.usableVisibleScreenRect.intersects(CanvasEngine.tileScreenFrame(frame, viewport: canvas.viewport))
        }
        let deadline = Date().addingTimeInterval(3)
        while !isOnScreen() && Date() < deadline {
            fixture.drain(0.02)
        }
        try expect(isOnScreen(), "opening the document did not bring the original tile into view")
    }

    private static func fileOutline(in view: NSView) -> NSOutlineView? {
        if let outline = view as? NSOutlineView { return outline }
        for child in view.subviews {
            if let outline = fileOutline(in: child) { return outline }
        }
        return nil
    }

    private static func row(for path: String, in outline: NSOutlineView) -> Int? {
        (0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? FileTreeOutlineItem)?.node.relativePath == path }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(description: message) }
    }
}
