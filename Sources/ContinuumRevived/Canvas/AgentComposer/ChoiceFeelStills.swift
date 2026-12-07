import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// Evidence, not a witness (`--choice-feel-film-check`): the real managed-agent
/// tile offscreen, its composer pickers at rest, hovered and pressed, each list
/// open with its icons, and the effort list's entrance as a frame strip — light
/// and dark. Nothing is placed on a display.
@MainActor
enum ChoiceFeelStills {
    private struct Failure: Error, CustomStringConvertible { let description: String }

    static func render(to directory: URL) async throws -> String {
        let previousAppearance = NSApp.appearance
        let previousReduced = ChoicePanelMotion.prefersReducedMotion
        ChoicePanelMotion.prefersReducedMotion = { false }
        defer {
            NSApp.appearance = previousAppearance
            ChoicePanelMotion.prefersReducedMotion = previousReduced
        }
        let catalog = AgentCatalogQAFixture.claude
        AgentModelCatalog.shared.resetForQA(snapshot: catalog)
        guard let model = catalog.models.first(where: {
            (AgentModelCatalog.shared.efforts(for: $0, harness: .claudeCode) ?? []).count >= 4
        }) else { throw Failure(description: "The claude fixture has no effort levels.") }
        let restoreSelection = AgentCatalogQAFixture.pinAmbientSelection(harness: .claudeCode, model: model)
        defer { restoreSelection() }

        var written: [String] = []
        for (name, tag) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            guard let appearance = NSAppearance(named: name) else { throw Failure(description: "No \(tag) appearance.") }
            let output = directory.appendingPathComponent(tag, isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            NSApp.appearance = appearance
            written += try await capture(appearance: appearance, model: model, to: output)
            try await ComposerGrowthProbe.film(to: output, appearance: appearance)
        }
        return "Choice feel rendered \(written.count) offscreen images in \(directory.path)"
    }

