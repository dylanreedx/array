import AppKit
import ContinuumRevivedCore
import Foundation

/// A keyboard delete must address the current visible tile, and closing a note
/// must leave its text recoverable. Drive the launch mount and its key monitor.
@MainActor
enum VisibleTileDeleteChecks {
    private typealias Fixture = WorkspaceInvariantsFixture

    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private final class KeyableWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }

    private enum Scenario: String {
        case visibility = "visible-tile-delete-check"
        case recovery = "note-delete-recovery-check"
        case saveFailure = "note-delete-canvas-fault-check"
    }

    static func run() -> Int32 { run(.visibility) }
    static func runRecovery() -> Int32 { run(.recovery) }
    static func runSaveFailure() -> Int32 { run(.saveFailure) }

    private static func run(_ scenario: Scenario) -> Int32 {
        do {
            try check(scenario)
            return 0
        } catch {
            fputs("\(scenario.rawValue): \(error)\n", stderr)
            return 1
        }
    }

    private static func check(_ scenario: Scenario) throws {
        guard ProcessInfo.processInfo.environment["CONTINUUM_APP_SUPPORT"] != nil else {
            throw Failure(description: "CONTINUUM_APP_SUPPORT is required for an isolated mount")
        }
        let unpin = QADefaultsPin.pin([
            DeleteConfirmPolicy.userDefaultsKey: DeleteConfirmPolicy.runtimes.rawValue,
            ZoneHydrationBudgetConfig.maxLiveZonesKey: ZoneHydrationBudgetConfig.defaultMaxLiveZones,
        ])
        defer { unpin() }

        let fixture = try Fixture(label: scenario.rawValue)
        defer { fixture.dispose() }
        guard let projectRoot = fixture.projectRoots[Fixture.projectA1],
              let bootViewport = Fixture.seededViewports[Fixture.workspaceA] else {
            throw Failure(description: "missing fixture project or viewport")
        }
        let store = ProjectStore(projectRoot: projectRoot)
        let layout = ProjectStoreLayout(projectRoot: projectRoot)
        let workspace = WorkspaceStore(workspaceId: Fixture.workspaceA, applicationSupportDirectory: fixture.appSupport)
        var document = try workspace.load()
        var state = try store.loadCanvas()
        guard let zoneIndex = document.zones.firstIndex(where: { $0.zoneId == Fixture.zoneA3 }),
              let seedIndex = state.tiles.firstIndex(where: { $0.id == Fixture.noteA3a }) else {
            throw Failure(description: "missing fixture Annex or seed note")
        }
        let annexX = 12_000.0
        document.zones[zoneIndex].origin.x = annexX
        document.zones[zoneIndex].size.height = 470
        state.tiles[seedIndex].frame.x = annexX + 40
        let staleNavId = UUID()
        let staleVisibleId = UUID()
        let visibleId = UUID()
        let deselectedId = UUID()
        let visibleTitle = "Travel Notes"
        let cases = [Fixture.noteA3a, staleNavId, staleVisibleId, visibleId, deselectedId]
        var bodies: [UUID: String] = [:]
        for (index, id) in cases.enumerated() {
            let body = "Note \(index) recovery witness\n"
            bodies[id] = body
            try store.saveNoteBody(id: id, text: body)
            if index == 0 { continue }
            let column = id == deselectedId ? 0 : index
            let y: Double = id == deselectedId ? 1230 : 1060
            var tile = Tile(
                id: id, kind: .note, title: id == visibleId ? visibleTitle : "Note \(index)",
                frame: TileFrame(x: annexX + 40 + Double(column) * 200, y: y, width: 180, height: 150),
                zPosition: .fromLegacyRank(index + 8), runtimeRef: nil, metadata: TileMetadata(noteId: id))
            tile.zoneId = Fixture.zoneA3
            state.tiles.append(tile)
        }
        let noteTimestamp = Date(timeIntervalSince1970: 1_900_000_000)
        let visibleDescriptor = NoteTile(
            id: visibleId, tileId: visibleId, filename: layout.noteFile(id: visibleId).lastPathComponent,
            title: visibleTitle, createdAt: noteTimestamp, updatedAt: noteTimestamp)
        try store.saveNoteState(NoteState(tiles: [visibleDescriptor]))
        try workspace.save(document)
        try store.saveCanvas(state)
        try fixture.mount()
        let scene = try fixture.requireMounted("keyboard delete")
        let testTrash = fixture.root.appendingPathComponent("Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: testTrash, withIntermediateDirectories: true)
        var trashAttempts = 0
        var trashedFiles: [URL] = []
        scene.delegate.qaTrashNoteBody = { staged in
            trashAttempts += 1
            let stem = staged.deletingPathExtension().lastPathComponent
            var destination = testTrash.appendingPathComponent(staged.lastPathComponent)
            var suffix = 2
            while FileManager.default.fileExists(atPath: destination.path) {
                destination = testTrash.appendingPathComponent("\(stem) \(suffix).\(staged.pathExtension)")
                suffix += 1
            }
            try FileManager.default.moveItem(at: staged, to: destination)
            trashedFiles.append(destination)
            return destination
        }
        let canvas = scene.canvas
        let broker = scene.delegate.qaFocusBroker
        guard !canvas.qaInstalledLayerZoneIds.contains(Fixture.zoneA3),
              canvas.tileView(for: Fixture.noteA3a) == nil else {
            throw Failure(description: "Annex must start unloaded after the production mount")
        }

        let window = KeyableWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = canvas
        window.orderFrontOffscreenForChecks()
        window.makeKey()
        scene.delegate.qaAttachWindowInstallingHotkeyMonitor(window)
        defer {
            scene.delegate.qaRemoveHotkeyMonitor()
            window.orderOut(nil)
            window.contentView = nil
        }

        let annexViewport = CanvasViewport(x: annexX - 80, y: 890, zoom: 1)
        func showAnnex() {
            canvas.setViewport(annexViewport)
            scene.runtime.reconcileHydration()
            canvas.layoutSubtreeIfNeeded()
        }

        func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws {
            guard let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: code), event.window === window else {
                throw Failure(description: "could not create a key event for the fixture window")
            }
            NSApp.sendEvent(event)
        }

        func select(_ id: UUID) throws {
            showAnnex()
            // Zone hydration builds a shown tile's real view over the next run
            // loop turns; until then the canvas holds its loading placeholder.
            let hydrated = Date().addingTimeInterval(10)
            while canvas.tileView(for: id) is DescriptorTileNSView, Date() < hydrated {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                canvas.layoutSubtreeIfNeeded()
            }
            guard let view = canvas.tileView(for: id),
                  canvas.bounds.intersects(view.convert(view.bounds, to: canvas)) else {
                throw Failure(description: "camera did not hydrate and show the note in the Annex")
            }
            let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            AppDelegate.routeTileClickFocus(at: point, in: canvas, focusBroker: broker)
            guard broker.activeSurface == .tile(id), canvas.canvasState.lastActiveTileId == id,
                  window.makeFirstResponder(canvas), window.firstResponder === canvas else {
                throw Failure(description: "could not focus note \(id) through the canvas, focus is \(String(describing: broker.activeSurface))")
            }
        }

        func panAway(from id: UUID) throws {
            canvas.setViewport(bootViewport)
            canvas.layoutSubtreeIfNeeded()
            guard let view = canvas.tileView(for: id),
                  !canvas.bounds.intersects(view.convert(view.bounds, to: canvas)),
                  canvas.canvasState.lastActiveTileId == id else {
                throw Failure(description: "pan must leave a loaded, offscreen last-active note")
            }
        }

        var failures: [String] = []
        func record(_ label: String, _ condition: Bool) {
            print("\(scenario.rawValue): \(condition ? "PASS" : "FAIL") \(label)")
            if !condition { failures.append(label) }
        }

        func noteIsIntact(_ id: UUID) throws -> Bool {
            let saved = try store.loadCanvas().tiles.contains { $0.id == id }
            return canvas.tileRecord(for: id) != nil && saved && store.tryLoadNoteBody(id: id) == bodies[id]
        }

        let backspace = "\u{7f}"
        if scenario == .visibility {
            try select(Fixture.noteA3a)
            try panAway(from: Fixture.noteA3a)
            try key(backspace, code: 51, modifiers: .command)
            record("⌘⌫ preserves the offscreen note tile and body", try noteIsIntact(Fixture.noteA3a))

            try select(staleNavId)
            try panAway(from: staleNavId)
            try key(" ", code: 49, modifiers: .control)
            guard broker.activeSurface == .modal(.navMode) else {
                throw Failure(description: "⌃Space did not reach the production navigation key monitor")
            }
            try key("x", code: 7)
            record("navigation mode X preserves the offscreen note tile and body", try noteIsIntact(staleNavId))
            if broker.activeSurface == .modal(.navMode) { try key("\u{1b}", code: 53) }

            try select(staleVisibleId)
            guard broker.requestFocus(.canvas, reason: .userClick),
                  canvas.canvasState.lastActiveTileId == staleVisibleId else {
                throw Failure(description: "canvas focus must leave the historical tile ID available")
            }
            try key(backspace, code: 51, modifiers: .command)
            record("⌘⌫ preserves a visible note after focus leaves it", try noteIsIntact(staleVisibleId))

            try select(deselectedId)
            canvas.tileSelection.selectOnly(visibleId)
            try key(backspace, code: 51, modifiers: .command)
            let deselectedNoteIntact = try noteIsIntact(deselectedId)
            let selectedNoteIntact = try noteIsIntact(visibleId)
            record("⌘⌫ preserves both notes when selection and focus disagree",
                   deselectedNoteIntact && selectedNoteIntact)
            canvas.tileSelection.clear()
        }

        try select(visibleId)
        guard let note = canvas.tileView(for: visibleId) as? NoteTileNSView,
              let original = bodies[visibleId],
              window.makeFirstResponder(note.textView) else {
            throw Failure(description: "could not focus the visible note editor")
        }
        let draft = "Just typed before deletion.\n"
        note.textView.insertText(draft, replacementRange: NSRange(location: original.utf16.count, length: 0))
        guard note.saveState == .saving, note.textView.string == original + draft,
              store.tryLoadNoteBody(id: visibleId) == original,
              window.makeFirstResponder(canvas) else {
            throw Failure(description: "the final edit must still be pending when the delete shortcut runs")
        }
        let savedTileBeforeDelete = fixture.readProjectFile(Fixture.projectA1).canvas?.tiles.first { $0.id == visibleId }
        guard let savedTileBeforeDelete else {
            throw Failure(description: "the note must have a record in canvas.json before deletion")
        }
        let latestText = original + draft

        if scenario == .saveFailure {
            let canvasFileName = layout.canvasFile.lastPathComponent
            StoreFileWriter.install(.init(fault: .failFrom(1), scope: layout.stateRoot,
                                          matching: { $0.lastPathComponent == canvasFileName }))
            defer { StoreFileWriter.uninstall() }
            try key(backspace, code: 51, modifiers: .command)
            guard StoreFileWriter.trace.contains(where: { $0.mutation == .write && $0.outcome == .failed }) else {
                throw Failure(description: "⌘⌫ did not reach the injected canvas write failure")
            }
            let diskTile = fixture.readProjectFile(Fixture.projectA1).canvas?.tiles.first { $0.id == visibleId }
            guard diskTile == savedTileBeforeDelete else {
                throw Failure(description: "failed canvas write changed the persisted note tile")
            }
            guard store.tryLoadNoteBody(id: visibleId) == latestText else {
                throw Failure(description: "canvas still contains the tile after the failed write, but its latest active note body is gone")
            }
            guard let liveNote = canvas.tileView(for: visibleId) as? NoteTileNSView,
                  liveNote.textView.string == latestText,
                  try store.loadNoteState().tiles.contains(where: { $0.id == visibleId && $0.tileId == visibleId }) else {
                throw Failure(description: "failed canvas write removed the live note or its index entry")
            }
            guard trashAttempts == 0 else {
                throw Failure(description: "failed canvas write sent a note to Trash")
            }
            print("\(scenario.rawValue): PASS the failed canvas write preserved the tile, index, and latest body")
            return
        }

        try key(backspace, code: 51, modifiers: .command)
        let removedFromDisk = fixture.readProjectFile(Fixture.projectA1).canvas?.tiles.contains { $0.id == visibleId } == false
        record("⌘⌫ removes the visible focused note tile", canvas.tileRecord(for: visibleId) == nil && removedFromDisk)
        let recoveryURL = testTrash.appendingPathComponent("\(visibleTitle).md")
        let recoveredBytes = try? Data(contentsOf: recoveryURL)
        record("Trash receives the note under its title with the latest bytes",
               recoveredBytes == Data(latestText.utf8) && store.tryLoadNoteBody(id: visibleId) == nil)
        let indexedAfterDelete = try store.tryLoadNoteState()?.tiles.contains(where: { $0.id == visibleId }) ?? false
        record("the deleted note no longer has an active index entry", !indexedAfterDelete)
        if scenario == .recovery {
            let undoMenuItem = NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
            guard window.firstResponder === canvas, canvas.validateMenuItem(undoMenuItem) else {
                throw Failure(description: "note deletion did not hand keyboard focus to the canvas with Undo available")
            }
            try key("z", code: 6, modifiers: .command)
            let restoredTile = fixture.readProjectFile(Fixture.projectA1).canvas?.tiles.first { $0.id == visibleId }
            guard let restored = canvas.tileView(for: visibleId) as? NoteTileNSView,
                  restoredTile?.zoneId == savedTileBeforeDelete.zoneId,
                  restoredTile?.frame == savedTileBeforeDelete.frame else {
                let status = scene.delegate.qaWorkspaceManagementMessage ?? "no workspace message"
                throw Failure(description: "⌘Z did not restore the note tile at its saved world frame. \(status)")
            }
            guard restored.textView.string == latestText,
                  store.tryLoadNoteBody(id: visibleId) == latestText,
                  try store.loadNoteState().tiles.contains(where: { $0.id == visibleId && $0.tileId == visibleId }) else {
                throw Failure(description: "⌘Z did not restore the latest note body and index entry")
            }
            guard failures.isEmpty else { throw Failure(description: failures.joined(separator: ", ")) }
            print("\(scenario.rawValue): PASS ⌘Z restores the tile, index, and latest body")

            try key("Z", code: 6, modifiers: [.command, .shift])
            guard canvas.tileRecord(for: visibleId) == nil,
                  fixture.readProjectFile(Fixture.projectA1).canvas?.tiles.contains(where: { $0.id == visibleId }) == false,
                  store.tryLoadNoteBody(id: visibleId) == nil,
                  try store.tryLoadNoteState()?.tiles.contains(where: { $0.id == visibleId }) != true,
                  let redoneTrashURL = trashedFiles.last,
                  try Data(contentsOf: redoneTrashURL) == Data(latestText.utf8) else {
                throw Failure(description: "⌘⇧Z did not re-delete the tile and leave its latest body in Trash")
            }
            print("\(scenario.rawValue): PASS ⌘⇧Z removes the restored note and leaves its latest body in Trash")
            return
        }

        guard failures.isEmpty else { throw Failure(description: failures.joined(separator: ", ")) }
    }
}
