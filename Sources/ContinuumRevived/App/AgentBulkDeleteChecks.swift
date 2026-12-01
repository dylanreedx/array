import AppKit
import ContinuumRevivedCore
import Foundation

/// `--agent-bulk-delete-check` — a cleanup of subagent rows never takes their
/// lead, and a Delete can be taken back.
///
/// On 2026-11-30 a lead with 223 subagents was deleted along with a cleanup of
/// subagent rows: the lead's row stayed selected while others were ⌘-clicked,
/// and Delete erased its record.
///
/// Every gesture is a real mouse or key event through `NSApp.sendEvent`, on the
/// production sidebar with the app's own handlers: click, ⌘-click, ⇧-click, the
/// bulk bar's Actions popover, the row menu, ⌘Z.
@MainActor
enum AgentBulkDeleteChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) throws {
        if !condition() { throw Failure(description: message()) }
    }

    private static func eventually(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Failure(description: "timed out: \(what)")
    }

    private static let reply = "bulk-delete-sentinel: the lead's reply that must come back"

    static func run() async throws -> String {
        guard ProcessInfo.processInfo.environment["CONTINUUM_APP_SUPPORT"] != nil else {
            throw Failure(description: "refusing to run without CONTINUUM_APP_SUPPORT")
        }
        let h = try QuickHideChecks.makeHarness(name: "bulk-delete")
        defer { h.tearDown() }
        let delegate = h.delegate
        let supervisor = delegate.qaAgentSupervisor
        let inbox = h.inbox
        inbox.presentsPopoversOffscreenForQA = true
        inbox.undoToastDuration = 120
        // The app builds the real dialog; only the click on it is the check's.
        var dialogs: [(title: String, text: String)] = []
        var dialogFaults: [String] = []
        delegate.qaDeleteAlertRunner = { alert in
            dialogs.append((alert.messageText, alert.informativeText))
            let name = "dialog-\(dialogs.count)"
            do { try render(alert, name, into: QuickHideChecks.sheetDirectory) }
            catch { dialogFaults.append("\(name): \(error)") }
            guard let index = alert.buttons.firstIndex(where: { $0.title == "Delete" }) else {
                dialogFaults.append("\(name) has no Delete button: \(alert.buttons.map(\.title))")
                return .alertFirstButtonReturn
            }
            return NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index)
        }

        func spawn(_ name: String, parent: AgentID? = nil) -> AgentID {
            supervisor.spawn(
                role: nil, prompt: nil, cwd: h.fixture.pbRoot, harness: .pi,
                model: "openai-codex/gpt-5.6-sol", thinking: "high",
                projectId: h.fixture.projectPb, projectRoot: h.fixture.pbRoot,
                parentAgentID: parent, displayName: name)
        }
        let lead = spawn("Profiler lead")
        let helpers = (1...5).map { spawn("Reader \($0)", parent: lead) }
        func onDisk(_ id: AgentID) -> Bool {
            FileManager.default.fileExists(atPath: AgentStore(smokeTest: false).layout.agentFile(id: id).path)
        }
        func refresh() {
            delegate.qaRefreshAgentSurfaces()
            inbox.layoutForQA()
        }
        // The lead has a turn on record, written by the app's own persistence.
        supervisor.setEventsPresented(true, for: lead)
        supervisor.qaDeliver(.turnStarted(threadId: AgentSupervisor.threadId(for: lead), turnId: "1"), to: lead)
        supervisor.qaDeliver(.contentDelta(threadId: AgentSupervisor.threadId(for: lead), turnId: "1", streamKind: .assistant, delta: reply), to: lead)
        supervisor.qaDeliver(.turnCompleted(threadId: AgentSupervisor.threadId(for: lead), turnId: "1", outcome: .completed, errorMessage: nil), to: lead)
        await supervisor.qaWaitForTranscriptPersistence(for: lead)
        await supervisor.qaSaveTranscript(for: lead)
        // The SAVED archive holds the reply: what a restore must bring back.
        func awaitSavedReply(_ what: String) async throws {
            for _ in 0..<300 {
                if await supervisor.qaSavedTranscriptContains(reply, for: lead) { return }
                await supervisor.qaSaveTranscript(for: lead)
                try await Task.sleep(for: .milliseconds(20))
            }
            throw Failure(description: "timed out: \(what) (blocked=\(supervisor.qaTranscriptPersistenceIsBlocked(lead)) released=\(supervisor.isTranscriptReleased(lead)))")
        }
        try await awaitSavedReply("the lead's transcript is saved")
        inbox.setScope(.all)
        refresh()

        func row(_ id: AgentID) throws -> NSView {
            inbox.layoutForQA()
            guard let index = inbox.tableRowForQA(agentId: id.rawValue) else {
                throw Failure(description: "\(supervisor.records[id]?.displayName ?? "?") has no row — \(inbox.titlesForQA)")
            }
            inbox.tableForQA.scrollRowToVisible(index)
            guard let view = inbox.tableForQA.view(atColumn: 0, row: index, makeIfNecessary: true) else {
                throw Failure(description: "row \(index) has no view")
            }
            inbox.layoutForQA()
            return view
        }
        /// The row's lower left, clear of its hover buttons and fold control.
        func click(_ id: AgentID, _ flags: NSEvent.ModifierFlags = []) throws {
            let view = try row(id)
            try QuickHideChecks.click(view, at: NSPoint(x: view.bounds.width * 0.4, y: view.bounds.midY), flags: flags)
            inbox.layoutForQA()
        }
        func selected() -> Set<UUID> { Set(inbox.qaSelectedAgentIdsForQA) }
        func pickInList(_ title: String) throws {
            guard let list = inbox.rowMenuListForQA ?? inbox.bulkChoiceListForQA else {
                throw Failure(description: "no choice popover is open to pick '\(title)'")
            }
            list.layoutSubtreeIfNeeded()
            let rows = QuickHideChecks.views(in: list) {
                $0 is NSControl && ($0.accessibilityLabel() ?? "").hasPrefix(title)
            }
            guard let item = rows.first else {
                throw Failure(description: "the popover has no '\(title)' — \(list.qaItems.map(\.title))")
            }
            try QuickHideChecks.click(item)
            inbox.layoutForQA()
        }
        func bulkDelete() throws {
            guard let button = inbox.bulkActionButtonForQA as? ChoiceButton else { throw Failure(description: "no bulk bar") }
            button.presentsOffscreenForQA = true
            try QuickHideChecks.click(button)
            try pickInList("Delete")
        }
        var undoState = ""
        func undo() throws {
            let toast = inbox.undoToastTextForQA
            // A closed offscreen popover leaves this inactive app with no key window;
            // a person's window is key again, as a click would make it.
            inbox.window?.makeKey()
            try QuickHideChecks.pressUndo(inbox)
            undoState = "toast before='\(toast)' after='\(inbox.undoToastTextForQA)' keyIsHarness=\(NSApp.keyWindow === inbox.window) key=\(String(describing: NSApp.keyWindow)) restorable=\(helpers.prefix(2).map { supervisor.isRestorableDeleted($0) })"
        }

        // (a) Open the lead, then ⌘-click subagents: the lead is still selected.
        try click(lead)
        refresh()
        try click(helpers[0], .command)
        try click(helpers[1], .command)
        try expect(selected() == Set([lead, helpers[0], helpers[1]].map(\.rawValue)),
                   "precondition: the opened lead stays in the ⌘-selection — got \(selected().count): \(inbox.titlesForQA)")
        try bulkDelete()
        try expect(supervisor.records[lead] != nil && onDisk(lead),
                   "(a) THE LEAD WAS DELETED by a cleanup of its subagents — \(String(describing: dialogs.last))")
        try expect(supervisor.records[helpers[0]] == nil && supervisor.records[helpers[1]] == nil,
                   "(a) the two chosen subagents are deleted")
        try expect(dialogs.last.map { $0.title == "Delete 2 agents?" && $0.text.contains("• Reader 1") && $0.text.contains("• Reader 2")
                       && $0.text.contains("Kept, because subagents are selected: Profiler lead.") } == true,
                   "(a) the dialog names who goes and who is kept — \(String(describing: dialogs.last))")
        try expect(inbox.undoToastTextForQA.contains("kept lead Profiler lead"),
                   "(a) the notice says the lead was kept — '\(inbox.undoToastTextForQA)'")
        QuickHideChecks.photograph(h.sidebar, "undo-notice")
        try undo()
        for _ in 0..<300 where supervisor.records[helpers[0]] == nil || supervisor.records[helpers[1]] == nil { try await Task.sleep(for: .milliseconds(10)) }
        try expect(supervisor.records[helpers[0]] != nil && supervisor.records[helpers[1]] != nil, "(a) after ⌘Z: \(undoState); now restorable=\(helpers.prefix(2).map { supervisor.isRestorableDeleted($0) }) deleted=\(supervisor.deletedAgents().map(\.displayName))")
        try await eventually("(a) ⌘Z restores both subagents") {
            supervisor.records[helpers[0]] != nil && supervisor.records[helpers[1]] != nil
        }
        refresh()
        try expect(supervisor.records[helpers[0]]?.parentAgentID == lead, "(a) a restored subagent is still the lead's")

        // The same through a ⇧-range and the row menu.
        inbox.clearSelectionForQA()
        try click(lead)
        refresh()
        try click(helpers[2], .shift)
        try expect(selected().contains(lead.rawValue) && selected().count > 1,
                   "precondition: a ⇧-range from the lead includes it — got \(selected().count)")
        let ranged = selected()
        let inRange = try row(helpers[2])
        try QuickHideChecks.rightClick(inRange, at: NSPoint(x: inRange.bounds.width * 0.4, y: inRange.bounds.midY))
        try pickInList("Delete")
        try expect(supervisor.records[lead] != nil && onDisk(lead), "(a) the row menu's Delete took the lead out of a ⇧-range")
        try expect(ranged.subtracting([lead.rawValue]).allSatisfy { supervisor.records[AgentID(rawValue: $0)] == nil },
                   "(a) every subagent in the range is deleted")
        try undo()
        try await eventually("(a) ⌘Z restores the range") {
            ranged.allSatisfy { supervisor.records[AgentID(rawValue: $0)] != nil }
        }
        refresh()

        // (b) The lead chosen by itself is deleted, says what it leads, and returns.
        inbox.clearSelectionForQA()
        try click(lead)
        refresh()
        let tileBefore = supervisor.records[lead]?.tileId
        try expect(tileBefore != nil, "precondition: opening the lead gave it a tile")
        let alone = try row(lead)
        try QuickHideChecks.rightClick(alone, at: NSPoint(x: alone.bounds.width * 0.4, y: alone.bounds.midY))
        try pickInList("Delete")
        try expect(supervisor.records[lead] == nil && !onDisk(lead), "(b) a lead chosen by itself is deleted")
        try expect(h.fixture.canvas.tileRecord(for: tileBefore!) == nil, "(b) its tile closed")
        let dialog = dialogs.last?.text ?? ""
        try expect(dialog.contains("Profiler lead (leads 5 subagents)") && dialog.contains("Their tiles close")
                    && !dialog.contains("stays on the canvas") && !dialog.contains("record is removed"),
                   "(b) the dialog says what really happens — '\(dialog)'")
        try undo()
        try await eventually("(b) ⌘Z restores the lead") { supervisor.records[lead] != nil }
        try await eventually("(b) the lead's tile is back") { supervisor.records[lead]?.tileId == tileBefore }
        try await awaitSavedReply("(b) THE TRANSCRIPT came back with it")
        try expect(onDisk(lead) && helpers.allSatisfy { supervisor.records[$0]?.parentAgentID == lead },
                   "(b) the record is on disk and still leads its subagents")
        try expect(!supervisor.isAgentRespawnSuppressed(forTile: tileBefore!), "(b) the restored tile is not tombstoned")
        refresh()

        // Later: the notice gone and the app relaunched, the command center restores it.
        inbox.clearSelectionForQA()
        let again = try row(lead)
        try QuickHideChecks.rightClick(again, at: NSPoint(x: again.bounds.width * 0.4, y: again.bounds.midY))
        try pickInList("Delete")
        try expect(supervisor.records[lead] == nil, "(c) deleted again")
        // A new app over the same stores: new delegate, supervisor and sidebar.
        let after = try QuickHideChecks.makeHarness(name: "bulk-delete-relaunch")
        defer { after.tearDown() }
        let relaunched = after.delegate.qaAgentSupervisor
        relaunched.restore()
        after.delegate.qaRefreshAgentSurfaces()
        try expect(relaunched.records[lead] == nil, "(c) a relaunch does not bring a deleted agent back by itself")
        // ⌘K needs the app's main window; an offscreen one, never the screen.
        let main = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 900), styleMask: [.borderless], backing: .buffered, defer: true)
        if QuickHideChecks.sheetDirectory != nil {
            main.contentView = after.fixture.canvas
            main.orderFrontOffscreenForChecks()
        }
        after.delegate.qaAttachWindowForOfflineCheck(main)
        guard let commandK = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: main.windowNumber, context: nil, characters: "k", charactersIgnoringModifiers: "k",
            isARepeat: false, keyCode: 40) else { throw Failure(description: "(c) no ⌘K event") }
        // A restored sidebar leaves a text field focused, where app chords are
        // withheld; the user presses ⌘K from the canvas.
        after.window.makeFirstResponder(after.fixture.canvas)
        try expect(after.delegate.handleHotkey(commandK), "(c) ⌘K is handled")
        guard let palette = after.delegate.qaShownProfilePalette else { throw Failure(description: "(c) ⌘K opened no command center") }
        palette.typeForQA("deleted profiler")
        try expect(palette.filteredDisplayNamesForQA == ["Restore Profiler lead"],
                   "(c) the command center offers the restore — got \(palette.filteredDisplayNamesForQA)")
        QuickHideChecks.photograph(after.fixture.canvas, "restore-in-command-center", panel: palette.panelViewForQA)
        try expect(palette.keyForQA(keyCode: 36), "(c) Return runs it")
        try await eventually("(c) the command center restores the lead") { relaunched.records[lead] != nil }
        var restoredText = false
        for _ in 0..<300 where !restoredText {
            restoredText = await relaunched.qaSavedTranscriptContains(reply, for: lead)
            if !restoredText { try await Task.sleep(for: .milliseconds(10)) }
        }
        try expect(restoredText, "(c) with its transcript")

        // (d) An agent the idle-record archive holds: Delete used to erase that
        // copy too. It must move aside and come back like any other.
        let shelved = spawn("Shelved reader")
        let store = AgentStore(smokeTest: false)
        try store.archive(id: shelved)
        try expect(!onDisk(shelved), "(d) precondition: only the archived copy is on disk")
        try expect(supervisor.delete(shelved).recordDeleted, "(d) an archived record can be deleted")
        try expect(!FileManager.default.fileExists(atPath: store.layout.archivedAgentFile(id: shelved).path)
                    && FileManager.default.fileExists(atPath: store.layout.deletedAgentFile(id: shelved).path),
                   "(d) THE ARCHIVED COPY WAS ERASED instead of moved aside")
        let back = await supervisor.restoreDeleted(shelved)
        try expect(back?.displayName == "Shelved reader" && onDisk(shelved), "(d) and it restores")

        try expect(dialogs.count >= 4 && dialogFaults.isEmpty, "the real dialog renders every time — \(dialogs.count) shown, \(dialogFaults)")

        return "AgentBulkDelete passed: a ⌘-selection and a ⇧-range holding a lead delete only the subagents and name the kept lead; "
            + "a lead chosen alone is deleted after saying what it leads; ⌘Z returns record, tile and transcript; "
            + "after the notice the command center restores it, and a relaunch never does so by itself; "
            + "the dialog says tiles close; an archived record moves aside instead of being erased"
    }

    /// Lays out the real alert in light and dark, never on screen, checks its
    /// words are inside it, and pictures it when a folder was given.
    private static func render(_ alert: NSAlert, _ name: String, into directory: String?) throws {
        for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            alert.window.appearance = NSAppearance(named: appearance)
            alert.layout()
            alert.window.orderFrontOffscreenForChecks()
            guard let view = alert.window.contentView else { throw Failure(description: "the alert has no view") }
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            for text in [alert.messageText, alert.informativeText] {
                guard let field = QuickHideChecks.views(in: view, where: { ($0 as? NSTextField)?.stringValue == text }).first,
                      !field.isHiddenOrHasHiddenAncestor, field.frame.height > 0 else {
                    throw Failure(description: "'\(text.prefix(40))' is not drawn in \(suffix)")
                }
            }
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds),
                  let context = NSGraphicsContext(bitmapImageRep: rep) else { throw Failure(description: "could not picture the alert") }
            // The window's material is not part of the view's drawing: paint its colour first.
            NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                NSColor.windowBackgroundColor.setFill()
                NSRect(origin: .zero, size: view.bounds.size).fill()
                NSGraphicsContext.restoreGraphicsState()
                view.cacheDisplay(in: view.bounds, to: rep)
            }
            guard let directory else { alert.window.orderOut(nil); continue }
            let url = URL(fileURLWithPath: directory).appendingPathComponent("\(name)-\(suffix).png")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try rep.representation(using: .png, properties: [:])?.write(to: url)
            alert.window.orderOut(nil)
        }
    }
}
