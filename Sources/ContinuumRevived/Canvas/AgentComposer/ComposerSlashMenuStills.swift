import AppKit
import ContinuumRevivedCore

/// Captures the real composer and its child panel on an offscreen canvas.
@MainActor
enum ComposerSlashMenuStills {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private struct Source: AgentCompletionSuggestionSource {
        func suggestions(for query: AgentCompletionQuery) async -> [AgentCompletion] {
            guard query.trigger == "/" else { return [] }

            func command(
                _ name: String, _ detail: String, _ surface: AgentCommandSurface,
                _ scope: AgentCompletionScope = .system
            ) -> AgentCompletion {
                AgentCompletion(
                    id: name, title: name, detail: detail, insertionText: "/\(name)",
                    payload: .command(AgentCommandInvocation(descriptorID: name, name: name, surface: surface)),
                    provenance: AgentCompletionProvenance(scope: scope, sourceIdentifier: "slash-menu-stills"))
            }

            let rows = [
                command("compact", "Summarize the conversation to free context", .array),
                command("model", "Choose the model for this agent", .providerSlash),
                command("review", "Review the current diff", .skill, .project),
                command("release-notes", "Draft notes from merged commits", .promptTemplate, .personal),
                command("rename", "Rename this agent", .array),
                command("context", "Show what fills the context window", .providerSlash),
            ]
            return rows.filter { $0.title.hasPrefix(query.text.lowercased()) }
        }
    }

    static func render(to directory: URL) async throws -> String {
        let previousAppearance = NSApp.appearance
        let previousMotion = ComposerPopoverMotion.animationsEnabledInChecks
        let previousReducedMotion = ComposerPopoverMotion.reduceMotionOverride
        ComposerPopoverMotion.animationsEnabledInChecks = true
        ComposerPopoverMotion.reduceMotionOverride = false
        defer {
            NSApp.appearance = previousAppearance
            ComposerPopoverMotion.animationsEnabledInChecks = previousMotion
            ComposerPopoverMotion.reduceMotionOverride = previousReducedMotion
        }

        let catalog = AgentCatalogQAFixture.codex
        AgentModelCatalog.shared.resetForQA(snapshot: catalog)
        guard let model = catalog.defaultModel else { throw Failure(description: "The model fixture is empty.") }
        let restoreSelection = AgentCatalogQAFixture.pinAmbientSelection(harness: .codex, model: model)
        defer { restoreSelection() }

        var written = 0
        for (name, tag) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            guard let appearance = NSAppearance(named: name) else {
                throw Failure(description: "Could not load \(tag) appearance.")
            }
            let output = directory.appendingPathComponent(tag, isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            NSApp.appearance = appearance
            written += try await capture(appearance: appearance, to: output)
        }
        return "Composer slash menu rendered \(written) offscreen stills in \(directory.path)"
    }

