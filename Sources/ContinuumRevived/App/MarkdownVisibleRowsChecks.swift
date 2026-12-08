#if ARRAY_CHECKS
import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// `--markdown-visible-rows-check`: the Markdown preview with only the rows the
/// clip shows attached (`MarkdownVisibleRowsConfig`) must look, select, copy,
/// scroll and read to accessibility exactly as the fully attached document does.
///
/// Every arm builds the document through the production owner,
/// `MarkdownDocumentSurface` in Preview mode, in a borderless window parked off
/// every display. The switch-off document is the reference each time.
@MainActor
enum MarkdownVisibleRowsChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(description: message) }
    }

    /// One Preview-mode Markdown document in its own off-screen window.
    @MainActor
    final class Fixture {
        let window: NSWindow
        let surface: MarkdownDocumentSurface
        let document: FileMarkdownDocumentView

        init(enabled: Bool, theme: TokenTheme, markdown: String, size: NSSize = NSSize(width: 620, height: 460), nativeCopyTitle: Bool = false) throws {
            MarkdownVisibleRowsConfig.qaOverride = enabled
            MarkdownVisibleRowsConfig.qaNativeCopyTitle = nativeCopyTitle
            defer { MarkdownVisibleRowsConfig.qaOverride = nil; MarkdownVisibleRowsConfig.qaNativeCopyTitle = false }
            window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: theme == .dark ? .darkAqua : .aqua)
            let source = NSScrollView()
            let text = NSTextView()
            source.documentView = text
            text.string = markdown
            surface = MarkdownDocumentSurface(textView: text, sourceScrollView: source,
                                              initialDraft: markdown, mode: .preview, theme: { theme })
            guard let body = surface.activeBody as? FileMarkdownDocumentView else {
                throw Failure(description: "Preview mode did not produce a FileMarkdownDocumentView")
            }
            document = body
            let host = NSView(frame: NSRect(origin: .zero, size: size))
            window.contentView = host
            document.frame = host.bounds
            document.autoresizingMask = [.width, .height]
            host.addSubview(document)
            window.orderFrontOffscreenForChecks()
            settle()
        }

        func settle() {
            window.contentView?.layoutSubtreeIfNeeded()
            document.layoutSubtreeIfNeeded()
        }

        func scroll(toY y: CGFloat) {
            document.qaScroll(toY: y)
            settle()
        }

        var maxScrollY: CGFloat { max(0, document.qaDocumentHeight - document.qaClipHeight) }

        func pixels() -> Data {
            settle()
            let rep = document.bitmapImageRepForCachingDisplay(in: document.bounds)!
            document.cacheDisplay(in: document.bounds, to: rep)
            return Data(bytes: rep.bitmapData!, count: rep.bytesPerPlane)
        }

        /// Rows whose frame meets the clip but which are not attached.
        func visibleButUnmounted() -> [Int] {
            let visible = document.qaDocumentVisibleRect
            return document.qaBlockViews.enumerated().compactMap { index, view in
                let meets = view.frame.maxY > visible.minY && view.frame.minY < visible.maxY
                return meets && view.superview == nil ? index : nil
            }
        }

        func close() { window.orderOut(nil); window.close() }
    }

    static func fixtureMarkdown(sections: Int = 24) -> String {
        var text = "# Visible rows witness\n\n"
        for section in 0..<sections {
            text += "## Section \(section + 1)\n\n"
            text += "Paragraph \(section) opens with **bold detail**, `inline code`, and a [link](https://example.com/\(section)). "
            text += String(repeating: "The document keeps its exact height while rows come and go. ", count: 3) + "\n\n"
            text += "- First point of section \(section)\n- Second point of section \(section)\n- Third point\n\n"
            text += "```swift\nlet section\(section) = rows.filter { $0.intersects(clip) }\nprint(section\(section))\n```\n\n"
            if section.isMultiple(of: 3) {
                text += "> Quoted remark \(section) about the clip.\n\n"
            }
            if section.isMultiple(of: 5) {
                text += "| Row | Value |\n| --- | --- |\n| \(section) | mounted |\n\n"
            }
        }
        text += "Final sentinel paragraph.\n"
        return text
    }

    static func run() throws {
        let markdown = fixtureMarkdown()
        try linksAndUpdates(markdown: markdown)
        try copyButtonBehavior()
        try pixelIdentity(markdown: markdown)
        try scrolling(markdown: markdown)
        try selectionAndCopy(markdown: markdown)
        try accessibility(markdown: markdown)
        try findReport(markdown: markdown)
        try productionDefault()
        try pinnedResponderPreparation(markdown: markdown)
    }

    /// A focused row far from the clip stays mounted, leaving a gap of detached
    /// rows between it and the clip's own set. Responsive scrolling may prepare
    /// content only where rows are attached, so the prepared region must not
    /// bridge that gap.
    static func pinnedResponderPreparation(markdown: String) throws {
        let on = try Fixture(enabled: true, theme: .dark, markdown: markdown)
        defer { on.close() }
        on.scroll(toY: on.maxScrollY)
        guard let focused = on.document.richInlineTextViewsInSelectionOrder()
            .last(where: { $0.window != nil && !$0.string.isEmpty }),
              on.window.makeFirstResponder(focused) else {
            throw Failure(description: "pinned-row witness could not focus a late row")
        }
        on.scroll(toY: 0)
        let attachedBefore = Set(on.document.qaMountedRowIndices)
        let pinned = attachedBefore.max() ?? 0
        let nearTop = on.document.qaBlockViews.indices.filter {
            on.document.qaBlockViews[$0].frame.minY < on.document.qaClipHeight * 2
        }
        try expect(pinned > (nearTop.max() ?? 0) + 3 && on.window.firstResponder === focused,
                   "positive control: the focused row must stay mounted far below the clip's own rows (row \(pinned))")
        // Shift the clip by a quarter of its height: every visible row is still mounted.
        on.scroll(toY: on.document.qaClipHeight / 4)
        try expect(on.visibleButUnmounted().isEmpty, "positive control: the shifted clip must already be fully mounted")
        let visible = on.document.qaDocumentVisibleRect
        let requested = FileMarkdownDocumentView.qaAttachedRegion(around: visible)
        let detachedInRequest = on.document.qaBlockViews.filter {
            $0.superview == nil && $0.frame.maxY > requested.minY && $0.frame.minY < requested.maxY
        }
        try expect(!detachedInRequest.isEmpty,
                   "positive control: the nominal overscan must reach detached rows, or the witness proves nothing")
        let prepared = on.document.qaPreparedRegion(requested: requested)
        let bridged = on.document.qaBlockViews.enumerated().filter { _, view in
            view.superview == nil && view.frame.maxY > prepared.minY && view.frame.minY < prepared.maxY
        }.map(\.offset)
        try expect(bridged.isEmpty,
                   "the prepared region y=\(Int(prepared.minY))...\(Int(prepared.maxY)) covers detached rows \(bridged); a pinned focused row must not stretch it across the gap")
        print("[markdown-visible-rows] pinned responder: row \(pinned) stays mounted; prepared region y=\(Int(prepared.minY))...\(Int(prepared.maxY)) covers only attached rows")
    }

    /// The switch's production default: with no QA override and no stored
    /// preference a new preview attaches only the rows its clip shows, and an
    /// explicit `markdownVisibleRows = NO` turns that off. Uses a private suite,
    /// never the real defaults domain.
    static func productionDefault() throws {
        MarkdownVisibleRowsConfig.qaOverride = nil
        let suite = "dev.arrayapp.visible-rows-default-check.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "no private defaults suite") }
        defer { defaults.removePersistentDomain(forName: suite) }
        MarkdownVisibleRowsConfig.qaDefaults = defaults
        defer { MarkdownVisibleRowsConfig.qaDefaults = nil }
        func mounted() -> Bool {
            FileMarkdownDocumentView(frame: NSRect(x: 0, y: 0, width: 620, height: 460)).virtualizesRows
        }
        let unset = mounted()
        defaults.set(false, forKey: MarkdownVisibleRowsConfig.enabledKey)
        let explicitOff = mounted()
        defaults.set(true, forKey: MarkdownVisibleRowsConfig.enabledKey)
        let explicitOn = mounted()
        try expect(unset, "with no preference the preview must attach only visible rows")
        try expect(!explicitOff, "markdownVisibleRows = NO must turn the switch off")
        try expect(explicitOn, "markdownVisibleRows = YES must keep the switch on")
        print("[markdown-visible-rows] default: on with no preference, off with an explicit NO")
    }

    /// Exercise the preview's real link delegate after jumping to rows that
    /// were initially detached, and verify a draft update becomes visible.
    static func linksAndUpdates(markdown: String) throws {
        let input = markdown + "\n[Remote target](https://example.com/final) and [Local target](Sources/Example.swift).\n"
        let off = try Fixture(enabled: false, theme: .dark, markdown: input)
        let on = try Fixture(enabled: true, theme: .dark, markdown: input)
        defer { off.close(); on.close() }
        func verify(_ fixture: Fixture, virtualized: Bool) throws -> [String] {
            guard let target = fixture.document.richInlineTextViewsInSelectionOrder().first(where: { $0.string.contains("Remote target") }) else {
                throw Failure(description: "link fixture did not render")
            }
            if virtualized { try expect(target.window == nil, "link row was already attached before the jump") }
            guard let row = fixture.document.qaBlockViews.first(where: { target.isDescendant(of: $0) }) else {
                throw Failure(description: "link row has no document block")
            }
            fixture.scroll(toY: row.frame.minY)
            try expect(target.window != nil, "jump did not attach the link row")
            let destinations = target.linkRanges.map(\.destination)
            for destination in ["https://example.com/final", "Sources/Example.swift"] {
                guard let link = target.linkRanges.first(where: { $0.destination == destination }) else {
                    throw Failure(description: "missing link \(destination)")
                }
                try expect(target.textView(target, clickedOnLink: destination, at: link.range.location),
                           "the preview's link delegate did not recognize \(destination)")
            }
            return destinations
        }
        let expected = try verify(off, virtualized: false)
        let actual = try verify(on, virtualized: true)
        try expect(actual == expected, "link destinations changed with visible rows")
        let updated = input + "\nLive update sentinel.\n"
        off.surface.replaceDraft(updated); on.surface.replaceDraft(updated)
        off.settle(); on.settle()
        off.scroll(toY: off.maxScrollY); on.scroll(toY: on.maxScrollY)
        try expect(off.document.qaVisibleText().contains("Live update sentinel")
                   && on.document.qaVisibleText().contains("Live update sentinel"),
                   "updated preview did not show its new last paragraph")
        try expect(on.visibleButUnmounted().isEmpty, "updated preview has an unattached visible row")
        print("[markdown-visible-rows] links and draft update: remounted remote and local links; appended paragraph is visible")
    }

    static func copyButtonBehavior() throws {
        let saved = NSPasteboard.general.pasteboardItems?.map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        } ?? []
        defer {
            NSPasteboard.general.clearContents()
            let items = saved.map { pairs -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (type, data) in pairs { item.setData(data, forType: type) }
                return item
            }
            if !items.isEmpty { NSPasteboard.general.writeObjects(items) }
        }
        for theme in TokenTheme.allCases {
            let markdown = fixtureMarkdown(sections: 15) + "\n```swift\nlet copySentinel = 42\n```\n\n" + String(repeating: "Tail paragraph.\n\n", count: 24)
            for fraction: CGFloat in [0, 0.25, 0.5, 0.75] {
                let stable = try Fixture(enabled: true, theme: theme, markdown: markdown)
                let native = try Fixture(enabled: false, theme: theme, markdown: markdown, nativeCopyTitle: true)
                defer { stable.close(); native.close() }
                guard let code = stable.document.qaBlockViews.compactMap({ $0 as? CodeBlockView }).last,
                      let original = native.document.qaBlockViews.compactMap({ $0 as? CodeBlockView }).last,
                      let host = stable.window.contentView else { throw Failure(description: "no code copy button") }
                try expect(code.window == nil, "copy row must start unattached")
                let scale = max(1, stable.window.backingScaleFactor)
                let y = ((code.frame.minY - 20) * scale).rounded() / scale + fraction / scale
                try expect(y < stable.maxScrollY, "copy fixture does not leave room for fractional offsets")
                stable.scroll(toY: y); native.scroll(toY: y)
                try expect(stable.document.qaScrollOffsetY == y && native.document.qaScrollOffsetY == y,
                           "copy fixture did not reach its requested fractional offset")
                let button = code.copyButton
                let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
                let hit = host.hitTest(host.convert(point, from: nil))
                try expect(hit === button, "\(theme): copy hit reaches \(String(describing: hit)), not the button")
                try expect(button.accessibilityLabel() == original.copyButton.accessibilityLabel(),
                           "\(theme): copy button accessibility label changed")
                func pixels(_ view: NSView) -> Data {
                    let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                    view.cacheDisplay(in: view.bounds, to: rep)
                    return Data(bytes: rep.bitmapData!, count: rep.bytesPerPlane)
                }
                button.highlight(true); original.copyButton.highlight(true)
                stable.settle(); native.settle()
                try expect(pixels(button) == pixels(original.copyButton),
                           "\(theme): pressed copy button differs from native at y=\(y)")
                button.highlight(false); original.copyButton.highlight(false)
                NSPasteboard.general.clearContents()
                guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: stable.window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
                      let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: stable.window.windowNumber,
                        context: nil, eventNumber: 2, clickCount: 1, pressure: 0) else {
                    throw Failure(description: "could not create Copy mouse events")
                }
                NSApp.postEvent(up, atStart: false)
                button.mouseDown(with: down)
                try expect((NSPasteboard.general.string(forType: .string) ?? "").contains("let copySentinel = 42"),
                           "\(theme): clicking Copy did not copy the code")
                NSPasteboard.general.clearContents()
                try expect(button.accessibilityPerformPress(), "\(theme): accessibility could not press Copy")
                try expect((NSPasteboard.general.string(forType: .string) ?? "").contains("let copySentinel = 42"),
                           "\(theme): accessibility press did not copy the code")
            }
        }
        print("[markdown-visible-rows] copy button: hit testing, pressed pixels, action and accessibility match native")
    }

    // MARK: 1. Pixel identity

    static func pixelIdentity(markdown: String) throws {
        for theme in TokenTheme.allCases {
            let off = try Fixture(enabled: false, theme: theme, markdown: markdown)
            let on = try Fixture(enabled: true, theme: theme, markdown: markdown)
            let control = try Fixture(enabled: false, theme: theme, markdown: markdown, nativeCopyTitle: true)
            defer { off.close(); on.close(); control.close() }
            try expect(off.document.qaMountedRowIndices.count == off.document.qaRowCount,
                       "switch off must attach every row; attached \(off.document.qaMountedRowIndices.count) of \(off.document.qaRowCount)")
            try expect(on.document.qaDocumentHeight == off.document.qaDocumentHeight,
                       "\(theme): document height changed with the switch on: \(on.document.qaDocumentHeight) vs \(off.document.qaDocumentHeight)")
            let maxY = off.maxScrollY
            try expect(maxY > off.document.qaClipHeight * 4, "fixture must scroll several clips; max offset \(maxY)")
            // Include a fractional device-pixel offset: a newly attached code
            // block's Copy label has previously differed there. The second off
            // fixture checks that the pixel comparison itself is stable.
            let pixel = 1 / max(1, on.window.backingScaleFactor)
            func aligned(_ y: CGFloat) -> CGFloat { (y / pixel).rounded() * pixel }
            for y in [0, aligned(maxY * 0.37), aligned(maxY * 0.5 + 13), aligned(maxY * 0.5 + 13) + pixel / 4, aligned(maxY * 0.5 + 13) + pixel / 2, aligned(maxY * 0.5 + 13) + 3 * pixel / 4, maxY] {
                off.scroll(toY: y)
                on.scroll(toY: y)
                control.scroll(toY: y)
                try expect(off.pixels() == control.pixels(),
                           "\(theme) y=\(y): two switch-off controls rendered different pixels")
                try expect(on.document.qaScrollOffsetY == off.document.qaScrollOffsetY,
                           "\(theme) y=\(y): scroll offsets differ \(on.document.qaScrollOffsetY) vs \(off.document.qaScrollOffsetY)")
                let mounted = on.document.qaMountedRowIndices.count
                try expect(mounted > 0 && mounted < on.document.qaRowCount / 2,
                           "\(theme) y=\(y): switch on attached \(mounted) of \(on.document.qaRowCount) rows; the feature is not active")
                try expect(on.pixels() == off.pixels(),
                           "\(theme) y=\(y): the switch-on document rendered different pixels from the switch-off document")
                print("[markdown-visible-rows] pixels \(theme) y=\(Int(y)): identical, \(mounted)/\(on.document.qaRowCount) rows attached")
            }
            // A theme update and a width change must still agree with the
            // original native title, not merely with the other switched arm.
            let alternate: TokenTheme = theme == .dark ? .light : .dark
            for fixture in [off, on, control] {
                fixture.window.appearance = NSAppearance(named: alternate == .dark ? .darkAqua : .aqua)
                fixture.document.applyTheme(alternate)
                fixture.window.setContentSize(NSSize(width: 450, height: 460))
                fixture.document.frame = fixture.window.contentView!.bounds
                fixture.scroll(toY: 0)
            }
            try expect(off.pixels() == control.pixels() && on.pixels() == control.pixels(),
                       "\(theme): theme change and resize differ from the native reference")
            // Restore the initial appearance and size for the positive control.
            for fixture in [off, on, control] {
                fixture.window.appearance = NSAppearance(named: theme == .dark ? .darkAqua : .aqua)
                fixture.document.applyTheme(theme)
                fixture.window.setContentSize(NSSize(width: 620, height: 460))
                fixture.document.frame = fixture.window.contentView!.bounds
                fixture.settle()
            }
            // Positive control: the comparison sees a missing visible row.
            on.scroll(toY: aligned(maxY * 0.5 + 13))
            off.scroll(toY: aligned(maxY * 0.5 + 13))
            let visible = on.document.qaDocumentVisibleRect
            guard let victim = on.document.qaBlockViews.firstIndex(where: {
                $0.frame.intersects(visible) && $0.superview != nil
                    && $0.frame.minY >= visible.minY && $0.frame.maxY <= visible.maxY
            }) else { throw Failure(description: "positive control: no fully visible row") }
            on.document.qaDetachRow(at: victim)
            try expect(on.pixels() != off.pixels(),
                       "positive control: detaching visible row \(victim) did not change the pixels; the comparison is blind")
        }
    }

    // MARK: 3. Scrolling

    static func scrolling(markdown: String) throws {
        let on = try Fixture(enabled: true, theme: .dark, markdown: markdown)
        let off = try Fixture(enabled: false, theme: .dark, markdown: markdown)
        defer { on.close(); off.close() }
        var steps = 0
        // Wheel-sized steps, down then up, through the clip view: every scroll
        // path (wheel, keyboard, scroller, restoration) ends in the clip's
        // `scroll(to:)`, whose bounds change is what attaches rows. Synthetic
        // wheel events in an off-screen window are processed asynchronously and
        // drop the first event, so they cannot be a deterministic witness here.
        for direction: CGFloat in [1, -1] {
            var moved = 0
            for _ in 0..<200 {
                let before = on.document.qaScrollOffsetY
                let next = min(on.maxScrollY, max(0, before + direction * 37))
                let clip = on.document.qaScrollView.contentView
                clip.scroll(to: NSPoint(x: 0, y: next))
                on.document.qaScrollView.reflectScrolledClipView(clip)
                off.document.qaScroll(toY: next)
                // Checked before any layout pass: a scroll must attach rows itself.
                let missing = on.visibleButUnmounted()
                try expect(missing.isEmpty,
                           "after a scroll step to y=\(on.document.qaScrollOffsetY), rows \(missing) meet the clip but are not attached")
                on.settle(); off.settle()
                try expect(on.document.qaScrollOffsetY == off.document.qaScrollOffsetY && on.document.qaScrollOffsetY == next,
                           "scroll diverged: on \(on.document.qaScrollOffsetY), off \(off.document.qaScrollOffsetY), asked \(next)")
                if on.document.qaScrollOffsetY != before { moved += 1 }
                steps += 1
            }
            try expect(moved >= 100, "scroll steps moved the document only \(moved) times")
        }
        // Jumps (scroller drags, restoration) as well as wheel steps.
        let maxY = on.maxScrollY
        for fraction in stride(from: 0.0, through: 1.0, by: 0.0625) {
            on.document.qaScroll(toY: maxY * fraction)
            let missing = on.visibleButUnmounted()
            try expect(missing.isEmpty, "after a jump to y=\(Int(maxY * fraction)), rows \(missing) meet the clip but are not attached")
            steps += 1
        }
        // A taller clip shows more rows: a resize must attach them.
        on.scroll(toY: maxY * 0.4)
        on.window.setContentSize(NSSize(width: 620, height: 900))
        on.document.frame = on.window.contentView!.bounds
        on.settle()
        try expect(on.visibleButUnmounted().isEmpty, "growing the tile left visible rows unattached")
        // Position survives a theme re-render, exactly as with the switch off.
        on.window.setContentSize(NSSize(width: 620, height: 460))
        on.document.frame = on.window.contentView!.bounds
        let y = (maxY * 0.6).rounded()
        on.scroll(toY: y); off.scroll(toY: y)
        on.document.applyTheme(.light); off.document.applyTheme(.light)
        on.settle(); off.settle()
        try expect(on.document.qaScrollOffsetY == off.document.qaScrollOffsetY,
                   "a theme change moved the reader differently: on \(on.document.qaScrollOffsetY), off \(off.document.qaScrollOffsetY), from \(y)")
        try expect(on.visibleButUnmounted().isEmpty, "a theme change left visible rows unattached")
        let appended = markdown + "\nAppended paragraph.\n"
        on.surface.replaceDraft(appended); off.surface.replaceDraft(appended)
        on.settle(); off.settle()
        try expect(on.document.qaScrollOffsetY == off.document.qaScrollOffsetY,
                   "re-rendering the draft moved the reader differently: on \(on.document.qaScrollOffsetY), off \(off.document.qaScrollOffsetY)")
        try expect(on.visibleButUnmounted().isEmpty, "re-rendering the draft left visible rows unattached")
        print("[markdown-visible-rows] scrolling: \(steps) steps, no visible row unattached, offsets equal to switch-off")
    }

    // MARK: 2. Selection into unattached rows, then copy

    static func selectionAndCopy(markdown: String) throws {
        let saved = NSPasteboard.general.pasteboardItems?.map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        } ?? []
        defer {
            NSPasteboard.general.clearContents()
            let items = saved.map { pairs -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (type, data) in pairs { item.setData(data, forType: type) }
                return item
            }
            if !items.isEmpty { NSPasteboard.general.writeObjects(items) }
        }

        func dragAndCopy(_ fixture: Fixture) throws -> (copied: String, selectedUnattached: Int) {
            fixture.scroll(toY: 0)
            let views = fixture.document.richInlineTextViewsInSelectionOrder()
            guard let first = views.first(where: { $0.superview != nil && $0.window != nil && !$0.string.isEmpty }) else {
                throw Failure(description: "no attached prose to start a selection in")
            }
            let window = fixture.window
            let down = first.convert(NSPoint(x: 4, y: first.bounds.midY), to: nil)
            // Below the clip: AppKit's autoscroll carries the drag down the document.
            let below = NSPoint(x: down.x + 40, y: -30)
            var number = 1
            func mouse(_ type: NSEvent.EventType, _ point: NSPoint) throws -> NSEvent {
                number += 1
                guard let event = NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: number, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
                ) else { throw Failure(description: "could not create \(type)") }
                return event
            }
            let start = try mouse(.leftMouseDown, down)
            for _ in 0..<60 { NSApp.postEvent(try mouse(.leftMouseDragged, below), atStart: false) }
            NSApp.postEvent(try mouse(.leftMouseUp, below), atStart: false)
            first.mouseDown(with: start)
            fixture.settle()
            try expect(fixture.document.qaScrollOffsetY > fixture.document.qaClipHeight * 2,
                       "the drag did not autoscroll the document (offset \(fixture.document.qaScrollOffsetY))")
            try expect(window.firstResponder === first,
                       "the selection's anchor stopped being first responder after the drag scrolled it away")
            let selected = fixture.document.richInlineTextViewsInSelectionOrder().filter { $0.selectedRange().length > 0 }
            let unattached = selected.filter { $0.window == nil }.count
            NSPasteboard.general.clearContents()
            // The real Copy route: the action goes to the window's first responder.
            _ = window.firstResponder?.tryToPerform(#selector(NSText.copy(_:)), with: nil)
            return (NSPasteboard.general.string(forType: .string) ?? "", unattached)
        }

        let off = try Fixture(enabled: false, theme: .dark, markdown: markdown)
        let reference = try dragAndCopy(off)
        off.close()
        let on = try Fixture(enabled: true, theme: .dark, markdown: markdown)
        defer { on.close() }
        let result = try dragAndCopy(on)
        try expect(!reference.copied.isEmpty && reference.copied.contains("\n"),
                   "reference drag copied nothing useful: \(reference.copied.prefix(80))")
        try expect(result.selectedUnattached > 0,
                   "the selection did not reach any unattached row; the witness does not cover the feature")
        try expect(result.copied == reference.copied,
                   "copy with the switch on yielded \(result.copied.count) characters, the switch-off copy \(reference.copied.count)")
        // Scroll the anchor's rows away too, then copy again: still the whole text.
        on.document.qaScroll(toY: on.maxScrollY)
        on.settle()
        NSPasteboard.general.clearContents()
        _ = on.window.firstResponder?.tryToPerform(#selector(NSText.copy(_:)), with: nil)
        try expect(NSPasteboard.general.string(forType: .string) == reference.copied,
                   "after scrolling the selection out of the clip, copy no longer yields the full text")
        // A selection to the last row, which has never been attached, the way a
        // drag released past the document's end leaves it.
        func extendToEnd(_ fixture: Fixture) -> String {
            fixture.scroll(toY: 0)
            let views = fixture.document.richInlineTextViewsInSelectionOrder().filter { !$0.string.isEmpty }
            views.forEach { $0.setSelectedRange(NSRange(location: 0, length: 0)) }
            guard let first = views.first, let last = views.last else { return "" }
            fixture.window.makeFirstResponder(first)
            first.qaExtendSelection(to: last, anchor: 0, targetCharacter: (last.string as NSString).length)
            NSPasteboard.general.clearContents()
            _ = fixture.window.firstResponder?.tryToPerform(#selector(NSText.copy(_:)), with: nil)
            return NSPasteboard.general.string(forType: .string) ?? ""
        }
        let fullOff = try Fixture(enabled: false, theme: .dark, markdown: markdown)
        let fullReference = extendToEnd(fullOff)
        fullOff.close()
        try expect(fullReference.contains("Final sentinel") && fullReference.contains("Paragraph 23 opens")
                   && fullReference.contains("mounted"),
                   "reference whole-document copy is incomplete (\(fullReference.count) chars)")
        let fresh = try Fixture(enabled: true, theme: .dark, markdown: markdown)
        defer { fresh.close() }
        let neverAttached = fresh.document.qaBlockViews.count - Set(fresh.document.qaMountedRowIndices).count
        let full = extendToEnd(fresh)
        try expect(full == fullReference,
                   "a selection into never-attached rows copied \(full.count) characters; switch off copies \(fullReference.count)")
        print("[markdown-visible-rows] selection: whole-document copy reached \(neverAttached) never-attached rows, identical to switch-off (\(full.count) chars)")
        print("[markdown-visible-rows] selection: drag copied \(result.copied.count) chars across \(result.selectedUnattached) unattached rows, identical to switch-off")
    }

    // MARK: 4. Accessibility and find

    static func accessibilityTexts(_ root: Any) -> [String] {
        var texts: [String] = []
        func walk(_ element: Any, depth: Int) {
            guard depth < 12, let object = element as? NSObject & NSAccessibilityProtocol else { return }
            let value = (object.accessibilityValue() as? String) ?? object.accessibilityLabel() ?? ""
            if !value.isEmpty { texts.append(value) }
            for child in object.accessibilityChildren() ?? [] { walk(child, depth: depth + 1) }
        }
        for child in ((root as? NSView)?.accessibilityChildren() ?? []) { walk(child, depth: 0) }
        return texts
    }

    static func documentBody(_ fixture: Fixture) -> NSView? {
        fixture.document.qaScrollView.documentView
    }

    static func accessibility(markdown: String) throws {
        let off = try Fixture(enabled: false, theme: .dark, markdown: markdown)
        let on = try Fixture(enabled: true, theme: .dark, markdown: markdown)
        defer { off.close(); on.close() }
        let y = (off.maxScrollY * 0.5).rounded()
        off.scroll(toY: y); on.scroll(toY: y)
        guard let offBody = documentBody(off), let onBody = documentBody(on) else {
            throw Failure(description: "no document body")
        }
        guard let offLast = off.document.richInlineTextViewsInSelectionOrder().first(where: { $0.string.contains("Final sentinel") }),
              let onLast = on.document.richInlineTextViewsInSelectionOrder().first(where: { $0.string.contains("Final sentinel") }) else {
            throw Failure(description: "accessibility frame fixture lacks its final text")
        }
        try expect(offLast.window != nil && onLast.window == nil,
                   "accessibility frame witness did not start with a detached row")
        guard let selected = on.document.richInlineTextViewsInSelectionOrder().first(where: { $0.window != nil && $0.string.utf16.count >= 4 }) else {
            throw Failure(description: "accessibility fixture has no visible selectable text")
        }
        on.window.makeFirstResponder(selected)
        let selectionViews = on.document.richInlineTextViewsInSelectionOrder()
        guard let lastSelection = selectionViews.last(where: { !$0.string.isEmpty }), lastSelection !== selected else {
            throw Failure(description: "accessibility fixture lacks a second selection row")
        }
        selected.qaExtendSelection(to: lastSelection, anchor: 1, targetCharacter: min(3, lastSelection.string.utf16.count))
        let offViews = off.document.richInlineTextViewsInSelectionOrder()
        guard let index = selectionViews.firstIndex(where: { $0 === selected }),
              offViews.count == selectionViews.count, let offTarget = offViews.last(where: { !$0.string.isEmpty }) else {
            throw Failure(description: "accessibility selection reference differs")
        }
        offViews[index].qaExtendSelection(to: offTarget, anchor: 1, targetCharacter: min(3, offTarget.string.utf16.count))
        let selectionBefore = selectionViews.map { $0.selectedRange() }
        try expect(selectionBefore.filter { $0.length > 0 }.count > 1,
                   "accessibility fixture did not select across rows")
        let reference = accessibilityTexts(offBody)
        let texts = accessibilityTexts(onBody)
        try expect(on.window.firstResponder === selected && selectionViews.map({ $0.selectedRange() }) == selectionBefore,
                   "accessibility traversal lost the active responder or multi-row selection")
        try expect(reference.contains(where: { $0.contains("Final sentinel") })
                   && reference.contains(where: { $0.contains("Paragraph 0 opens") }),
                   "reference accessibility tree lacks the first and last rows")
        try expect(texts == reference,
                   "accessibility text differs with the switch on: \(texts.count) strings vs \(reference.count)")
        try expect(onLast.window != nil && on.document.qaMountedRowIndices.count == on.document.qaRowCount,
                   "accessibility traversal left rows detached")
        func frames(_ root: NSView) -> [NSRect] {
            var result: [NSRect] = []
            func walk(_ value: Any, depth: Int) {
                guard depth < 12, let object = value as? NSObject & NSAccessibilityProtocol else { return }
                result.append(object.accessibilityFrame())
                for child in object.accessibilityChildren() ?? [] { walk(child, depth: depth + 1) }
            }
            for child in root.accessibilityChildren() ?? [] { walk(child, depth: 0) }
            return result
        }
        let expectedFrames = frames(offBody), actualFrames = frames(onBody)
        func distance(_ a: NSRect, _ b: NSRect) -> CGFloat {
            max(abs(a.minX - b.minX), abs(a.minY - b.minY), abs(a.width - b.width), abs(a.height - b.height))
        }
        let maxFrameDifference = zip(expectedFrames, actualFrames).map { distance($0, $1) }.max() ?? .infinity
        // TextKit may grow a text view by a point when it attaches. That is a
        // usable screen frame; an unattached view at (0,0) is not.
        try expect(expectedFrames.count == actualFrames.count && maxFrameDifference <= 2,
                   "accessibility screen frames differ by up to \(maxFrameDifference) points (counts \(expectedFrames.count)/\(actualFrames.count))")
        // An accessibility client can retain this element while the document
        // moves. It must remain attached and track the same screen geometry.
        off.scroll(toY: 0); on.scroll(toY: 0)
        try expect(onLast.window != nil && distance(offLast.accessibilityFrame(), onLast.accessibilityFrame()) <= 2,
                   "a retained accessibility element lost its frame after scrolling")
        guard let victim = on.document.qaBlockViews.firstIndex(where: { onLast.isDescendant(of: $0) }) else {
            throw Failure(description: "accessibility positive control could not find the final row")
        }
        on.document.qaDetachRow(at: victim)
        try expect(onLast.window == nil && distance(offLast.accessibilityFrame(), onLast.accessibilityFrame()) > 2,
                   "accessibility positive control did not detect a detached frame")
        let update = markdown + "\nAccessible update sentinel.\n"
        off.surface.replaceDraft(update); on.surface.replaceDraft(update)
        off.settle(); on.settle()
        try expect(on.document.qaMountedRowIndices.count == on.document.qaRowCount,
                   "an accessibility-traversed document detached rows after an update")
        try expect(accessibilityTexts(onBody) == accessibilityTexts(offBody),
                   "accessibility tree differs after a draft update")
        print("[markdown-visible-rows] accessibility: \(texts.count) strings and screen frames match; real rows remain attached after traversal and update")
    }

    static func findReport(markdown: String) throws {
        let off = try Fixture(enabled: false, theme: .dark, markdown: markdown)
        let on = try Fixture(enabled: true, theme: .dark, markdown: markdown)
        defer { off.close(); on.close() }
        let reference = off.document.richInlineTextViewsInSelectionOrder()
        let views = on.document.richInlineTextViewsInSelectionOrder()
        try expect(views.map(\.usesFindBar) == reference.map(\.usesFindBar)
                   && views.map(\.usesFindPanel) == reference.map(\.usesFindPanel),
                   "row find configuration changed with visible rows")
        let findBar = views.filter(\.usesFindBar).count
        let findPanel = views.filter(\.usesFindPanel).count
        try expect(findBar == 0 && findPanel == 0,
                   "preview find behavior changed; update the witness to exercise the new path")
        guard let focused = views.first(where: { $0.window != nil && !$0.string.isEmpty }) else {
            throw Failure(description: "find fixture has no visible text row")
        }
        try expect(on.window.makeFirstResponder(focused), "find fixture could not focus its row")
        on.scroll(toY: on.maxScrollY)
        try expect(on.window.firstResponder === focused && focused.window != nil,
                   "scrolling detached the focused row that would receive a find action")
        print("[markdown-visible-rows] find: preview has no document-wide find; row settings match and the focused row stays attached")
    }
}
#endif
