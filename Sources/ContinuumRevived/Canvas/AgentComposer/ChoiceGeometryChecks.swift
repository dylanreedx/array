import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// Deterministic geometry witness for the agent tile's custom selects
/// (`--choice-geometry-check`).
///
/// Every earlier truncation gate measured the closed TRIGGER. Nothing compared a
/// popped-open ROW's label frame against the string that row has to draw, which
/// is where the reported defect lived: the panel sizes itself from the glyph run
/// (`NSString.size`) while each row insets its label by the row chrome AND the
/// label cell's own horizontal padding, so every row elided at every panel width.
///
/// The fixtures use realistic LIVE display names ("Claude Sonnet 4.5"), not the
/// bare ids the other QA fixtures carry: an id with no display name is short
/// enough to hide the deficit behind `minimumWidth`, which is exactly why the
/// shipped gates stayed green.
@MainActor
enum ChoiceGeometryChecks {
    enum CheckError: Error, CustomStringConvertible {
        case message(String)
        var description: String {
            if case let .message(text) = self { return text }
            return "choice geometry check failed"
        }
    }

    private static func expect(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        if !condition { throw CheckError.message(message()) }
    }

    /// The width below which a real label ELIDES, measured from a real
    /// `NSTextField` and from nothing the production controls compute.
    ///
    /// This must not route through `ChoiceLabelMetrics`: a gate that re-derives
    /// its expectation from the same expression the control sizes itself with
    /// agrees with the control by construction and cannot fail.
    private static func requiredLabelWidth(_ title: String, font: NSFont) -> CGFloat {
        let field = NSTextField(labelWithString: title)
        field.font = font
        // `intrinsicContentSize` is itself the under-reporting quantity — it omits
        // the cell's horizontal inset, so a gate built on it declared a label that
        // elides at four points too narrow to be "wide enough". Ask the cell.
        let unbounded = NSRect(
            x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        return ceil(max(field.intrinsicContentSize.width,
                        field.cell?.cellSize(forBounds: unbounded).width ?? 0))
    }

    /// Titles of the length the live catalogue actually produces.
    private static let longTitles = [
        "Claude Fable 5.1",
        "Claude Sonnet 4.5",
        "GPT-5.6 Luna",
        "openai-codex/gpt-5.3-codex-spark",
    ]

    private static let zooms: [AgentPageZoom] = [
        AgentPageZoom(percent: 80),
        AgentPageZoom(percent: 100),
        AgentPageZoom(percent: 125),
        AgentPageZoom(percent: 150),
    ]

    static func run() throws {
        // FIRST, before anything writes: the owner's agent keys must come out of
        // this leg exactly as they went in, never rewritten even for a moment.
        let standardGuard = QAStandardDefaultsGuard(keys: QAStandardDefaultsGuard.agentSelectionKeys)
        // Hermetic against ambient harness state, in-process only: deleting the key
        // here deleted the owner's real harness choice inside the prod bundle.
        let unpinAmbientSelection = AgentCatalogQAFixture.pinAmbientSelection(
            harness: .claudeCode,
            model: AgentModelCatalog.shared.snapshot(for: .claudeCode).seedModel ?? "")
        defer { unpinAmbientSelection() }

        try checkMeasuredCellInset()
        try checkPopoverRowsDrawTheirTitles()
        try checkTriggerKeepsItsTitleAtIntrinsicWidth()
        try checkFooterDoesNotCondenseWithSurplusWidth()
        try checkCatalogRefreshRerunsTheFitDecision()
        try checkShortRowShortensOneTriggerAndNoMenu()
        try checkSubPointRoundingKeepsTheTitle()
        try ChoiceFeelChecks.run()
        try checkGeminiModelRowsCarryTheirMark()
        try checkIconAndLabelVerticalCentering()
        let touched = standardGuard.finish()
        guard touched.isEmpty else {
            throw CheckError.message("the leg wrote the owner's agent keys in the standard defaults domain: \(touched)")
        }
    }

    // MARK: - 1. The cell inset is a measurement, not a guess

    private static func checkMeasuredCellInset() throws {
        for zoom in zooms {
            let font = NSFont.token(.label, zoom: zoom)
            let inset = ChoiceLabelMetrics.cellInset(for: font)
            try expect(inset > 0,
                       "a label cell's horizontal inset must measure above zero at \(zoom.percent)%, got \(inset)")
            for title in longTitles {
                let measured = ChoiceLabelMetrics.labelWidth(for: title, font: font)
                let needed = requiredLabelWidth(title, font: font)
                try expect(measured >= needed,
                           "measured label width \(measured) is under what a real label needs "
                           + "(\(needed)) for \"\(title)\" at \(zoom.percent)%")
            }
        }
    }

    // MARK: - 2. THE GAP: a popped-open row must be able to draw its own title

    private static func checkPopoverRowsDrawTheirTitles() throws {
        let cases: [(name: String, presentation: ChoiceListPresentation, icons: Bool, details: Bool)] = [
            ("choices", .choices, false, false),
            ("choices+detail", .choices, false, true),
            ("compactChoices", .compactChoices, false, false),
            ("compactChoices+detail", .compactChoices, false, true),
            ("commands", .commands, false, false),
            ("commands+icon", .commands, true, false),
            ("slashCommands", .slashCommands, false, true),
            ("slashCommands-no-icon", .slashCommands, false, false),
            ("completions", .completions, false, true),
        ]
        for testCase in cases {
            for zoom in zooms {
                let items = longTitles.enumerated().map { index, title in
                    ChoiceItem(
                        id: "id-\(index)",
                        title: title,
                        detail: testCase.details ? "\(title) — the id tail it demotes" : nil,
                        icon: testCase.icons ? .system("gearshape") : nil)
                }
                let list = ChoiceListView(
                    items: items, selectedID: items.first?.id,
                    presentation: testCase.presentation)
                list.applyPageZoom(zoom)
                // The panel adopts exactly this size (ChoicePopoverController), so
                // this is the width production gives the list, not a chosen one.
                list.frame = NSRect(origin: .zero, size: list.intrinsicContentSize)
                list.layoutSubtreeIfNeeded()

                let titleFont = NSFont.token(.body, zoom: zoom)
                let detailFont = NSFont.token(.caption, zoom: zoom)
                let frames = list.qaRowTextFrames
                try expect(frames.count == items.count,
                           "every row must be laid out, got \(frames.count) of \(items.count)")
                for (item, frame) in zip(items, frames) {
                    let needed = requiredLabelWidth(item.title, font: titleFont)
                    try expect(frame.title.width + 0.5 >= needed,
                               "[\(testCase.name) @\(zoom.percent)%] row \"\(item.title)\" draws in "
                               + "\(frame.title.width)pt but needs \(needed)pt "
                               + "(panel width \(list.bounds.width)pt, short by "
                               + "\(needed - frame.title.width)pt) — the row truncates at the panel's own width")
                    if let detail = item.detail, let detailFrame = frame.detail {
                        let detailNeeded = requiredLabelWidth(detail, font: detailFont)
                        try expect(detailFrame.width + 0.5 >= detailNeeded,
                                   "[\(testCase.name) @\(zoom.percent)%] detail \"\(detail)\" draws in "
                                   + "\(detailFrame.width)pt but needs \(detailNeeded)pt")
                    }
                }
            }
        }
    }

    // MARK: - 3. The closed trigger keeps its title at its own intrinsic width

    private static func checkTriggerKeepsItsTitleAtIntrinsicWidth() throws {
        for zoom in zooms {
            for title in longTitles {
                let button = ChoiceButton(title: "Model")
                button.applyPageZoom(zoom)
                button.items = [ChoiceItem(id: "only", title: title)]
                button.selectedID = "only"
                button.frame = NSRect(origin: .zero, size: button.intrinsicContentSize)
                button.layoutSubtreeIfNeeded()
                let needed = requiredLabelWidth(title, font: NSFont.token(.label, zoom: zoom))
                try expect(button.qaTitleFrameWidth + 0.5 >= needed,
                           "[trigger @\(zoom.percent)%] \"\(title)\" draws in \(button.qaTitleFrameWidth)pt "
                           + "but needs \(needed)pt at the button's own intrinsic width "
                           + "(\(button.intrinsicContentSize.width)pt)")
                try expect(button.qaTitleDrawsWithoutTruncation,
                           "[trigger @\(zoom.percent)%] \"\(title)\" reports truncation at intrinsic width")
            }
        }
    }

    // MARK: - 4. Surplus width must never produce a condensed or elided footer

    private static func checkFooterDoesNotCondenseWithSurplusWidth() throws {
        AgentModelCatalog.shared.resetForQA(
            options: ["anthropic/claude-sonnet-4-5", "openai-codex/gpt-5.3-codex-spark"],
            displayNames: [
                "anthropic/claude-sonnet-4-5": "Claude Sonnet 4.5",
                "openai-codex/gpt-5.3-codex-spark": "GPT-5.3 Codex Spark",
            ])
        defer { AgentModelCatalog.shared.resetForQA() }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 120),
            styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let footer = AgentComposerFooterView(
            frame: NSRect(x: 0, y: 40, width: 640, height: AgentComposerFooterView.height))
        window.contentView?.addSubview(footer)
        window.orderFrontOffscreenForChecks()
        footer.apply(AgentLaunchSelection(
            harness: .pi, model: "anthropic/claude-sonnet-4-5", thinking: "medium"))
        footer.frame = NSRect(x: 0, y: 40, width: 640, height: AgentComposerFooterView.height)
        window.contentView?.layoutSubtreeIfNeeded()
        footer.layoutSubtreeIfNeeded()

        try expect(footer.qaFitsCurrentTitles,
                   "640pt is plenty of room for three triggers, yet the footer reports no fit")
        try expect(!footer.effortButton.isHidden,
                   "effort must stay visible when the row has surplus width")
        try expect(footer.modelButton.qaRenderedTitle == "Claude Sonnet 4.5",
                   "the model trigger must show the live display name with room to spare, got "
                   + "\"\(footer.modelButton.qaRenderedTitle)\"")
        for (name, button) in [("harness", footer.harnessButton),
                               ("model", footer.modelButton),
                               ("effort", footer.effortButton)] {
            let needed = requiredLabelWidth(
                button.qaRenderedTitle, font: NSFont.token(.label, zoom: .default))
            try expect(button.qaTitleFrameWidth + 0.5 >= needed && button.qaTitleDrawsWithoutTruncation,
                       "[footer @640pt] the \(name) trigger truncates \"\(button.qaRenderedTitle)\" "
                       + "in \(button.qaTitleFrameWidth)pt (needs \(needed)pt) "
                       + "while the row has surplus width")
        }
    }

