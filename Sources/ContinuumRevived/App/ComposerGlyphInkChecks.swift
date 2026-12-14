import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// `--composer-glyph-ink-check`: the composer's mic, Send arrow and Stop square
/// draw their INK centred in their buttons, and the mic and the action glyph
/// share one centre line.
///
/// Centring the image view's frame is not enough (7c551ca94 did that and the
/// arrow still sat off the mic): an SF Symbol's image box carries its own
/// alignment padding, so a centred box can draw its ink off centre. This check
/// never reads a frame to decide alignment. It renders the real managed agent
/// tile's composer box, offscreen, at 1x and 2x in light and dark, through
/// the production presentation path (turn snapshots, typing through the text
/// system), and measures where the glyph pixels actually are.
///
/// Ink edges are estimated to a fraction of a pixel from the anti-aliased
/// coverage of the outermost row and column, so a 1x render is held to the
/// same 0.5 pt as a 2x one.
@MainActor
enum ComposerGlyphInkChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    private final class KeyableFixtureWindow: NSWindow {
        override var canBecomeKey: Bool { true }
    }

    static let tolerance: CGFloat = 0.5

    struct Ink {
        let name: String
        /// Ink centre minus button centre, in points; +y is up.
        let dx: CGFloat
        let dy: CGFloat
        /// The ink centre's y in the box, in points (bottom-up).
        let centreY: CGFloat
        let size: CGSize
    }

    static func run() throws -> String {
        let suiteName = "continuum.qa.composerGlyphInk.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else { throw Failure(description: "no defaults suite") }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        ComposerDictationController.defaults = defaults
        ComposerDictationController.qaEngineFactory = { FakeDictationEngine() }
        defer {
            ComposerDictationController.qaEngineFactory = nil
            ComposerDictationController.defaults = .standard
        }
        defaults.set(true, forKey: DictationConfig.enabledKey)

        let out: URL
        if let path = ProcessInfo.processInfo.environment["CONTINUUM_GLYPH_INK_OUT"], !path.isEmpty {
            out = URL(fileURLWithPath: path)
        } else {
            out = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("qa-runs/composer-glyph-ink")
        }
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        var failures: [String] = []
        var lines: [String] = []
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let tone = appearance == .aqua ? "light" : "dark"
            let tileId = UUID()
            let tile = Tile(
                id: tileId, kind: .managedAgent, title: "INK",
                frame: TileFrame(x: 40, y: 40, width: 560, height: 420),
                zPosition: .fromLegacyRank(1), runtimeRef: nil,
                metadata: TileMetadata(launchProfileId: "managed"))
            let canvas = CanvasNSView(canvasState: CanvasState(
                viewport: CanvasViewport(x: 0, y: 0, zoom: 1), tiles: [tile], groups: [], lastActiveTileId: tileId))
            canvas.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
            let window = KeyableFixtureWindow(contentRect: canvas.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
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
                throw Failure(description: "composer glyph ink: the tile installed no composer box")
            }
            let mic = tileView.qaDictationButtonForChecks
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
            _ = app.focusBroker.requestFocus(.tile(tileId), reason: .userClick)
            settle()

            func clearDraft() {
                composer.textView.selectAll(nil)
                composer.textView.deleteBackward(nil)
            }
            // (state name, prepare)
            let states: [(String, () -> Void)] = [
                ("empty", { clearDraft(); tileView.qaApplyTurnSnapshotForChecks(ready) }),
                ("draft", { clearDraft(); tileView.qaApplyTurnSnapshotForChecks(ready); composer.qaTypeForChecks("fix the login bug") }),
                ("working", { clearDraft(); tileView.qaApplyTurnSnapshotForChecks(working) }),
            ]
            for (state, prepare) in states {
                prepare()
                // Rest the controls: no focus ring, no hover.
                window.makeFirstResponder(nil)
                settle()
                for scale in [CGFloat(1), 2] {
                    let label = "\(tone) \(state) @\(Int(scale))x"
                    guard let rep = render(box, scale: scale) else {
                        failures.append("\(label): could not render the composer box"); continue
                    }
                    var measured: [Ink] = []
                    for (name, button) in [("mic", mic as NSView), (actionName(action), action as NSView)] where !button.isHidden {
                        let rect = button.convert(button.bounds, to: box)
                        guard let ink = measureInk(name: name, rect: rect, in: rep, box: box, scale: scale) else {
                            failures.append("\(label): \(name) drew no ink"); continue
                        }
                        measured.append(ink)
                        lines.append(String(format: "%@ %@: ink %.2fx%.2f pt, offset dx %+.2f dy %+.2f pt (button %@)",
                                            label, name, ink.size.width, ink.size.height, ink.dx, ink.dy,
                                            NSStringFromRect(rect)))
                        if abs(ink.dx) > tolerance || abs(ink.dy) > tolerance {
                            failures.append(String(format: "%@: %@ ink is off its button's centre by dx %+.2f dy %+.2f pt",
                                                   label, name, ink.dx, ink.dy))
                        }
                    }
                    if measured.count == 2 {
                        let drift = measured[0].centreY - measured[1].centreY
                        lines.append(String(format: "%@ mic vs %@ centre line: %+.2f pt", label, measured[1].name, drift))
                        if abs(drift) > tolerance {
                            failures.append(String(format: "%@: the mic and %@ ink centres differ by %+.2f pt vertically",
                                                   label, measured[1].name, drift))
                        }
                    }
                    // The footer crop: the box's controls row, for a human to read.
                    if scale == 2, let row = tileView.qaProviderFooterForChecks.superview {
                        let rowRect = row.convert(row.bounds, to: box)
                        let crop = NSRect(x: rowRect.minX, y: rowRect.minY, width: rowRect.width, height: rowRect.height)
                        if let png = cropPNG(rep, rect: crop, box: box, scale: scale) {
                            try png.write(to: out.appendingPathComponent("footer-\(tone)-\(state)@2x.png"))
                        }
                    }
                }
            }
        }
        let report = lines.joined(separator: "\n")
        try (report + "\n").write(to: out.appendingPathComponent("ink-offsets.txt"), atomically: true, encoding: .utf8)
        if !failures.isEmpty {
            throw Failure(description: "composer glyph ink:\n" + failures.joined(separator: "\n") + "\n-- measured --\n" + report)
        }
        return "mic, Send and Stop ink centred within \(tolerance) pt of their buttons and on one centre line, 1x and 2x, light and dark\n" + report
    }

    private static func actionName(_ action: ComposerActionButton) -> String {
        switch action.presentation.primaryAction {
        case .send: return "send"
        case .stop: return "stop"
        case .unavailable: return "unavailable"
        }
    }

    /// The box drawn by AppKit into a bitmap at `scale` device pixels per point.
    static func render(_ view: NSView, scale: CGFloat) -> NSBitmapImageRep? {
        let size = view.bounds.size
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int((size.width * scale).rounded()), pixelsHigh: Int((size.height * scale).rounded()),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    /// Pixel (column, row-from-top) range of a rect given in the view's points.
    private static func pixelRect(_ rect: NSRect, box: NSView, scale: CGFloat) -> (x0: CGFloat, y0: CGFloat, w: CGFloat, h: CGFloat) {
        let top = box.isFlipped ? rect.minY : box.bounds.height - rect.maxY
        return (rect.minX * scale, top * scale, rect.width * scale, rect.height * scale)
    }

    /// Premultiplied RGBA, so a glyph over a transparent fill still differs.
    private static func rgb(_ rep: NSBitmapImageRep, _ x: Int, _ y: Int) -> (CGFloat, CGFloat, CGFloat, CGFloat) {
        guard let data = rep.bitmapData else { return (0, 0, 0, 0) }
        let bpp = rep.bitsPerPixel / 8
        let base = y * rep.bytesPerRow + x * bpp
        return (CGFloat(data[base]) / 255, CGFloat(data[base + 1]) / 255,
                CGFloat(data[base + 2]) / 255, CGFloat(data[base + 3]) / 255)
    }

    /// Where the glyph's pixels are, inside the button's inscribed disc.
    ///
    /// The fill is sampled inside the circle well clear of the glyph; a pixel's
    /// ink coverage is its distance from that fill over the strongest ink
    /// pixel's. The ink box's edges are the outermost inked row and column,
    /// shortened by how little of that row/column the glyph covers.
    static func measureInk(name: String, rect: NSRect, in rep: NSBitmapImageRep, box: NSView, scale: CGFloat) -> Ink? {
        let p = pixelRect(rect, box: box, scale: scale)
        let cx = p.x0 + p.w / 2, cy = p.y0 + p.h / 2
        let radius = min(p.w, p.h) / 2
        // Inside the disc but beyond any glyph (glyphs stay within ~half the radius).
        let sampleX = Int(cx.rounded(.down)), sampleY = Int((cy + radius * 0.78).rounded(.down))
        let fill = rgb(rep, sampleX, sampleY)
        let reach = radius - 2.5 * scale
        let xs = max(0, Int((cx - reach).rounded(.down)))...min(rep.pixelsWide - 1, Int((cx + reach).rounded(.up)))
        let ys = max(0, Int((cy - reach).rounded(.down)))...min(rep.pixelsHigh - 1, Int((cy + reach).rounded(.up)))
        var diff: [Int: [Int: CGFloat]] = [:]
        var strongest: CGFloat = 0
        for y in ys {
            for x in xs {
                let dxp = CGFloat(x) + 0.5 - cx, dyp = CGFloat(y) + 0.5 - cy
                guard dxp * dxp + dyp * dyp <= reach * reach else { continue }
                let c = rgb(rep, x, y)
                let d = max(abs(c.0 - fill.0), abs(c.1 - fill.1), abs(c.2 - fill.2), abs(c.3 - fill.3))
                diff[y, default: [:]][x] = d
                strongest = max(strongest, d)
            }
        }
        guard strongest > 0.15 else { return nil }
        var columns: [Int: CGFloat] = [:], rows: [Int: CGFloat] = [:]
        for (y, row) in diff {
            for (x, d) in row {
                let coverage = min(1, d / strongest)
                guard coverage > 0.06 else { continue }
                columns[x] = max(columns[x] ?? 0, coverage)
                rows[y] = max(rows[y] ?? 0, coverage)
            }
        }
        guard let minX = columns.keys.min(), let maxX = columns.keys.max(),
              let minY = rows.keys.min(), let maxY = rows.keys.max() else { return nil }
        let left = CGFloat(minX) + 1 - columns[minX]!
        let right = CGFloat(maxX) + columns[maxX]!
        let top = CGFloat(minY) + 1 - rows[minY]!
        let bottom = CGFloat(maxY) + rows[maxY]!
        let inkCX = (left + right) / 2, inkCY = (top + bottom) / 2
        // Pixel rows run downward; report +y up, in points.
        let dx = (inkCX - cx) / scale
        let dy = -(inkCY - cy) / scale
        let centreYFromTop = inkCY / scale
        let centreY = box.isFlipped ? centreYFromTop : box.bounds.height - centreYFromTop
        return Ink(name: name, dx: dx, dy: dy, centreY: centreY,
                   size: CGSize(width: (right - left) / scale, height: (bottom - top) / scale))
    }

    private static func cropPNG(_ rep: NSBitmapImageRep, rect: NSRect, box: NSView, scale: CGFloat) -> Data? {
        let p = pixelRect(rect, box: box, scale: scale)
        guard let cg = rep.cgImage,
              let cropped = cg.cropping(to: CGRect(x: p.x0.rounded(.down), y: p.y0.rounded(.down),
                                                   width: p.w.rounded(.up), height: p.h.rounded(.up))) else { return nil }
        return NSBitmapImageRep(cgImage: cropped).representation(using: .png, properties: [:])
    }
}
