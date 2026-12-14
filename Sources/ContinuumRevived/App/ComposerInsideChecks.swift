import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// `--composer-inside-check`: the managed agent tile's composer is ONE object
/// (the "Inside" direction from the 2026-12-01 composer round).
///
/// Drives a real `ManagedAgentTileNSView` installed on a real canvas, in an
/// off-screen window, through its production presentation path (turn
/// snapshots, typing through the text system, dictation settings):
///
/// 1. the controls row and every control on it sit inside the box's frame;
/// 2. at rest nothing draws an outline (box, editor, pickers, mic), and the
///    pickers paint no fill; focusing the editor puts the focus ring on the box;
/// 3. Stop is the neutral circle, never the failed red;
/// 4. the mic is always there while dictation is offered and fits: alone on
///    an empty draft, with Send beside it once text is typed, with Stop
///    beside it while working (draft or not);
/// 5. the busy draft's split Steer control: Stop, then one accent capsule with
///    the menu chevron inside it, and the chevron opens Array's choice menu;
/// 6. narrow tiles collapse the harness to its mark before the model loses
///    its name;
/// 7. the stall bar's Retry/Stop chips are a visible step off the box's fill.
@MainActor
enum ComposerInsideChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    private final class KeyableFixtureWindow: NSWindow {
        override var canBecomeKey: Bool { true }
    }

    static func run() throws -> String {
        func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
            if try !condition() { throw Failure(description: "composer inside: " + message) }
        }

        let suiteName = "continuum.qa.composerInside.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else { throw Failure(description: "no defaults suite") }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        ComposerDictationController.defaults = defaults
        ComposerDictationController.qaEngineFactory = { FakeDictationEngine() }
        defer {
            ComposerDictationController.qaEngineFactory = nil
            ComposerDictationController.defaults = .standard
        }
        defaults.set(true, forKey: DictationConfig.enabledKey)

        let tileId = UUID(uuidString: "00000000-0000-0000-0000-0000000C1501")!
        let tile = Tile(
            id: tileId, kind: .managedAgent, title: "INSIDE",
            frame: TileFrame(x: 40, y: 40, width: 560, height: 420),
            zPosition: .fromLegacyRank(1), runtimeRef: nil,
            metadata: TileMetadata(launchProfileId: "managed"))
        let canvas = CanvasNSView(canvasState: CanvasState(
            viewport: CanvasViewport(x: 0, y: 0, zoom: 1), tiles: [tile], groups: [], lastActiveTileId: tileId))
        canvas.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        let window = KeyableFixtureWindow(contentRect: canvas.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = canvas
        window.orderFrontOffscreenForChecks()
        window.makeKey()
        defer { window.orderOut(nil) }
        let app = AppDelegate()
        app.canvasView = canvas
        canvas.focusBroker = app.focusBroker
        let tileView = ManagedAgentTileNSView(tile: tile)
        canvas.install(tileView: tileView, for: tile)
        func settle() {
            for _ in 0..<3 {
                tileView.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
        }
        settle()

        guard let composer = tileView.qaComposerForChecks,
              let box = tileView.qaComposerBoxForChecks,
              let action = tileView.qaPageZoomActionButton else {
            throw Failure(description: "composer inside: the tile installed no composer box")
        }
        let footer = tileView.qaProviderFooterForChecks
        let mic = tileView.qaDictationButtonForChecks
        let sendChoice = tileView.qaSendChoiceForChecks
        let theme = box.effectiveTokenTheme
        func hex(_ color: CGColor?) -> String {
            guard let color, let rgb = color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil),
                  let c = rgb.components, c.count >= 3 else { return "nil" }
            return String(format: "%02X%02X%02X", Int((c[0] * 255).rounded()), Int((c[1] * 255).rounded()), Int((c[2] * 255).rounded()))
        }
        func inBox(_ view: NSView) -> NSRect { view.convert(view.bounds, to: box) }
        func contained(_ view: NSView) -> Bool {
            box.bounds.insetBy(dx: -0.5, dy: -0.5).contains(inBox(view))
        }

        let ready = AgentTileTurnSnapshot(
            state: .ready,
            capabilities: AgentTurnCapabilities(canSend: true, canStop: false, canSteer: false, canQueue: false),
            turnStartedAt: nil)
        let working = AgentTileTurnSnapshot(
            state: .working,
            capabilities: AgentTurnCapabilities(canSend: false, canStop: true, canSteer: true, canQueue: true),
            turnStartedAt: Date())
        tileView.qaApplyTurnSnapshotForChecks(ready)
        settle()

        // 1. One object: the editor and every control live inside the box.
        try expect(composer.isDescendant(of: box), "the editor must be inside the composer box")
        guard let row = footer.superview, row.identifier?.rawValue == "agentTile.providerControls" else {
            throw Failure(description: "composer inside: the pickers are not on the controls row")
        }
        try expect(row.superview === box, "the controls row must be a subview of the composer box, got \(String(describing: row.superview))")
        try expect(inBox(row).minY >= -0.5 && inBox(row).maxY <= inBox(composer).minY + 0.5,
                   "the row must sit along the box's foot, under the editor (row \(inBox(row)), editor \(inBox(composer)))")
        for (name, view) in [("row", row), ("harness", footer.harnessButton), ("model", footer.modelButton),
                             ("effort", footer.effortButton), ("mic", mic as NSView)] where !view.isHidden {
            try expect(contained(view), "\(name) must be inside the box frame: \(inBox(view)) in \(box.bounds)")
        }

        // 2. No outline at rest; pickers unfilled; focus draws the ring on the box.
        try expect((box.layer?.borderWidth ?? 1) == 0, "the box must draw no outline at rest")
        try expect((composer.layer?.borderWidth ?? 1) == 0 && composer.layer?.backgroundColor == nil,
                   "the editor must paint no shell of its own inside the box")
        for picker in [footer.harnessButton, footer.modelButton, footer.effortButton] as [ChoiceButton] {
            try expect((picker.layer?.borderWidth ?? 1) == 0 && picker.layer?.backgroundColor == nil,
                       "a resting picker must paint no fill and no outline")
        }
        try expect((mic.layer?.borderWidth ?? 1) == 0 && mic.layer?.backgroundColor == nil,
                   "the resting mic must paint no fill and no outline")
        try expect((box.layer?.shadowOpacity ?? 0) > 0, "the box must lift off the strip with its contact shadow")
        try expect(hex(box.layer?.backgroundColor) == hex(SurfaceToken.tileBody.color.cgColor(for: theme)),
                   "the box must paint the tile-body fill")
        _ = app.focusBroker.requestFocus(.tile(tileId), reason: .userClick)
        settle()
        try expect(composer.textView.window?.firstResponder === composer.textView,
                   "selecting the tile must focus its composer")
        try expect((box.layer?.borderWidth ?? 0) > 0
                   && hex(box.layer?.borderColor) == hex(AgentLineRole.focusRing.color.cgColor(for: theme)),
                   "a focused editor must put the focus ring on the whole box")
        composer.textView.window?.makeFirstResponder(nil)
        settle()
        try expect((box.layer?.borderWidth ?? 1) == 0, "the ring must leave with focus")

        // 4a. Ready, empty draft: the mic alone.
        try expect(!mic.isHidden && action.isHidden,
                   "an empty ready draft must show the mic alone (mic hidden \(mic.isHidden), send hidden \(action.isHidden))")
        // 4b. Typing through the text system adds Send beside the mic; the mic stays.
        _ = app.focusBroker.requestFocus(.tile(tileId), reason: .userClick)
        settle()
        try expect(composer.textView.window?.firstResponder === composer.textView, "the editor must take focus to type")
        composer.qaTypeForChecks("fix the login bug")
        settle()
        try expect(!mic.isHidden && !action.isHidden && action.presentation.primaryAction == .send && action.isEnabled,
                   "typing must keep the mic and add an enabled Send (mic hidden \(mic.isHidden), action \(action.presentation.title))")
        let rowGap = (row as? NSStackView)?.spacing ?? -1
        try expect(abs(inBox(action).minX - inBox(mic).maxX - rowGap) < 0.5
                   && abs(inBox(action).midY - inBox(mic).midY) < 0.5,
                   "Send must sit on the mic's trailing side at the row's spacing, centred with it (mic \(inBox(mic)), send \(inBox(action)))")
        try expect(contained(action), "Send must be inside the box frame")
        try expect(hex(action.layer?.backgroundColor) == hex(AccentToken.accentInput.color.cgColor(for: theme)),
                   "Send must be the row's one accent")
        try expect(abs(action.frame.width - action.frame.height) < 0.5, "Send must be a circle, got \(action.frame.size)")
        try expect(action.accessibilityLabel() == "Send prompt" && action.toolTip == "Send prompt",
                   "the icon-only Send must keep its words for VoiceOver and the tooltip")
        // Clearing the draft gives the slot back to the mic.
        composer.textView.selectAll(nil)
        composer.textView.deleteBackward(nil)
        settle()
        try expect(!mic.isHidden && action.isHidden, "clearing the draft must leave the mic alone")

        // 3 + 4c. Working, empty draft: Stop (neutral), mic beside it.
        tileView.qaApplyTurnSnapshotForChecks(working)
        settle()
        try expect(!action.isHidden && action.presentation.primaryAction == .stop, "a working turn must show Stop")
        let stopFill = hex(action.layer?.backgroundColor)
        try expect(stopFill == hex(AgentSurfaceRole.rowSelected.color.cgColor(for: theme))
                   && stopFill != hex(AccentToken.accentFailed.color.cgColor(for: theme)),
                   "Stop must be the neutral grey, never the failed red (got \(stopFill))")
        try expect(abs(action.frame.width - action.frame.height) < 0.5, "Stop must be a circle, got \(action.frame.size)")
        try expect(!mic.isHidden, "while working with an empty draft the mic must stay reachable beside Stop")
        try expect(action.accessibilityLabel() == "Stop current agent turn", "Stop must keep its VoiceOver label")

        // 5. Working with a draft: Stop + one split Steer capsule, chevron inside.
        composer.qaTypeForChecks("also check the iOS build")
        settle()
        try expect(!mic.isHidden && inBox(mic).maxX <= inBox(action).minX + 0.5,
                   "a typed busy draft must keep the mic, before Stop")
        try expect(!sendChoice.isHidden && sendChoice.qaPrimaryTitle == "Steer", "a typed busy draft must offer Steer")
        try expect(action.isCompact && action.presentation.primaryAction == .stop, "Stop must stay, as a circle, beside Steer")
        let capsule = sendChoice.primaryButton.convert(sendChoice.primaryButton.bounds, to: box)
        let chevron = sendChoice.menuButton.convert(sendChoice.menuButton.bounds, to: box)
        try expect(!sendChoice.menuButton.isHidden && capsule.insetBy(dx: -0.5, dy: -0.5).contains(chevron),
                   "the menu chevron must sit inside the Steer capsule, not beside it (capsule \(capsule), chevron \(chevron))")
        let stopFrame = inBox(action)
        try expect(capsule.minX - stopFrame.maxX <= CGFloat(AgentPageZoom.default.scaled(2)) + 0.5,
                   "Stop and Steer must sit as one group (gap \(capsule.minX - stopFrame.maxX))")
        try expect(contained(sendChoice), "the split Steer control must be inside the box frame")
        sendChoice.presentsOffscreenForQA = true
        try expect(sendChoice.menuButton.sendAction(sendChoice.menuButton.action, to: sendChoice.menuButton.target)
                   && sendChoice.qaMenuIsPresented,
                   "the chevron must open Array's choice menu")
        try expect(sendChoice.qaPresentedMenuRows == sendChoice.qaMenuRows,
                   "the menu must list every way in with its chord, got \(sendChoice.qaPresentedMenuRows)")
        _ = sendChoice.menuButton.sendAction(sendChoice.menuButton.action, to: sendChoice.menuButton.target)
        sendChoice.presentsOffscreenForQA = false
        try expect(!sendChoice.qaMenuIsPresented, "pressing the chevron again must close the menu")
        // The old stock menu never moved the keyboard; the shared popover hands
        // it back on close, and it must go back to the draft, not the chevron.
        try expect(composer.textView.window?.firstResponder === composer.textView,
                   "closing the send menu must leave the keyboard in the draft, got \(String(describing: composer.textView.window?.firstResponder))")

        // 7. The stall bar's chips are a visible step off the box.
        var stalled = working
        stalled.stall = AgentTurnStall(quietSince: Date().addingTimeInterval(-60), minutes: 1, openWork: false, canRetry: true)
        composer.textView.selectAll(nil)
        composer.textView.deleteBackward(nil)
        tileView.qaApplyTurnSnapshotForChecks(stalled)
        settle()
        try expect(tileView.qaStallNotice == ["No output for 1 min", "Retry", "Stop"],
                   "the stall bar must offer Retry and Stop, got \(tileView.qaStallNotice)")
        let chips = allSubviews(of: composer).compactMap { $0 as? ComposerReplyOptionChipButton }.filter { !$0.isHidden }
        try expect(chips.count == 2, "the stall bar must show two chips, got \(chips.count)")
        for chip in chips {
            let fill = hex(chip.layer?.backgroundColor)
            try expect(fill == hex(AgentSurfaceRole.artifact.color.cgColor(for: theme)) && fill != hex(box.layer?.backgroundColor),
                       "a stall chip must be one step off the box's fill, got \(fill)")
            try expect(contained(chip), "a stall chip must be inside the box")
        }

        // 6. Narrow tiles: the unified provider+model trigger carries the
        //    provider mark and keeps a model name down through narrow widths
        //    while the row stays inside the composer box.
        tileView.qaApplyTurnSnapshotForChecks(working)
        composer.qaTypeForChecks("also check the iOS build")
        try expect(footer.harnessButton.isHidden && footer.modelButton.selectedIcon != nil,
                   "the separate harness button must be unified into the provider-marked model trigger")
        var modelLostAt: CGFloat?
        var width: CGFloat = 560
        while width >= 320 {
            tileView.frame.size.width = width
            settle()
            if modelLostAt == nil, footer.modelButton.qaRenderedTitle == "Model" { modelLostAt = width }
            try expect(contained(row), "at \(width) pt the row must stay inside the box")
            width -= 10
        }
        tileView.frame.size.width = 360
        settle()
        try expect(footer.modelButton.qaRenderedTitle != "Model" && !footer.modelButton.qaRenderedTitle.isEmpty,
                   "at 360 pt the model must keep its name, got \(footer.modelButton.qaRenderedTitle.debugDescription)")

        // Settings off: no mic, and the empty slot is Send again.
        tileView.frame.size.width = 560
        composer.textView.selectAll(nil)
        composer.textView.deleteBackward(nil)
        tileView.qaApplyTurnSnapshotForChecks(ready)
        defaults.set(false, forKey: DictationConfig.enabledKey)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: defaults)
        settle()
        try expect(mic.isHidden && !action.isHidden && action.presentation.primaryAction == .send,
                   "with dictation off the slot must be Send (disabled until there is text)")

        return "controls inside the box; no resting outline; ring on focus; neutral Stop; mic always shown beside Send/Stop; split Steer with the shared menu; unified provider+model trigger (model kept a name to \(modelLostAt.map { "\(Int($0)) pt" } ?? "320 pt")); stall chips one step off the box"
    }

    private static func allSubviews(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap(allSubviews(of:))
    }
}
