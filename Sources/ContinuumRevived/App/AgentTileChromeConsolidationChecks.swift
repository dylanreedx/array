import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// The production tile has one identity/status bar; checkout context lives by
/// the composer in both renderers, appearances, and narrow/wide layouts.
@MainActor
enum AgentTileChromeConsolidationChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }
    private static func expect(_ value: @autoclosure () -> Bool, _ message: String) throws {
        if !value() { throw Failure(description: message) }
    }

    static func run() throws {
        let key = AgentTranscriptCanvasView.rendererEnvironmentKey
        let previous = ProcessInfo.processInfo.environment[key]
        let pointer = ManagedAgentTileNSView.qaPointerInside
        ManagedAgentTileNSView.qaPointerInside = { _ in false }
        defer {
            if let previous { setenv(key, previous, 1) } else { unsetenv(key) }
            ManagedAgentTileNSView.qaPointerInside = pointer
        }
        var failures: [String] = []
        var cases = 0
        for renderer in ["canvas", "list"] {
            setenv(key, renderer, 1)
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                failures += try checkCompletionMarkers(renderer: renderer, appearance: appearance)
                for width: CGFloat in [320, 900] {
                    let (tile, window) = TileChromeCanvasChecks.makeTile(width: width, height: 640, appearance: appearance)
                    defer { window.orderOut(nil) }
                    tile.appendUserPrompt("Inspect the session context layout.")
                    tile.applyBranchContext(AgentRowContext(agentKind: .managed, checkedOutBranch: "array/integration"))
                    tile.ingest(.turnStarted(threadId: "chrome", turnId: "consolidation"))
                    try expect(!tile.qaPageZoomHeaderView.qaTimerIsActive,
                               "the session context must not duplicate the compact activity clock")
                    tile.ingest(.turnCompleted(threadId: "chrome", turnId: "consolidation", outcome: .completed, errorMessage: nil))
                    // Same public property the session observer / status sweep
                    // writes: it used to change only the outer bar, leaving a
                    // visible Configuring label and duplicate title underneath.
                    tile.agentStatus = .done
                    tile.setTitleBarIdentity(title: tile.qaAgentHeaderName, providerModel: tile.chromeSnapshot?.providerModel)
                    tile.wakeChrome()
                    tile.layoutSubtreeIfNeeded()
                    let context = tile.qaPageZoomHeaderView
                    let label = "\(renderer) \(appearance.rawValue) \(width)pt"
                    if context.isDescendant(of: tile.qaPageZoomComposeBackdrop) {
                        failures.append("\(label): session context is crowding the composer")
                    }
                    let root = tile.qaPageZoomContentRoot
                    let contextFrame = context.convert(context.bounds, to: root)
                    let composerFrame = tile.qaPageZoomComposeBackdrop.convert(
                        tile.qaPageZoomComposeBackdrop.bounds, to: root)
                    let contextAboveComposer = root.isFlipped
                        ? contextFrame.maxY <= composerFrame.minY : contextFrame.minY >= composerFrame.maxY
                    if !contextAboveComposer {
                        failures.append("\(label): session context is not under the title bar: \(contextFrame) vs composer \(composerFrame)")
                    }
                    if context.qaBranchFrame.midX <= context.bounds.midX {
                        failures.append("\(label): branch is not on the right: \(context.qaBranchFrame) in \(context.bounds)")
                    }
                    let fields = textFields(in: tile.qaPageZoomContentRoot)
                    if fields.contains(where: { $0.stringValue == tile.qaAgentHeaderName || $0.stringValue == "Configuring" }) {
                        failures.append("\(label): duplicate identity or stale Configuring label is still visible")
                    }
                    try expect(tile.chromeSnapshot?.agentStatus == .done, "\(label): the outer bar ignored the status update")
                    try expect(context.qaBranch?.contains("array/integration") == true
                        && context.qaBranch?.contains("shared") == true, "\(label): shared branch context was lost")
                    for zoom in [AgentPageZoom.default, AgentPageZoom(percent: 150)] {
                        tile.setPageZoom(zoom)
                        tile.layoutSubtreeIfNeeded()
                        let branch = context.qaBranchFrame
                        try expect(context.bounds.insetBy(dx: -1, dy: -1).contains(branch),
                                   "\(label) @\(zoom.percent)%: the branch escaped the context strip: \(branch) in \(context.bounds)")
                    }
                    tile.applyBranchContext(AgentRowContext(agentKind: .managed,
                        worktreeBranch: "agent/assigned", checkedOutBranch: "agent/moved"))
                    try expect(tile.chromeSnapshot?.agentStatusLabel == "Done",
                               "\(label): a branch refresh restored a stale operational label")
                    try expect(context.qaBranchIsWarning && context.qaBranch?.contains("agent/moved") == true,
                               "\(label): checkout mismatch warning was lost")
                    tile.applyBranchContext(nil)
                    try expect(context.qaBranch == nil, "\(label): unknown branch must hide the chip")
                    tile.applyAwarenessSignal(AgentSignal(id: "consolidation-push", kind: .gitPushSucceeded,
                        agentID: nil, tileID: tile.tile.id, threadID: nil, occurredAt: Date(), source: .managedRuntime))
                    tile.layoutSubtreeIfNeeded()
                    let badge = context.subviews.flatMap(\.subviews).compactMap { $0 as? AgentSignalBadgeView }.first
                    try expect(!context.isHidden && badge?.isHidden == false && badge?.signal?.kind == .gitPushSucceeded,
                               "\(label): awareness signal was lost when there was no branch")
                    tile.applyAwarenessSignal(nil)
                    try expect(context.isHidden, "\(label): an empty context strip must reclaim its space")
                    if let directory = ProcessInfo.processInfo.environment["AGENT_CHROME_CONSOLIDATION_PNG_DIR"] {
                        // The crowded case: a long branch beside a live status badge.
                        tile.applyBranchContext(AgentRowContext(agentKind: .managed,
                            checkedOutBranch: "agent/investigate-notifications-and-header-layout"))
                        tile.applyAwarenessSignal(AgentSignal(id: "consolidation-capture", kind: .actionRequired,
                            agentID: nil, tileID: tile.tile.id, threadID: nil, occurredAt: Date(), source: .managedRuntime))
                        let url = URL(fileURLWithPath: directory, isDirectory: true)
                        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                        for zoom in [AgentPageZoom(percent: 150), AgentPageZoom.default] {
                            tile.setPageZoom(zoom)
                            tile.layoutSubtreeIfNeeded()
                            let image = try TranscriptViewportClippingChecks.render(tile).image
                            let name = "chrome-\(renderer)-\(appearance == .aqua ? "light" : "dark")-\(Int(width))pt-\(zoom.percent).png"
                            try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                                .write(to: url.appendingPathComponent(name))
                        }
                    }
                    cases += 1
                }
            }
        }
        try expect(failures.isEmpty, failures.joined(separator: "\n"))
        print("agent chrome consolidation: \(cases) renderer/appearance/width cases; one identity/status, checkout context under the title bar")
    }

    private static func checkCompletionMarkers(renderer: String, appearance: NSAppearance.Name) throws -> [String] {
        let mode = appearance == .aqua ? "light" : "dark"
        let label = "\(renderer) \(mode)"
        let (tile, window) = TileChromeCanvasChecks.makeTile(width: 700, height: 360, appearance: appearance)
        defer { window.orderOut(nil) }
        tile.applyBranchContext(AgentRowContext(agentKind: .managed, checkedOutBranch: "main"))
        tile.appendUserPrompt("Verify that trail maps open offline.")
        tile.ingest(.sessionStateChanged(.running))
        tile.ingest(.turnStarted(threadId: "chrome", turnId: "maps"))
        tile.wakeChrome()
        tile.layoutSubtreeIfNeeded()
        try expect(tile.chromeSnapshot?.agentStatusLabel == AgentStatusVocabulary.label(for: .working)
            && tile.qaStatusPillRectInBar()?.isEmpty == false, "\(label): working tile must draw its status pill")

        tile.ingest(.turnCompleted(threadId: "chrome", turnId: "maps", outcome: .completed, errorMessage: nil))
        try expect(tile.agentStatus == .done, "\(label): the completed turn must reach Done")
        func showSignal(_ kind: AgentSignalKind) {
            tile.applyAwarenessSignal(AgentSignal(id: kind.rawValue, kind: kind, agentID: nil,
                tileID: tile.tile.id, threadID: "chrome", occurredAt: Date(), source: .managedRuntime))
            tile.wakeChrome()
            tile.layoutSubtreeIfNeeded()
        }
        func badgeFrame(_ kind: AgentSignalKind) -> NSRect? {
            let context = tile.qaPageZoomHeaderView
            guard let badge = context.subviews.flatMap(\.subviews)
                .compactMap({ $0 as? AgentSignalBadgeView })
                .first(where: { !$0.isHidden && $0.signal?.kind == kind })
            else { return nil }
            return tile.qaUnderBarRect(badge.bounds, in: badge)
        }

        showSignal(.completed)
        let done = tile.qaStatusPillRectInBar()
        let completed = badgeFrame(.completed)
        if renderer == "canvas",
           let directory = ProcessInfo.processInfo.environment["ARRAY_COMPLETION_CHROME_PNG_DIR"] {
            let destination = URL(fileURLWithPath: directory, isDirectory: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            let pixels = try TranscriptViewportClippingChecks.render(tile)
            let crop = CGRect(x: 0, y: 0, width: pixels.width, height: Int(102 * pixels.scale))
            guard let header = pixels.image.cropping(to: crop),
                  let png = NSBitmapImageRep(cgImage: header).representation(using: .png, properties: [:])
            else { throw Failure(description: "\(label): could not capture the tile header") }
            try png.write(to: destination.appendingPathComponent("tile-completion-\(mode).png"))
        }
        let markers = [done, completed].compactMap { $0 }.filter { !$0.isEmpty }
        print("agent completion chrome: \(label), Done=\(String(describing: done)), Completed=\(String(describing: completed))")
        var failures: [String] = []
        if markers.count != 1 || completed?.isEmpty != false {
            failures.append("\(label): unread completion drew \(markers.count) completion markers; expected only Completed")
        }

        // When the viewport has left the context strip above its top edge, the
        // pinned copy of the title bar is the only status surface still visible.
        tile.setStickyHeadTop(120)
        guard let head = tile.qaStickyHeadView else {
            throw Failure(description: "\(label): the pinning fixture did not draw a sticky head")
        }
        func renderPinnedHead() throws -> Data {
            tile.layoutSubtreeIfNeeded()
            guard let bitmap = head.bitmapImageRepForCachingDisplay(in: head.bounds) else {
                throw Failure(description: "\(label): could not allocate a pinned header bitmap")
            }
            head.cacheDisplay(in: head.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else {
                throw Failure(description: "\(label): could not capture the pinned header")
            }
            return png
        }
        let unreadPinned = try renderPinnedHead()
        tile.applyAwarenessSignal(nil)
        let readPinned = try renderPinnedHead()
        tile.layoutSubtreeIfNeeded()
        try expect(tile.qaStatusPillRectInBar()?.isEmpty == false && badgeFrame(.completed) == nil,
            "\(label): clearing the signal must restore the ordinary Done pill")
        tile.agentStatus = nil
        let statuslessPinned = try renderPinnedHead()
        try expect(unreadPinned == readPinned && readPinned != statuslessPinned,
            "\(label): a pinned header beyond the badge must draw Done with or without the unread signal")
        tile.setStickyHeadTop(nil)

        tile.ingest(.turnStarted(threadId: "chrome", turnId: "retry"))
        tile.ingest(.turnCompleted(threadId: "chrome", turnId: "retry", outcome: .failed, errorMessage: "Map check failed."))
        showSignal(.failed)
        try expect(badgeFrame(.failed)?.isEmpty == false && badgeFrame(.completed) == nil
            && tile.chromeSnapshot?.agentStatusLabel != AgentStatusVocabulary.label(for: .done),
            "\(label): a failed turn must draw the Failed badge without a completion marker")
        return failures
    }

    private static func textFields(in view: NSView) -> [NSTextField] {
        guard !view.isHidden else { return [] }
        return (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap { textFields(in: $0) }
    }
}
