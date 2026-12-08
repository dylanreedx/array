import AppKit
import ContinuumRevivedCore

#if ARRAY_CHECKS
/// `--markdown-park-wake-check`: a far-parked Markdown tile must come back with every
/// row its clip shows attached, whatever changed while it was parked. The park and the
/// return are the canvas's own (`parkBodyFarOffscreen` / `promoteBodyToNative` via the
/// camera), driven off screen. Judged on the outcome: a row that the clip shows and
/// the view has not attached paints blank until the next scroll.
@MainActor
enum MarkdownParkWakeChecks {
    struct Failure: Error, CustomStringConvertible { var description: String }

    static func spin(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    /// Rows the clip shows that are not attached.
    static func visibleButUnmounted(_ document: FileMarkdownDocumentView) -> [Int] {
        let visible = document.qaScrollView.contentView.bounds
        let mounted = Set(document.qaMountedRowIndices)
        return document.qaRowViews.enumerated()
            .filter { $0.element.frame.maxY >= visible.minY && $0.element.frame.minY <= visible.maxY && !mounted.contains($0.offset) }
            .map(\.offset)
    }

    static func run() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let rootPath = env["CONTINUUM_PROJECT_ROOT"], let supportPath = env["CONTINUUM_APP_SUPPORT"] else {
            throw Failure(description: "requires isolated CONTINUUM_PROJECT_ROOT and CONTINUUM_APP_SUPPORT")
        }
        // A long preview document, so the clip never reaches most of its rows.
        setenv("CANVAS_MOTION_MARKDOWN_MODE", "preview", 0)
        setenv("CANVAS_MOTION_DOCUMENT_SECTIONS", "100", 0)
        let fixture = try CanvasMotionWorkload(root: URL(fileURLWithPath: rootPath),
            support: URL(fileURLWithPath: supportPath), markdownCount: 4, agentCount: 0, offscreen: true)
        defer { fixture.close() }
        let canvas = fixture.canvas
        let tileID = fixture.markdownTileIDs[0]
        canvas.surfaceResidencyEnabled = true
        canvas.filePreviewResidencyEnabled = true
        canvas.farParkingEnabled = true
        canvas.centerOnTile(tileID)
        await spin(3)
        canvas.promoteAllSurfacedTiles()
        await spin(0.5)

        func tile() throws -> TileNSView {
            guard let t = canvas.tileView(for: tileID) else { throw Failure(description: "tile missing") }
            return t
        }
        func document() throws -> FileMarkdownDocumentView {
            guard let d = CanvasZoomStepCostChecks.markdownDocuments(in: canvas)
                .first(where: { CanvasZoomStepCostChecks.tile(containing: $0)?.tile.id == tileID }) else {
                throw Failure(description: "the tile's Markdown document is not in the view tree")
            }
            return d
        }
        let home = canvas.viewport
        var failures: [String] = []

        for scenario in ["scroll while parked", "resize while parked", "scroll and resize while parked"] {
            canvas.setViewport(home); canvas.centerOnTile(tileID); await spin(1.5)
            canvas.promoteAllSurfacedTiles(); await spin(0.3)
            let doc = try document()
            guard doc.qaRowCount > 100, doc.qaScrollView.contentView.bounds.height > 100 else {
                throw Failure(description: "\(scenario): the document is not laid out (\(doc.qaRowCount) rows)")
            }
            doc.qaScroll(toY: 0); await spin(0.3)
            if !visibleButUnmounted(doc).isEmpty { throw Failure(description: "\(scenario): control: not attached at rest") }
            let total = doc.qaScrollView.documentView?.frame.height ?? 0

            // Far away: the canvas's own pass parks the tile.
            canvas.setViewport(CanvasViewport(x: home.x + 200_000, y: home.y + 200_000, zoom: 1))
            var waited = 0.0
            while !(try tile()).isFarParked, waited < 15 { await spin(0.5); waited += 0.5; _ = canvas.qaRunFarParkingPass() }
            guard try tile().isFarParked else {
                let t = try tile()
                throw Failure(description: "\(scenario): the tile never far-parked (residency=\(t.surfaceResidency) frame=\(t.frame) viewport=\(canvas.viewport))")
            }
            let parkedBefore = canvas.qaFarParkedTileCount

            let parkedDoc = doc
            if scenario.contains("scroll") { parkedDoc.qaScroll(toY: total * 0.6) }
            if scenario.contains("resize") {
                let t = try tile()
                t.setFrameSize(NSSize(width: t.frame.width + 160, height: t.frame.height + 240))
                t.layoutSubtreeIfNeeded()
            }
            await spin(0.5)

            // Back: the canvas's own return.
            canvas.setViewport(home); canvas.centerOnTile(tileID)
            waited = 0
            while (try tile()).isFarParked, waited < 15 { await spin(0.5); waited += 0.5 }
            guard !(try tile()).isFarParked else { throw Failure(description: "\(scenario): the tile never returned") }
            await spin(1.0)
            let back = doc
            let missing = visibleButUnmounted(back)
            let clip = back.qaScrollView.contentView.bounds
            print("[park-wake] \(scenario): parked=\(parkedBefore) rows=\(back.qaRowCount) clip=\(Int(clip.minY))...\(Int(clip.maxY)) mounted=\(back.qaMountedRowIndices.count) visible-but-unmounted=\(missing)")
            if !missing.isEmpty { failures.append("\(scenario): rows \(missing.prefix(8)) show in the clip but are not attached") }
        }
        guard failures.isEmpty else { throw Failure(description: failures.joined(separator: "; ")) }
    }
}
#endif
