import AppKit
import ContinuumRevivedCore

/// `--composer-popover-motion-check`: the shared composer popover layer, driven
/// through a real `AgentComposerView`, its real text view key path and the
/// real `CompletionPopoverController` / `ChoicePopoverController` pair.
///
/// What it holds: motion is paint, never state. Mid-open, a keyboard move and
/// Return act on the final rows at once; a filter narrows the SAME panel and
/// refocuses its best match before any height eases; Return that beats the
/// provider accepts the new query's row; Escape closes at once; Reduce Motion
/// drops the rise, the glide and the height ease. Plus the slash rows'
/// hierarchy (source caption, matched-character emphasis) and the empty state
/// that gives Return back to the composer.
@MainActor
enum ComposerPopoverMotionChecks {
    struct CheckError: Error, CustomStringConvertible { let description: String }

    private final class ProbeSource: AgentCompletionSuggestionSource, @unchecked Sendable {
        /// Nanoseconds each answer waits — long enough for a key to beat it.
        var delay: UInt64 = 0
        /// Rows a catalogue change adds ahead of the others.
        var extra: [AgentCompletion] = []
        func suggestions(for query: AgentCompletionQuery) async -> [AgentCompletion] {
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            if query.trigger == "@" {
                let files = ["README.md", "Package.swift", "RELEASE.md"].map {
                    AgentCompletion(id: $0, title: $0, detail: $0, insertionText: "@\($0)")
                }
                let needle = query.text.lowercased()
                return needle.isEmpty ? files : files.filter { $0.title.lowercased().hasPrefix(needle) }
            }
            guard query.trigger == "/" else { return [] }
            let all: [AgentCompletion] = [
                AgentCompletion(id: "help", title: "help", detail: "Show help", insertionText: "/help"),
                AgentCompletion(id: "hello", title: "hello", detail: "Say hello", insertionText: "/hello"),
                AgentCompletion(id: "history", title: "history", detail: "Past prompts", insertionText: "/history"),
                AgentCompletion(
                    id: "review", title: "review", detail: "Review the diff", insertionText: "/review",
                    payload: .command(AgentCommandInvocation(
                        descriptorID: "skill.review", name: "review", surface: .skill)),
                    provenance: AgentCompletionProvenance(scope: .project, sourceIdentifier: "probe")),
            ]
            let needle = query.text.lowercased()
            return (extra + all).filter { needle.isEmpty || $0.title.hasPrefix(needle) }
        }
    }