    private static func capture(appearance: NSAppearance, to directory: URL) async throws -> Int {
        let tile = Tile(
            id: UUID(), kind: .managedAgent, title: "Implementation review",
            frame: TileFrame(x: 20, y: 20, width: 592, height: 420),
            zPosition: .fromLegacyRank(1), runtimeRef: nil,
            metadata: TileMetadata(launchProfileId: "managed-agent"))
        let canvas = CanvasNSView(canvasState: CanvasState(
            viewport: CanvasViewport(x: 0, y: 0, zoom: 1), tiles: [tile], groups: [], lastActiveTileId: nil))
        canvas.frame = NSRect(x: 0, y: 0, width: 632, height: 460)
        let window = NSWindow(contentRect: canvas.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = canvas
        window.orderFrontOffscreenForChecks()
        defer { window.orderOut(nil); window.close() }

        let tileView = ManagedAgentTileNSView(tile: tile)
        canvas.install(tileView: tileView, for: tile)
        tileView.wakeChrome()
        canvas.layoutSubtreeIfNeeded()
        guard let composer = tileView.qaComposerForChecks, composer.window === window else {
            throw Failure(description: "The tile did not mount its composer in the offscreen window.")
        }
        composer.qaBindCompletionSource(Source())
        let completion = composer.qaCompletionController
        defer { completion.dismiss() }
        let editor = composer.textView
        guard window.makeFirstResponder(editor), composer.isEditorFocused else {
            throw Failure(description: "The offscreen editor did not take first responder.")
        }
        try await Task.sleep(for: .milliseconds(100))

        func key(_ characters: String, code: UInt16) throws {
            guard let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
            ) else { throw Failure(description: "Could not create a key event for \(characters).") }
            editor.keyDown(with: event)
        }

        var images: [(name: String, image: CGImage)] = []
        func grab(_ name: String, showsMenu: Bool = true) throws {
            let panel = completion.qaPanel
            guard !showsMenu || panel != nil else {
                throw Failure(description: "The slash panel closed before \(name).")
            }
            images.append((name, try image(of: window, panel: panel)))
        }

        try grab("01-composer", showsMenu: false)
        try key("/", code: 44)
        try await waitFor("the open menu") { completion.qaTitles.count == 6 }
        try await Task.sleep(for: .milliseconds(24))
        try grab("02-opening")
        try await Task.sleep(for: .milliseconds(28))
        try grab("03-opening")
        try await Task.sleep(for: .milliseconds(150))
        try grab("04-open")

        try key("r", code: 15)
        try key("e", code: 14)
        try await waitFor("the /re filter") { completion.qaTitles.count == 3 }
        try await Task.sleep(for: .milliseconds(25))
        try grab("05-filtering")
        try await Task.sleep(for: .milliseconds(150))
        try grab("06-filtered")

        let initialFocus = completion.qaFocusedTitle
        try key("\u{F701}", code: 125)
        try await waitFor("the second row to focus") {
            completion.qaFocusedTitle != nil && completion.qaFocusedTitle != initialFocus
        }
        try await Task.sleep(for: .milliseconds(25))
        try grab("07-selecting")
        try await Task.sleep(for: .milliseconds(120))
        try grab("08-selected")

        for (name, image) in images {
            guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                throw Failure(description: "Could not encode \(name).")
            }
            try png.write(to: directory.appendingPathComponent("\(name).png"), options: .atomic)
        }
        return images.count
    }

    private static func waitFor(_ state: String, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !ready() {
            guard ContinuousClock.now < deadline else {
                throw Failure(description: "Timed out waiting for \(state).")
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private static func image(of window: NSWindow, panel: NSPanel?) throws -> CGImage {
        let frame = window.frame
        let frames = [frame] + (panel.map { [$0.frame] } ?? [])
        guard frames.allSatisfy({ rect in !NSScreen.screens.contains { $0.frame.intersects(rect) } }) else {
            throw Failure(description: "A capture window was placed on a display.")
        }

        CATransaction.flush()
        let canvas = try windowImage(window)
        guard let panel else { return canvas }
        guard panel.isVisible else { throw Failure(description: "The slash panel is hidden.") }
        guard frame.contains(panel.frame) else {
            throw Failure(description: "The slash panel extends outside the capture canvas.")
        }

        // The window server captures an individual offscreen window, including
        // its presentation layers and alpha. Blend the child at its live frame.
        let overlay = try windowImage(panel)
        guard let context = CGContext(
            data: nil, width: canvas.width, height: canvas.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: canvas.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw Failure(description: "Could not create the composer composite.")
        }
        let scale = CGFloat(canvas.width) / frame.width
        let child = panel.frame
        context.draw(canvas, in: CGRect(x: 0, y: 0, width: canvas.width, height: canvas.height))
        context.draw(overlay, in: CGRect(x: (child.minX - frame.minX) * scale, y: (child.minY - frame.minY) * scale,
                                         width: child.width * scale, height: child.height * scale))
        guard let image = context.makeImage() else { throw Failure(description: "Could not draw the slash panel.") }
        return image
    }

    private static func windowImage(_ window: NSWindow) throws -> CGImage {
        guard let image = CGWindowListCreateImage(
            .null, .optionIncludingWindow, CGWindowID(window.windowNumber), [.boundsIgnoreFraming, .bestResolution]
        ), image.width >= Int(window.frame.width), image.height >= Int(window.frame.height) else {
            throw Failure(description: "The window server returned no image for window \(window.windowNumber).")
        }
        return image
    }
}
