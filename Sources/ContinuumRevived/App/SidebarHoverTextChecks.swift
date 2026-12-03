import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore
import Foundation

/// `--sidebar-hover-text-check` — hovering a sidebar row reveals its actions
/// (Share, Snooze, Settle, Pop out, Stop) and must not re-lay-out the row's text:
/// Dylan saw the branch truncate on hover when it fits, which flickered. The
/// pointer is driven through `AgentInboxView.mouseMoved`, the production hover
/// path, in both sidebar layouts. For each row the text frames before and after
/// hover are compared; a long branch must keep the same truncation and fade
/// under the actions instead. A lead's title owns the first line even when
/// Share and the settle nudge occupy the second. An ended lead's failure
/// detail stays available in the hover card while its row shows the clock.
@MainActor
enum SidebarHoverTextChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    private static func expect(_ condition: Bool, _ label: String) throws {
        guard condition else { throw Failure(description: label) }
        print("PASS sidebar hover text: \(label)")
    }

    private final class KeyWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }

    private static func row(_ title: String, branch: String, parent: UUID? = nil) -> AgentInboxRow {
        let now = Date()
        return AgentInboxRow(
            id: UUID(), title: title, projectName: "checkout-web", projectId: UUID(),
            workspaceName: "A", workspaceId: UUID(), state: .ready, lifecycle: .active,
            model: "claude-opus-5-5", branch: branch, elapsed: nil, elapsedStartedAt: nil,
            lastActiveAt: now, depth: parent == nil ? 0 : 1, createdAt: now, parentId: parent,
            harness: "Claude Code", terminalEvent: nil, terminalIsUnread: false, identityColor: nil,
            selfReport: nil, hasTile: true, isPinned: false)
    }

    static func run(snapshotDirectory: URL? = nil) async throws {
        var titleFailures: [String] = []
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            do {
                try checkTitleWidth(appearance: appearance, snapshotDirectory: snapshotDirectory)
            } catch {
                titleFailures.append(String(describing: error))
            }
        }
        guard titleFailures.isEmpty else { throw Failure(description: titleFailures.joined(separator: "\n")) }
        for layout in SidebarLayout.allCases {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                try await runOne(layout: layout, appearance: appearance, snapshotDirectory: snapshotDirectory)
            }
        }
    }

    private static func checkTitleWidth(appearance: NSAppearance.Name, snapshotDirectory: URL?) throws {
        let theme = appearance == .aqua ? "light" : "dark"
        let now = Date(timeIntervalSince1970: 1_763_000_000)
        let projectID = UUID(uuidString: "00000000-0000-0000-0000-000000000280")!
        func finished(id: UUID, age: TimeInterval) -> AgentInboxRow {
            let ended = now.addingTimeInterval(-age)
            return AgentInboxRow(
                id: id, title: "Audit receipt email", projectName: "checkout-web", projectId: projectID,
                state: .ready, model: "claude-opus-5-5", branch: "checkout/retry", lastActiveAt: ended,
                createdAt: ended.addingTimeInterval(-600), harness: "Claude Code",
                terminalEvent: AgentTerminalEvent(sequence: 1, turnID: "receipt", outcome: .succeeded, endedAt: ended))
        }
        // Both completions have the same clock. The sidebar offers the nudge to
        // the older one, giving us identical first lines with different actions below.
        let nudged = finished(id: UUID(uuidString: "00000000-0000-0000-0000-000000000281")!, age: 601)
        let control = finished(id: UUID(uuidString: "00000000-0000-0000-0000-000000000282")!, age: 600)
        let (inbox, window) = host(width: 280, layout: .defaultLayout, appearance: appearance)
        defer { window.orderOut(nil) }
        inbox.clock = { now }
        inbox.reload(rows: [nudged, control])
        inbox.layoutForQA()
        guard let cell = inbox.ownershipCellForQA(id: nudged.id),
              let referenceCell = inbox.ownershipCellForQA(id: control.id) else {
            throw Failure(description: "\(theme): missing one of the finished rows")
        }
        try hover(cell, in: inbox, window: window)
        if let snapshotDirectory {
            try snapshot(cell, snapshotDirectory, "title-width-\(theme)-hover")
        }
        guard let share = cell.hoverShareButtonForQA, share.bounds.width > 0,
              let nudge = cell.settleNudgeViewForQA, nudge.bounds.width > 0,
              referenceCell.settleNudgeViewForQA == nil,
              let clock = cell.qaGeometry.labels.first(where: { $0.element == "state" }), !clock.isHidden,
              let referenceClock = referenceCell.qaGeometry.labels.first(where: { $0.element == "state" }),
              clock.frame == referenceClock.frame else {
            throw Failure(description: "\(theme): the fixture needs a visible Share, just one All set? nudge, and matching clocks")
        }
        let title = cell.titleFrameForQA
        let reference = referenceCell.titleFrameForQA
        let needed = cell.titleNaturalWidthForQA
        let shareFrame = share.convert(share.bounds, to: cell)
        let nudgeFrame = nudge.convert(nudge.bounds, to: cell)
        try expect(title.midY < min(shareFrame.midY, nudgeFrame.midY),
                   "\(theme): Share and All set? are on the line below the title")
        try expect(reference.width > 0 && abs(title.minX - reference.minX) < 0.5
                    && abs(title.width - reference.width) < 0.5 && title.maxX <= clock.frame.minX
                    && !cell.qaFadedLabelsForQA.contains("title"),
                   "\(theme): hovered title has \(title.width)pt of \(reference.width)pt beside its clock (needs \(needed)pt, faded \(cell.qaFadedLabelsForQA.contains("title")))")
        try expect(!title.intersects(shareFrame) && !title.intersects(nudgeFrame),
                   "\(theme): title \(title) must clear both Share \(shareFrame) and All set? \(nudgeFrame)")
    }

    private static func host(width: CGFloat, layout: SidebarLayout, appearance: NSAppearance.Name) -> (AgentInboxView, NSWindow) {
        let inbox = AgentInboxView(frame: NSRect(x: 0, y: 0, width: width, height: 400))
        inbox.prefersReducedMotion = { true }
        inbox.hoverCardEnabled = false
        inbox.onRevealRow = { _ in }
        inbox.onRowAction = { _, _ in }
        inbox.wiredRowActions = [.share, .settle, .snooze, .popOut, .stopAgent]
        inbox.setSidebarLayoutForQA(layout)
        let window = KeyWindow(contentRect: inbox.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = inbox
        window.orderFrontOffscreenForChecks()
        inbox.setScope(.all)
        return (inbox, window)
    }

    private static func hover(_ cell: AgentInbox96CellView, in inbox: AgentInboxView, window: NSWindow) throws {
        cell.layoutSubtreeIfNeeded()
        let point = cell.convert(NSPoint(x: cell.bounds.midX, y: cell.bounds.midY), to: nil)
        guard let event = NSEvent.mouseEvent(
            with: .mouseMoved, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
        else { throw Failure(description: "could not synthesise a pointer move") }
        inbox.mouseMoved(with: event)
        inbox.layoutForQA()
        cell.layoutSubtreeIfNeeded()
    }

    private static func runOne(layout: SidebarLayout, appearance: NSAppearance.Name, snapshotDirectory: URL?) async throws {
        let tag = "\(layout.rawValue)/\(appearance == .aqua ? "light" : "dark")"
        let (inbox, window) = host(width: 360, layout: layout, appearance: appearance)
        defer { window.orderOut(nil) }
        let fits = row("Fix toggle", branch: "main")
        let long = row("Audit the receipt email path", branch: "checkout/retry-the-receipt-email-after-a-card-decline-on-saved-cards")
        inbox.reload(rows: [(fits, fits.title), (long, long.title)].map { $0.0 })
        inbox.layoutForQA()

        for (name, agent, mustFade) in [("fitting", fits, false), ("long branch", long, true)] {
            guard let cell = inbox.ownershipCellForQA(id: agent.id) else { throw Failure(description: "\(tag): no row for \(name)") }
            cell.layoutSubtreeIfNeeded()
            let before = cell.qaTextFramesForQA
            try expect(cell.qaVisibleActionFramesForQA.isEmpty && cell.qaFadedLabelsForQA.isEmpty,
                "\(tag) \(name): at rest no action shows and no text is faded")
            try hover(cell, in: inbox, window: window)
            let actions = cell.qaVisibleActionFramesForQA
            try expect(!actions.isEmpty, "\(tag) \(name): hovering shows the row's actions")
            try expect(cell.qaTextFramesForQA == before,
                "\(tag) \(name): hover leaves every text frame as it was (\(before) -> \(cell.qaTextFramesForQA))")
            if mustFade {
                try expect(cell.qaFadedLabelsForQA.contains("branch"),
                    "\(tag) \(name): the long branch fades under the actions")
            } else {
                try expect(cell.qaFadedLabelsForQA.isEmpty,
                    "\(tag) \(name): text that fits is not faded (\(cell.qaFadedLabelsForQA))")
            }
            if let directory = snapshotDirectory { try snapshot(cell, directory, "\(name.replacingOccurrences(of: " ", with: "-"))-\(tag.replacingOccurrences(of: "/", with: "-"))-hover") }
            inbox.mouseExited(with: NSEvent.mouseEvent(
                with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!)
            inbox.layoutForQA(); cell.layoutSubtreeIfNeeded()
            try expect(cell.qaTextFramesForQA == before, "\(tag) \(name): leaving restores the same frames")
        }

        let now = Date()
        let ended = now.addingTimeInterval(-120)
        let detail = "Bundle verification returned exit 7."
        var failed = AgentInboxRow(
            id: UUID(), title: "Verify the signed bundle", state: .failed,
            lastActiveAt: ended, createdAt: ended.addingTimeInterval(-300),
            terminalEvent: AgentTerminalEvent(sequence: 1, turnID: "bundle", outcome: .failed, endedAt: ended))
        failed.failureDetail = detail
        inbox.clock = { now }
        inbox.reload(rows: [failed])
        inbox.layoutForQA()
        guard let failedCell = inbox.ownershipCellForQA(id: failed.id) else {
            throw Failure(description: "\(tag): no completed lead row")
        }
        try expect(failedCell.clockTextForQA == "2m ago" && failedCell.reportPillForQA == nil
                    && !failedCell.visibleTextForQA.contains(where: { $0.contains(detail) }),
                   "\(tag): a failed lead's row shows only its completion clock")

        inbox.hoverCardEnabled = true
        inbox.hoverCardScheduler = { _, work in work(); return {} }
        try expect(inbox.hoverRowForQA(id: failed.id) && inbox.isHoverCardVisibleForQA
                    && inbox.hoverCardLinesForQA.contains(where: { $0.contains(detail) }),
                   "\(tag): the failure detail is in the actual hover card")
    }

    private static func snapshot(_ view: NSView, _ directory: URL, _ name: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw Failure(description: "could not render \(name)")
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw Failure(description: "could not encode \(name) as PNG")
        }
        try data.write(to: directory.appendingPathComponent(name + ".png"))
    }
}
