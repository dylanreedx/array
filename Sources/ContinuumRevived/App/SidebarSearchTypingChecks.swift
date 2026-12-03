import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

@MainActor
enum SidebarSearchTypingChecks {
    static func run() throws -> String {
        typealias Q = QuickHideChecks
        Q.acceptFirstMouseEverywhere()
        let suiteName = "dev.arrayapp.qa.sidebar-search.\(UUID())"
        guard let defaults = QAIsolatedDefaults(isolatedSuiteName: suiteName) else {
            throw Q.Failure(description: "could not isolate sidebar search defaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        WorkspaceSidebarConfig.setScope(.all, defaults: defaults)

        let frame = NSRect(x: 0, y: 0, width: 840, height: 560)
        let window = Q.KeyWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        let content = NSView(frame: frame)
        let width = CGFloat(WorkspaceSidebarConfig.defaultWidth)
        let sidebar = WorkspaceSidebarView(
            frame: NSRect(x: 0, y: 0, width: width, height: frame.height), inboxDefaults: defaults)
        let canvas = CanvasNSView(canvasState: CanvasState(
            viewport: CanvasViewport(x: 0, y: 0, zoom: 1), tiles: [], groups: [], lastActiveTileId: nil),
            showsZoneChrome: false)
        canvas.autoLayoutDefaults = defaults
        canvas.frame = NSRect(x: width, y: 0, width: frame.width - width, height: frame.height)
        content.addSubview(sidebar)
        content.addSubview(canvas)
        window.contentView = content
        window.orderFrontOffscreenForChecks()
        window.makeKey()
        defer { window.orderOut(nil) }

        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("array-sidebar-search-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let delegate = AppDelegate()
        delegate.qaSettingsDefaults = defaults
        delegate.agentSupervisor = AgentSupervisor(
            store: AgentStore(applicationSupportDirectory: support),
            makeRunner: { _ in ScriptedAgentRunner(script: []) }, idleSessionDefaults: defaults)
        delegate.qaInstallCanvasForChecks(canvas)
        delegate.qaInstallWorkspaceSidebar(sidebar)
        delegate.qaAttachWindowInstallingHotkeyMonitor(window)
        delegate.qaInstallTileFocusMonitor()
        defer {
            delegate.qaRemoveTileFocusMonitor()
            delegate.qaRemoveHotkeyMonitor()
        }
        try Q.expect(delegate.qaFocusBroker.requestFocus(.canvas, reason: .userClick) && window.firstResponder === canvas,
                     "canvas must start focused")

        let inbox = sidebar.inboxForQA
        let matching = UUID()
        let other = UUID()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        inbox.reload(rows: [
            AgentInboxRow(id: matching, title: "Orchid renderer", state: .working, createdAt: now),
            AgentInboxRow(id: other, title: "Juniper parser", state: .working, createdAt: now),
        ])
        content.layoutSubtreeIfNeeded()
        inbox.layoutForQA()
        try Q.expect(Set(inbox.rowIdsForQA) == [matching, other], "fixture must show both rows before searching")

        let field = inbox.searchFieldViewForQA
        // Click once to enter the field, then click again to position the caret.
        // The first release can be handled inside AppKit's text tracking loop.
        try Q.click(field)
        try Q.click(field)
        let responderAfterClick = String(describing: window.firstResponder)
        try Q.key(31, "o", in: window)
        try Q.key(15, "r", in: window)
        try Q.expect(inbox.searchQueryForQA == "or" && inbox.rowIdsForQA == [matching],
                     "click → type ‘or’ must filter to Orchid (query ‘\(inbox.searchQueryForQA)’, rows \(inbox.rowIdsForQA), responder after click \(responderAfterClick))")
        try Q.key(51, "\u{7f}", in: window)
        try Q.key(51, "\u{7f}", in: window)
        try Q.expect(inbox.searchQueryForQA.isEmpty && Set(inbox.rowIdsForQA) == [matching, other],
                     "deleting the query in the field must restore both rows")
        try Q.click(canvas)
        try Q.expect(window.firstResponder === canvas, "clicking the canvas must return keyboard focus to it")
        return "SidebarSearchTyping: window mouse and key events filtered 2 rows to 1, deleting restored 2, and clicking the canvas returned focus"
    }
}
