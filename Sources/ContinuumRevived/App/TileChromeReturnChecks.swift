import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore
import Foundation

/// Far parking takes a tile's header, brackets, under-bar and outlines out of
/// the window. These check that what comes back is what a tile that was never
/// parked shows, and that a zoom moves a tile's chrome and body together.
@MainActor
enum TileChromeReturnChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(description: message) }
    }

    /// One file tile and one agent tile (branch row, ownership outline, signal
    /// border) on a real canvas in an off-screen window, camera on a fixed clock.
    @MainActor
    private final class Scene {
        let canvas: CanvasNSView
        let window: NSWindow
        let file: FileTileNSView
        let agent: ManagedAgentTileNSView
        private var now: TimeInterval = 1_000
        var views: [(String, TileNSView)] { [("file", file), ("agent", agent)] }

        init(fileTile: Tile, agentTile: Tile, parks: Bool) {
            canvas = CanvasNSView(canvasState: CanvasState(viewport: CanvasViewport(x: 0, y: 0, zoom: 1),
                tiles: [fileTile, agentTile], groups: [], lastActiveTileId: nil))
            canvas.farParkingEnabled = parks
            canvas.surfaceResidencyEnabled = false
            canvas.frame = NSRect(x: 0, y: 0, width: 1_400, height: 900)
            window = NSWindow(contentRect: canvas.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = canvas
            window.orderFrontOffscreenForChecks()
            file = FileTileNSView(tile: fileTile)
            canvas.install(tileView: file, for: fileTile)
            agent = ManagedAgentTileNSView(tile: agentTile)
            canvas.install(tileView: agent, for: agentTile)
            agent.applyBranchContext(AgentRowContext(agentKind: .managed, checkedOutBranch: "array/integration"))
            agent.setOwnershipMark(.init(text: "Yours · shared with Sam", colour: .systemPurple, outlined: true))
            agent.applyAwarenessSignal(AgentSignal(id: "chrome-return", kind: .completed, agentID: nil, tileID: agentTile.id,
                                                   threadID: nil, occurredAt: Date(), source: .managedRuntime))
            canvas.cameraDriver.nowProvider = { [weak self] in self?.now ?? 0 }
            pump()
        }

        func close() { window.orderOut(nil) }

        func pump() {
            for _ in 0..<3 {
                canvas.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }

        func look(x: Double, y: Double = 0) {
            canvas.setViewport(CanvasViewport(x: x, y: y, zoom: 1))
            pump()
        }

        func pinch(_ magnification: Double, _ phase: NSEvent.Phase) {
            now += 0.02
            canvas.handlePinch(magnification: magnification, phase: phase, location: CGPoint(x: 40, y: 40), timestamp: now)
        }

        func settle() {
            now += 10
            canvas.cameraDriver.qaMarkSettledNow()
        }
    }

    private static func withScenes(parks: [Bool], _ body: ([Scene]) throws -> Void) throws {
        let path = NSTemporaryDirectory() + "tile-chrome-return-\(UUID().uuidString).md"
        try ("# Notes\n\n" + String(repeating: "A paragraph long enough to wrap. ", count: 12))
            .write(toFile: path, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: path) }
        var metadata = TileMetadata()
        metadata.filePath = path
        // The same models in every scene: titles and icons come from them.
        let fileTile = Tile(id: UUID(), kind: .file, title: "notes.md",
                            frame: TileFrame(x: 40, y: 40, width: 620, height: 420),
                            zPosition: .fromLegacyRank(1), runtimeRef: nil, metadata: metadata)
        let agentTile = Tile(id: UUID(), kind: .managedAgent, title: "Chrome return",
                             frame: TileFrame(x: 700, y: 40, width: 620, height: 420),
                             zPosition: .fromLegacyRank(2), runtimeRef: nil, metadata: TileMetadata())
        let scenes = parks.map { Scene(fileTile: fileTile, agentTile: agentTile, parks: $0) }
        defer { scenes.forEach { $0.close() } }
        try body(scenes)
    }

    /// What the layer tree holds now, without asking any view to draw again.
    private static func pixels(_ view: NSView, _ rect: NSRect) throws -> [UInt8] {
        guard let layer = view.layer,
              let context = CGContext(data: nil, width: Int(rect.width * 2), height: Int(rect.height * 2), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw Failure(description: "no layer or bitmap for \(view)")
        }
        context.scaleBy(x: 2, y: 2)
        context.translateBy(x: -rect.minX, y: -rect.minY)
        layer.render(in: context)
        if let dir = ProcessInfo.processInfo.environment["TILE_CHROME_RETURN_STILLS"], let image = context.makeImage() {
            stills += 1
            try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(stills).png"))
        }
        return Array(UnsafeRawBufferPointer(start: context.data!, count: context.bytesPerRow * context.height))
    }
    private static var stills = 0

    private static func differing(_ a: [UInt8], _ b: [UInt8]) -> Int {
        guard a.count == b.count else { return max(a.count, b.count) }
        return stride(from: 0, to: a.count, by: 4).reduce(0) { total, i in
            total + ((0..<4).contains { abs(Int(a[i + $0]) - Int(b[i + $0])) > 2 } ? 1 : 0)
        }
    }

    private static func header(_ view: TileNSView) -> NSRect {
        NSRect(x: 0, y: 0, width: view.bounds.width, height: view.qaTitleBarFrame.height + 24)
    }

    private static func park(_ scene: Scene) throws {
        scene.look(x: 40_000)
        while scene.canvas.qaRunFarParkingPass() {}
        scene.pump()
        for (name, view) in scene.views {
            try expect(view.isFarParked && view.qaTitleBarWindow == nil, "fixture: \(name) was not far-parked with its header out of the window")
        }
    }

    /// `--tile-chrome-return-check`
    static func runReturn() throws {
        var failures: [String] = []
        func check(_ condition: Bool, _ message: String) { if !condition { failures.append(message) } }
        defer { AppThemeController.apply(.neutral); CornerStyleController.apply(.standard) }

        for (from, to) in [(AppTheme.neutral, AppTheme.black), (.stone, .paper)] {
            try expect(from.appearance == to.appearance, "fixture: \(from) and \(to) must share an appearance")
            AppThemeController.apply(from)
            try withScenes(parks: [true, false]) { scenes in
                let (parked, control) = (scenes[0], scenes[1])
                var old: [[UInt8]] = []
                for ((name, a), (_, b)) in zip(parked.views, control.views) {
                    let pa = try pixels(a, header(a)), pb = try pixels(b, header(b))
                    try expect(Set(pa).count > 8, "fixture: \(name)'s header drew nothing")
                    try expect(differing(pa, pb) == 0, "fixture: twin \(name) headers differ before any parking by \(differing(pa, pb)) px")
                    old.append(pb)
                }
                try park(parked)
                control.look(x: 40_000)
                AppThemeController.apply(to)
                parked.look(x: 0); control.look(x: 0)
                for (index, pair) in zip(parked.views, control.views).enumerated() {
                    let ((name, a), (_, b)) = pair
                    try expect(!a.isFarParked, "fixture: \(name) did not come back")
                    let pa = try pixels(a, header(a)), pb = try pixels(b, header(b))
                    try expect(differing(pb, old[index]) > 1_000, "positive control: \(from) to \(to) did not change the never-parked \(name) header")
                    check(differing(pa, pb) == 0, "\(from) to \(to) while parked: the returned \(name) header differs from a never-parked one in \(differing(pa, pb)) px")
                }
            }
        }
        AppThemeController.apply(.neutral)

        try withScenes(parks: [true, false]) { scenes in
            let (parked, control) = (scenes[0], scenes[1])
            try park(parked)
            control.look(x: 40_000)
            let before = control.agent.qaAwarenessBorderCornerRadius
            CornerStyleController.apply(.sharp)
            parked.look(x: 0); control.look(x: 0)
            try expect(control.agent.qaAwarenessBorderCornerRadius != before, "positive control: Sharp did not change the never-parked border")
            check(parked.agent.qaAwarenessBorderCornerRadius == control.agent.qaAwarenessBorderCornerRadius,
                  "corner style while parked: the returned border radius is \(parked.agent.qaAwarenessBorderCornerRadius), a never-parked one's is \(control.agent.qaAwarenessBorderCornerRadius)")
            CornerStyleController.apply(.standard)
        }

        try withScenes(parks: [true, false]) { scenes in
            let (parked, control) = (scenes[0], scenes[1])
            // Pin the headers once, so the pinned copy is part of the stack.
            for scene in scenes { scene.look(x: 0, y: 200); scene.look(x: 0) }
            func order(_ view: NSView) -> [String] { view.subviews.map { String(describing: type(of: $0)) } }
            let before = parked.views.map { order($0.1) }
            try park(parked)
            parked.look(x: 0)
            for ((name, view), was) in zip(parked.views, before) {
                try expect(was.count >= 3, "fixture: \(name) has too few layers to order: \(was)")
                check(order(view) == was, "\(name) stacking changed over a park: \(was) became \(order(view))")
            }
            for ((name, a), (_, b)) in zip(parked.views, control.views) {
                let strip = NSRect(x: 0, y: 0, width: a.bounds.width, height: 20)
                let resting = try pixels(b, strip)
                a.qaShowCornerBrackets(); b.qaShowCornerBrackets()
                CATransaction.flush()
                let shown = try pixels(b, strip), returned = try pixels(a, strip)
                try expect(differing(shown, resting) > 20, "positive control: hovering a never-parked \(name) showed no top brackets")
                check(differing(returned, shown) == 0, "\(name): top corner brackets after a park differ from a never-parked tile's in \(differing(returned, shown)) px")
            }
        }
        try expect(failures.isEmpty, "\n" + failures.joined(separator: "\n"))
        print("tile chrome return: headers match a never-parked tile after a dark-to-dark and a light-to-light theme change; corner style, stacking order and top corner brackets come back")
    }

    /// `--zoom-chrome-sync-check`
    static func runZoomSync() throws {
        var failures: [String] = []
        func check(_ condition: Bool, _ message: String) { if !condition { failures.append(message) } }

        // The pinch, as `magnify(with:)` delivers it: a `.began` with no step, then `.changed`.
        try withScenes(parks: [false]) { scenes in
            let scene = scenes[0]
            try expect(!scene.file.qaAccessoryIsSurfaced && scene.file.qaTitleAccessory != nil, "fixture: the file tile needs a native title accessory")
            scene.pinch(0, .began)
            var steps = 0, surfaced = 0
            for _ in 0..<8 {
                scene.pinch(-0.04, .changed)
                scene.canvas.cameraDriver.qaFlushPending()
                steps += 1
                if scene.file.qaAccessoryIsSurfaced { surfaced += 1 }
            }
            try expect(scene.canvas.viewport.zoom < 0.9, "positive control: the pinch did not zoom (\(scene.canvas.viewport.zoom))")
            check(surfaced == steps, "pinch: the title accessory was a picture in \(surfaced) of \(steps) steps")
            scene.pinch(0, .ended)
            scene.settle()
            check(!scene.file.qaAccessoryIsSurfaced && scene.file.qaTitleAccessory?.window != nil, "pinch: the native accessory did not return at the settle")
        }

        // The row and the body, at every step out to 25% and back, then at the settle.
        try withScenes(parks: [false]) { scenes in
            let scene = scenes[0], agent = scene.agent
            for factor in [0.975, 1 / 0.975] {
                scene.pinch(0, .began)
                // The row's bottom padding rests over the body's top edge by the bar's
                // natural screen growth (28 - 24 pt), at 100% too. More is the bug.
                let reserve = Double(TileNSView.minScreenGrabPx - TileNSView.titleBarHeight)
                var worstLag = 0.0, worstCover = 0.0, rows = Set<Int>()
                for _ in 0..<55 {
                    scene.pinch(factor - 1, .changed)
                    scene.canvas.cameraDriver.qaFlushPending()
                    let zoom = scene.canvas.viewport.zoom
                    guard let row = agent.qaUnderBarFrame, let body = agent.qaContentViewFrame else {
                        throw Failure(description: "fixture: the agent has no row or body")
                    }
                    rows.insert(Int(row.maxY))
                    worstLag = max(worstLag, abs(Double(body.minY - agent.contentTopInsetWorldHeight)) * zoom)
                    worstCover = max(worstCover, (Double(row.maxY - body.minY) - reserve) * zoom)
                }
                let zoom = scene.canvas.viewport.zoom
                let before = Double(agent.qaContentViewFrame?.minY ?? 0)
                scene.settle()
                let jump = abs(Double(agent.qaContentViewFrame?.minY ?? 0) - before) * zoom
                let way = factor < 1 ? "out" : "in"
                print(String(format: "[zoom-chrome-sync] zoom %@ to %.2f: row took %d positions; body behind its place by up to %.1f pt, row over body past its resting overlap by up to %.1f pt, body jump at settle %.1f pt (screen points)",
                             way, zoom, rows.count, worstLag, worstCover, jump))
                try expect(rows.count > 4, "positive control: the row did not resize during the zoom \(way)")
                check(worstLag < 0.5 && worstCover < 0.5 && jump < 0.5,
                      String(format: "zoom %@: body behind by %.1f pt, covered by %.1f pt, jumped %.1f pt at the settle", way, worstLag, worstCover, jump))
            }
        }
        try expect(failures.isEmpty, "\n" + failures.joined(separator: "\n"))
        print("zoom chrome sync: a pinch pictures title accessories from its first step and restores them at the settle; an under-bar and its body move in the same step")
    }
}
