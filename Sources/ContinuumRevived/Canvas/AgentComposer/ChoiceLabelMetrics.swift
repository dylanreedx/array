import AppKit
import ContinuumRevivedAgentUI

/// How much width a label needs to DRAW a string, measured rather than guessed.
///
/// `NSString.size(withAttributes:)` returns the glyph run only. An `NSTextField`
/// label draws inside its cell, and the cell keeps a horizontal inset of its
/// own, so a control that sizes itself (or its rows) from the glyph run hands
/// the label a frame a few points short of what the cell needs — and the cell
/// then elides at EVERY width, however much free space surrounds it.
///
/// That inset used to be a hard-coded `+ 4` in `ChoiceButton` and absent
/// entirely from `ChoiceListView`'s rows. It is measured here instead, once per
/// font, from a real label: a guess cannot survive a font change, and at a page
/// zoom `AgentPageZoom.scaled` quantizes to a half point, which can round a
/// guessed constant below the cell's real inset.
@MainActor
enum ChoiceLabelMetrics {
    private static var insetCache: [String: CGFloat] = [:]
    private static var lineHeightCache: [String: CGFloat] = [:]
    private static var capInsetCache: [String: (capTop: CGFloat, baseline: CGFloat)] = [:]

    /// The cell's own horizontal inset at `font`.
    ///
    /// Measured from two probe strings of different lengths and taking the
    /// larger difference: the inset is a per-cell constant, so two probes both
    /// witness it and neither can be mistaken for a per-character effect.
    ///
    /// The probe reads `NSCell.cellSize(forBounds:)`, NOT the field's
    /// `intrinsicContentSize`. `intrinsicContentSize` is the very quantity that
    /// under-reports the cell inset (the `HonestWidthLabel` finding), so probing
    /// it measured the inset as ~0 and `ceil` turned that into 1pt while the cell
    /// actually wanted 4 — every trigger title was handed three points less than
    /// it needed and elided at EVERY width, which is what "Hi…" for "High" on a
    /// 1250pt row was.
    static func cellInset(for font: NSFont) -> CGFloat {
        let key = "\(font.fontName)|\(font.pointSize)|\(font.fontDescriptor.symbolicTraits.rawValue)"
        if let cached = insetCache[key] { return cached }
        var inset: CGFloat = 0
        for probe in ["Hn", "Claude Sonnet 4.5 (Extended Thinking)"] {
            let field = NSTextField(labelWithString: probe)
            field.font = font
            let glyphs = (probe as NSString).size(withAttributes: [.font: font]).width
            inset = max(inset, drawingWidth(of: field) - glyphs)
        }
        let rounded = max(0, ceil(inset))
        insetCache[key] = rounded
        return rounded
    }

    /// What a label's own cell says it needs to draw its current string in full,
    /// asked of AppKit rather than derived from the glyph run.
    static func drawingWidth(of field: NSTextField) -> CGFloat {
        let unbounded = NSRect(
            x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        return max(field.intrinsicContentSize.width,
                   field.cell?.cellSize(forBounds: unbounded).width ?? 0)
    }

    /// The width a label must be given to draw `title` at `font` in full.
    static func labelWidth(for title: String, font: NSFont) -> CGFloat {
        ceil((title as NSString).size(withAttributes: [.font: font]).width) + cellInset(for: font)
    }

    /// The single-line height a label's cell actually draws at `font`.
    /// AppKit draws a label's text top-aligned in its cell, so centring a
    /// label in a hardcoded frame taller than this leaves the text above the
    /// centre of an adjacent icon. Measured once per font and cached, so
    /// `layout()` only ever reads the cache.
    static func lineHeight(for font: NSFont) -> CGFloat {
        let key = "\(font.fontName)|\(font.pointSize)|\(font.fontDescriptor.symbolicTraits.rawValue)"
        if let cached = lineHeightCache[key] { return cached }
        let field = NSTextField(labelWithString: "Hg")
        field.font = font
        let unbounded = NSRect(
            x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        let height = ceil(max(field.intrinsicContentSize.height,
                              field.cell?.cellSize(forBounds: unbounded).height ?? 0))
        lineHeightCache[key] = height
        return height
    }

    /// Where a label's capitals sit inside its own line-height frame, measured
    /// from the frame's top edge: the cap line and the baseline. Text is
    /// optically centred on its capitals, not on its line box (which reserves
    /// descender room below), so a label placed by its frame alone draws low.
    ///
    /// Read off the ink of a real label drawn once at 4x, and cached per font:
    /// AppKit's own baseline accessors disagree with where its cell draws.
    static func capInsets(for font: NSFont) -> (capTop: CGFloat, baseline: CGFloat) {
        let key = "\(font.fontName)|\(font.pointSize)|\(font.fontDescriptor.symbolicTraits.rawValue)"
        if let cached = capInsetCache[key] { return cached }
        let height = lineHeight(for: font)
        let field = NSTextField(labelWithString: "H")
        field.font = font
        field.frame = NSRect(x: 0, y: 0, width: 80, height: height)
        let factor = 4
        var insets = (capTop: height * 0.25, baseline: height * 0.8)
        if let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 80 * factor, pixelsHigh: Int(height) * factor,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
            rep.size = field.bounds.size
            field.cacheDisplay(in: field.bounds, to: rep)
            if let data = rep.bitmapData {
                var top = rep.pixelsHigh
                var bottom = -1
                for y in 0..<rep.pixelsHigh {
                    for x in 0..<rep.pixelsWide where data[y * rep.bytesPerRow + x * 4 + 3] > 12 {
                        top = min(top, y)
                        bottom = max(bottom, y)
                    }
                }
                if bottom >= top {
                    insets = (CGFloat(top) / CGFloat(factor), CGFloat(bottom + 1) / CGFloat(factor))
                }
            }
        }
        capInsetCache[key] = insets
        return insets
    }

    /// `value` snapped to the nearest device pixel at `scale`.
    static func pixelRounded(_ value: CGFloat, scale: CGFloat) -> CGFloat {
        (value * scale).rounded() / scale
    }

    /// The origin that centres a `length`-long item in `container`, on a device
    /// pixel. `floor` to whole points pushed every icon up to 0.75pt low at a
    /// fractional page zoom.
    static func centredOrigin(container: CGFloat, length: CGFloat, scale: CGFloat) -> CGFloat {
        pixelRounded((container - length) / 2, scale: scale)
    }

    /// The `y` (bottom-up) of a line-height label whose capitals are centred in
    /// a container `height` tall.
    static func labelOriginY(containerHeight: CGFloat, font: NSFont, scale: CGFloat) -> CGFloat {
        let insets = capInsets(for: font)
        let capCentre = (insets.capTop + insets.baseline) / 2
        return pixelRounded(containerHeight / 2 + capCentre - lineHeight(for: font), scale: scale)
    }

    /// The backing scale a view draws at.
    static func scale(of view: NSView) -> CGFloat {
        view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }
}
