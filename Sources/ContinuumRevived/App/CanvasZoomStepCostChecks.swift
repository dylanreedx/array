import AppKit
import ContinuumRevivedCore
import Foundation
import ObjectiveC

/// What does ONE zoom step make AppKit and Core Animation redo?
///
/// The zoom profile (`.plans/110-native-refresh-inventory/rescued-profiling/zoom-profile.md`)
/// puts 78% of the main thread inside the CA commit after each camera step:
/// layers repainting, views laying out, scroll views retiling, tracking areas
/// rebuilt. Array's own camera code is cheap; AppKit's reaction to a world-plane
/// bounds-size change is not.
///
/// This check builds the motion probe's real scene (`CanvasMotionWorkload`, the
/// production boot mount, 24 Markdown + 8 agents) in an OFF-SCREEN window that is
/// never activated, drives zoom through the production camera driver entry
/// (`noteScrollZoom`, what `CanvasNSView.scrollWheel` calls for Cmd-scroll), and
/// lets the ordinary main run loop run the display cycle and the CA commit. A
/// sample of this process during the zoom has the same shape as the release
/// profile of the visible probe (commit 73% vs 78%, repaint 32% vs 43%,
/// `setBoundsSize` 14% vs 18%, backing cascade 10% vs 11%).
///
/// It counts per camera step, by class: layer repaints (`-[CALayer display]`),
/// view layouts (`-[NSView layout]`), scroll view retiles (`-[NSScrollView tile]`)
/// and clip-view geometry writes. Counting needs the ObjC runtime: the counted
/// methods are AppKit's and CA's, and a hook on them is the only way to see work
/// AppKit does on its own. The hooks are installed only inside this process.
///
/// Witnesses (the default run):
///
/// 1. **No pixel-grid retile while the camera moves.** A zoom step moves the
///    device-pixel grid, and AppKit retiles every scroll view to re-snap its clip
///    view to it: a fraction-of-a-point nudge that reflows the document and the
///    scrollers. Before the fix, 128 code-block retiles per step in four visible
///    Markdown tiles. `CodeBlockScrollView.tile` now defers those to the settle.
/// 2. **No sub-pixel clip re-snap while the camera moves.** The backing cascade
///    also re-snaps each clip view's bounds origin by under a device pixel per step
///    (128 per step before the fix); `CodeBlockClipView` defers those to the settle.
/// 3. **Everything deferred is released at the settle.** Nothing may stay waiting
///    once the camera rests. (Retiling or re-applying clip bounds at rest then moves
///    nothing; those clauses are guards only: both also held with the whole settle
///    flush removed, so they are not what proves the settle runs.)
///
/// Gated on `--canvas-zoom-step-cost-check`. Diagnosis, never in the matrix:
/// `CANVAS_ZOOM_STEP_COST_REPORT=1` prints the per-class table and the
/// throughput (camera states per second at 120 Hz input);
/// `CANVAS_ZOOM_STEP_COST_NO_HOOKS=1` times without the hooks. The report also
/// splits repaints by why the view cannot be seen, with the instructions each
/// group spends. `CANVAS_ZOOM_STEP_COST_PICTURES=1` lets quiet previews become
/// pictures as in the app (an off-display window otherwise reads as covered).
/// `CANVAS_ZOOM_STEP_COST_ROW_ROUNDS=N` (use with NO_HOOKS) prints instructions
/// per camera state with the Markdown visible-rows switch off and on, N rounds.
@MainActor
enum CanvasZoomStepCostChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    /// Per-class tallies, written by the hooked methods while `counting`.
    nonisolated(unsafe) static var counting = false
    nonisolated(unsafe) static var displays: [String: Int] = [:]
    /// Nanoseconds inside `-[CALayer display]` per delegate class, outermost call
    /// only (a backing layer's own `display` calls CALayer's).
    nonisolated(unsafe) static var displayNanos: [String: UInt64] = [:]
    nonisolated(unsafe) static var displayDepth = 0
    nonisolated(unsafe) static var displayInstructions: [String: UInt64] = [:]
    nonisolated(unsafe) static var countsInstructions = false
    nonisolated(unsafe) static var layouts: [String: Int] = [:]
    nonisolated(unsafe) static var tileRequests: [String: Int] = [:]
    nonisolated(unsafe) static var tiles: [String: Int] = [:]
    /// The witnessed code blocks' tile inputs at their previous real retile during
    /// the gesture (nil until one is seen: the view's last retile before the gesture
    /// is unknown here). A retile with its inputs unchanged since then only
    /// re-snaps to the moving pixel grid.
    nonisolated(unsafe) static var gestureStartGeometry: [ObjectIdentifier: [CGFloat]?] = [:]
    nonisolated(unsafe) static var gridOnlyRetiles = 0
    nonisolated(unsafe) static var subPixelClipResnaps = 0
    nonisolated(unsafe) static var clipOriginRequests = 0

    static func geometry(_ scroll: NSScrollView) -> [CGFloat] {
        let document = scroll.documentView?.frame.size ?? .zero
        let insets = scroll.contentInsets
        return [scroll.bounds.width, scroll.bounds.height, document.width, document.height,
                insets.top, insets.left, insets.bottom, insets.right,
                CGFloat(scroll.scrollerStyle.rawValue), scroll.hasHorizontalScroller ? 1 : 0,
                scroll.hasVerticalScroller ? 1 : 0, scroll.autohidesScrollers ? 1 : 0]
    }
    nonisolated(unsafe) static var clipOriginWrites = 0
    nonisolated(unsafe) static var clipSizeWrites = 0

    static func reset() {
        displays = [:]; layouts = [:]; tileRequests = [:]; tiles = [:]; gridOnlyRetiles = 0; subPixelClipResnaps = 0; clipOriginRequests = 0
        displayNanos = [:]; displayDepth = 0; displayInstructions = [:]
        clipOriginWrites = 0; clipSizeWrites = 0
    }

    static func name(_ object: AnyObject?) -> String {
        guard let object else { return "nil" }
        return String(describing: type(of: object))
    }

    /// Replace `selector` on `cls` itself; an inherited method gets an override on
    /// `cls` that calls the inherited implementation.
    private static func hook(_ cls: AnyClass, _ selector: Selector, _ block: (IMP) -> Any) {
        guard let method = class_getInstanceMethod(cls, selector) else { return }
        let original = method_getImplementation(method)
        let replacement = imp_implementationWithBlock(block(original))
        if !class_addMethod(cls, selector, replacement, method_getTypeEncoding(method)) {
            method_setImplementation(method, replacement)
        }
    }

    private static var installed = false
    static func installHooks() {
        guard !installed else { return }
        installed = true
        typealias VoidIMP = @convention(c) (AnyObject, Selector) -> Void
        typealias PointIMP = @convention(c) (AnyObject, Selector, NSPoint) -> Void
        typealias SizeIMP = @convention(c) (AnyObject, Selector, NSSize) -> Void

        // A layer subclass is hooked only where it has its OWN `display`, so an
        // inherited implementation is never counted twice. Subclasses first: their
        // inherited-implementation test must see CALayer's original.
        let displaySel = #selector(CALayer.display)
        let ownDisplay: [AnyClass] = ["_NSViewBackingLayer", "NSViewBackingLayer"]
            .compactMap { NSClassFromString($0) }
            .filter { cls in
                guard let superclass = class_getSuperclass(cls),
                      let mine = class_getInstanceMethod(cls, displaySel),
                      let theirs = class_getInstanceMethod(superclass, displaySel) else { return false }
                return method_getImplementation(mine) != method_getImplementation(theirs)
            }
        for cls in ownDisplay + [CALayer.self] {
            hook(cls, displaySel) { original in
                let block: @convention(block) (CALayer) -> Void = { layer in
                    guard counting else { unsafeBitCast(original, to: VoidIMP.self)(layer, displaySel); return }
                    // AppKit's private ContentLayer has no delegate: name it by the
                    // view whose layer holds it, which is the view that draws it.
                    let owner = (layer.delegate ?? layer.superlayer?.delegate) as? NSView
                    let unseen = owner.map { $0.visibleRect.isEmpty } ?? false
                    let key = (layer.delegate.map { name($0) }
                        ?? "layer:" + name(layer) + "<" + name(layer.superlayer?.delegate) + ">")
                        + (unseen ? " [unseen] " + MainActor.assumeIsolated { owner.map(reason) ?? "" } : "")
                    displays[key, default: 0] += 1
                    let outermost = displayDepth == 0
                    displayDepth += 1
                    let start = DispatchTime.now().uptimeNanoseconds
                    let spentBefore = outermost && countsInstructions ? instructions() : 0
                    unsafeBitCast(original, to: VoidIMP.self)(layer, displaySel)
                    displayDepth -= 1
                    if outermost {
                        displayNanos[key, default: 0] &+= DispatchTime.now().uptimeNanoseconds &- start
                        if countsInstructions { displayInstructions[key, default: 0] &+= instructions() &- spentBefore }
                    }
                }
                return block
            }
        }
        let layoutSel = #selector(NSView.layout)
        hook(NSView.self, layoutSel) { original in
            let block: @convention(block) (NSView) -> Void = { view in
                if counting { layouts[name(view), default: 0] += 1 }
                unsafeBitCast(original, to: VoidIMP.self)(view, layoutSel)
            }
            return block
        }
        // Requests reach the subclass's own override; real retiles reach
        // NSScrollView's implementation.
        let tileSel = #selector(NSScrollView.tile)
        hook(CodeBlockScrollView.self, tileSel) { original in
            let block: @convention(block) (NSScrollView) -> Void = { scroll in
                if counting { tileRequests[name(scroll), default: 0] += 1 }
                unsafeBitCast(original, to: VoidIMP.self)(scroll, tileSel)
            }
            return block
        }
        hook(NSScrollView.self, tileSel) { original in
            let block: @convention(block) (NSScrollView) -> Void = { scroll in
                if counting {
                    tiles[name(scroll), default: 0] += 1
                    let id = ObjectIdentifier(scroll)
                    if let previous = gestureStartGeometry[id] {
                        let now = geometry(scroll)
                        if let previous, now == previous,
                           CanvasNSView.enclosing(scroll)?.defersPixelGridRetile == true {
                            gridOnlyRetiles += 1
                        }
                        gestureStartGeometry[id] = .some(now)
                    }
                }
                unsafeBitCast(original, to: VoidIMP.self)(scroll, tileSel)
            }
            return block
        }
        let sizeSel = #selector(NSView.setFrameSize(_:))
        hook(NSClipView.self, sizeSel) { original in
            let block: @convention(block) (NSClipView, NSSize) -> Void = { clip, size in
                if counting { clipSizeWrites += 1 }
                unsafeBitCast(original, to: SizeIMP.self)(clip, sizeSel, size)
            }
            return block
        }
        let originSel = #selector(NSView.setBoundsOrigin(_:))
        hook(CodeBlockClipView.self, originSel) { original in
            let block: @convention(block) (NSClipView, NSPoint) -> Void = { clip, point in
                if counting { clipOriginRequests += 1 }
                unsafeBitCast(original, to: PointIMP.self)(clip, originSel, point)
            }
            return block
        }
        hook(NSClipView.self, originSel) { original in
            let block: @convention(block) (NSClipView, NSPoint) -> Void = { clip, point in
                if counting {
                    clipOriginWrites += 1
                    if let scroll = clip.superview as? NSScrollView,
                       gestureStartGeometry[ObjectIdentifier(scroll)] != nil, point != clip.bounds.origin,
                       CanvasNSView.enclosing(clip)?.defersPixelGridRetile == true {
                        let pixel = clip.convertFromBacking(NSRect(x: 0, y: 0, width: 1, height: 1)).size
                        if abs(point.x - clip.bounds.origin.x) < abs(pixel.width),
                           abs(point.y - clip.bounds.origin.y) < abs(pixel.height) {
                            subPixelClipResnaps += 1
                        }
                    }
                }
                unsafeBitCast(original, to: PointIMP.self)(clip, originSel, point)
            }
            return block
        }
    }

    struct Tally {
        var steps = 0
        var milliseconds = 0.0
        var displays: [String: Int] = [:]
        var layouts: [String: Int] = [:]
        var tileRequests: [String: Int] = [:]
        var tiles: [String: Int] = [:]
        var clipOriginWrites = 0
        var clipSizeWrites = 0

        func perStep(_ value: Int) -> Double { Double(value) / Double(max(1, steps)) }
        static func total(_ table: [String: Int]) -> Int { table.values.reduce(0, +) }
    }

    /// Yield to the ordinary main run loop. A nested `RunLoop.run` would not drain
    /// the main dispatch queue from inside this main-actor job, so deferred work
    /// (the settle, far-parking passes) would silently never run.
    static func spin(_ seconds: TimeInterval) async {
        try? await Task.sleep(for: .milliseconds(Int(seconds * 1_000)))
    }

    /// Zoom input at 120 Hz, as the motion probe posts it. The driver paces its
    /// commits from completion, so `steps` is camera states actually applied.
    static func measure(_ canvas: CanvasNSView, posts: Int, factor: (Int) -> Double) async -> Tally {
        let before = canvas.qaViewportApplyCount
        let anchor = CGPoint(x: canvas.bounds.midX, y: canvas.bounds.midY)
        reset()
        let start = ProcessInfo.processInfo.systemUptime
        counting = true
        for index in 0..<posts {
            canvas.cameraDriver.noteScrollZoom(
                deltaY: log(factor(index)) / canvas.cameraDriver.tuning.scrollZoomGain, location: anchor)
            await spin(1.0 / 120)
        }
        counting = false
        return Tally(steps: canvas.qaViewportApplyCount - before,
                     milliseconds: (ProcessInfo.processInfo.systemUptime - start) * 1_000,
                     displays: displays, layouts: layouts, tileRequests: tileRequests, tiles: tiles,
                     clipOriginWrites: clipOriginWrites, clipSizeWrites: clipSizeWrites)
    }

    /// Why a view with an empty `visibleRect` cannot be seen.
    static func reason(_ view: NSView) -> String {
        if sequence(first: view, next: \.superview).contains(where: { $0 is TileSurfaceParkView }) { return "parked" }
        if view.isHiddenOrHasHiddenAncestor { return "hidden" }
        guard let tile = tile(containing: view) else { return "no-tile" }
        return tile.visibleRect.isEmpty ? "tile-off-viewport" : "clipped-in-visible-tile"
    }

    /// Instructions this process has retired: unlike time, steady on a busy Mac.
    static func instructions() -> UInt64 {
        var info = rusage_info_v4()
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return info.ri_instructions
    }

    static func report(_ tally: Tally) {
        let f = { (value: Double) in String(format: "%.1f", value) }
        print("[zoom-step-cost] steps=\(tally.steps) statesPerSecond=\(f(Double(tally.steps) / (tally.milliseconds / 1_000))) "
              + "msPerState=\(f(tally.milliseconds / Double(max(1, tally.steps)))) "
              + "displays/step=\(f(tally.perStep(Tally.total(tally.displays)))) "
              + "layouts/step=\(f(tally.perStep(Tally.total(tally.layouts)))) "
              + "scrollTiles/step=\(f(tally.perStep(Tally.total(tally.tiles)))) "
              + "clipSizeWrites/step=\(f(tally.perStep(tally.clipSizeWrites))) "
              + "clipOriginWrites/step=\(f(tally.perStep(tally.clipOriginWrites)))")
        guard ProcessInfo.processInfo.environment["CANVAS_ZOOM_STEP_COST_REPORT"] == "1" else { return }
        var groups: [String: (displays: Int, instructions: UInt64)] = [:]
        for (key, count) in tally.displays {
            let group = key.components(separatedBy: " [unseen] ").dropFirst().first ?? "seen"
            groups[group, default: (0, 0)].displays += count
            groups[group, default: (0, 0)].instructions += displayInstructions[key] ?? 0
        }
        for (group, total) in groups.sorted(by: { $0.value.displays > $1.value.displays }) {
            print(String(format: "  why %8.1f/step  %6.1f Minstr/step  %@", tally.perStep(total.displays),
                         Double(total.instructions) / 1e6 / Double(max(1, tally.steps)), group))
        }
        for (title, table) in [("tile", tally.tiles), ("display", tally.displays), ("layout", tally.layouts)] {
            for (key, count) in table.sorted(by: { $0.value > $1.value }).prefix(30) {
                print(String(format: "  %@ %8.2f/step  %@", title, tally.perStep(count), key))
            }
        }
    }

    /// Split views mounted in the visible tiles.
    private static func splitViews(in canvas: CanvasNSView) -> [CanvasZoomDeferredSplitView] {
        var found: [CanvasZoomDeferredSplitView] = []
        func walk(_ view: NSView) {
            if let split = view as? CanvasZoomDeferredSplitView { found.append(split) }
            view.subviews.forEach(walk)
        }
        canvas.visibleTileViews.forEach(walk)
        return found
    }

    static func codeBlockScrollViews(in canvas: CanvasNSView) -> [CodeBlockScrollView] {
        var found: [CodeBlockScrollView] = []
        func walk(_ view: NSView) {
            if let scroll = view as? CodeBlockScrollView { found.append(scroll) }
            for child in view.subviews { walk(child) }
        }
        for tile in canvas.visibleTileViews { walk(tile) }
        return found
    }

    static func run() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let rootPath = env["CONTINUUM_PROJECT_ROOT"], let supportPath = env["CONTINUUM_APP_SUPPORT"] else {
            throw Failure(description: "requires isolated CONTINUUM_PROJECT_ROOT and CONTINUUM_APP_SUPPORT")
        }
        let hooks = env["CANVAS_ZOOM_STEP_COST_NO_HOOKS"] != "1"
        countsInstructions = env["CANVAS_ZOOM_STEP_COST_REPORT"] == "1"
        if hooks { installHooks() }
        // The non-report witness asserts all >=32 code blocks inside the 4 visible
        // Markdown tiles stay mounted for grid-retile verification.
        if env["CANVAS_ZOOM_STEP_COST_REPORT"] != "1" && hooks {
            MarkdownVisibleRowsConfig.qaOverride = false
        }
        let fixture = try CanvasMotionWorkload(root: URL(fileURLWithPath: rootPath),
            support: URL(fileURLWithPath: supportPath), markdownCount: 24, agentCount: 8, offscreen: true)
        MarkdownVisibleRowsConfig.qaOverride = nil
        defer { fixture.close() }
        let canvas = fixture.canvas
        if env["CANVAS_ZOOM_STEP_COST_PICTURES"] == "1" { canvas.occlusionVisibilityProvider = { true } }
        // The boot mount's far-parking passes park the 24 off-view tiles' bodies,
        // as in the probe after its warmup and in any settled app.
        await spin(Double(env["CANVAS_ZOOM_STEP_COST_WARMUP"] ?? "") ?? 3)
        var parked = -1
        let parkDeadline = ProcessInfo.processInfo.systemUptime + 30
        while canvas.qaFarParkedTileCount != parked, ProcessInfo.processInfo.systemUptime < parkDeadline {
            parked = canvas.qaFarParkedTileCount
            await spin(1)
        }
        print("[zoom-step-cost] scene: tiles=\(canvas.tileViewsInVisualOrder.count) "
              + "visible=\(canvas.visibleTileViews.count) farParked=\(canvas.qaFarParkedTileCount) zoom=\(canvas.viewport.zoom)")

        if env["CANVAS_ZOOM_STEP_COST_REPORT"] == "1" || !hooks {
            // Diagnosis: the probe's shape, in and out around the start zoom.
            let posts = Int(env["CANVAS_ZOOM_STEP_COST_STEPS"] ?? "") ?? 240
            // A profiler attaches here, after warmup and parking.
            print("[zoom-step-cost] zoom phase starts pid=\(getpid())"); fflush(stdout)
            if let rounds = env["CANVAS_ZOOM_STEP_COST_ROW_ROUNDS"].flatMap(Int.init) {
                for round in 0..<rounds {
                    for virtual in round.isMultiple(of: 2) ? [false, true] : [true, false] {
                        for document in markdownDocuments(in: canvas) { document.setVirtualizesRows(virtual) }
                        await spin(0.6)
                        let before = instructions()
                        let tally = await measure(canvas, posts: posts) { ($0 / 8) % 2 == 0 ? 1.03 : 1 / 1.03 }
                        print("[zoom-step-cost] round=\(round) visibleRows=\(virtual) states=\(tally.steps) "
                              + "Minstr/state=\((instructions() - before) / 1_000_000 / UInt64(max(1, tally.steps)))")
                    }
                }
                return
            }
            report(await measure(canvas, posts: posts) { ($0 / 8) % 2 == 0 ? 1.03 : 1 / 1.03 })
            return
        }

        let codeBlocks = codeBlockScrollViews(in: canvas)
        guard codeBlocks.count >= 32 else {
            throw Failure(description: "positive control: expected the visible Markdown tiles' code blocks, found \(codeBlocks.count)")
        }
        gestureStartGeometry = Dictionary(uniqueKeysWithValues: codeBlocks.map { (ObjectIdentifier($0), nil) })
        let startZoom = canvas.viewport.zoom
        let splits = splitViews(in: canvas)
        let flushesBefore = splits.map(\.qaBackingFlushes)
        let deferralsBefore = canvas.qaSplitViewBackingDeferrals
        // Zoom IN only, so the gesture ends on a different pixel grid than it began.
        let motion = await measure(canvas, posts: 24) { _ in 1.03 }
        report(motion)
        guard motion.steps >= 6, canvas.viewport.zoom > startZoom * 1.1 else {
            throw Failure(description: "the camera did not zoom: \(motion.steps) states, zoom \(startZoom) -> \(canvas.viewport.zoom)")
        }
        let requests = motion.tileRequests["CodeBlockScrollView", default: 0]
        guard requests >= motion.steps * 32 else {
            throw Failure(description: "positive control: AppKit asked code blocks to retile \(requests) times in \(motion.steps) steps; the scenario no longer moves the pixel grid")
        }
        // A code block mounted or resized mid-gesture tiles, as it must (its text
        // view's document also drifts by fractions of a point with the zoom), and
        // so does any after a settle; the defect is a retile whose own geometry
        // did not change since its previous retile while the gesture was moving.
        let resnaps = gridOnlyRetiles
        guard resnaps == 0 else {
            throw Failure(description: "code blocks re-snapped to the moving pixel grid \(resnaps) times in \(motion.steps) zoom steps (\(String(format: "%.1f", motion.perStep(resnaps)))/step) with their own geometry unchanged; they must wait for the settle")
        }

        guard clipOriginRequests >= motion.steps * 32 else {
            throw Failure(description: "positive control: AppKit re-snapped code-block clips \(clipOriginRequests) times in \(motion.steps) steps; the scenario no longer moves the pixel grid")
        }
        guard subPixelClipResnaps == 0 else {
            throw Failure(description: "code-block clip views re-snapped their origin by under a device pixel \(subPixelClipResnaps) times in \(motion.steps) zoom steps (\(String(format: "%.1f", motion.perStep(subPixelClipResnaps)))/step); they must wait for the settle")
        }

        // Settle, then the resting witness.
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while canvas.isCameraInMotion, ProcessInfo.processInfo.systemUptime < deadline { await spin(0.05) }
        await spin(0.3)
        guard !canvas.isCameraInMotion else { throw Failure(description: "the camera never settled") }
        guard canvas.qaDeferredPixelGridRetileCount == 0 else {
            throw Failure(description: "\(canvas.qaDeferredPixelGridRetileCount) deferred retiles survived the settle")
        }
        guard !splits.isEmpty, canvas.qaSplitViewBackingDeferrals > deferralsBefore else {
            throw Failure(description: "positive control: \(splits.count) split views on screen, none put off a backing change during the zoom")
        }
        let unflushed = zip(splits, flushesBefore).filter { $0.qaBackingFlushes == $1 }.count
        guard canvas.qaDeferredSplitViews.isEmpty, unflushed == 0 else {
            throw Failure(description: "split views after the settle: \(canvas.qaDeferredSplitViews.count) still waiting, \(unflushed) of \(splits.count) never got their backing change")
        }
        // A row under the title bar reserves its height at the top of the body.
        let rows = canvas.visibleTileViews.filter { $0.qaUnderBarFrame != nil }
        guard !rows.isEmpty else { throw Failure(description: "positive control: no visible tile has an under-bar") }
        let misplaced = rows.filter { view in
            guard let body = view.qaContentViewFrame, let row = view.qaUnderBarFrame else { return false }
            return abs(body.minY - view.contentTopInsetWorldHeight) > 0.01
                || row.maxY > body.minY + TileNSView.minScreenGrabPx - TileNSView.titleBarHeight + 0.5
        }.count
        guard misplaced == 0 else {
            throw Failure(description: "\(misplaced) of \(rows.count) bodies were not under their under-bar after the settle")
        }
        // Guard: re-applying a clip's bounds at rest (the call the backing cascade
        // makes, which snaps to device pixels) moves nothing.
        let offGrid = codeBlockScrollViews(in: canvas).filter { scroll in
            let clip = scroll.contentView
            let before = clip.bounds.origin
            clip.bounds = clip.bounds
            return abs(before.x - clip.bounds.origin.x) > 1e-6 || abs(before.y - clip.bounds.origin.y) > 1e-6
        }.count
        guard offGrid == 0 else {
            throw Failure(description: "\(offGrid) code-block clips were off the resting pixel grid after the settle")
        }
        var moved = 0
        for scroll in codeBlockScrollViews(in: canvas) {
            let clip = scroll.contentView
            let before = (clip.frame, clip.bounds)
            scroll.tile()
            let after = (clip.frame, clip.bounds)
            func same(_ a: CGRect, _ b: CGRect) -> Bool {
                abs(a.minX - b.minX) < 1e-6 && abs(a.minY - b.minY) < 1e-6
                    && abs(a.width - b.width) < 1e-6 && abs(a.height - b.height) < 1e-6
            }
            if !same(before.0, after.0) || !same(before.1, after.1) { moved += 1 }
        }
        guard moved == 0 else {
            throw Failure(description: "\(moved) code blocks changed geometry when retiled at rest")
        }
        print("[zoom-step-cost] \(motion.steps) zoom steps: \(requests) code-block retile requests deferred, 0 grid-only re-snaps; \(clipOriginRequests) sub-pixel clip re-snaps deferred, 0 reached AppKit; "
              + "every deferred retile ran at settle; \(splits.count) split views got their backing change and \(rows.count) under-bar bodies rest under their row")
    }

    /// `--zoom-reflow-check`: zooming out and back re-wraps no text. A tile's
    /// width does not change with the camera, but pixel snapping re-rounds
    /// interior widths by up to a device pixel, and below about zoom 0.25 on a
    /// 2x display one device pixel is wider than a fixed 2 pt guard.
    ///
    /// RED with the fixed guard: every visible Markdown row is measured again on
    /// the way out and on the way back (150-400 ms stalls in the motion probe).
    static func runReflow() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let rootPath = env["CONTINUUM_PROJECT_ROOT"], let supportPath = env["CONTINUUM_APP_SUPPORT"] else {
            throw Failure(description: "requires isolated CONTINUUM_PROJECT_ROOT and CONTINUUM_APP_SUPPORT")
        }
        // The motion probe's arm: residency on, so tiles also cross between
        // their parked and mounted layouts during the sweep.
        setenv("ARRAY_TILE_SURFACE_RESIDENCY", "1", 1)
        let fixture = try CanvasMotionWorkload(root: URL(fileURLWithPath: rootPath),
            support: URL(fileURLWithPath: supportPath), markdownCount: 6, agentCount: 12, offscreen: true)
        defer { fixture.close() }
        let canvas = fixture.canvas
        await spin(3)
        let startZoom = canvas.viewport.zoom
        let startWidth = AssistantProseView.qaWidthRemeasures
        guard AssistantProseView.qaMeasurementCount > 0, !markdownDocuments(in: canvas).isEmpty else {
            throw Failure(description: "positive control: the scene measured no Markdown rows")
        }
        var lowest = startZoom, highest = startZoom
        // The motion probe's whole range and beyond (out under 0.2, in past 0.5)
        // in many small steps: a width measured at one zoom is compared with the
        // same width rounded at another.
        for (pass, step) in [0.9983, 0.9969, 0.9941].enumerated() {
            for target in [0.19, 0.53, 0.19, startZoom] {
                let from = canvas.viewport.zoom
                let factor = target < from ? step : 1 / step
                // Anchored where the motion probe anchors its zoom.
                for _ in 0..<Int((log(target / from) / log(factor)).rounded(.up)) {
                    fixture.postMagnify(delta: factor - 1)
                    await spin(1.0 / 120)
                }
                lowest = min(lowest, canvas.viewport.zoom)
                highest = max(highest, canvas.viewport.zoom)
                await spin(0.5)
            }
            print("[zoom-reflow] pass \(pass): scale \(canvas.window?.backingScaleFactor ?? 0), zoom \(lowest) to \(highest), width re-measures \(AssistantProseView.qaWidthRemeasures - startWidth) \(AssistantProseView.qaRecentWidthTriggers.last ?? "-")")
        }
        guard lowest < 0.23, highest > 0.5 else {
            throw Failure(description: "positive control: the zoom only covered \(lowest) to \(highest)")
        }
        let jiggle = AssistantProseView.qaWidthRemeasures - startWidth
        guard jiggle == 0 else {
            throw Failure(description: "zooming re-wrapped text \(jiggle) times with no width change: "
                + AssistantProseView.qaRecentWidthTriggers.suffix(4).joined(separator: "; "))
        }
        // A real width change still re-wraps.
        guard let document = markdownDocuments(in: canvas).first(where: { $0.window != nil }) else {
            throw Failure(description: "positive control: no mounted Markdown document")
        }
        let before = AssistantProseView.qaMeasurementCount
        guard let tile = CanvasZoomStepCostChecks.tile(containing: document) else {
            throw Failure(description: "positive control: the document is in no tile")
        }
        // The jiggle an on-screen window measured at the motion probe's zoom
        // (602.44 -> 605.34 pt): two device-pixel roundings of one width.
        func resize(by delta: CGFloat) async -> Int {
            let count = AssistantProseView.qaMeasurementCount
            tile.setFrameSize(NSSize(width: tile.frame.width + delta, height: tile.frame.height))
            tile.layoutSubtreeIfNeeded()
            await spin(0.3)
            return AssistantProseView.qaMeasurementCount - count
        }
        var replayed = 0
        for delta in [-2.9, 2.9, -2.9, 2.9] { replayed += await resize(by: delta) }
        guard replayed == 0 else {
            throw Failure(description: "a 2.9 pt rounding jiggle at zoom \(canvas.viewport.zoom) re-wrapped \(replayed) rows: "
                + AssistantProseView.qaRecentWidthTriggers.suffix(4).joined(separator: "; "))
        }
        tile.setFrameSize(NSSize(width: tile.frame.width - 120, height: tile.frame.height))
        tile.layoutSubtreeIfNeeded()
        await spin(0.3)
        guard AssistantProseView.qaMeasurementCount > before else {
            throw Failure(description: "a 120 pt narrower tile did not re-wrap")
        }
        print("[zoom-reflow] no re-wrap across the zoom sweeps; a real resize re-wrapped")
    }

    static func tile(containing view: NSView) -> TileNSView? {
        sequence(first: view, next: \.superview).lazy.compactMap { $0 as? TileNSView }.first
    }

    // MARK: Markdown visible rows, switch on vs off

    static func markdownDocuments(in canvas: CanvasNSView) -> [FileMarkdownDocumentView] {
        var found: [FileMarkdownDocumentView] = []
        func walk(_ view: NSView) {
            if let document = view as? FileMarkdownDocumentView { found.append(document); return }
            for child in view.subviews { walk(child) }
        }
        for tile in canvas.tileViewsInVisualOrder { walk(tile) }
        return found
    }

    /// `--markdown-visible-rows-zoom-cost-check`. The motion workload's scene,
    /// the production zoom entry, and `MarkdownVisibleRowsConfig` flipped on every
    /// Markdown document between arms. Six or more interleaved pairs (order
    /// alternating), each a 48-post in-and-out zoom from the same camera. Layer
    /// repaints per camera state are the verdict; milliseconds are reported only,
    /// because the Mac running this is loaded.
    static func runVisibleRowsComparison() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let rootPath = env["CONTINUUM_PROJECT_ROOT"], let supportPath = env["CONTINUUM_APP_SUPPORT"] else {
            throw Failure(description: "requires isolated CONTINUUM_PROJECT_ROOT and CONTINUUM_APP_SUPPORT")
        }
        MarkdownVisibleRowsConfig.qaOverride = false
        let fixture = try CanvasMotionWorkload(root: URL(fileURLWithPath: rootPath),
            support: URL(fileURLWithPath: supportPath), markdownCount: 24, agentCount: 8, offscreen: true)
        defer { fixture.close() }
        MarkdownVisibleRowsConfig.qaOverride = nil
        let canvas = fixture.canvas
        installHooks()
        await spin(Double(env["CANVAS_ZOOM_STEP_COST_WARMUP"] ?? "") ?? 3)
        var parked = -1
        let parkDeadline = ProcessInfo.processInfo.systemUptime + 30
        while canvas.qaFarParkedTileCount != parked, ProcessInfo.processInfo.systemUptime < parkDeadline {
            parked = canvas.qaFarParkedTileCount
            await spin(1)
        }
        let documents = markdownDocuments(in: canvas)
        guard documents.count >= 4 else {
            throw Failure(description: "positive control: expected the scene's Markdown documents, found \(documents.count)")
        }
        // Drive the production camera at both clamps and intermediate scales.
        // Compare actual preview pixels in the same document with the switch
        // flipped; require virtualization to remain active in every arm.
        let originalViewport = canvas.viewport
        func previewPixels(_ document: FileMarkdownDocumentView) -> Data {
            document.layoutSubtreeIfNeeded()
            let rep = document.bitmapImageRepForCachingDisplay(in: document.bounds)!
            document.cacheDisplay(in: document.bounds, to: rep)
            return Data(bytes: rep.bitmapData!, count: rep.bytesPerPlane)
        }
        /// A capture is taken once two consecutive ones agree: a change of attached
        /// rows or zoom settles over a few layout turns, and a frame grabbed mid-way
        /// differs from the settled one whichever arm it belongs to.
        func settledPixels(_ document: FileMarkdownDocumentView) async -> Data? {
            var last = previewPixels(document)
            for _ in 0..<8 {
                await spin(0.1)
                let next = previewPixels(document)
                if next == last { return next }
                last = next
            }
            return nil
        }
        for zoom in [0.1, 0.2, 0.35, 0.5, 1.0, 2.0, 4.0] {
            canvas.setViewport(CanvasViewport(x: originalViewport.x, y: originalViewport.y, zoom: zoom))
            await spin(0.2)
            guard let document = documents.first(where: { $0.window != nil && $0.qaRowCount > 10 && $0.bounds.width > 0 && $0.bounds.height > 0 }) else {
                throw Failure(description: "zoom \(zoom): no attached Markdown preview to compare")
            }
            document.setVirtualizesRows(false)
            guard let reference = await settledPixels(document) else {
                throw Failure(description: "zoom \(zoom): the fully attached preview never settled, so it cannot be a reference")
            }
            document.setVirtualizesRows(true)
            await spin(0.1)
            let mounted = document.qaMountedRowIndices.count
            guard mounted > 0, mounted < document.qaRowCount else {
                throw Failure(description: "zoom \(zoom): virtualization inactive (\(mounted)/\(document.qaRowCount))")
            }
            guard let candidate = await settledPixels(document) else {
                throw Failure(description: "zoom \(zoom): the visible-row preview never settled to a stable frame")
            }
            guard candidate == reference else {
                throw Failure(description: "zoom \(zoom): visible-row preview pixels differ from fully attached preview")
            }
            print("[visible-rows-zoom] pixel parity at \(zoom)x, \(mounted)/\(document.qaRowCount) rows attached")
        }
        canvas.setViewport(originalViewport)
        await spin(0.5)
        let pairs = max(6, Int(env["MARKDOWN_VISIBLE_ROWS_PAIRS"] ?? "") ?? 6)
        let posts = 48
        struct Arm { var ms: Double; var displays: Double; var inline: Double; var layouts: Double; var churn: Int; var attached: Int }
        var on: [Arm] = [], off: [Arm] = []

        func arm(_ enabled: Bool) async -> Arm {
            for document in documents { document.setVirtualizesRows(enabled) }
            await spin(0.6)
            let churnBefore = documents.reduce(0) { $0 + $1.qaMountChangeCount }
            let tally = await measure(canvas, posts: posts) { ($0 / 8) % 2 == 0 ? 1.03 : 1 / 1.03 }
            let churn = documents.reduce(0) { $0 + $1.qaMountChangeCount } - churnBefore
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            while canvas.isCameraInMotion, ProcessInfo.processInfo.systemUptime < deadline { await spin(0.05) }
            await spin(0.3)
            return Arm(ms: tally.milliseconds / Double(max(1, tally.steps)),
                       displays: tally.perStep(Tally.total(tally.displays)),
                       inline: tally.perStep(tally.displays["RichInlineTextView", default: 0]),
                       layouts: tally.perStep(Tally.total(tally.layouts)),
                       churn: churn,
                       attached: documents.reduce(0) { $0 + $1.qaMountedRowIndices.count })
        }

        let f = { (value: Double) in String(format: "%.1f", value) }
        for document in documents { document.setVirtualizesRows(true) }
        for (index, document) in documents.enumerated() {
            print("[visible-rows-zoom] document \(index + 1): \(document.qaMountedRowIndices.count)/\(document.qaRowCount) rows attached, "
                  + "clip \(Int(document.qaDocumentVisibleRect.width))x\(Int(document.qaDocumentVisibleRect.height)) pt, document \(Int(document.qaDocumentHeight)) pt tall")
        }
        for pair in 0..<pairs {
            let order = pair.isMultiple(of: 2) ? [false, true] : [true, false]
            for enabled in order {
                let result = await arm(enabled)
                if enabled { on.append(result) } else { off.append(result) }
                print("[visible-rows-zoom] pair=\(pair + 1) switch=\(enabled ? "on " : "off") msPerState=\(f(result.ms)) "
                      + "displays/step=\(f(result.displays)) richInline/step=\(f(result.inline)) layouts/step=\(f(result.layouts)) "
                      + "attachedRows=\(result.attached) mountChanges=\(result.churn)")
            }
        }
        for document in documents { document.setVirtualizesRows(false) }
        func median(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            return sorted.count.isMultiple(of: 2)
                ? (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2 : sorted[sorted.count / 2]
        }
        let onDisplays = median(on.map(\.displays)), offDisplays = median(off.map(\.displays))
        let onInline = median(on.map(\.inline)), offInline = median(off.map(\.inline))
        print("[visible-rows-zoom] medians over \(pairs) pairs: off msPerState=\(f(median(off.map(\.ms)))) on msPerState=\(f(median(on.map(\.ms)))); "
              + "off displays/step=\(f(offDisplays)) on displays/step=\(f(onDisplays)); "
              + "off richInline/step=\(f(offInline)) on richInline/step=\(f(onInline)); "
              + "off layouts/step=\(f(median(off.map(\.layouts)))) on layouts/step=\(f(median(on.map(\.layouts))))")

        guard offInline > 100 else {
            throw Failure(description: "positive control: switch off repainted only \(f(offInline)) Markdown text views per step; the scene no longer repaints rows on zoom")
        }
        let churned = on.map(\.churn).reduce(0, +)
        guard churned == 0 else {
            throw Failure(description: "the attached row set changed \(churned) times during zoom gestures; it must hold still while the camera moves")
        }
        for (index, pair) in zip(on, off).enumerated() where pair.0.displays >= pair.1.displays {
            throw Failure(description: "pair \(index + 1): switch on repainted \(f(pair.0.displays)) layers per step, not fewer than switch off \(f(pair.1.displays))")
        }
        guard onInline <= offInline * 0.5 else {
            throw Failure(description: "switch on still repainted \(f(onInline)) Markdown text views per step against \(f(offInline)) off; expected at most half")
        }
    }
}