    // MARK: - 5. An async catalogue refresh re-runs the fit decision

    private static func checkCatalogRefreshRerunsTheFitDecision() throws {
        // Before the refresh the catalogue has bare ids; after it, the long live
        // names arrive. The host width is chosen BETWEEN the two fitting widths,
        // so the refresh genuinely changes the answer the fit decision owes.
        let model = "pi/m1"
        let longName = "Claude Sonnet 4.5 Extended Thinking"
        AgentModelCatalog.shared.resetForQA(options: [model], displayNames: [:])
        defer { AgentModelCatalog.shared.resetForQA() }

        let gap = CGFloat(Space.m)
        let fixedWidth = ChoiceButton.fittingWidth(forTitle: AgentHarness.pi.rawValue)
            + gap + ChoiceButton.fittingWidth(forTitle: "Medium") + gap
        let beforeWidth = fixedWidth + ChoiceButton.fittingWidth(forTitle: model)
        let afterWidth = fixedWidth + ChoiceButton.fittingWidth(forTitle: longName)
        try expect(afterWidth > beforeWidth + 8,
                   "fixture is inert: the live name must need more room than the id "
                   + "(\(afterWidth) vs \(beforeWidth))")
        let hostWidth = ceil((beforeWidth + afterWidth) / 2)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 120),
            styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let footer = AgentComposerFooterView(
            frame: NSRect(x: 0, y: 40, width: hostWidth, height: AgentComposerFooterView.height))
        window.contentView?.addSubview(footer)
        window.orderFrontOffscreenForChecks()
        footer.apply(AgentLaunchSelection(harness: .pi, model: model, thinking: "medium"))
        footer.frame = NSRect(x: 0, y: 40, width: hostWidth, height: AgentComposerFooterView.height)
        window.contentView?.layoutSubtreeIfNeeded()
        footer.layoutSubtreeIfNeeded()
        try expect(footer.modelButton.qaRenderedTitle == model,
                   "before the refresh the trigger shows the bare id, got "
                   + "\"\(footer.modelButton.qaRenderedTitle)\"")

