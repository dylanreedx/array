import AppKit
import ContinuumRevivedAgentContent
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// `--composer-bottom-render <dir>`: stills of the composer box, not a gate.
///
/// Renders the REAL managed-agent tile (Component Lab fixture), light and
/// dark, in the seven states of the 2026-12-01 composer round, through the
/// window server. Offscreen windows only; the model picker is the
/// real `ProviderModelPickerView` drawn inside the capture window (a real
/// panel would clamp itself onto the user's screen and take the keyboard).
@MainActor
enum ComposerBottomRender {
    struct Failure: Error, CustomStringConvertible { let description: String }

    private final class CaptureWindow: NSWindow {
        override var canBecomeKey: Bool { true }
    }

    enum State: String, CaseIterable {
        case idle = "1-idle-send"
        case working = "2-working-stop"
        case stalled = "3-stalled"
        case attachment = "4-attachment"
        case narrow = "5-narrow"
        case modelOpen = "6-model-open"
        case canvasFar = "7-canvas-zoom-60"
    }

    static let tileSize = NSSize(width: 560, height: 520)

    static func run(outDir: URL) async throws -> String {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        let states = (env["CB_STATES"]?.split(separator: ",").compactMap { s in State.allCases.first { $0.rawValue.hasPrefix(String(s)) } })
            ?? State.allCases
        let assets = outDir.appendingPathComponent("assets", isDirectory: true)
        try fm.createDirectory(at: assets, withIntermediateDirectories: true)
        let sample = try makeSamples(in: assets)
        var written = 0
        for dark in [false, true] {
            for state in states {
                let url = outDir.appendingPathComponent("\(state.rawValue)-\(dark ? "dark" : "light").png")
                try await capture(state, dark: dark, sample: sample, to: url)
                written += 1
            }
        }
        return "wrote \(written) stills to \(outDir.path)"
    }

    private static func capture(_ state: State, dark: Bool, sample: Samples, to url: URL) async throws {
        var size = tileSize
        if state == .narrow { size.width = 360 }
        let (window, tile, plane, host) = makeHost(dark: dark, tileSize: size, canvasZoom: state == .canvasFar ? 0.6 : 1)
        defer { window.orderOut(nil) }
        let composer = tile.qaComposerForChecks
        let ready = AgentTileTurnSnapshot(
            state: .ready,
            capabilities: AgentTurnCapabilities(canSend: true, canStop: false, canSteer: false, canQueue: false),
            turnStartedAt: nil)
        let working = AgentTileTurnSnapshot(
            state: .working,
            capabilities: AgentTurnCapabilities(canSend: false, canStop: true, canSteer: true, canQueue: true),
            turnStartedAt: Date())
        switch state {
        case .idle, .modelOpen, .canvasFar:
            tile.qaApplyTurnSnapshotForChecks(ready)
            tile.qaSetComposerDraftForChecks("Add a test for the expired-token path on cold start.")
        case .working:
            tile.qaApplyTurnSnapshotForChecks(working)
        case .stalled:
            var stalled = working
            stalled.stall = AgentTurnStall(quietSince: Date().addingTimeInterval(-60), minutes: 1, openWork: false, canRetry: true)
            tile.qaApplyTurnSnapshotForChecks(stalled)
        case .attachment:
            tile.qaApplyTurnSnapshotForChecks(ready)
            tile.qaSetComposerDraftForChecks("Make the onboarding match this mock.")
            composer?.qaShowImageAttachmentsForCapture(sample.attachments)
            composer?.qaAddFileReferenceForChecks(sample.file)
        case .narrow:
            tile.qaApplyTurnSnapshotForChecks(working)
            tile.qaSetComposerDraftForChecks("also check the iOS build")
        }
        try await settle(tile, plane: plane)
        if state == .modelOpen {
            try showModelPicker(in: tile, host: host)
            try await settle(tile, plane: plane)
        }
        try snapshot(window, to: url)
    }

    /// The real picker surface (and its real shadow chrome), placed above the
    /// trigger where the panel opens when there is no room below.
    private static func showModelPicker(in tile: ManagedAgentTileNSView, host: NSView) throws {
        let button = tile.qaProviderFooterForChecks.modelButton
        let picker = ProviderModelPickerView(items: button.items, selectedID: button.selectedID)
        let chrome = ChoicePanelShadowView(surface: picker)
        let size = picker.intrinsicContentSize
        let margin = ChoicePanelShadowView.margin
        // The tile's body rests in its own off-screen host window (drawn
        // chrome), bottom-aligned with the tile; map through that window.
        var root: NSView = button
        while let up = root.superview { root = up }
        let inRoot = button.convert(button.bounds, to: root)
        let anchor = NSRect(x: tile.frame.minX + inRoot.minX, y: tile.frame.minY + inRoot.minY,
                            width: inRoot.width, height: inRoot.height)
        let gap = CGFloat(Space.s)
        chrome.frame = NSRect(x: anchor.minX - margin, y: anchor.maxY + gap - margin,
                              width: size.width + margin * 2, height: size.height + margin * 2)
        host.addSubview(chrome)
        chrome.layoutSubtreeIfNeeded()
        // Measure where the surface actually landed and lift it clear of the trigger.
        let surface = chrome.surface.convert(chrome.surface.bounds, to: host)
        chrome.frame.origin.y += (anchor.maxY + gap) - surface.minY
    }

