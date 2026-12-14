import AppKit

/// Shared, template-preserving bitmap images for SF Symbols installed below the
/// canvas world plane.
///
/// An `NSSymbolImageRep` is a vector recipe. When the plane's effective backing
/// scale changes during zoom, AppKit asks every resident symbol image view to
/// rasterize that recipe again. These images instead contain one explicit bitmap
/// representation: Core Animation can scale the pixels with the rest of the
/// plane, while `isTemplate` leaves the owning view's live `contentTintColor` in
/// charge of appearance.
@MainActor
enum CanvasSymbolImage {
    private struct Key: Hashable {
        let name: String
        let pointSize: CGFloat?
        let weight: CGFloat?
    }

    private static let rasterScale: CGFloat = 2
    private static var cache: [Key: NSImage] = [:]

    static func image(
        named name: String,
        pointSize: CGFloat? = nil,
        weight: NSFont.Weight? = nil
    ) -> NSImage? {
        let key = Key(name: name, pointSize: pointSize, weight: weight?.rawValue)
        if let cached = cache[key] { return cached }

        guard var source = NSImage(systemSymbolName: name, accessibilityDescription: nil) else {
            return nil
        }
        if let pointSize {
            let configuration = NSImage.SymbolConfiguration(
                pointSize: pointSize,
                weight: weight ?? .regular
            )
            guard let configured = source.withSymbolConfiguration(configuration) else { return nil }
            source = configured
        }

        let logicalSize = source.size
        guard logicalSize.width > 0, logicalSize.height > 0 else { return nil }
        let pixelsWide = max(1, Int((logicalSize.width * rasterScale).rounded(.up)))
        let pixelsHigh = max(1, Int((logicalSize.height * rasterScale).rounded(.up)))
        guard let representation = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelsWide,
            pixelsHigh: pixelsHigh,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        representation.size = logicalSize
        guard let context = NSGraphicsContext(bitmapImageRep: representation) else { return nil }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        source.draw(
            in: NSRect(origin: .zero, size: logicalSize),
            from: .zero,
            operation: .sourceOver,
            fraction: 1,
            respectFlipped: true,
            hints: nil
        )
        NSGraphicsContext.restoreGraphicsState()

        let image = NSImage(size: logicalSize)
        image.addRepresentation(representation)
        image.isTemplate = true
        cache[key] = image
        return image
    }

    private struct CentredKey: Hashable {
        let name: String
        let pointSize: CGFloat
        let weight: CGFloat
        let fitting: CGFloat
        let canvas: CGFloat
    }
    private static var centredCache: [CentredKey: NSImage] = [:]
    /// Ink sampling density when locating a symbol's ink: an eighth of a point.
    private static let inkProbeScale: CGFloat = 8

