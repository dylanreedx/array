import AppKit
import ContinuumRevivedCore

/// A file in a distant zone has a model but no live view at launch. Open it
/// through the Command Center keyboard path, just as a user would.
@MainActor
enum UnloadedFileReuseChecks {
    private typealias Fixture = WorkspaceInvariantsFixture

    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private final class FixtureWindow: NSWindow {
        override var canBecomeKey: Bool { true }
    }

    static func run() throws -> String {
        guard ProcessInfo.processInfo.environment["CONTINUUM_APP_SUPPORT"] != nil else {
            throw Failure(description: "unloaded file reuse check requires isolated CONTINUUM_APP_SUPPORT")
        }
        try checkReusableFile(ownedBy: Fixture.projectA1)
        try checkReusableFile(ownedBy: Fixture.projectA2)
        return "unloaded-file-reuse: Command Center revealed the original tile in an unloaded zone of either project, with one saved tile; the API refused the cold occurrence"
    }

    private static func checkReusableFile(ownedBy owningProjectId: UUID) throws {
        let fixture = try Fixture(label: "unloaded-file-reuse")
        defer { fixture.dispose() }
        guard let projectRoot = fixture.projectRoots[Fixture.projectA1],
              let owningRoot = fixture.projectRoots[owningProjectId] else {
            throw Failure(description: "fixture project roots are missing")
        }
        let sourceStore = ProjectStore(projectRoot: projectRoot)
        let projectStore = ProjectStore(projectRoot: owningRoot)
        let sameProject = owningProjectId == Fixture.projectA1
        let workspaceStore = WorkspaceStore(workspaceId: Fixture.workspaceA, applicationSupportDirectory: fixture.appSupport)
        var document = try workspaceStore.load()
        let zoneId = sameProject ? UUID() : Fixture.zoneA2
        let origin = ZonePoint(x: 90_000, y: 80_000)
        let placement = ZonePlacement(zoneId: zoneId, projectId: owningProjectId,
                                      origin: origin, size: ZoneSize(width: 1_200, height: 850),
                                      color: "blue", collapsed: false, hydrationPolicy: .automatic)
        document.zones.removeAll { $0.zoneId == zoneId }
        document.zones.append(placement)
        try workspaceStore.save(document)
        var sourceState = try sourceStore.loadCanvas()
        guard let index = sourceState.tiles.firstIndex(where: { $0.id == Fixture.fileA1 }) else {
            throw Failure(description: "fixture has no original file tile")
        }
        let frame = TileFrame(x: origin.x + 50, y: origin.y + 90, width: 640, height: 480)
        var file = sourceState.tiles.remove(at: index)
        file.zoneId = zoneId
        file.frame = frame
        if !sameProject {
            // This project opened a standalone file, so the tile's persistence
            // owner and the path's checkout are different.
            guard let path = file.metadata.filePath else { throw Failure(description: "fixture file has no path") }
            file.metadata.documentLocation = DocumentLocation(path: path, scope: .standalone)
            try sourceStore.saveCanvas(sourceState)
            var state = try projectStore.loadCanvas()
            let previousOrigin = Fixture.seed.zones[zoneId]!.origin
            for index in state.tiles.indices where state.tiles[index].zoneId == zoneId {
                state.tiles[index].frame.x += origin.x - previousOrigin.x
                state.tiles[index].frame.y += origin.y - previousOrigin.y
            }
            state.tiles.append(file)
            try projectStore.saveCanvas(state)
        } else {
            sourceState.tiles.insert(file, at: index)
            try sourceStore.saveCanvas(sourceState)
        }

        let suiteName = "array.unloaded-file-reuse.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw Failure(description: "could not isolate Command Center preferences")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        fixture.configureMount = { delegate, _ in delegate.qaSettingsDefaults = defaults }
        try fixture.mount()
        let mounted = try fixture.requireMounted("unloaded file reuse")
        let canvas = mounted.canvas
        let window = FixtureWindow(contentRect: NSRect(origin: .zero, size: canvas.frame.size),
                                   styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = canvas
        window.orderFrontOffscreenForChecks()
        window.makeKey()
        mounted.delegate.qaAttachWindowInstallingHotkeyMonitor(window)
        defer {
            mounted.delegate.qaRemoveHotkeyMonitor()
            window.orderOut(nil)
            window.contentView = nil
        }
        canvas.layoutSubtreeIfNeeded()
        try expect(!canvas.installedZoneLayerIds.contains(zoneId) && canvas.tileView(for: Fixture.fileA1) == nil,
                   "control: the distant file tile must start without an installed layer or view")
        if !sameProject {
            try expect(mounted.runtime.controller(for: owningProjectId) == nil,
                       "control: the distant project's controller must start unacquired")
            guard let location = file.metadata.documentLocation else {
                throw Failure(description: "fixture file has no document location")
            }
            let preflight = mounted.runtime.preflightExplicitOpen(
                location: location, projectId: Fixture.projectA1,
                destinationZoneId: Fixture.zoneA1, anchorTileId: nil)
            try expect(preflight == .unsupported("zone_unhydrated") &&
                       !canvas.installedZoneLayerIds.contains(zoneId),
                       "API preflight must refuse the cold occurrence without loading its zone")
        }

        func send(_ text: String, keyCode: UInt16 = 0, modifiers: NSEvent.ModifierFlags = []) throws {
            guard let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text,
                isARepeat: false, keyCode: keyCode)
            else { throw Failure(description: "could not make a Command Center key event") }
            NSApp.sendEvent(event)
        }

        func openFromCommandCenter() throws {
            try send("k", keyCode: 40, modifiers: .command)
            guard let palette = mounted.delegate.qaProfilePalette, palette.isVisible else {
                throw Failure(description: "Command-K did not open Command Center")
            }
            for character in "open file" { try send(String(character)) }
            try expect(palette.selectedDisplayNameForQA == "Open File...",
                       "typing open file must select the Open File action")
            try send("\r", keyCode: 36)
            try expect(palette.isChoosingFileForQA, "Return must enter the file chooser")
            for character in Fixture.fileA1Name { try send(String(character)) }
            let deadline = Date().addingTimeInterval(8)
            while !palette.fileRowsForQA.contains(where: { $0.name == Fixture.fileA1Name }) && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            try expect(palette.fileRowsForQA.map(\.name) == [Fixture.fileA1Name],
                       "the real file index must return the seeded file")
            try send("\r", keyCode: 36)
            try expect(!palette.isVisible, "Return on the result must complete the open")
        }

        let path = projectRoot.appendingPathComponent(Fixture.fileA1Name)
            .standardizedFileURL.resolvingSymlinksInPath().path
        func assertOriginalTile(_ step: String) throws {
            let persisted = try projectStore.loadCanvas().tiles.filter {
                $0.kind == .file && ($0.metadata.documentLocation?.path ?? $0.metadata.filePath) == path
            }
            try expect(persisted.map(\.id) == [Fixture.fileA1],
                       "\(step): expected one saved file tile with the original ID, found \(persisted.map(\.id))")
            try expect(persisted.first?.zoneId == zoneId && persisted.first?.frame == frame,
                       "\(step): the original world frame and zone must be preserved")
            try expect(canvas.tileView(for: Fixture.fileA1) is FileTileNSView &&
                       canvas.installedZoneLayerIds.contains(zoneId),
                       "\(step): opening must hydrate the original file tile")
            try expect(mounted.delegate.qaFocusBroker.activeSurface == .tile(Fixture.fileA1),
                       "\(step): opening must focus the original tile")
            func tileIsInView() -> Bool {
                let screenFrame = CanvasEngine.tileScreenFrame(frame, viewport: canvas.viewport)
                return canvas.usableVisibleScreenRect.intersects(screenFrame)
            }
            let deadline = Date().addingTimeInterval(3)
            while !tileIsInView() && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            try expect(tileIsInView(), "\(step): opening must frame the original tile on the canvas")
        }

        try openFromCommandCenter()
        try assertOriginalTile("first open")
        if sameProject {
            try openFromCommandCenter()
            try assertOriginalTile("second open")
        } else {
            let sourceFiles = try sourceStore.loadCanvas().tiles.filter { $0.kind == .file }
            try expect(sourceFiles.isEmpty, "opening across projects must not add a tile to the active project's canvas")
        }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(description: message) }
    }
}