    // MARK: - Host

    private static func makeHost(dark: Bool, tileSize: NSSize, canvasZoom: CGFloat)
        -> (NSWindow, ManagedAgentTileNSView, NSView, NSView) {
        let margin: CGFloat = 28
        // Head-room above the tile for the open picker.
        let hostSize = NSSize(width: max(tileSize.width * canvasZoom + margin * 2, 420),
                              height: tileSize.height * canvasZoom + margin * 2)
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSView(frame: NSRect(origin: .zero, size: hostSize))
        host.wantsLayer = true
        host.appearance = appearance
        host.layer?.backgroundColor = SurfaceToken.canvas.color.cgColor(for: dark ? .dark : .light)
        let window = CaptureWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = host
        window.orderFrontOffscreenForChecks()
        let plane = NSView(frame: host.bounds)
        plane.setBoundsSize(NSSize(width: host.bounds.width / canvasZoom, height: host.bounds.height / canvasZoom))
        host.addSubview(plane)
        let tile = LabCatalog.makeManagedAgentFixtureView(includeApproval: false)
        tile.frame = NSRect(x: margin / canvasZoom, y: margin / canvasZoom, width: tileSize.width, height: tileSize.height)
        plane.addSubview(tile)
        tile.layoutSubtreeIfNeeded()
        return (window, tile, plane, host)
    }

    private static func settle(_ tile: NSView, plane: NSView) async throws {
        for _ in 0..<6 {
            tile.layoutSubtreeIfNeeded()
            plane.displayIfNeeded()
            pump(0.06)
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private static func pump(_ seconds: TimeInterval) {
        CATransaction.flush()
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private static func snapshot(_ window: NSWindow, to url: URL) throws {
        window.displayIfNeeded()
        CATransaction.flush()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        guard let image = CGWindowListCreateImage(
            .null, .optionIncludingWindow, CGWindowID(window.windowNumber),
            [.boundsIgnoreFraming, .bestResolution]
        ) else { throw Failure(description: "window server returned no image") }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw Failure(description: "png encode failed")
        }
        try data.write(to: url)
    }

    // MARK: - Samples

    struct Samples {
        var attachments: [AgentPromptImageAttachment]
        var file: AgentPromptFileReference
    }

    private static func makeSamples(in dir: URL) throws -> Samples {
        let w = 1600, h = 1000
        let image = NSImage(size: NSSize(width: w, height: h), flipped: true) { rect in
            SurfaceToken.tileBody.color.nsColor(for: .light).setFill(); rect.fill()
            LineToken.separator.color.nsColor(for: .light).setFill()
            NSBezierPath(rect: NSRect(x: 0, y: 0, width: rect.width, height: 110)).fill()
            AccentToken.accentWorking.color.nsColor(for: .light).withAlphaComponent(0.85).setFill()
            NSBezierPath(roundedRect: NSRect(x: 120, y: 200, width: rect.width - 240, height: 320), xRadius: 24, yRadius: 24).fill()
            LineToken.separator.color.nsColor(for: .light).setFill()
            for i in 0..<4 {
                NSBezierPath(roundedRect: NSRect(x: 120, y: 580 + CGFloat(i) * 90, width: rect.width * 0.6, height: 44),
                             xRadius: 12, yRadius: 12).fill()
            }
            return true
        }
        let url = dir.appendingPathComponent("onboarding-mock.png")
        let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
        try rep.representation(using: .png, properties: [:])!.write(to: url)
        let metadata = AgentImageAttachmentMetadata(
            id: AgentImageAttachmentID(rawValue: "cb-0")!, displayName: "onboarding-mock.png",
            contentType: "public.png", byteCount: 220_000, pixelWidth: UInt(w), pixelHeight: UInt(h))
        let fileURL = dir.appendingPathComponent("AuthClient.swift")
        try Data("// sample\n".utf8).write(to: fileURL)
        return Samples(
            attachments: [AgentPromptImageAttachment(metadata: metadata, fileURL: url)],
            file: AgentPromptFileReference(displayName: "AuthClient.swift", contentType: "public.swift-source", fileURL: fileURL))
    }
}