    /// The symbol drawn on a transparent `canvas`-point square with its INK
    /// centred, to a fraction of a pixel.
    ///
    /// An SF Symbol's image box carries alignment padding that is not symmetric
    /// about its ink (`arrow.up` draws low and left in its box), so centring
    /// the box — or the box cropped to the ink and then snapped to a pixel —
    /// leaves the glyph visibly off its button's centre, and two neighbouring
    /// glyphs off each other's centre line. Here the ink is located once at 8x
    /// and the vector is drawn offset so the ink's centre is the canvas centre;
    /// anti-aliasing carries the sub-pixel part. A view that shows the image at
    /// the canvas size, on whole points, shows the ink centred at 1x and 2x.
    ///
    /// The symbol is first scaled down, as `.scaleProportionallyDown` did, so
    /// its box fits `fitting` points; glyph sizes are unchanged from the
    /// frame-centred images this replaces.
    static func inkCentredImage(
        named name: String, pointSize: CGFloat, weight: NSFont.Weight, fitting: CGFloat, canvas: CGFloat
    ) -> NSImage? {
        let key = CentredKey(name: name, pointSize: pointSize, weight: weight.rawValue, fitting: fitting, canvas: canvas)
        if let cached = centredCache[key] { return cached }
        guard canvas > 0,
              let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)) else { return nil }
        let box = symbol.size
        guard box.width > 0, box.height > 0 else { return nil }
        let fit = min(1, fitting / box.width, fitting / box.height)
        let drawn = NSSize(width: box.width * fit, height: box.height * fit)

        func raster(pixelsWide: Int, pixelsHigh: Int, size: NSSize, draw: () -> Void) -> NSBitmapImageRep? {
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: pixelsWide, pixelsHigh: pixelsHigh,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
            // Before the context: it reads the point size it draws in from the rep.
            rep.size = size
            guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            draw()
            NSGraphicsContext.restoreGraphicsState()
            return rep
        }

        // 1. Where the ink is, in the drawn box's bottom-up points.
        let probeWide = max(1, Int((drawn.width * inkProbeScale).rounded(.up)))
        let probeHigh = max(1, Int((drawn.height * inkProbeScale).rounded(.up)))
        let probeSize = NSSize(width: CGFloat(probeWide) / inkProbeScale, height: CGFloat(probeHigh) / inkProbeScale)
        guard let probe = raster(pixelsWide: probeWide, pixelsHigh: probeHigh, size: probeSize, draw: {
            symbol.draw(in: NSRect(origin: .zero, size: drawn), from: .zero, operation: .sourceOver,
                        fraction: 1, respectFlipped: true, hints: nil)
        }), let data = probe.bitmapData else { return nil }
        let bpp = probe.bitsPerPixel / 8
        var minX = probeWide, maxX = -1, minRow = probeHigh, maxRow = -1
        for row in 0..<probeHigh {
            for x in 0..<probeWide where data[row * probe.bytesPerRow + x * bpp + 3] != 0 {
                minX = min(minX, x); maxX = max(maxX, x)
                minRow = min(minRow, row); maxRow = max(maxRow, row)
            }
        }
        guard maxX >= minX, maxRow >= minRow else { return nil }
        let inkMidX = CGFloat(minX + maxX + 1) / 2 / inkProbeScale
        // Bitmap rows run top-down; drawing coordinates run bottom-up.
        let inkMidY = probeSize.height - CGFloat(minRow + maxRow + 1) / 2 / inkProbeScale

        // 2. Draw the vector with that centre on the canvas centre, its origin
        //    snapped to the raster's pixel grid. A symbol drawn at a fractional
        //    origin snaps itself, unpredictably (it left a square stop glyph
        //    half a pixel low); snapping here first bounds the error at half a
        //    raster pixel and keeps the strokes as crisp as before. Resampling
        //    the 8x probe into place was exact but visibly softened them.
        let side = Int((canvas * rasterScale).rounded())
        let canvasSize = NSSize(width: CGFloat(side) / rasterScale, height: CGFloat(side) / rasterScale)
        guard let rep = raster(pixelsWide: side, pixelsHigh: side, size: canvasSize, draw: {
            let origin = NSPoint(
                x: ((canvasSize.width / 2 - inkMidX) * rasterScale).rounded() / rasterScale,
                y: ((canvasSize.height / 2 - inkMidY) * rasterScale).rounded() / rasterScale)
            symbol.draw(in: NSRect(origin: origin, size: drawn), from: .zero, operation: .sourceOver,
                        fraction: 1, respectFlipped: true, hints: nil)
        }) else { return nil }
        let image = NSImage(size: canvasSize)
        image.addRepresentation(rep)
        image.isTemplate = true
        centredCache[key] = image
        return image
    }

    static func owns(_ image: NSImage?) -> Bool {
        guard let image else { return false }
        return cache.values.contains { $0 === image } || centredCache.values.contains { $0 === image }
    }

    /// Direct witness for the two properties the appearance render cannot infer
    /// from pixels alone: the vector recipe is gone, and the cached bitmap remains
    /// a template that each owning view may tint after an appearance flip.
    static func qaBitmapContractHolds() -> Bool {
        guard let first = image(named: "house", pointSize: 11, weight: .semibold),
              let second = image(named: "house", pointSize: 11, weight: .semibold) else {
            return false
        }
        guard first === second,
              first.isTemplate,
              first.representations.count == 1,
              let representation = first.representations.first as? NSBitmapImageRep,
              representation.pixelsWide == Int((first.size.width * rasterScale).rounded(.up)),
              representation.pixelsHigh == Int((first.size.height * rasterScale).rounded(.up)),
              let bytes = representation.bitmapData else {
            return false
        }
        let byteCount = representation.bytesPerRow * representation.pixelsHigh
        return (0..<byteCount).contains { bytes[$0] != 0 }
    }
}
