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

    static func run() -> Int32 {
        do {
            try check()
            return 0
        } catch {
            fputs("visible-tile-delete-check: \(error)\n", stderr)
            return 1
        }
    }

    private static func check() throws {
        guard ProcessInfo.processInfo.environment["CONTINUUM_APP_SUPPORT"] != nil else {
            throw Failure(description: "CONTINUUM_APP_SUPPORT is required for an isolated mount")
        }
        let unpin = QADefaultsPin.pin([
            DeleteConfirmPolicy.userDefaultsKey: DeleteConfirmPolicy.runtimes.rawValue,
            ZoneHydrationBudgetConfig.maxLiveZonesKey: ZoneHydrationBudgetConfig.defaultMaxLiveZones,
        ])
        defer { unpin() }

        let fixture = try Fixture(label: "visible-tile-delete")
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
                id: id, kind: .note, title: "Note \(index)",
                frame: TileFrame(x: annexX + 40 + Double(column) * 200, y: y, width: 180, height: 150),
                zPosition: .fromLegacyRank(index + 8), runtimeRef: nil, metadata: TileMetadata(noteId: id))
            tile.zoneId = Fixture.zoneA3
            state.tiles.append(tile)
        }
        try workspace.save(document)
        try store.saveCanvas(state)
        try fixture.mount()
        let scene = try fixture.requireMounted("keyboard delete")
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
            print("visible-tile-delete-check: \(condition ? "PASS" : "FAIL") \(label)")
            if !condition { failures.append(label) }
        }

        func noteIsIntact(_ id: UUID) throws -> Bool {
            let saved = try store.loadCanvas().tiles.contains { $0.id == id }
            return canvas.tileRecord(for: id) != nil && saved && store.tryLoadNoteBody(id: id) == bodies[id]
        }

        let backspace = "\u{7f}"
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
        try key(backspace, code: 51, modifiers: .command)
        let removedFromDisk = try !store.loadCanvas().tiles.contains { $0.id == visibleId }
        record("⌘⌫ removes the visible focused note tile", canvas.tileRecord(for: visibleId) == nil && removedFromDisk)
        let recoveryURL = layout.stateRoot.appendingPathComponent("deleted-notes", isDirectory: true)
            .appendingPathComponent(layout.noteFile(id: visibleId).lastPathComponent)
        let recovered = try? String(contentsOf: recoveryURL, encoding: .utf8)
        record("the deleted note body and its pending edit are recoverable byte for byte",
               recovered == original + draft && store.tryLoadNoteBody(id: visibleId) == nil)

        guard failures.isEmpty else { throw Failure(description: failures.joined(separator: ", ")) }
    }
}