        AgentModelCatalog.shared.resetForQA(
            options: [model], displayNames: [model: longName])
        NotificationCenter.default.post(
            name: AgentModelCatalog.didRefreshNotification, object: AgentModelCatalog.shared)
        // Two passes: the fit decision runs in `layout()` and re-installs titles,
        // which the stack then re-solves — production gets both across run-loop
        // turns, and a check that took only one would be measuring a half-applied
        // layout rather than the footer's settled answer.
        window.contentView?.layoutSubtreeIfNeeded()
        footer.layoutSubtreeIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
        footer.layoutSubtreeIfNeeded()

        try expect(footer.modelButton.qaRenderedTitle != model,
                   "the refresh must install the live display name on the trigger")
        try expect(footer.modelButton.qaTitleFrameWidth + 0.5 >= requiredLabelWidth(
                       footer.modelButton.qaRenderedTitle, font: NSFont.token(.label, zoom: .default))
                   && footer.modelButton.qaTitleDrawsWithoutTruncation,
                   "after an async catalogue refresh the model trigger draws \""
                   + "\(footer.modelButton.qaRenderedTitle)\" in \(footer.modelButton.qaTitleFrameWidth)pt "
                   + "but needs \(footer.modelButton.qaMeasuredTitleWidth)pt — the fit decision did not "
                   + "re-run when the longer title arrived")
    }

    // MARK: - 6. A row a point short shortens ONE trigger, and never a menu

    private static func checkShortRowShortensOneTriggerAndNoMenu() throws {
        // All-or-nothing compaction turned "Claude Code / Claude Sonnet 4.5 /
        // Medium" into "Claude / claude-sonnet-4-5 / Med" a point below the full
        // fit, menu rows included, though each menu sizes to its own content.
        let model = "anthropic/claude-sonnet-4-5"
        let fixtureEfforts = ["low", "medium", "high"]
        let catalog = AgentModelCatalog.shared
        let previousClaudeSnapshot = catalog.snapshot(for: .claudeCode)
        // snapshot(for:) omits effort levels; retain the exact prior capabilities too.
        let previousClaudeEfforts: [String: [String]] = Dictionary(uniqueKeysWithValues:
            previousClaudeSnapshot.models.compactMap { model in
                catalog.efforts(for: model, harness: .claudeCode).map { (model, $0) }
            })
        let previousClaude = AgentHarnessCatalogSnapshot(
            harness: .claudeCode, readiness: previousClaudeSnapshot.readiness,
            models: previousClaudeSnapshot.models, displayNames: previousClaudeSnapshot.displayNames,
            contextWindows: previousClaudeSnapshot.contextWindows, effortLevels: previousClaudeEfforts,
            refreshedAt: previousClaudeSnapshot.refreshedAt, defaultModel: previousClaudeSnapshot.defaultModel)
        defer { catalog.resetForQA(snapshot: previousClaude) }
        catalog.resetForQA(snapshot: .init(
            harness: .claudeCode, readiness: .ready, models: [model],
            effortLevels: [model: fixtureEfforts]))
        try expect(AgentModelConfig.thinkingOptions(for: model, harness: .claudeCode) == fixtureEfforts,
                   "the shortened-row fixture must advertise its Claude effort menu")

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 120),
            styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let footer = AgentComposerFooterView(
            frame: NSRect(x: 0, y: 40, width: 640, height: AgentComposerFooterView.height))
        window.contentView?.addSubview(footer)
        window.orderFrontOffscreenForChecks()
        footer.apply(AgentLaunchSelection(harness: .claudeCode, model: model, thinking: "medium"))
        // The footer's own measure of the full titles, one point short of it.
        let hostWidth = floor(footer.qaRequiredWidth(for: .full)) - 1
        try expect(footer.qaRequiredWidth(for: .shortEffort) <= hostWidth,
                   "fixture is inert: shortening the effort alone does not fit \(hostWidth)pt; \(footer.qaFitTiersDescription)")
        let fullModelTitle = footer.modelButton.items.first(where: { $0.id == model })?.title ?? ""
        footer.frame = NSRect(x: 0, y: 40, width: hostWidth, height: AgentComposerFooterView.height)
        for _ in 0..<2 {
            window.contentView?.layoutSubtreeIfNeeded()
            footer.layoutSubtreeIfNeeded()
        }

        let rendered = [footer.modelButton, footer.effortButton].map(\.qaRenderedTitle)
        try expect(footer.harnessButton.isHidden && rendered == [fullModelTitle, "Med"],
                   "[footer @\(hostWidth)pt, 1pt under the full fit] expected only the effort to shorten "
                   + "(\(fullModelTitle) / Med) with the separate harness trigger unified into the model picker, got \(rendered); \(footer.qaFitTiersDescription)")
        for (label, button) in [("model", footer.modelButton), ("effort", footer.effortButton)] {
            try expect(button.qaTitleDrawsWithoutTruncation,
                       "[footer @\(hostWidth)pt] the \(label) trigger ellipsizes \"\(button.qaRenderedTitle)\"")
        }
        try expect(fullModelTitle == model
                       && footer.modelButton.items.allSatisfy {
                           !$0.id.contains("/") || $0.title != AgentComposerFooterView.abbreviatedModel($0.id)
                       }
                       && footer.qaEffortTitles == fixtureEfforts.map(\.capitalized),
                   "a shortened trigger shortened its menu rows too: "
                   + "model \(footer.qaModelTitles), effort \(footer.qaEffortTitles)")
        footer.effortButton.presentPopover()
        defer { footer.effortButton.dismissPopoverForQA() }
        try expect(footer.effortButton.qaTruncatedPresentedRowTitles == [],
                   "the effort menu ellipsizes \(footer.effortButton.qaTruncatedPresentedRowTitles ?? ["<not presented>"])")
    }

    // MARK: - 7. Sub-point layout rounding never ellipsizes a title

    private static func checkSubPointRoundingKeepsTheTitle() throws {
        // A canvas zoom snaps view frames to device pixels, so the footer's stack
        // can hand a trigger a fraction of a point under its intrinsic width with
        // the row full of surplus. Measured in the dictation film (r10), a working
        // Codex tile at canvas zoom 3.13: harness frame 103.888pt, intrinsic 104pt,
        // label 37.888pt for "Codex", which needs 38pt. AppKit drew "Cod…".
        // `qaTitleDrawsWithoutTruncation` allows 0.5pt and passed it, so this
        // compares strictly against what the label's own cell needs.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 120),
            styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let button = ChoiceButton(title: "Codex")
        button.selectedIcon = .provider("openai/")
        window.contentView?.addSubview(button)
        window.orderFrontOffscreenForChecks()
        let intrinsic = button.intrinsicContentSize.width
        for deficit in [0.112, 0.25, 0.5, 0.9] as [CGFloat] {
            button.frame = NSRect(x: 0, y: 40, width: intrinsic - deficit, height: ChoiceButton.controlHeight)
            button.layoutSubtreeIfNeeded()
            try expect(button.qaTitleFrameWidth >= button.qaTitleDrawingWidth - 0.001,
                       "[\"Codex\" trigger \(deficit)pt under its intrinsic \(intrinsic)pt] the label gets "
                       + "\(button.qaTitleFrameWidth)pt but its cell needs \(button.qaTitleDrawingWidth)pt, "
                       + "so it ellipsizes a title the row has room for")
        }
        // Negative control: a trigger genuinely too narrow still ellipsizes. The
        // tolerance absorbs rounding, never a real shortfall.
        button.frame = NSRect(x: 0, y: 40, width: intrinsic - 12, height: ChoiceButton.controlHeight)
        button.layoutSubtreeIfNeeded()
        try expect(button.qaTitleFrameWidth < button.qaTitleDrawingWidth - 8,
                   "a trigger 12pt short must still shorten its label (got \(button.qaTitleFrameWidth)pt for "
                   + "\(button.qaTitleDrawingWidth)pt)")
    }

    // MARK: - 8. Gemini model rows draw Gemini's mark

    private static func checkGeminiModelRowsCarryTheirMark() throws {
        let footer = AgentComposerFooterView(frame: NSRect(x: 0, y: 0, width: 560, height: 32))
        _ = footer.qaPickHarness(.gemini)
        let rows = footer.qaModelItems.filter { $0.id.hasPrefix("google/") }
        try expect(!rows.isEmpty, "the Gemini model picker has no rows")
        guard let mark = BrandMark96.load("gemini")?.tiffRepresentation else {
            throw CheckError.message("the Gemini mark did not load")
        }
        for row in rows {
            try expect(row.icon?.image()?.tiffRepresentation == mark,
                       "model row \(row.id) does not draw the Gemini mark")
        }
        // Effort-suffixed agy models decompose into base models + a real
        // effort picker, matching Claude Code and Codex. Standalone models
        // without effort variants (Orchestrator) hide the effort button.
        let names = AgentModelCatalog.shared.snapshot(for: .gemini).displayNames
        try expect(rows.allSatisfy { names[$0.id] == $0.title }, "Gemini model rows must show clean base names: \(rows.map(\.title))")
        try expect(!footer.effortButton.isHidden, "the effort picker must be visible on Gemini effort-capable models")
        try expect(footer.qaEffortTitles == ["Low", "Medium", "High", "Xhigh"],
                   "Gemini 4 Neon must offer its sorted effort levels (got \(footer.qaEffortTitles))")
        _ = footer.qaPickModel("google/gemini-4-carbon")
        try expect(!footer.effortButton.isHidden && footer.qaEffortTitles == ["Low", "Medium", "High"],
                   "Gemini 4 Carbon must offer Low/Medium/High (got \(footer.qaEffortTitles))")
        // Switching from xhigh on Neon to Carbon (which does not offer xhigh)
        // must auto-adjust to a supported effort rather than leaving xhigh stale.
        _ = footer.qaPickModel("google/gemini-4-neon")
        _ = footer.qaPickThinking("xhigh")
        try expect(footer.qaSettings.thinking == "xhigh", "Neon must accept xhigh")
        _ = footer.qaPickModel("google/gemini-4-carbon")
        try expect(footer.qaSettings.thinking == "medium",
                   "switching Neon(xhigh) -> Carbon must auto-adjust to medium, got \(footer.qaSettings.thinking)")
        _ = footer.qaPickModel("google/gemini-pro-orchestrator-neon")
        try expect(footer.effortButton.isHidden, "standalone Orchestrator models must hide the effort picker")
        // Legacy suffixed records (persisted before effort decomposition) stay
        // visible as an off-catalog model with the effort picker hidden, and
        // switching to a decomposed base model restores the effort picker.
        footer.apply(AgentLaunchSelection(harness: .gemini, model: "google/gemini-4-neon-high", thinking: "medium"))
        try expect(footer.qaModelItems.contains(where: { $0.id == "google/gemini-4-neon-high" }),
                   "legacy suffixed Gemini record must stay visible in the model picker")
        try expect(footer.effortButton.isHidden,
                   "legacy suffixed Gemini record must hide the separate effort picker")
        _ = footer.qaPickModel("google/gemini-4-neon")
        try expect(!footer.effortButton.isHidden && footer.qaEffortTitles == ["Low", "Medium", "High", "Xhigh"],
                   "switching off a legacy suffixed Gemini model must restore the effort picker")
        _ = footer.qaPickHarness(.codex)
        try expect(!footer.effortButton.isHidden, "the effort picker must come back on Codex")
    }

    // MARK: - 9. Icons and labels share the control's vertical centre

    /// A subview's rendered ink extent in its parent's top-down space.
    private static func renderedInk(of subview: NSView, in parent: NSView) -> (minY: CGFloat, maxY: CGFloat)? {
        guard !subview.isHidden, subview.bounds.width > 0, subview.bounds.height > 0,
              let rep = subview.bitmapImageRepForCachingDisplay(in: subview.bounds) else { return nil }
        subview.cacheDisplay(in: subview.bounds, to: rep)
        guard let data = rep.bitmapData else { return nil }
        var minY = rep.pixelsHigh
        var maxY = -1
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide where data[y * rep.bytesPerRow + x * 4 + 3] > 12 {
                minY = min(minY, y)
                maxY = max(maxY, y)
            }
        }
        guard maxY >= minY else { return nil }
        let scale = CGFloat(rep.pixelsHigh) / subview.bounds.height
        let top = parent.isFlipped ? subview.frame.minY : parent.bounds.height - subview.frame.maxY
        return (top + CGFloat(minY) / scale, top + CGFloat(maxY + 1) / scale)
    }

    private static func fmt(_ value: CGFloat) -> String { String(format: "%.2f", value) }

    /// Every icon's and the label block's ink centre against the control's
    /// centre; each is held to `tolerance`, so icon and label are within twice
    /// that of each other. Offenders are appended, never thrown, so one red run
    /// lists them all.
    private static func measureCentering(
        _ control: NSView, name: String, labelsSpanBlock: Bool = false,
        tolerance: CGFloat = 0.5, into offenders: inout [String]
    ) {
        control.layoutSubtreeIfNeeded()
        let boxMid = control.bounds.height / 2
        var labelInks: [(minY: CGFloat, maxY: CGFloat)] = []
        for sub in control.subviews where !sub.isHidden {
            if sub is NSImageView, let ink = renderedInk(of: sub, in: control) {
                let mid = (ink.minY + ink.maxY) / 2
                if abs(mid - boxMid) > tolerance {
                    offenders.append("[\(name)] icon ink midY \(fmt(mid)) vs control midY \(fmt(boxMid)): "
                                     + "\(fmt(mid - boxMid))pt")
                }
            } else if let field = sub as? NSTextField {
                // Measured on a capital: a descender ("Stop") or an ascender
                // would bias the ink centre of the real string.
                let shown = field.stringValue
                field.stringValue = "H"
                if let ink = renderedInk(of: field, in: control) { labelInks.append(ink) }
                field.stringValue = shown
            }
        }
        guard !labelInks.isEmpty else { return }
        let top = labelInks.map(\.minY).min() ?? 0
        let bottom = labelInks.map(\.maxY).max() ?? 0
        let labelMid = (top + bottom) / 2
        if abs(labelMid - boxMid) > tolerance {
            offenders.append("[\(name)] label ink midY \(fmt(labelMid)) vs control midY \(fmt(boxMid)): "
                             + "\(fmt(labelMid - boxMid))pt")
        }
    }

    private static func checkIconAndLabelVerticalCentering() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 320),
            styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        window.orderFrontOffscreenForChecks()
        var offenders: [String] = []
        func host(_ view: NSView) -> NSView {
            window.contentView?.addSubview(view)
            return view
        }

        for zoom in zooms {
            let tag = "@\(zoom.percent)%"
            func action(_ state: AgentComposerTurnPresentationState, _ caps: AgentComposerPresentedCapabilities,
                        draft: Bool) -> ComposerActionButton {
                let button = ComposerActionButton(presentation: .resolve(state: state, capabilities: caps, hasDraft: draft))
                button.applyPageZoom(zoom)
                button.frame = NSRect(origin: .zero, size: button.intrinsicContentSize)
                _ = host(button)
                return button
            }
            let send = action(.ready, AgentComposerPresentedCapabilities(canSend: true, canStop: false, canSteer: false, canQueue: false), draft: true)
            measureCentering(send, name: "Send \(tag)", into: &offenders)
            send.removeFromSuperview()
            let stop = action(.working, AgentComposerPresentedCapabilities(canSend: false, canStop: true, canSteer: false, canQueue: false), draft: false)
            measureCentering(stop, name: "Stop \(tag)", into: &offenders)
            stop.isCompact = true
            stop.frame = NSRect(origin: .zero, size: stop.intrinsicContentSize)
            measureCentering(stop, name: "Stop compact \(tag)", into: &offenders)
            stop.removeFromSuperview()

            let sendChoice = ComposerSendChoiceView(frame: .zero)
            sendChoice.setChoices(ComposerSendChoiceView.choices(for: AgentTurnCapabilities(
                canSend: true, canStop: true, canSteer: true, canQueue: true)))
            sendChoice.applyPageZoom(zoom)
            sendChoice.primaryButton.applyPageZoom(zoom)
            sendChoice.menuButton.applyPageZoom(zoom)
            sendChoice.frame = NSRect(origin: .zero, size: sendChoice.intrinsicContentSize)
            _ = host(sendChoice)
            sendChoice.layoutSubtreeIfNeeded()
            measureCentering(sendChoice.primaryButton, name: "Steer \(tag)", into: &offenders)
            measureCentering(sendChoice.menuButton, name: "Steer chevron \(tag)", into: &offenders)
            sendChoice.removeFromSuperview()

            // The mic: icon only, so its ink centre against its own bounds.
            let mic = ComposerDictationButton(frame: .zero)
            mic.applyPageZoom(zoom)
            mic.frame = NSRect(origin: .zero, size: mic.intrinsicContentSize)
            _ = host(mic)
            measureCentering(mic, name: "Dictation mic \(tag)", into: &offenders)
            mic.removeFromSuperview()

            // A bare trigger with a leading icon, then the footer's three real
            // triggers inside the composer.
            let choice = ChoiceButton(title: "Claude Code")
            choice.selectedIcon = .provider("anthropic/")
            choice.applyPageZoom(zoom)
            choice.frame = NSRect(origin: .zero, size: choice.intrinsicContentSize)
            _ = host(choice)
            measureCentering(choice, name: "ChoiceButton \(tag)", into: &offenders)
            choice.removeFromSuperview()

            let footer = AgentComposerFooterView(frame: NSRect(x: 0, y: 0, width: 640, height: 40))
            _ = footer.qaPickHarness(.claudeCode)
            footer.applyPageZoom(zoom)
            _ = host(footer)
            footer.layoutSubtreeIfNeeded()
            for (button, label) in [(footer.harnessButton, "Footer harness"), (footer.modelButton, "Footer model"),
                                    (footer.effortButton, "Footer effort")] where !button.isHidden {
                measureCentering(button, name: "\(label) \(tag)", into: &offenders)
            }
            footer.removeFromSuperview()

            // Rows with an icon: one line, then title over detail.
            for (presentation, pname) in [(ChoiceListPresentation.choices, "choices"), (.commands, "commands"),
                                          (.menu, "menu"), (.slashCommands, "slashCommands")] {
                for detail in [false, true] {
                    let items = (0..<2).map { index in
                        ChoiceItem(id: "r\(index)", title: "Hello Home",
                                   detail: detail ? "Hello Home" : nil, icon: .system("gearshape"))
                    }
                    let list = ChoiceListView(items: items, selectedID: nil, presentation: presentation)
                    list.applyPageZoom(zoom)
                    list.frame = NSRect(origin: .zero, size: list.intrinsicContentSize)
                    _ = host(list)
                    list.layoutSubtreeIfNeeded()
                    if let row = list.qaRowViews.first {
                        // A detail row centres its title+detail block, so only
                        // the icon is held to the row centre there.
                        measureCentering(row, name: "Row \(pname)\(detail ? "+detail" : "") \(tag)",
                                         tolerance: 0.5, into: &offenders)
                    }
                    list.removeFromSuperview()
                }
            }
        }
        try expect(offenders.isEmpty,
                   "\(offenders.count) off-centre icon/label measurements (limit 0.5pt):\n  "
                   + offenders.joined(separator: "\n  "))
    }
}
