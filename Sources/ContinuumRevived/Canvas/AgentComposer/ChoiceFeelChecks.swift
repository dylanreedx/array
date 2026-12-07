import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// How a dropdown FEELS, witnessed through the real event path: the trigger
/// says it is clickable, hovers, holds its press until release, and its list
/// arrives with the shared motion (or none under Reduce Motion), every option
/// beside its icon. Runs inside `--choice-geometry-check`.
@MainActor
enum ChoiceFeelChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    private static func expect(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        if !condition { throw Failure(description: "choice feel: \(message())") }
    }

    /// A check window that can be key, so a posted click lands on its view
    /// rather than activating the window.
    private final class KeyWindow: NSWindow {
        override var canBecomeKey: Bool { true }
    }

    static func run() throws {
        let catalog = AgentModelCatalog.shared
        let previous = catalog.snapshot(for: .claudeCode)
        let previousEfforts: [String: [String]] = Dictionary(uniqueKeysWithValues:
            previous.models.compactMap { model in catalog.efforts(for: model, harness: .claudeCode).map { (model, $0) } })
        defer {
            catalog.resetForQA(snapshot: AgentHarnessCatalogSnapshot(
                harness: .claudeCode, readiness: previous.readiness, models: previous.models,
                displayNames: previous.displayNames, contextWindows: previous.contextWindows,
                effortLevels: previousEfforts, refreshedAt: previous.refreshedAt, defaultModel: previous.defaultModel))
        }
        let fixture = AgentCatalogQAFixture.claude
        catalog.resetForQA(snapshot: fixture)
        guard let model = fixture.models.first(where: { (catalog.efforts(for: $0, harness: .claudeCode) ?? []).count >= 4 }),
              let efforts = catalog.efforts(for: model, harness: .claudeCode) else {
            throw Failure(description: "choice feel: the claude fixture advertises no effort levels")
        }

        let previousReduced = ChoicePanelMotion.prefersReducedMotion
        defer { ChoicePanelMotion.prefersReducedMotion = previousReduced }

        let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 420),
                               styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil) }
        let footer = AgentComposerFooterView(
            frame: NSRect(x: 20, y: 360, width: 640, height: AgentComposerFooterView.height))
        window.contentView?.addSubview(footer)
        window.orderFrontOffscreenForChecks()
        window.makeKey()
        footer.apply(AgentLaunchSelection(harness: .claudeCode, model: model, thinking: efforts[1]))
        window.contentView?.layoutSubtreeIfNeeded()
        footer.layoutSubtreeIfNeeded()
        let button = footer.effortButton
        button.presentsOffscreenForQA = true
        try expect(!button.isHidden && button.frame.width > 0, "the effort trigger is not laid out")

        // 1. The pointer: AppKit's own cursor-rect walk registers a pointing hand.
        window.resetCursorRects()
        try expect(button.qaRegisteredCursors.contains(.pointingHand),
                   "the trigger registered no pointing-hand cursor rect (got \(button.qaRegisteredCursors))")

        // 2. Hover: the tracking area exists, and entering paints the hover fill.
        // AppKit installs tracking areas on its own update pass; run it.
        button.updateTrackingAreas()
        try expect(button.trackingAreas.contains { $0.options.contains(.mouseEnteredAndExited) && $0.owner === button },
                   "the trigger has no enter/exit tracking area")
        let theme = button.effectiveTokenTheme
        let resting = button.layer?.backgroundColor
        guard let enter = NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                 trackingNumber: 0, userData: nil),
              let exit = NSEvent.enterExitEvent(with: .mouseExited, location: .zero, modifierFlags: [], timestamp: 0,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                trackingNumber: 0, userData: nil) else {
            throw Failure(description: "choice feel: could not synthesize tracking events")
        }
        button.mouseEntered(with: enter)
        try expect(button.qaIsHovered
                   && button.layer?.backgroundColor?.components == AgentSurfaceRole.rowHover.color.cgColor(for: theme).components
                   && button.layer?.backgroundColor?.components != resting?.components,
                   "hovering did not paint the hover fill")
        try expect(button.layer?.animation(forKey: "choiceButton.fill") != nil, "the hover fill snapped instead of easing")

        // 3. Press through NSApp: the pressed fill holds while the button is down,
        // the list opens, and the release clears the press.
        let centre = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            guard let event = NSEvent.mouseEvent(
                with: type, location: centre, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                throw Failure(description: "choice feel: could not create a mouse event")
            }
            return event
        }
        ChoicePanelMotion.prefersReducedMotion = { false }
        NSApp.sendEvent(try mouse(.leftMouseDown))
        try expect(button.qaIsPressed
                   && button.layer?.backgroundColor?.components == AgentSurfaceRole.rowSelected.color.cgColor(for: theme).components,
                   "a held press does not paint the pressed fill")
        try expect(button.qaIsPopoverPresented, "pressing the trigger did not open its list")
        NSApp.sendEvent(try mouse(.leftMouseUp))
        try expect(!button.qaIsPressed, "releasing the trigger left it pressed")

        // 4. The list arrives with the shared motion, dropping down from a trigger
        // it sits below, and settles on its final frame with no filter left.
        guard let panel = button.qaPresentedPanel, let chrome = panel.contentView, let layer = chrome.layer else {
            throw Failure(description: "choice feel: the open list has no panel")
        }
        let triggerOnScreen = window.convertPoint(toScreen: centre)
        try expect(panel.frame.maxY <= triggerOnScreen.y, "fixture: the list did not open below its trigger")
        guard let entrance = layer.animation(forKey: ChoicePanelMotion.enterKey) as? CAAnimationGroup,
              let slide = entrance.animations?.compactMap({ $0 as? CABasicAnimation })
                  .first(where: { $0.keyPath == "transform.translation.y" }),
              let from = (slide.fromValue as? NSNumber)?.doubleValue else {
            throw Failure(description: "choice feel: the list appeared without the shared entrance")
        }
        try expect(from > 0, "a list below its trigger must drop down from it (translation from \(from))")
        try expect(entrance.duration >= 0.12 && entrance.duration <= 0.18,
                   "the entrance lasts \(entrance.duration)s, outside 120-180 ms")
        RunLoop.current.run(until: Date().addingTimeInterval(entrance.duration + 0.2))
        try expect(layer.animation(forKey: ChoicePanelMotion.enterKey) == nil && layer.opacity == 1
                   && (layer.filters?.isEmpty ?? true),
                   "the entrance did not settle on the final frame (opacity \(layer.opacity), filters \(layer.filters ?? []))")

        // 5. Every option sits beside its icon, and every enabled row says it is
        // clickable. The levels follow the CLI's own order.
        guard let list = button.qaPresentedList else { throw Failure(description: "choice feel: no open list") }
        try expect(list.qaVisibleIconIDs == Set(efforts),
                   "effort rows without an icon: \(Set(efforts).subtracting(list.qaVisibleIconIDs).sorted())")
        try expect(button.items.enumerated().allSatisfy { $0.element.icon == .level($0.offset + 1, of: efforts.count) },
                   "effort icons do not climb in the catalogue's order")
        panel.resetCursorRects()
        try expect(list.qaPointingHandRowIDs == Set(efforts),
                   "rows without a pointing hand: \(Set(efforts).subtracting(list.qaPointingHandRowIDs).sorted())")
        button.mouseExited(with: exit)
        button.dismissPopoverForQA()
        RunLoop.current.run(until: Date().addingTimeInterval(ChoicePanelMotion.leaveDuration + 0.1))

        // 6. Reduce Motion: the same press opens the list with no entrance at all.
        ChoicePanelMotion.prefersReducedMotion = { true }
        NSApp.sendEvent(try mouse(.leftMouseDown))
        NSApp.sendEvent(try mouse(.leftMouseUp))
        guard let still = button.qaPresentedPanel?.contentView?.layer else {
            throw Failure(description: "choice feel: the reduced-motion press did not open the list")
        }
        try expect(still.animation(forKey: ChoicePanelMotion.enterKey) == nil,
                   "Reduce Motion still animated the list in")
        button.dismissPopoverForQA()

        // 7. The model picker's provider rail draws the CLI marks, not letters.
        // Two providers Array has marks for, qualified the way the catalogue is.
        let railIDs = ["anthropic/rail-fixture"] + AgentCatalogQAFixture.codex.models
        let picker = ProviderModelPickerView(
            items: railIDs.map { ChoiceItem(id: $0, title: $0, icon: .provider($0)) }, selectedID: railIDs[0])
        try expect(picker.qaProviderIDs.count == 2 && Set(picker.qaProvidersWithMarks) == Set(picker.qaProviderIDs),
                   "provider rail buttons without a mark: \(Set(picker.qaProviderIDs).subtracting(picker.qaProvidersWithMarks).sorted())")
        print("ChoiceFeelChecks passed: cursor, hover, held press, drop-down entrance \(Int(entrance.duration * 1000)) ms, reduced motion, \(efforts.count) effort icons, rail marks for \(picker.qaProviderIDs)")
    }
}