    /// `NSApp.sendEvent` delivers keys to the app's key window; this inactive
    /// check app never activates (that would take the user's keyboard), so the
    /// fixture window holds key itself.
    private final class KeyWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var isKeyWindow: Bool { true }
    }

    static func run() async throws {
        func fail(_ message: String) -> CheckError { CheckError(description: "composer popover motion: \(message)") }
        func key(_ code: UInt16, _ characters: String, _ window: NSWindow) throws -> NSEvent {
            guard let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
            ) else { throw fail("could not make a key event") }
            return event
        }
        func waitUntil(_ condition: () -> Bool) async -> Bool {
            let timeout: TimeInterval = 2
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if condition() { return true }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            return condition()
        }

        // Exercise the instant presentation as a negative control for the
        // motion assertions without building a second app.
        ComposerPopoverMotion.animationsEnabledInChecks =
            ProcessInfo.processInfo.environment["CONTINUUM_QA_NO_COMPOSER_POPOVER_MOTION"] != "1"
        ComposerPopoverMotion.reduceMotionOverride = false
        defer {
            ComposerPopoverMotion.animationsEnabledInChecks = false
            ComposerPopoverMotion.reduceMotionOverride = nil
        }

        let composer = AgentComposerView(frame: NSRect(x: 0, y: 0, width: 480, height: 200))
        let textView = composer.textView
        let source = ProbeSource()
        composer.qaBindCompletionSource(source)
        // Room above the composer, as a tile has: the menu opens there.
        let window = KeyWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 480),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 480))
        host.addSubview(composer)
        window.contentView = host
        window.orderFrontOffscreenForChecks()
        window.makeKey()
        defer { composer.removeFromSuperview(); window.orderOut(nil); window.close() }
        guard window.makeFirstResponder(textView), composer.isEditorFocused else {
            throw fail("the composer editor would not take first responder")
        }
        let completion = composer.qaCompletionController

        func setText(_ value: String) {
            let all = NSRange(location: 0, length: (textView.string as NSString).length)
            textView.insertText(value, replacementRange: all)
            textView.setSelectedRange(NSRange(location: (value as NSString).length, length: 0))
            textView.textDidChange(Notification(name: NSText.didChangeNotification, object: textView))
            textView.textViewDidChangeSelection(
                Notification(name: NSTextView.didChangeSelectionNotification, object: textView))
        }

        // 1. Open: the panel is on screen at once (model state), still fading in,
        //    and its surface carries the rise.
        setText("/")
        guard await waitUntil({ completion.isPresented }), let panel = completion.qaPanel else {
            throw fail("typing / did not present the slash menu")
        }
        guard panel.alphaValue < 1 else {
            throw fail("the open was not animated: panel alpha already \(panel.alphaValue) at present")
        }
        guard panel.contentView?.layer?.animation(forKey: "composerPopover.rise") != nil else {
            throw fail("the open carried no rise while motion is allowed")
        }

        // 2. Hierarchy: the command row says where it comes from; no query, no emphasis.
        guard completion.qaTitles == ["help", "hello", "history", "/review"] else {
            throw fail("unexpected rows \(completion.qaTitles)")
        }
        guard completion.qaTrailing == [nil, nil, nil, "Project skill"] else {
            throw fail("source captions were \(completion.qaTrailing)")
        }
        guard completion.qaEmphasis.allSatisfy(\.isEmpty) else {
            throw fail("an empty query emphasised characters: \(completion.qaEmphasis)")
        }

        // 3. Mid-open keyboard: Down moves focus and the shared highlight NOW, gliding.
        NSApp.sendEvent(try key(125, "", window))
        guard completion.qaFocusedTitle == "hello" else {
            throw fail("Down mid-open focused \(completion.qaFocusedTitle ?? "nil"), not hello")
        }
        guard let list = completion.qaList, let highlight = list.qaFocusHighlightFrame,
              let focusedRow = list.focusedID.flatMap(list.rowView(id:)),
              highlight == focusedRow.frame else {
            throw fail("the gliding highlight's model frame is not on the focused row")
        }

        // 4. Filter in place: same panel, new rows, best match refocused at once.
        setText("/he")
        guard await waitUntil({ completion.qaTitles == ["help", "hello"] }) else {
            throw fail("filtering to /he showed \(completion.qaTitles)")
        }
        guard completion.qaPanel === panel else {
            throw fail("filtering re-opened a new panel instead of narrowing the open one")
        }
        guard completion.qaFocusedTitle == "help" else {
            throw fail("the filtered list did not refocus its best match: \(completion.qaFocusedTitle ?? "nil")")
        }
        // ... and the highlight lands there without sliding in from the old rows.
        guard let filtered = completion.qaList, let best = filtered.focusedID.flatMap(filtered.rowView(id:)) else {
            throw fail("the filtered list has no focused row")
        }
        filtered.layoutSubtreeIfNeeded()
        guard filtered.qaFocusHighlightFrame == best.frame,
              filtered.layer?.sublayers?.contains(where: { $0.animationKeys()?.isEmpty == false }) != true else {
            throw fail("after a filter the highlight slid in instead of landing on the best match: highlight \(String(describing: filtered.qaFocusHighlightFrame)) row \(best.frame) animating \(filtered.layer?.sublayers?.compactMap { $0.animationKeys() } ?? [])")
        }
        guard completion.qaEmphasis == [[NSRange(location: 0, length: 2)], [NSRange(location: 0, length: 2)]] else {
            throw fail("matched characters were \(completion.qaEmphasis)")
        }

        // 5. Return that beats the provider accepts the NEW query's best row.
        source.delay = 80_000_000
        setText("/hel")
        NSApp.sendEvent(try key(36, "\r", window))
        guard textView.string == "/hel" else {
            throw fail("Return accepted a row of the stale query: \(textView.string)")
        }
        guard await waitUntil({ textView.string == "/help" }) else {
            throw fail("the deferred Return never accepted the new best match: \(textView.string)")
        }
        source.delay = 0

        // 6. Escape closes at once, whatever the fade is doing.
        setText("/h")
        guard await waitUntil({ completion.isPresented }) else { throw fail("/h did not reopen") }
        NSApp.sendEvent(try key(53, "\u{1b}", window))
        guard !completion.isPresented else { throw fail("Escape left the menu presented") }

        // 7. Empty state: shown, never focused, and Return falls through.
        setText("/h")
        guard await waitUntil({ completion.qaTitles.count == 3 }) else { throw fail("/h did not reopen") }
        setText("/hzz")
        guard await waitUntil({ completion.qaTitles.first?.hasPrefix("No commands match") == true }) else {
            throw fail("an unmatched query showed no empty state")
        }
        guard completion.qaTitles.first?.hasPrefix("No commands match") == true,
              completion.qaFocusedTitle == nil else {
            throw fail("empty state was \(completion.qaTitles), focused \(completion.qaFocusedTitle ?? "nil")")
        }
        // The one-row empty state stays on the side the full menu opened on.
        guard let emptyPanel = completion.qaPanel,
              let triggerY = Optional(textView.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil).maxY),
              emptyPanel.frame.minY + ChoicePanelShadowView.margin >= triggerY else {
            throw fail("the shrunken menu flipped below the composer")
        }
        guard !composer.composerRequestedCompletionCommand(textView, command: .accept) else {
            throw fail("the empty state swallowed Return instead of leaving it to the composer")
        }
        completion.dismiss()

        // 7b. Keys through the real application event path. Right on a command
        //     row is the editor's: the caret moves, nothing is accepted.
        setText("/he")
        guard await waitUntil({ completion.qaTitles == ["help", "hello"] }) else { throw fail("/he did not reopen") }
        textView.setSelectedRange(NSRange(location: 2, length: 0))
        textView.textViewDidChangeSelection(
            Notification(name: NSTextView.didChangeSelectionNotification, object: textView))
        guard await waitUntil({ completion.isPresented }) else { throw fail("/h|e showed no menu") }
        NSApp.sendEvent(try key(124, "\u{F703}", window))
        guard textView.string == "/he", textView.selectedRange().location == 3 else {
            throw fail("Right on a command row did not move the caret: \(textView.string) @\(textView.selectedRange())")
        }
        // Tab completes the focused command row.
        guard await waitUntil({ completion.qaTitles == ["help", "hello"] }) else { throw fail("menu lost after Right") }
        NSApp.sendEvent(try key(48, "\t", window))
        guard await waitUntil({ textView.string == "/help" }) else {
            throw fail("Tab did not complete the focused row: \(textView.string)")
        }
        completion.dismiss()

        // 7c. Little room above: the panel fits the side it opens on and never
        //     covers the composer.
        composer.setFrameOrigin(NSPoint(x: 0, y: 480 - 200 - 60))
        setText("/")
        guard await waitUntil({ completion.isPresented && completion.qaTitles.count == 4 }),
              let cramped = completion.qaPanel else { throw fail("cramped: / did not present") }
        let composerOnScreen = window.convertToScreen(composer.convert(composer.bounds, to: nil))
        let surface = cramped.frame.insetBy(dx: ChoicePanelShadowView.margin, dy: ChoicePanelShadowView.margin)
        guard !surface.intersects(composerOnScreen) else {
            throw fail("cramped: panel \(surface) covers the composer \(composerOnScreen)")
        }
        completion.dismiss()
        composer.setFrameOrigin(.zero)

        // 7d. The @ picker shares the layer: it rises in, and narrows in place.
        setText("@")
        guard await waitUntil({ completion.qaTitles.count == 3 }), let filePanel = completion.qaPanel else {
            throw fail("@ did not present the file picker")
        }
        guard filePanel.contentView?.layer?.animation(forKey: "composerPopover.rise") != nil else {
            throw fail("the @ picker opened without the composer motion")
        }
        setText("@R")
        guard await waitUntil({ completion.qaTitles == ["README.md", "RELEASE.md"] }) else {
            throw fail("@R showed \(completion.qaTitles)")
        }
        guard completion.qaPanel === filePanel, completion.qaFocusedTitle == "README.md" else {
            throw fail("the @ picker re-opened or lost its best match while filtering")
        }
        completion.dismiss()

        // 9. Review defects, each through the real key / mouse path.
        // 9a. Return while a filter is pending never sends the draft, even
        //     with the empty state still on screen.
        setText("/hzz")
        guard await waitUntil({ completion.qaTitles.first?.hasPrefix("No commands match") == true }) else {
            throw fail("9a: no empty state")
        }
        source.delay = 150_000_000
        setText("/he")
        let sendsBefore = composer.qaSendRequestCount
        NSApp.sendEvent(try key(36, "\r", window))
        guard composer.qaSendRequestCount == sendsBefore else {
            throw fail("9a: Return over a pending filter sent the draft")
        }
        guard await waitUntil({ textView.string == "/help" }) else {
            throw fail("9a: the pending Return never accepted the new best row: \(textView.string)")
        }
        source.delay = 0
        completion.dismiss()

        // 9b. A dismissal cancels a deferred acceptance.
        setText("/h")
        guard await waitUntil({ completion.qaTitles.count == 3 }) else { throw fail("9b: /h did not open") }
        source.delay = 150_000_000
        setText("/he")
        NSApp.sendEvent(try key(36, "\r", window))
        // The host window losing key is how an outside click closes a passive panel.
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        guard !completion.isPresented else { throw fail("9b: losing key left the menu open") }
        try? await Task.sleep(nanoseconds: 300_000_000)
        guard textView.string == "/he", !completion.isPresented else {
            throw fail("9b: a row was accepted after the panel dismissed: \(textView.string), presented \(completion.isPresented)")
        }
        source.delay = 0

        // 9c. A same-query catalogue change keeps the highlighted row.
        func context(_ revision: UInt64) -> AgentCompletionContext {
            AgentCompletionContext(
                agentID: AgentID(rawValue: UUID(uuidString: "C0C0C0C0-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!),
                backend: .claudeCode,
                checkoutRoot: URL(fileURLWithPath: "/tmp/composer-motion-check", isDirectory: true),
                arrayProjectRoot: URL(fileURLWithPath: "/tmp/composer-motion-check", isDirectory: true),
                trustState: .trusted, commandCatalogueRevision: revision)
        }
        composer.qaBindCompletionContext(context(0))
        setText("/he")
        guard await waitUntil({ completion.qaTitles == ["help", "hello"] }) else { throw fail("9c: /he did not open") }
        NSApp.sendEvent(try key(125, "", window))
        guard completion.qaFocusedTitle == "hello" else { throw fail("9c: Down did not reach hello") }
        source.extra = [AgentCompletion(id: "heap", title: "heap", detail: "Heap", insertionText: "/heap")]
        composer.qaBindCompletionContext(context(1))
        guard await waitUntil({ completion.qaTitles == ["heap", "help", "hello"] }) else {
            throw fail("9c: the catalogue change did not requery: \(completion.qaTitles)")
        }
        guard completion.qaFocusedTitle == "hello" else {
            throw fail("9c: a same-query refresh moved the highlight to \(completion.qaFocusedTitle ?? "nil")")
        }
        NSApp.sendEvent(try key(36, "\r", window))
        guard await waitUntil({ textView.string == "/hello" }) else {
            throw fail("9c: Return accepted \(textView.string), not the highlighted hello")
        }
        source.extra = []
        composer.qaBindCompletionContext(nil)
        completion.dismiss()

        // 9d. A click on a stale row is refused and leaves the menu open.
        setText("/he")
        guard await waitUntil({ completion.qaTitles == ["help", "hello"] }),
              let clickPanel = completion.qaPanel else { throw fail("9d: /he did not open") }
        source.delay = 300_000_000
        setText("/hel")
        guard let staleList = completion.qaList, let staleRow = staleList.rowView(id: "hello") else {
            throw fail("9d: no stale hello row")
        }
        staleList.layoutSubtreeIfNeeded()
        let point = staleRow.convert(NSPoint(x: staleRow.bounds.midX, y: staleRow.bounds.midY), to: nil)
        // AppKit swallows a first click on a non-key panel of this inactive
        // check app, so the real event goes to the view the panel hit-tests.
        guard let event = NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: clickPanel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
              let target = clickPanel.contentView?.hitTest(point), target === staleRow
        else { throw fail("9d: the click does not hit the stale row") }
        target.mouseDown(with: event)
        guard completion.isPresented, completion.qaPanel === clickPanel, textView.string == "/hel" else {
            throw fail("9d: a stale click closed the menu or accepted: \(textView.string), presented \(completion.isPresented)")
        }
        try? await Task.sleep(nanoseconds: 450_000_000)
        source.delay = 0
        guard completion.qaTitles == ["help", "hello"], completion.isPresented, textView.string == "/hel" else {
            throw fail("9d: the menu did not survive to show the new rows")
        }
        completion.dismiss()

        // 8. Reduce Motion: no rise, no glide, and the height lands at once.
        ComposerPopoverMotion.reduceMotionOverride = true
        setText("/")
        guard await waitUntil({ completion.isPresented && completion.qaTitles.count == 4 }),
              let calmPanel = completion.qaPanel else {
            throw fail("Reduce Motion: / did not present")
        }
        guard calmPanel.contentView?.layer?.animation(forKey: "composerPopover.rise") == nil else {
            throw fail("Reduce Motion still rose the surface")
        }
        NSApp.sendEvent(try key(125, "", window))
        guard let calmList = completion.qaList, let calmRow = calmList.focusedID.flatMap(calmList.rowView(id:)),
              calmList.qaFocusHighlightFrame == calmRow.frame,
              calmList.layer?.sublayers?.contains(where: { $0.animationKeys()?.isEmpty == false }) != true else {
            throw fail("Reduce Motion: the highlight glided or missed the focused row")
        }
        let before = calmPanel.frame
        setText("/he")
        guard await waitUntil({ completion.qaTitles == ["help", "hello"] }) else {
            throw fail("Reduce Motion: filter failed")
        }
        let landed = calmPanel.frame
        try? await Task.sleep(nanoseconds: 200_000_000)
        guard landed.height < before.height, landed == calmPanel.frame else {
            throw fail("Reduce Motion: the height eased (\(before.height) → \(landed.height) → \(calmPanel.frame.height))")
        }
        completion.dismiss()
        try await ComposerGrowthProbe.check()
    }
}
