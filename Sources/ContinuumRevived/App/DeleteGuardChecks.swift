import AppKit
import ContinuumRevivedCore
import Foundation

/// Three deletes that destroyed more than the person agreed to. Each case drives
/// the production path; the two dialogs are answered with real events.
@MainActor
enum DeleteGuardChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(description: message) }
    }

    static func run(only: String?) throws {
        _ = NSApplication.shared
        let cases: [(String, () throws -> Void)] = [
            ("board-return", boardReturn),
            ("helper-result-file", helperResultFile),
            ("bulk-recheck", bulkRecheck),
        ]
        for (name, body) in cases where only == nil || only == name {
            try body()
            print("delete guard ok: \(name)")
        }
        try expect(only == nil || cases.contains { $0.0 == only }, "unknown case \(only ?? "")")
    }

    // MARK: dialogs

    /// Runs `body`, which shows a modal alert, and hands that alert's window to
    /// `answer` once it is up. The window is moved off screen first.
    private static func answeringModal(_ answer: @escaping @MainActor (NSWindow) -> Void,
                                       during body: () -> Void) throws {
        @MainActor final class Seen { var shown = false; var ticksAfter = 0 }
        let seen = Seen()
        let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let window = NSApp.modalWindow else { return }
                if seen.shown {
                    // Still up a second later: the answer closed nothing.
                    seen.ticksAfter += 1
                    if seen.ticksAfter == 20 { NSApp.abortModal() }
                    return
                }
                seen.shown = true
                window.setFrameOrigin(NSPoint(x: -60_000, y: -60_000))
                window.alphaValue = 1
                window.ignoresMouseEvents = false
                window.makeKey()
                answer(window)
                // The event was sent from a timer, so the modal loop needs one
                // of its own to notice that the answer stopped it.
                if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                                 timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                 subtype: 0, data1: 0, data2: 0) {
                    NSApp.postEvent(wake, atStart: false)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        body()
        try expect(seen.shown, "no confirmation dialog appeared")
    }

    private static func pressReturn(in window: NSWindow) {
        guard let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36) else { return }
        NSApp.sendEvent(event)
    }

    private static func button(titled title: String, in view: NSView?) -> NSButton? {
        guard let view else { return nil }
        if let button = view as? NSButton, button.title == title { return button }
        for child in view.subviews { if let found = button(titled: title, in: child) { return found } }
        return nil
    }

    private static func click(_ title: String, in window: NSWindow) {
        window.layoutIfNeeded()
        guard let target = button(titled: title, in: window.contentView) else {
            fputs("delete guard: no button titled \(title)\n", stderr)
            return
        }
        let point = target.convert(NSPoint(x: target.bounds.midX, y: target.bounds.midY), to: nil)
        func mouse(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
        }
        // The check app is never active, so let this button take the first click.
        if let method = class_getInstanceMethod(type(of: target), #selector(NSView.acceptsFirstMouse(for:))) {
            let always: @convention(block) (NSView, NSEvent?) -> Bool = { _, _ in true }
            method_setImplementation(method, imp_implementationWithBlock(always))
        }
        // The button's tracking loop takes the mouse-up from the queue.
        NSApp.postEvent(mouse(.leftMouseUp), atStart: false)
        NSApp.sendEvent(mouse(.leftMouseDown))
        if let up = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .modalPanel, dequeue: true) {
            NSApp.sendEvent(up)
        }
    }

    // MARK: D4

    // NOT YET A WITNESS for the Return key: this case also passes with the old
    // button order, because the synthetic Return never reaches the dialog of a
    // check app that has no key window. Only the click half is proven.
    private static func boardReturn() throws {
        let fixture = try BoardLibraryChecks.Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.withMountedScene { canvas, _, spawner, _, _ in
            guard case let .spawned(boardId, tileId) = spawner.spawnBoard(title: "Keep"),
                  let view = canvas.tileView(for: tileId) as? KanbanTileNSView,
                  let delete = view.onDeleteBoard else {
                throw Failure(description: "the production board tile did not mount with a delete action")
            }
            let file = fixture.store.layout.boardFile(id: boardId).path
            try answeringModal({ pressReturn(in: $0) }) { delete(boardId) }
            try expect(FileManager.default.fileExists(atPath: file), "Return on the delete dialog destroyed the board")
            try expect(canvas.tileView(for: tileId) != nil, "Return on the delete dialog closed the board's tile")
            try answeringModal({ click("Delete Board", in: $0) }) { delete(boardId) }
            try expect(!FileManager.default.fileExists(atPath: file), "clicking Delete Board must still delete it")
        }
    }

    // MARK: D5 and D6

    private static func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("delete-guards-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private static func record(_ name: String, cwd: URL, parent: AgentID? = nil) -> AgentRecord {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        return AgentRecord(id: AgentID(rawValue: UUID()), displayName: name, harness: .pi,
                           model: AgentCatalogQAFixture.pi[0], thinking: "none", cwd: cwd.path, projectId: UUID(),
                           parentAgentID: parent, createdAt: now, lastActivityAt: now)
    }

    private static func helperResultFile() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AgentStore(applicationSupportDirectory: root.appendingPathComponent("support"))
        let lead = record("lead", cwd: root)
        var helper = record("helper", cwd: root, parent: lead.id)
        helper.spawnResultHandle = "helper-result"
        try store.upsert(lead)
        try store.upsert(helper)
        let result = SpawnResultFile.url(parentCwd: root.path, handle: "helper-result")
        try FileManager.default.createDirectory(at: result.deletingLastPathComponent(), withIntermediateDirectories: true)
        let body = Data("{\"report\":\"the helper's only copy\"}".utf8)
        try body.write(to: result)
        let supervisor = AgentSupervisor(store: store, makeRunner: { _ in ScriptedAgentRunner(script: []) })
        supervisor.restore()
        try expect(supervisor.archive(helper.id).recordDeleted, "setup: the helper must be deleted")
        try expect((try? Data(contentsOf: result)) == body, "deleting a helper removed its result from the lead's folder")
    }

    private static func bulkRecheck() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AgentStore(applicationSupportDirectory: root.appendingPathComponent("support"))
        let busy = record("starts working", cwd: root)
        let idle = record("stays idle", cwd: root)
        try store.upsert(busy)
        try store.upsert(idle)
        let app = AppDelegate()
        app.agentSupervisor = AgentSupervisor(store: store, makeRunner: { _ in
            ScriptedAgentRunner(script: [.turnStarted(threadId: "guard", turnId: "t1")], holdUntilStopped: true)
        })
        app.agentSupervisor.restore()
        let supervisor = app.agentSupervisor
        defer { supervisor.stop(busy.id, byUser: true) }
        var startedUnderDialog = false
        try answeringModal({ window in
            supervisor.send("start while the dialog is open", to: busy.id)
            startedUnderDialog = supervisor.isRunning(busy.id)
            click("Delete", in: window)
        }) {
            _ = app.performInboxBulkAction(.delete, on: [busy.id.rawValue, idle.id.rawValue])
        }
        try expect(startedUnderDialog, "setup: the agent must be working before Delete is clicked")
        try expect(supervisor.records[idle.id] == nil, "the confirmed idle agent is deleted")
        try expect(supervisor.records[busy.id] != nil, "an agent that started working under the dialog was deleted")
        try expect(supervisor.isRunning(busy.id), "…and its turn was stopped")
    }
}