    private static func capture(appearance: NSAppearance, model: String, to directory: URL) async throws -> [String] {
        let tile = Tile(
            id: UUID(), kind: .managedAgent, title: "Implementation review",
            frame: TileFrame(x: 20, y: 20, width: 620, height: 520),
            zPosition: .fromLegacyRank(1), runtimeRef: nil,
            metadata: TileMetadata(launchProfileId: "managed-agent"))
        let canvas = CanvasNSView(canvasState: CanvasState(
            viewport: CanvasViewport(x: 0, y: 0, zoom: 1), tiles: [tile], groups: [], lastActiveTileId: nil))
        canvas.frame = NSRect(x: 0, y: 0, width: 660, height: 560)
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
        let footer = tileView.qaProviderFooterForChecks
        guard footer.window === window else { throw Failure(description: "The tile did not mount its footer.") }
        let efforts = AgentModelCatalog.shared.efforts(for: model, harness: .claudeCode) ?? []
        footer.apply(AgentLaunchSelection(harness: .claudeCode, model: model, thinking: efforts.count > 2 ? efforts[2] : "high"))
        canvas.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))

        var names: [String] = []
        func save(_ image: CGImage, _ name: String) throws {
            guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                throw Failure(description: "Could not encode \(name).")
            }
            try png.write(to: directory.appendingPathComponent("\(name).png"), options: .atomic)
            names.append(name)
        }
        // The composer card's bottom band, where the pickers live.
        let row = footer.convert(footer.bounds, to: nil).insetBy(dx: -24, dy: -18)

        for (label, button) in [("effort", footer.effortButton), ("harness", footer.harnessButton)] {
            button.presentsOffscreenForQA = true
            let centre = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            func mouse(_ type: NSEvent.EventType) -> NSEvent? {
                NSEvent.mouseEvent(with: type, location: centre, modifierFlags: [],
                                   timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                   context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
            }
            try save(try crop(try image(of: window, panel: nil), window: window, to: row), "\(label)-1-rest")
            if let enter = NSEvent.enterExitEvent(with: .mouseEntered, location: centre, modifierFlags: [], timestamp: 0,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                  trackingNumber: 0, userData: nil) {
                button.mouseEntered(with: enter)
            }
            try await Task.sleep(for: .milliseconds(180))
            try save(try crop(try image(of: window, panel: nil), window: window, to: row), "\(label)-2-hover")

            // Press: the list opens on mouse-down, so frame 0 is the pressed
            // trigger under a list that has not yet faded in.
            guard let down = mouse(.leftMouseDown) else { throw Failure(description: "No mouse event.") }
            button.mouseDown(with: down)
            CATransaction.flush()
            guard let panel = button.qaPresentedPanel else { throw Failure(description: "\(label) list did not open.") }
            let start = CACurrentMediaTime()
            var strip: [(ms: Int, image: CGImage)] = []
            let union = row.union(window.convertFromScreen(panel.frame)).insetBy(dx: -8, dy: -8)
            for target in [0, 30, 60, 90, 130, 220] {
                let elapsed = (CACurrentMediaTime() - start) * 1000
                if Double(target) > elapsed { try await Task.sleep(for: .milliseconds(Int(Double(target) - elapsed))) }
                let ms = Int((CACurrentMediaTime() - start) * 1000)
                strip.append((ms, try crop(try image(of: window, panel: panel), window: window, to: union)))
            }
            try save(try crop(try image(of: window, panel: nil), window: window, to: row), "\(label)-3-pressed-trigger")
            if let up = mouse(.leftMouseUp) { button.mouseUp(with: up) }
            try await Task.sleep(for: .milliseconds(200))
            try save(try crop(try image(of: window, panel: panel), window: window, to: union), "\(label)-4-open")
            try save(try hstack(strip.map(\.image)), "\(label)-5-open-strip-" + strip.map { "\($0.ms)" }.joined(separator: "-"))
            button.dismissPopoverForQA()
            if let exit = NSEvent.enterExitEvent(with: .mouseExited, location: centre, modifierFlags: [], timestamp: 0,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                 trackingNumber: 0, userData: nil) {
                button.mouseExited(with: exit)
            }
            try await Task.sleep(for: .milliseconds(250))
        }

        // The model picker hosts itself on a screen, so its surface is shown in
        // its own offscreen window with the same panel chrome.
        let items = footer.modelButton.items + AgentCatalogQAFixture.codex.models.map {
            ChoiceItem(id: $0, title: AgentCatalogQAFixture.codex.displayNames[$0] ?? $0, icon: .provider($0))
        }
        let picker = ProviderModelPickerView(items: items, selectedID: model)
        let chrome = ChoicePanelShadowView(surface: picker)
        let size = picker.intrinsicContentSize
        let margin = ChoicePanelShadowView.margin
        let pickerWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: size.width + margin * 2 + 40, height: size.height + margin * 2 + 40),
            styleMask: .borderless, backing: .buffered, defer: false)
        pickerWindow.isReleasedWhenClosed = false
        pickerWindow.appearance = appearance
        let host = NSView(frame: NSRect(origin: .zero, size: pickerWindow.frame.size))
        host.wantsLayer = true
        host.layer?.backgroundColor = SurfaceToken.canvas.color.cgColor(for: host.effectiveTokenTheme)
        chrome.frame = NSRect(x: 20, y: 20, width: size.width + margin * 2, height: size.height + margin * 2)
        host.addSubview(chrome)
        pickerWindow.contentView = host
        pickerWindow.orderFrontOffscreenForChecks()
        defer { pickerWindow.orderOut(nil); pickerWindow.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        try save(try image(of: pickerWindow, panel: nil), "model-picker-open")
        return names
    }

    static func hstack(_ images: [CGImage]) throws -> CGImage {
        guard let first = images.first else { throw Failure(description: "No frames.") }
        let gap = 12
        let width = images.reduce(0) { $0 + $1.width } + gap * (images.count - 1)
        guard let context = CGContext(
            data: nil, width: width, height: first.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw Failure(description: "No strip context.")
        }
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: first.height))
        var x = 0
        for image in images {
            context.draw(image, in: CGRect(x: x, y: 0, width: image.width, height: image.height))
            x += image.width + gap
        }
        guard let strip = context.makeImage() else { throw Failure(description: "No strip image.") }
        return strip
    }

    /// `rect` in window coordinates, cut from a full-window capture.
    private static func crop(_ image: CGImage, window: NSWindow, to rect: NSRect) throws -> CGImage {
        let scale = CGFloat(image.width) / window.frame.width
        let bounded = rect.intersection(NSRect(origin: .zero, size: window.frame.size))
        let flipped = CGRect(x: bounded.minX * scale, y: (window.frame.height - bounded.maxY) * scale,
                             width: bounded.width * scale, height: bounded.height * scale).integral
        guard let cut = image.cropping(to: flipped) else { throw Failure(description: "Crop failed.") }
        return cut
    }

    static func image(of window: NSWindow, panel: NSWindow?) throws -> CGImage {
        let frame = window.frame
        let frames = [frame] + (panel.map { [$0.frame] } ?? [])
        guard frames.allSatisfy({ rect in !NSScreen.screens.contains { $0.frame.intersects(rect) } }) else {
            throw Failure(description: "A capture window was placed on a display.")
        }
        CATransaction.flush()
        let base = try windowImage(window)
        guard let panel, panel.isVisible else { return base }
        let overlay = try windowImage(panel)
        guard let context = CGContext(
            data: nil, width: base.width, height: base.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: base.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw Failure(description: "No composite context.")
        }
        let scale = CGFloat(base.width) / frame.width
        let child = panel.frame
        context.draw(base, in: CGRect(x: 0, y: 0, width: base.width, height: base.height))
        context.draw(overlay, in: CGRect(x: (child.minX - frame.minX) * scale, y: (child.minY - frame.minY) * scale,
                                         width: child.width * scale, height: child.height * scale))
        guard let composite = context.makeImage() else { throw Failure(description: "No composite.") }
        return composite
    }

    private static func windowImage(_ window: NSWindow) throws -> CGImage {
        guard let image = CGWindowListCreateImage(
            .null, .optionIncludingWindow, CGWindowID(window.windowNumber), [.boundsIgnoreFraming, .bestResolution]
        ), image.width >= Int(window.frame.width), image.height >= Int(window.frame.height) else {
            throw Failure(description: "No window-server image for window \(window.windowNumber).")
        }
        return image
    }
}
