import Foundation
import AppKit
import ContinuumRevivedCore
import ContinuumRevivedAgentUI

/// The "All set?" settle nudge: a real button on the row's meta line.
///
/// Native fundamentals, each of which the first version lacked: it is sized
/// from its own content (8pt padding, a 4pt icon-to-text gap) rather than a
/// hard-coded frame; its fill is `SidebarControlRole`, which stays distinct
/// from the row's own resting and hover fills (the old one painted the row's
/// hover colour, so it vanished into a hovered row); and it answers the
/// pointer — hover and press each paint their own step — and the keyboard,
/// with a capsule focus ring. Witness: `--sidebar-ux-check` (settle nudge).
@MainActor
final class InboxSettleNudgeButton: NSButton, TokenThemed {
    static let horizontalPadding: CGFloat = 8
    static let iconTextGap: CGFloat = 4
    static let height: CGFloat = 18

    /// Whether the pointer is over the button (driven by its tracking area).
    var isPointerInside = false {
        didSet { if oldValue != isPointerInside { applyTokens() } }
    }
    private var pointerTracking: NSTrackingArea?
    /// The line the pill sits on: where its title's x-height centre and its
    /// icon's ink centre go, top-down in the pill's bounds. nil centres by box.
    var opticalCentreY: CGFloat? {
        didSet { if oldValue != opticalCentreY { needsDisplay = true } }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        cell = InboxSettleNudgeCell(textCell: "")
        isBordered = false
        setButtonType(.momentaryPushIn)
        wantsLayer = true
        layer?.masksToBounds = true
        focusRingType = .exterior
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { cell?.cellSize ?? .zero }

    // This control paints its complete bounds. NSButton's native alignment rect
    // inherits bezel/image insets; using that rect in Auto Layout displaced the
    // slim row's constrained capsules by a symbol-dependent 2–5 points.
    override var alignmentRectInsets: NSEdgeInsets {
        NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
    }

    /// Plain: words only, no fill or capsule at rest, pressed or hovered; the
    /// pointer brightens the ink. The sidebar head and its actions use this.
    var isPlain = false {
        didSet { if oldValue != isPlain { needsLayout = true; applyTokens() } }
    }

    override func layout() {
        super.layout()
        if isPlain { layer?.cornerRadius = 0 } else { layer?.applyCapsule() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerTracking { removeTrackingArea(pointerTracking) }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        pointerTracking = area
    }

    override func mouseEntered(with event: NSEvent) { isPointerInside = true }
    override func mouseExited(with event: NSEvent) { isPointerInside = false }

    override var isHidden: Bool {
        didSet { if isHidden { isPointerInside = false } }
    }

    /// The press state is the cell's highlight, which AppKit's own tracking sets.
    fileprivate func pressedStateChanged() { applyTokens() }

    func applyTokens() {
        let role: SidebarControlRole = (cell?.isHighlighted ?? false)
            ? .pressed : (isPointerInside ? .hover : .resting)
        layer?.backgroundColor = isPlain ? nil : role.color.cgColor(in: self)
        // Plain: bright words as in variants/A, in the primary token itself.
        let foreground = TextToken.textPrimary.color.nsColor(in: self)
        contentTintColor = foreground
        attributedTitle = NSAttributedString(
            string: title, attributes: [.font: font as Any, .foregroundColor: foreground])
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTokens()
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        let radius = CornerStyle.current == .sharp ? 0 : bounds.height / 2
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
}

/// Lays the nudge out from its content: padding, icon, gap, title, padding.
/// `imageRect`/`titleRect` are the ONE geometry — drawing, sizing and the
/// witness all read them.
private final class InboxSettleNudgeCell: NSButtonCell {
    override var isHighlighted: Bool {
        didSet {
            guard oldValue != isHighlighted else { return }
            (controlView as? InboxSettleNudgeButton)?.pressedStateChanged()
        }
    }

    private var textSize: NSSize {
        let size = attributedTitle.size()
        return NSSize(width: ceil(size.width), height: ceil(size.height))
    }

    private var iconSize: NSSize { image?.size ?? .zero }

    /// The row's optical line, when the pill is placed on one, and the scale it
    /// rasterises at.
    private var opticalLine: (y: CGFloat, scale: CGFloat)? {
        guard let button = controlView as? InboxSettleNudgeButton, let y = button.opticalCentreY else { return nil }
        return (y, button.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
    }

    /// Top-down ink of the icon / the title's x-height inside their own boxes,
    /// measured once per image or font and scale on a probe pill — this cell's
    /// own drawing, without a fill.
    private static var iconInks: [String: NSCache<NSImage, NSNumber>] = [:]
    private static var titleXCentres: [String: CGFloat] = [:]
    private static var iconXInks: [String: NSCache<NSImage, NSNumber>] = [:]
    private static func probeInk(scale: CGFloat, image: NSImage?, title: NSAttributedString,
                                 horizontal: Bool = false, part: (NSButtonCell, NSRect) -> NSRect) -> CGFloat? {
        let probe = InboxSettleNudgeButton(frame: .zero)
        probe.image = image
        probe.attributedTitle = title
        probe.setFrameSize(probe.intrinsicContentSize)
        guard let cell = probe.cell as? NSButtonCell else { return nil }
        let rect = part(cell, probe.bounds)
        return InkProbe.ink(of: probe, scale: scale, in: rect.insetBy(dx: -1, dy: -1)).map {
            horizontal ? $0.midX - rect.minX : $0.midY - rect.minY
        }
    }
    private func iconInkMidY(scale: CGFloat) -> CGFloat {
        guard let image else { return 0 }
        let key = "\(scale)"
        let cache = Self.iconInks[key] ?? NSCache<NSImage, NSNumber>()
        Self.iconInks[key] = cache
        if let cached = cache.object(forKey: image) { return CGFloat(cached.doubleValue) }
        let mid = Self.probeInk(scale: scale, image: image, title: NSAttributedString()) {
            $0.imageRect(forBounds: $1)
        } ?? image.size.height / 2
        cache.setObject(NSNumber(value: Double(mid)), forKey: image)
        return mid
    }
    private func iconInkMidX(scale: CGFloat) -> CGFloat {
        guard let image else { return 0 }
        let key = "\(scale)"
        let cache = Self.iconXInks[key] ?? NSCache<NSImage, NSNumber>()
        Self.iconXInks[key] = cache
        if let cached = cache.object(forKey: image) { return CGFloat(cached.doubleValue) }
        let mid = Self.probeInk(scale: scale, image: image, title: NSAttributedString(), horizontal: true) {
            $0.imageRect(forBounds: $1)
        } ?? image.size.width / 2
        cache.setObject(NSNumber(value: Double(mid)), forKey: image)
        return mid
    }

    private func titleXCentre(scale: CGFloat) -> CGFloat {
        let font = attributedTitle.length > 0
            ? attributedTitle.attribute(.font, at: 0, effectiveRange: nil) as? NSFont : nil
        let key = "\(font?.fontName ?? ""):\(font?.pointSize ?? 0):\(scale)"
        if let cached = Self.titleXCentres[key] { return cached }
        let probe = NSAttributedString(string: "xxxx", attributes: font.map { [.font: $0] } ?? [:])
        let centre = Self.probeInk(scale: scale, image: nil, title: probe) {
            $0.titleRect(forBounds: $1)
        } ?? textSize.height / 2
        Self.titleXCentres[key] = centre
        return centre
    }

    override var cellSize: NSSize {
        let icon = iconSize.width > 0 ? iconSize.width + (title.isEmpty ? 0 : InboxSettleNudgeButton.iconTextGap) : 0
        return NSSize(
            width: InboxSettleNudgeButton.horizontalPadding * 2 + icon + textSize.width,
            height: InboxSettleNudgeButton.height)
    }

    override func imageRect(forBounds rect: NSRect) -> NSRect {
        let size = iconSize
        guard size.width > 0 else { return .zero }
        let y = opticalLine.map { InkProbe.snap($0.y - iconInkMidY(scale: $0.scale), scale: $0.scale) }
            ?? ((rect.height - size.height) / 2).rounded()
        return NSRect(
            x: rect.minX + (title.isEmpty
                ? opticalLine.map { InkProbe.snap(rect.width / 2 - iconInkMidX(scale: $0.scale), scale: $0.scale) }
                    ?? (rect.width - size.width) / 2
                : InboxSettleNudgeButton.horizontalPadding),
            y: rect.minY + y, width: size.width, height: size.height)
    }

    override func titleRect(forBounds rect: NSRect) -> NSRect {
        let icon = imageRect(forBounds: rect)
        let x = icon.width > 0
            ? icon.maxX + InboxSettleNudgeButton.iconTextGap
            : rect.minX + InboxSettleNudgeButton.horizontalPadding
        let height = textSize.height
        let y = opticalLine.map { InkProbe.snap($0.y - titleXCentre(scale: $0.scale), scale: $0.scale) }
            ?? ((rect.height - height) / 2).rounded()
        return NSRect(
            x: x, y: rect.minY + y,
            width: max(0, rect.maxX - InboxSettleNudgeButton.horizontalPadding - x),
            height: height)
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let tint = (controlView as? NSButton)?.contentTintColor ?? .labelColor
        if let image {
            let target = imageRect(forBounds: cellFrame)
            let tinted = NSImage(size: image.size, flipped: false) { bounds in
                image.draw(in: bounds)
                tint.set()
                bounds.fill(using: .sourceAtop)
                return true
            }
            tinted.draw(in: target, from: .zero, operation: .sourceOver,
                        fraction: 1, respectFlipped: true, hints: nil)
        }
        attributedTitle.draw(with: titleRect(forBounds: cellFrame),
                             options: [.usesLineFragmentOrigin])
    }
}

// Program 96 — the redesigned agent row, as a REAL cell.
//
// Everything before this was a painting: `SidebarDensityProposalView` draws the
// anatomy into a bitmap so it can be reviewed, and you cannot click it, hover it,
// scroll it or select in it. This is the same anatomy as an `AgentInboxRowCell`,
// so the SHIPPED `AgentInboxView` renders it — with its real scrolling, hover,
// multi-selection, context menus, disclosure triangles, jump pills, rename and
// accessibility, none of which is reimplemented here.
//
// It is the production card. The optional injection seam remains only so the
// Component Lab can render the retired queue-94 cell as a comparison.
//
// WHAT IS SHARED, AND WHY IT MATTERS: the ink alignment and the brand marks live
// here, and `SidebarScreenshotChecks` calls into them. So the review images, this
// cell, and the alignment witness are all one implementation — a witness that
// measured a copy would prove nothing about what you are clicking on.

// MARK: - Ink-aligned symbols

/// Placing a glyph by its INK rather than by its bounding box.
///
/// SF Symbols do not share an optical size. Measured across the status set:
/// `hand.raised.fill` covers 68% of its box horizontally where the circles cover
/// 86%, so centring them in one slot scatters their left edges across 1.44 pt of
/// a 16 pt slot — a ragged margin down a leading column, which is exactly what
/// Dylan reported seeing.
///
/// Their LARGEST dimensions already agree to within 5%, which is why the first
/// attempt at this — normalising the largest dimension — corrected nothing and
/// was caught by its own check. Width is the axis that moves.
@MainActor
enum InkAlignedSymbol {
    /// How much of the slot the ink fills.
    static let inkTargetFraction: CGFloat = 0.82

    /// Which edge to line up. A leading column aligns left edges; a glyph sitting
    /// beside its own word centres.
    enum Alignment { case centred, leadingEdge }

    private static var imageCache: [String: NSImage?] = [:]
    private static var inkCache: [String: NSRect?] = [:]

    /// The symbol at a size large enough that the ink measurement is not itself
    /// quantised by the render.
    static func image(_ name: String) -> NSImage? {
        if let cached = imageCache[name] { return cached }
        let config = NSImage.SymbolConfiguration(pointSize: 96, weight: .semibold)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        image?.isTemplate = true
        imageCache[name] = image
        return image
    }

    /// The glyph's ink extent as a fraction of a unit square, measured top-down so
    /// it composes with `respectFlipped:` drawing without a second flip.
    static func ink(_ name: String) -> NSRect? {
        if let cached = inkCache[name] { return cached }
        let measured = image(name).flatMap { measureInk(of: $0) }
        inkCache[name] = measured
        return measured
    }

    /// Where to draw the unit-square glyph image so its ink lands correctly on
    /// `slot` at a common extent. Pure arithmetic, so a gate can drive it directly.
    static func rect(
        slot: NSRect, ink: NSRect, alignment: Alignment = .centred,
        fraction: CGFloat = inkTargetFraction
    ) -> NSRect {
        let target = slot.width * fraction
        let side = target / max(max(ink.width, ink.height), 0.0001)
        let x = alignment == .leadingEdge
            ? slot.minX - (ink.minX * side)
            : slot.midX - (ink.midX * side)
        return NSRect(x: x, y: slot.midY - (ink.midY * side), width: side, height: side)
    }

    /// Render into a square bitmap and find the alpha extent.
    static func measureInk(of image: NSImage, side: Int = 128) -> NSRect? {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        let box = NSRect(x: 0, y: 0, width: CGFloat(side), height: CGFloat(side))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        // A template image draws in the current fill colour; force an opaque one so
        // the scan measures the glyph and not an antialiased ghost.
        NSColor.black.setFill()
        image.draw(in: box, from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return inkBounds(of: rep)
    }

    /// Alpha extent of a bitmap, normalised to its own size, measured top-down.
    static func inkBounds(of rep: NSBitmapImageRep, threshold: Int = 24) -> NSRect? {
        guard let data = rep.bitmapData else { return nil }
        let width = rep.pixelsWide, height = rep.pixelsHigh
        let rowBytes = rep.bytesPerRow, pixelBytes = rep.bitsPerPixel / 8
        let alphaOffset = pixelBytes - 1
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            let row = y * rowBytes
            for x in 0..<width where Int(data[row + x * pixelBytes + alphaOffset]) > threshold {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        return NSRect(
            x: CGFloat(minX) / CGFloat(width), y: CGFloat(minY) / CGFloat(height),
            width: CGFloat(maxX - minX + 1) / CGFloat(width),
            height: CGFloat(maxY - minY + 1) / CGFloat(height))
    }

    /// Draw `name` so its ink lands on `slot`, in `colour`.
    ///
    /// `fraction` overrides how much of the slot the ink fills. Every glyph in the
    /// status column takes the default: they are all square, so one fraction gives
    /// them one optical weight. The parameter survives because the density mocks
    /// draw at other sizes.
    static func draw(
        _ name: String, in slot: NSRect, colour: NSColor, alignment: Alignment,
        flipped: Bool, fraction: CGFloat = inkTargetFraction
    ) {
        guard let image = image(name), let ink = ink(name) else { return }
        drawTinted(image, in: rect(slot: slot, ink: ink, alignment: alignment,
                                   fraction: fraction),
                   colour: colour, flipped: flipped)
    }

    /// Draw an image flattened to one colour.
    ///
    /// A translucent `sourceAtop` fill BLENDS with the source's own colour instead
    /// of replacing it — Anthropic's `#D97757` under a 72%-black tint came out
    /// maroon rather than grey. Flatten with an opaque fill and apply the opacity
    /// at draw time, so a mark's own palette can never leak through. The tinted
    /// copy is built at the DESTINATION size: the vendor SVGs report up to 1024 pt
    /// and the slot is 14.
    static func drawTinted(
        _ image: NSImage, in rect: NSRect, colour: NSColor?, flipped: Bool
    ) {
        let drawable: NSImage
        let fraction = colour?.alphaComponent ?? 1
        if let colour = colour?.withAlphaComponent(1) {
            let scale: CGFloat = 3
            let size = NSSize(
                width: max(1, rect.width * scale), height: max(1, rect.height * scale))
            let copy = NSImage(size: size)
            copy.lockFocus()
            image.draw(in: NSRect(origin: .zero, size: size))
            colour.set()
            NSRect(origin: .zero, size: size).fill(using: .sourceAtop)
            copy.unlockFocus()
            drawable = copy
        } else {
            drawable = image
        }
        drawable.draw(
            in: rect, from: .zero, operation: .sourceOver, fraction: fraction,
            respectFlipped: flipped, hints: nil)
    }
}

// MARK: - Ink at the real raster

/// Where ink really lands, measured on the raster AppKit paints at a backing
/// scale. A 96 pt measurement scaled down drifts by a raster row at 11 pt, and an
/// image view's box or baseline says nothing about its glyph. Callers cache by
/// content and scale; nothing here runs per layout pass.
@MainActor
enum InkProbe {
    /// A view's own drawing (and its subviews'), as `cacheDisplay` paints it, in
    /// the view's top-down points. Alpha is the ink, so tints and appearance do
    /// not move it.
    static func ink(of view: NSView, scale: CGFloat) -> NSRect? {
        rendered(view, scale: scale).flatMap { points(InkAlignedSymbol.inkBounds(of: $0), size: view.bounds.size) }
    }

    /// The same, restricted to `region` (top-down points in the view): one mark
    /// among several a view paints.
    static func ink(of view: NSView, scale: CGFloat, in region: NSRect) -> NSRect? {
        let pixels = NSRect(x: region.minX * scale, y: region.minY * scale,
                            width: region.width * scale, height: region.height * scale).integral
        guard let rep = rendered(view, scale: scale),
              let cropped = rep.cgImage?.cropping(to: pixels) else { return nil }
        let unit = NSRect(origin: .zero, size: NSSize(width: pixels.width / scale, height: pixels.height / scale))
        return points(InkAlignedSymbol.inkBounds(of: NSBitmapImageRep(cgImage: cropped)), size: unit.size)
            .map { $0.offsetBy(dx: pixels.minX / scale, dy: pixels.minY / scale) }
    }

    /// The x-height band of a rendered LABEL, top-down in its points: its
    /// rendered baseline — the bottom of the rows dense with ink, below which a
    /// descender is a lone stem — and the font's x-height above it. Density
    /// alone cannot find the x-height of "Pb", whose capital fills the rows
    /// above it.
    static func xHeightBand(of label: NSTextField, scale: CGFloat) -> (top: CGFloat, bottom: CGFloat)? {
        guard let font = label.font, let rep = rendered(label, scale: scale), let data = rep.bitmapData
        else { return nil }
        let pixelBytes = rep.bitsPerPixel / 8
        var counts = [Int](repeating: 0, count: rep.pixelsHigh)
        for y in 0..<rep.pixelsHigh {
            let row = y * rep.bytesPerRow
            for x in 0..<rep.pixelsWide where Int(data[row + x * pixelBytes + pixelBytes - 1]) > 24 {
                counts[y] += 1
            }
        }
        guard let peak = counts.max(), peak > 0,
              let last = counts.indices.last(where: { counts[$0] * 5 >= peak * 2 }) else { return nil }
        let baseline = CGFloat(last + 1) * label.bounds.height / CGFloat(rep.pixelsHigh)
        return (baseline - font.xHeight, baseline)
    }

    /// The optical centre of a line of `font` text inside a label of `height`:
    /// the middle of the x-height, top-down from the label's top. Lowercase
    /// carries a line; a capital/ascender reference ("Hl") sat a point high.
    static func xHeightCentre(font: NSFont, height: CGFloat, scale: CGFloat) -> CGFloat {
        let key = "\(font.fontName):\(font.pointSize):\(height):\(scale)"
        if let cached = xHeightCentres[key] { return cached }
        let label = NSTextField(labelWithString: "xxxx")
        label.frame = NSRect(x: 0, y: 0, width: 48, height: height)
        label.font = font
        let centre = ink(of: label, scale: scale)?.midY ?? height / 2
        xHeightCentres[key] = centre
        return centre
    }
    private static var xHeightCentres: [String: CGFloat] = [:]

    /// Top-down ink of `view` cached by `key` and scale: for controls whose
    /// drawing depends only on what the key names.
    static func cachedInk(_ key: String, scale: CGFloat, of view: () -> NSView) -> NSRect? {
        let full = "\(key)@\(scale)"
        if let cached = viewInks[full] { return cached }
        let measured = ink(of: view(), scale: scale)
        viewInks[full] = measured
        return measured
    }
    private static var viewInks: [String: NSRect?] = [:]

    /// `y` moved onto the backing grid at `scale`.
    static func snap(_ y: CGFloat, scale: CGFloat) -> CGFloat { (y * scale).rounded() / scale }

    private static func bitmap(size: NSSize, scale: CGFloat) -> NSBitmapImageRep? {
        guard size.width > 0, size.height > 0 else { return nil }
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(ceil(size.width * scale)),
            pixelsHigh: Int(ceil(size.height * scale)), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        rep?.size = size
        return rep
    }

    private static func rendered(_ view: NSView, scale: CGFloat) -> NSBitmapImageRep? {
        guard let rep = bitmap(size: view.bounds.size, scale: scale) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    private static func points(_ unit: NSRect?, size: NSSize) -> NSRect? {
        unit.map { NSRect(x: $0.minX * size.width, y: $0.minY * size.height,
                          width: $0.width * size.width, height: $0.height * size.height) }
    }
}

// MARK: - Brand marks

/// Vendor marks bundled into the app at build time, with a repo-relative fallback
/// for a bare SwiftPM executable. Nothing here performs a network request.
@MainActor
enum BrandMark96 {
    private static var cache: [String: NSImage?] = [:]

    /// Provider silhouettes use the strongest possible monochrome foreground.
    /// `NSColor.labelColor` looks like this treatment but resolves at ~85% alpha;
    /// at 14pt that softness costs real legibility. Resolve explicitly to opaque
    /// black/white from the same appearance mapping as every tokenized view.
    static func foreground(in view: NSView) -> NSColor {
        BrandToken.providerForeground.nsColor(for: view.effectiveTokenTheme)
    }

    /// The mark for a model id, or nil when Array has no asset for its vendor.
    ///
    /// **Keyed off the PROVIDER, not the model's spelling**, and that distinction
    /// cost the first render of this cell. The S0 mock used display names —
    /// `GPT-5.6 Sol`, `Opus` — so a `hasPrefix("GPT")` test matched. Real ids are
    /// fully qualified `provider/model` (`openai-codex/gpt-5.6-sol`,
    /// `anthropic/claude-opus-...`), exactly as non-negotiable #5 requires, so that
    /// test matched nothing and every production row fell through to printing its
    /// whole model id. One more way the mock flattered itself.
    ///
    /// Still a mock's affordance, though: a row's provider should come off the
    /// agent record, not be parsed out of a string. P3.1.
    static func mark(forModel model: String) -> NSImage? {
        // Match the provider segment when there is one, and the bare name when
        // there is not: production ids are `provider/model`, but a fixture or a
        // legacy record can carry `gpt-5.6-sol` alone, and a row that shows a mark
        // beside rows that show text is a right-hand column with no rhythm at all.
        let qualified = model.split(separator: "/").first.map(String.init)?.lowercased()
        let bare = model.lowercased()
        let key: String
        switch qualified ?? bare {
        case let p where p.hasPrefix("openai"): key = "openai-light"   // incl. openai-codex
        case let p where p.hasPrefix("anthropic"), let p where p.hasPrefix("claude"):
            key = "anthropic"
        case let p where p.hasPrefix("xai"), let p where p.hasPrefix("grok"):
            key = "xai-light"
        case let p where p.hasPrefix("google"), let p where p.hasPrefix("gemini"):
            key = "gemini"
        case let p where p == "pi" || p.hasPrefix("pi-"):
            key = "pi"
        case let p where p.hasPrefix("gpt") || p.hasPrefix("o1") || p.hasPrefix("o3"):
            key = "openai-light"
        case let p where p.hasPrefix("opus") || p.hasPrefix("sonnet")
                        || p.hasPrefix("haiku"):
            key = "anthropic"
        default: return nil
        }
        return load(key)
    }

    /// What to print when there is no mark. The model's own trailing segment, not
    /// the fully-qualified id: `mistral-large-3` says what is running, where
    /// `mistralai/mistral-large-3` spends the whole band saying it twice.
    ///
    /// The exact id stays in the tooltip and the accessibility label either way —
    /// §4.3 requires that at every step of the sacrifice ladder, and a partial id
    /// is exactly what non-negotiable #5 says fuzzy-matches the wrong model.
    static func fallbackName(forModel model: String) -> String {
        model.split(separator: "/").last.map(String.init) ?? model
    }

    static func load(_ key: String) -> NSImage? {
        if let cached = cache[key] { return cached }
        let bundled = Bundle.main.resourceURL?
            .appendingPathComponent("BrandMarks", isDirectory: true)
            .appendingPathComponent("\(key).svg")
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // App
            .deletingLastPathComponent()   // ContinuumRevived
            .deletingLastPathComponent()   // Sources
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent(
                "docs/38-tickets/96-agent-sidebar-product-redesign/brand-marks/\(key).svg")
        let url = bundled.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            ?? source
        let image = NSImage(contentsOf: url)
        cache[key] = image
        return image
    }
}

// MARK: - The cell

/// The program-96 card row.
///
/// Three bands at a fixed pitch, a leading attention column, and a provider mark
/// where the model name used to be. Laid out in `layout()` rather than with Auto
/// Layout: the bands are fixed heights by design, so the arithmetic here is the
/// same arithmetic `SidebarDensityProposal` reports and the two cannot drift.
@MainActor
final class AgentInbox96CellView: NSTableCellView, AgentInboxRowCell {
    var activeIndicatorStyle = SidebarActiveIndicatorStyle.fallback.rawValue {
        didSet {
            guard activeIndicatorStyle != oldValue else { return }
            card.indicatorStyle = activeIndicatorStyle
            applyOwnershipMotion()
            needsLayout = true
        }
    }

    /// The folded parent's rollup shares this lane with the branch.
    var branchLaneTextForQA: String {
        // Plan 106: a folded lead's facts follow its project on line 2.
        if proposal.isTwoLine, let tail = selfReportTextForQA?.string { return tail }
        return branchLabel.stringValue
    }

    static let statusSymbolsInUse = [
        "checkmark.circle.fill", "questionmark.circle.fill",
        "exclamationmark.triangle.fill", "stop.circle.fill", "xmark.circle.fill",
    ]
    /// Pitch and anatomy for THIS cell, handed in by whoever built it, so the Lab
    /// can retune live without a static anyone else can see.
    let proposal: SidebarDensityProposal
    let anatomy: SidebarRowAnatomy

    private let card = AgentInboxCardView()
    /// Workspace identity stays within the card; the agent's own colour dot
    /// remains a separate title decoration. Alternatives are QA-only.
    enum WorkspaceTreatment: String, CaseIterable {
        case outline, wash, iconBadge, workspaceLabel, projectText
    }
    var workspaceTreatmentForQA: WorkspaceTreatment = .iconBadge {
        didSet { needsLayout = true }
    }
    private let workspaceLabel = NSTextField(labelWithString: "")
    private var workspaceLabelNaturalWidth: CGFloat = 0
    var workspaceMarkColour: NSColor? {
        didSet { needsLayout = true }
    }
    var qaWorkspaceMarkFrame: NSRect? {
        guard workspaceMarkColour != nil else { return nil }
        if !workspaceLabel.isHidden { return workspaceLabel.convert(workspaceLabel.bounds, to: self) }
        return decorations.workspaceSlot.map { decorations.convert($0, to: self) }
    }
    var qaWorkspaceTreatmentIsInsideCard: Bool {
        guard let frame = qaWorkspaceMarkFrame else { return workspaceMarkColour == nil }
        return card.frame.insetBy(dx: -0.5, dy: -0.5).contains(frame)
    }
    var qaWorkspaceLabel: String? { workspaceLabel.isHidden ? nil : workspaceLabel.stringValue }
    var qaWorkspaceIconBadgeGeometry: (badge: NSRect, ink: NSRect, textCentre: CGFloat, textGap: CGFloat, statusClear: Bool)? {
        guard workspaceTreatmentForQA == .iconBadge, workspaceMarkColour != nil,
              let slot = decorations.workspaceSlot, let ink = qaRenderedInk(projectIcon),
              let textCentre = qaLineCentre(of: placementLabel) else { return nil }
        let badge = decorations.convert(slot, to: card)
        let status = throbber?.frame ?? (statusGlyph.isHidden ? nil : statusGlyph.frame)
        return (badge, ink, textCentre, placementLabel.frame.minX - badge.maxX,
                status.map { !$0.intersects(badge) } ?? true)
    }
    var qaWorkspaceTextForQA: NSTextField? {
        if workspaceTreatmentForQA == .workspaceLabel, !workspaceLabel.isHidden { return workspaceLabel }
        if workspaceTreatmentForQA == .projectText, workspaceMarkColour != nil { return placementLabel }
        return nil
    }

    /// Palette swatches identify a workspace; small type needs semantic text ink.
    /// Keep the selected hue in the badge fill and blend the existing primary
    /// token over that hue for legible text in the current appearance.
    private func workspaceTextInk(_ colour: NSColor) -> NSColor {
        guard let rgb = colour.usingColorSpace(.sRGB) else {
            return TextToken.textPrimary.color.nsColor(in: self)
        }
        let hue = ChipColor(r: rgb.redComponent, g: rgb.greenComponent, b: rgb.blueComponent)
        let theme = effectiveTokenTheme
        let primary = TextToken.textPrimary.color.resolved(for: theme)
        return TokenColor(primary.composited(over: hue, alpha: theme == .light ? 0.82 : 0.88))
            .nsColor(for: theme)
    }

    /// The sidebar peek's dimming, on this cell's CONTENTS rather than on the cell:
    /// the cell's own opacity belongs to the list's row motion, which hides a live
    /// cell under its photograph and restores the opacity it found when it ends.
    private(set) var peekAlpha: CGFloat = 1
    func setPeekAlpha(_ alpha: CGFloat, animated: Bool) {
        guard alpha != peekAlpha else { return }
        peekAlpha = alpha
        for view in subviews {
            if animated { view.animator().alphaValue = alpha } else { view.alphaValue = alpha }
        }
    }
    private let groupBackground = InboxGroupBackgroundView()
    // Ticket: .plans/0721-subagents-handoff.md
    /// The tree connector, in the indent gutters to the left of the card.
    private let spine = InboxSpineView()
    // Plan: .plans/106-sidebar-ownership (LOCKED: T2 + N1)
    /// This row's strip of its lead's card, its slice of the moving border, and
    /// the stem. Used by the two-line proposal only.
    private lazy var ownershipChrome = InboxOwnershipChrome(sheet: groupBackground)
    private(set) var ownership = InboxOwnershipSlice()
    /// A subagent: one line inside its lead's card, under the lead's title.
    var isSubagentRow: Bool {
        proposal.isTwoLine && shown.map { $0.row.depth > 0 || $0.row.parentId != nil } == true
    }
    private let titleShimmer = InboxShimmerOverlay()
    private let pulseDots = InboxPulseDotsView()
    /// A lead's second line after its project — what it needs from you, what it
    /// says it is doing, or its folded subagents' live facts — and, on a
    /// subagent row, the status after its title.
    private let tailLabel = NSTextField(labelWithString: "")
    /// A subagent's report result, painted as a small pill in its clock's place.
    private var reportPillText: String?
    private let hoverPopOut = InboxRowHoverActionButton(symbol: "arrow.up.forward.app", label: "Pop out")
    private let hoverStop = InboxRowHoverActionButton(symbol: "stop.fill", label: "Stop")
    private var onHoverPopOut: (() -> Void)?
    private var onHoverStop: (() -> Void)?
    static let subagentTitleFont = NSFont.systemFont(ofSize: Typography.style(for: .body).size)
    private let jumpHint = InboxJumpHintView()
    private let disclosureButton = InboxSwarmFoldControl(frame: .zero)
    /// Design round: the lead's agent icon as its fold control (`InboxLeadIconPlate`).
    private let leadPlate = InboxLeadIconPlate(frame: .zero)
    /// Whether this row draws the icon plate instead of the classic fold glyph.
    static var leadPlateOn: Bool { InboxLeadIconVariant.current != .off && AgentCharacterController.shared.isEnabled }
    private var showsLeadPlate = false
    var leadPlateShownForQA: Bool { showsLeadPlate && !leadPlate.isHidden }
    var leadPlateForQA: InboxLeadIconPlate { leadPlate }
    var foldGlyphVisibleForQA: Bool { !disclosureButton.isHidden && disclosureButton.alphaValue > 0.5 }
    var leadPlateStateForQA: String { "shows=\(showsLeadPlate) hidden=\(leadPlate.isHidden) frame=\(leadPlate.frame) alpha=\(disclosureButton.alphaValue)" }
    var onToggleDisclosure: (() -> Void)?
    private let settleNudge = InboxSettleNudgeButton(frame: .zero)
    private var onSettleNudge: (() -> Void)?
    /// T3 nightly's hover actions (confidence pass, sidebar stream): the status
    /// slot cross-fades to [Snooze] [Settle] while the pointer is over the row.
    private let hoverSnooze = InboxRowHoverActionButton(symbol: "clock", label: "Snooze")
    private let hoverSettle = InboxRowHoverActionButton(symbol: "tray.and.arrow.down", label: "Settle")
    private var onHoverSnooze: (() -> Void)?
    private var onHoverSettle: (() -> Void)?
    /// Share by link (`.plans/105-collaboration`, round 2 panel 2).
    private let hoverShare = InboxRowHoverActionButton(symbol: "square.and.arrow.up", label: "Share")
    private var onHoverShare: (() -> Void)?
    private var hoverActionsShown = false
    private var hoverActionsHovered = false
    /// .plans/87: a hidden session drawn in place while `Hidden (N)` is open —
    /// everything dimmed but its Show pill, which is always there.
    private(set) var isRevealedHidden = false
    static let revealedHiddenAlpha: CGFloat = 0.38
    // Plan: .plans/79-session-handoff/README.md
    /// A session from another app offers these instead, on the bottom line beside
    /// the provider mark (mock 4). Clicking the row itself is Watch.
    private let hoverMoveHere = InboxSettleNudgeButton(frame: .zero)
    private let hoverCopy = InboxSettleNudgeButton(frame: .zero)
    private let hoverHide = InboxSettleNudgeButton(frame: .zero)
    private var onHoverMoveHere: (() -> Void)?
    private var onHoverCopy: (() -> Void)?
    private var onHoverHide: (() -> Void)?
    /// Where the session lives (`· cmux`), after the project name.
    private let whereDot = NSTextField(labelWithString: "·")
    private let whereIcon = NSImageView(frame: .zero)
    private let whereLabel = NSTextField(labelWithString: "")

    private let placementLabel = NSTextField(labelWithString: "")
    /// Set by the list before `apply`: the row sits under its own project
    /// heading (`By project`), so a chip naming that project is not drawn.
    var placementRepeatsHeading = false
    /// The project the chip would have named, still read by VoiceOver.
    private var placementSpokenOnly: String?
    private let projectIcon = NSImageView(frame: .zero)
    private static let metadataIconSide: CGFloat = 12
    private static var metadataSymbols: [String: NSImage] = [:]
    private var metadataRasterScale: CGFloat = 1
    private var projectIconInkCenterY: CGFloat = 6
    private var projectIconInkRect = NSRect(x: 0, y: 0, width: 12, height: 12)
    private var whereIconInkCenterY: CGFloat = 6

    private static func metadataSymbol(_ name: String, pointSize: CGFloat? = nil) -> NSImage? {
        let key = "\(name):\(pointSize ?? 0)"
        if let image = metadataSymbols[key] { return image }
        guard var image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        if let pointSize { image = image.withSymbolConfiguration(.init(pointSize: pointSize, weight: .medium)) ?? image }
        image.isTemplate = true
        metadataSymbols[key] = image
        return image
    }

    // MARK: Optical lines

    /// Each line's optical centre — the middle of its x-height — top-down from
    /// the top of its band. Every icon on a line puts its measured ink midY here.
    private var lineCentres = (top: CGFloat(0), title: CGFloat(0), detail: CGFloat(0))
    /// Measured ink midY, top-down inside each icon's own frame or slot.
    private var statusInkMidY: CGFloat = 0
    private var branchInkMidY: CGFloat = 0
    private var markInkMidY: CGFloat = 0
    private static let branchGlyphSide: CGFloat = 11
    private static let markSide: CGFloat = 14

    /// Ink midY of `image` as `view` paints it in a `side` square at `scale`,
    /// top-down, measured once per image, kind, side and scale through the real
    /// view's own drawing. Layout reads the result.
    private static var slotInks: [String: NSCache<NSImage, NSNumber>] = [:]
    private static func inkMidY(_ kind: String, of image: NSImage?, side: CGFloat, scale: CGFloat,
                                view: (NSImage, NSRect) -> NSView) -> CGFloat {
        guard let image else { return side / 2 }
        let key = "\(kind):\(side):\(scale)"
        let cache: NSCache<NSImage, NSNumber>
        if let existing = slotInks[key] { cache = existing } else {
            cache = NSCache<NSImage, NSNumber>()
            cache.countLimit = 64
            slotInks[key] = cache
        }
        if let cached = cache.object(forKey: image) { return CGFloat(cached.doubleValue) }
        let box = NSRect(x: 0, y: 0, width: side, height: side)
        let mid = InkProbe.ink(of: view(image, box), scale: scale)?.midY ?? side / 2
        cache.setObject(NSNumber(value: Double(mid)), forKey: image)
        return mid
    }

    /// NSImageView's baseline includes symbol padding, so equal baselines can
    /// still put the visible glyphs on different lines. Measure the native view
    /// once per image, when it changes; layout only uses the cached offset.
    private static func metadataInkCenter(of image: NSImage?, scale: CGFloat) -> CGFloat {
        inkMidY("metadata", of: image, side: metadataIconSide, scale: scale) { image, box in
            let view = NSImageView(frame: box)
            view.imageScaling = .scaleProportionallyDown
            view.image = image
            return view
        }
    }

    private static var metadataInkRects: [CGFloat: NSCache<NSImage, NSValue>] = [:]
    /// Native image ink cached when content/backing changes, never in layout.
    private static func metadataInkRect(of image: NSImage?, scale: CGFloat) -> NSRect {
        let box = NSRect(x: 0, y: 0, width: metadataIconSide, height: metadataIconSide)
        guard let image else { return box }
        let cache: NSCache<NSImage, NSValue>
        if let existing = metadataInkRects[scale] { cache = existing } else {
            cache = NSCache<NSImage, NSValue>()
            cache.countLimit = 64
            metadataInkRects[scale] = cache
        }
        if let cached = cache.object(forKey: image) { return cached.rectValue }
        let view = NSImageView(frame: box)
        view.imageScaling = .scaleProportionallyDown
        view.image = image
        let ink = InkProbe.ink(of: view, scale: scale) ?? box
        cache.setObject(NSValue(rect: ink), forKey: image)
        return ink
    }

    /// The line centres and the fixed icons' ink, for this backing scale.
    private func refreshInkMetrics() {
        let scale = metadataRasterScale
        lineCentres = (
            InkProbe.xHeightCentre(font: placementLabel.font ?? .token(.caption), height: proposal.bandTop, scale: scale),
            InkProbe.xHeightCentre(font: titleLabel.font ?? .token(.title), height: proposal.bandTitle, scale: scale),
            InkProbe.xHeightCentre(font: branchLabel.font ?? .token(.label), height: proposal.bandDetail, scale: scale))
        refreshContentInk()
    }

    /// The ink of what THIS row draws: called when its content or scale changes.
    private func refreshContentInk() {
        let scale = metadataRasterScale
        projectIconInkRect = Self.metadataInkRect(of: projectIcon.image, scale: scale)
        projectIconInkCenterY = projectIconInkRect.midY
        whereIconInkCenterY = Self.metadataInkCenter(of: whereIcon.image, scale: scale)
        let alignment = statusGlyph.alignment, fraction = statusGlyph.inkFraction
        statusInkMidY = Self.inkMidY("status:\(alignment):\(fraction)",
                                     of: statusGlyph.symbol.flatMap(InkAlignedSymbol.image),
                                     side: anatomy.statusIconSide, scale: scale) { [symbol = statusGlyph.symbol] _, box in
            let probe = StatusGlyphView(frame: box)
            probe.alignment = alignment
            probe.inkFraction = fraction
            probe.symbol = symbol
            return probe
        }
        let detailSymbol = decorations.detailSymbol
        branchInkMidY = Self.inkMidY("branch", of: InkAlignedSymbol.image(detailSymbol),
                                     side: Self.branchGlyphSide, scale: scale) { _, box in
            let probe = Decorations(frame: box)
            probe.drawsBranchGlyph = true
            probe.detailSymbol = detailSymbol
            probe.branchSlot = box
            return probe
        }
        markInkMidY = Self.inkMidY("mark", of: decorations.mark, side: Self.markSide, scale: scale) { image, box in
            let probe = Decorations(frame: box)
            probe.mark = image
            probe.markSlot = box
            return probe
        }
    }

    /// `y` (top-down in the card) on the backing grid.
    private func snapped(_ y: CGFloat) -> CGFloat { InkProbe.snap(y, scale: metadataRasterScale) }

    private let stateLabel = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(labelWithString: "")
    private let branchLabel = NSTextField(labelWithString: "")
    // Plan: .plans/102-managed-agent-mode (P2b, the sidebar status line)
    /// What the agent said about this turn — "Needs you: …", its declared `now`,
    /// or its report's check result — drawn in the branch lane while there is one.
    /// The compact card has no fourth band (see the rollup, which takes this lane
    /// the same way), so the row's height never moves; the branch stays in the
    /// hover card. Hidden, and the row exactly as before, when there is nothing.
    private let selfReportLabel = NSTextField(labelWithString: "")
    private var selfReportLine: InboxSelfReportLine?
    /// The model NAME, drawn only when there is no mark for its vendor. §4.5
    /// specifies a two-character badge here; `GE` for Gemini was unreadable to the
    /// person who commissioned it, so the fallback is the name. Recorded as a
    /// proposed §4.5 amendment in `brand-marks/PROVENANCE.md`.
    private let modelLabel = NSTextField(labelWithString: "")

    /// Painted, not sub-viewed: the status glyph, the branch glyph and the
    /// provider mark are three small images whose placement is arithmetic. One
    /// `NSImageView` each would be three more views per row to lay out and recycle,
    /// and `docs/internals/performance.md` is explicit that a view per content item
    /// is how the Markdown tile froze the app.
    private let decorations = Decorations()
    /// The exact model id, shown over the provider mark only. Retained here:
    /// `addToolTip(_:owner:userData:)` does not retain its owner.
    private var markToolTip: NSString?
    private var markToolTipRect: NSRect?
    /// Plan 110: whether this row shows a character, and its art width at 1 pt
    /// per art pixel. Layout reserves the slot only while there is one.
    private var characterSize: NSSize?
    private static let characterGap: CGFloat = 4


    private var shown: (row: AgentInboxRow, emphasis: RowEmphasis, indent: Double,
                        disclosure: RowDisclosure, rollup: ChildRollup?,
                        isSelected: Bool, now: Date)?
    /// Whether motion is allowed. Injected rather than read from the system here so
    /// the QA seam the list already owns (`AgentInboxView.prefersReducedMotion`) can
    /// drive it, and so a check can render both branches.
    var prefersReducedMotion: () -> Bool
    /// Whether hover may MOVE anything (the deck breathe). Set by the list to
    /// its own preference, which production reads from the system on every
    /// hover; the fill still cross-fades either way.
    var reducesHoverMotion: () -> Bool
    /// Whether the deck is posed for hover. Held apart from `card.isHovered`
    /// so a repeat of the same interaction never restarts a spring.
    private var deckHovered = false
    /// The leading status glyph. A VIEW, not a painted decoration, for one reason:
    /// it is the only thing on the row that can animate.
    private let statusGlyph = StatusGlyphView()
    /// A standing (pinned) lead's pin, beside its clock. The pin is the only
    /// thing that says a lead is pinned: the list draws no heading for them.
    private let pinGlyph = StatusGlyphView()
    // Sidebar round (array/sidebar-next): the Ledger layout. nil draws today's
    // row. Set by the list before `apply`.
    struct LedgerFacts: Equatable {
        /// The lead's reconciled tally; nil on a helper or a lead with none.
        var tally: SidebarLeadTally?
    }
    var ledger: LedgerFacts?
    /// Both layouts expose the same complete count partition to VoiceOver.
    var sidebarTally: SidebarLeadTally?
    private var renderedTally: SidebarLeadTally? { sidebarTally ?? ledger?.tally }
    var ledgerChipTextForQA: String? { ledger?.tally?.countLine }
    var ledgerStatusSymbolForQA: String? { statusGlyph.isHidden ? nil : statusGlyph.symbol }
    var stateTextForQA: String { stateLabel.isHidden ? "" : stateLabel.stringValue }

    /// The Ledger helper's status icon: one per tally state, quiet but for a
    /// failure or a raised hand. Working shows its dots instead.
    static func ledgerSymbol(_ row: AgentInboxRow) -> String? {
        switch SidebarRecovery.state(for: row) {
        case .working: return nil
        case .needsYou: return "questionmark.circle.fill"
        case .paused: return "pause.circle"
        case .failed: return "exclamationmark.triangle.fill"
        case .stopped: return "stop.circle"
        case .done: return "checkmark.circle"
        }
    }

    /// The Ledger helper's trailing column: the clock while it works, otherwise
    /// the age of its last outcome. The icon beside it says what happened.
    static func ledgerClock(_ row: AgentInboxRow, now: Date) -> String? {
        if ask(row) != nil { return "waiting" }
        if row.state == .working { return AgentInboxCellView.elapsedText(stateAge(row, now: now)) }
        let at = row.terminalEvent?.endedAt ?? row.lastActiveAt
        guard let at else { return nil }
        let age = max(0, now.timeIntervalSince(at))
        if age < 60 { return "now" }
        let minutes = Int(age / 60)
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        return hours < 24 ? "\(hours)h ago" : "\(hours / 24)d ago"
    }
    /// The agent's own throbber — the tile's gyro — added only while the row is
    /// working. Its phase is the AGENT's timeline (wall-clock `beginTime` plus
    /// `phaseOffset(for:)`), never the view's age, so a reload, a hover, a
    /// recycled cell or a fresh one all land on the pose the tile is showing.
    /// It is pure Core Animation — Array does no per-frame work — and it stops
    /// itself out of a window or under a hidden ancestor (`canAnimate`).
    private var throbber: DualPlaneGyroTiltedThinkingIndicatorView?
    private var layoutColumnWidth: Double?
    private var indent: Double = 0
    // Ticket: .plans/0721-subagents-handoff.md
    /// Where this row sits in the tree. Set through its OWN call for the reason
    /// `applyInteraction` is: `apply` paints what the agent IS, and which rows are
    /// drawn above and below it is a fact about the LIST. It also changes the row's
    /// height, so the list has to derive it before it answers `heightOfRow` — one
    /// value, computed once, used by both.
    private var nesting: InboxNesting = .none
    /// Where the PARENT row's disclosure control ends, in the parent card's own
    /// x. The control carries its child count ("▾ 2"), so it can reach past the
    /// lane into the next indent level; a child's title must clear it.
    private var parentDisclosureTrailing: CGFloat = 0

    /// The row height this anatomy needs: the card, plus the gap that separates it
    /// from the next one. Every band is always drawn, which is the entire point of
    /// the redesign, so unlike the queue-94 row this does not vary with content.
    static func rowHeight(for proposal: SidebarDensityProposal) -> Double {
        Double(proposal.pitch)
    }

    /// Plan 110 › size: how much a two-line lead card's second line (where its
    /// character and provider mark sit) grows for the character size: its 16 pt
    /// band times the size's factor, so 0 / 8 / 20 pt for Small / Medium / Large,
    /// and 0 while characters are off. The title line keeps the sidebar's type.
    static func characterLineExtra(for proposal: SidebarDensityProposal) -> CGFloat {
        guard proposal.isTwoLine else { return 0 }
        return (proposal.bandDetail * (AgentCharacterController.shared.layoutFactor - 1)).rounded()
    }

    /// A lead card's height: the proposal's, plus its character line's growth.
    static func leadCardHeight(for proposal: SidebarDensityProposal) -> CGFloat {
        proposal.cardHeight + characterLineExtra(for: proposal)
    }

    // Ticket: .plans/0721-subagents-handoff.md
    /// The list's outer gutter — where a ROOT card's leading edge sits. Named
    /// rather than typed at the one call site, because the tree connector has to
    /// land in the same lanes the cards were pushed into.
    static let outerGutter: Double = Double(SidebarDensityProposal.outerGutter)

    /// The rhythm the connector shares with the cards. Every term is the list's
    /// own: the lane IS the indent step, so widening the nesting moves both.
    static var spineMetrics: InboxSpineMetrics {
        InboxSpineMetrics(
            gutter: outerGutter,
            indentPerLevel: AgentInboxView.indentPerLevel,
            lineWidth: LineWidth.hairline,
            endGap: Space.s,
            laneInset: InboxSwarmFoldControl.laneInset)
    }

    /// How much taller than a card a row at this place in the tree is. Read by the
    /// list to answer `heightOfRow` and by this cell to keep the card the same
    /// height it would have been anywhere else — one function, so the extra room a
    /// group's last row gets cannot end up inside its card.
    static func trailingGap(for nesting: InboxNesting) -> Double {
        spineMetrics.trailingGap(nesting)
    }

    // Plan: .plans/106-sidebar-ownership
    /// The same, when subagents live inside their lead's card: an open lead
    /// tucks its first row up under its second line, and the card's last row
    /// carries the card's foot and half the gap to the next card.
    static func ownershipTrailingGap(for nesting: InboxNesting) -> Double {
        if nesting.depth == 0 && nesting.nextDepth > 0 { return -Double(InboxOwnershipChrome.headOverlap) }
        if nesting.depth > 0 && nesting.nextDepth == 0 {
            return Double(InboxOwnershipChrome.footPad + SidebarDensityProposal.production.gapBetweenRows / 2)
        }
        return 0
    }

    init(
        proposal: SidebarDensityProposal, anatomy: SidebarRowAnatomy,
        prefersReducedMotion: @escaping () -> Bool = {
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }
    ) {
        self.proposal = proposal
        self.anatomy = anatomy
        self.prefersReducedMotion = prefersReducedMotion
        self.reducesHoverMotion = prefersReducedMotion
        super.init(frame: NSRect(x: 0, y: 0, width: 280,
                                 height: Self.rowHeight(for: proposal)))
        wantsLayer = true

        addSubview(groupBackground)
        addSubview(card)
        workspaceLabel.isHidden = true
        workspaceLabel.font = .token(.caption)
        workspaceLabel.lineBreakMode = .byTruncatingTail
        workspaceLabel.setAccessibilityIdentifier("ContinuumSidebarWorkspaceLabel")
        // ABOVE the card: a parent's descender crosses its own card's leading
        // inset, and the card paints a fill while hovered, selected or active.
        addSubview(spine)
        ownershipChrome.install(in: self)
        card.addSubview(decorations)
        card.addSubview(workspaceLabel)
        card.addSubview(statusGlyph)
        pinGlyph.symbol = "pin.fill"
        pinGlyph.isHidden = true
        card.addSubview(pinGlyph)

        placementLabel.font = .token(.caption)
        projectIcon.imageScaling = .scaleProportionallyDown
        projectIcon.setAccessibilityElement(false)
        card.addSubview(projectIcon)
        // Status is telemetry, not a heading. Keep the label rung's 11pt size so
        // it fits the fixed 14pt band, but use a regular monospaced face: the
        // changing word/time pair stays quiet and its digits do not breathe.
        stateLabel.font = .monospacedSystemFont(
            ofSize: Typography.style(for: .label).size, weight: .regular)
        titleLabel.font = .token(.title)
        branchLabel.font = .token(.label)
        modelLabel.font = .token(.label)
        stateLabel.alignment = .right
        modelLabel.alignment = .right
        branchLabel.lineBreakMode = .byTruncatingMiddle
        selfReportLabel.font = .token(.label)
        selfReportLabel.isHidden = true
        for label in [placementLabel, stateLabel, titleLabel, branchLabel, modelLabel, selfReportLabel] {
            label.lineBreakMode = label === branchLabel ? .byTruncatingMiddle : .byTruncatingTail
            label.cell?.truncatesLastVisibleLine = true
            card.addSubview(label)
        }
        tailLabel.lineBreakMode = .byTruncatingTail
        tailLabel.cell?.truncatesLastVisibleLine = true
        tailLabel.isHidden = true
        card.addSubview(tailLabel)
        card.addSubview(titleShimmer)
        card.addSubview(pulseDots)

        card.addSubview(leadPlate)
        leadPlate.isHidden = true
        disclosureButton.target = self
        disclosureButton.action = #selector(disclosureClicked)
        disclosureButton.prefersReducedMotion = prefersReducedMotion
        card.addSubview(disclosureButton)
        // ONE action, one label. The "×" this used to carry was title text, not a
        // target — the whole pill settled — and there is no "dismiss the nudge"
        // concept to give a real one: the nudge already withdraws on its own
        // phase timer. The checkmark is the hover Settle's own glyph.
        let metaSize = Typography.style(for: .label).size
        settleNudge.title = "All set?"
        settleNudge.font = .systemFont(ofSize: metaSize, weight: .medium)
        settleNudge.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: metaSize - 2, weight: .semibold))
        settleNudge.image?.isTemplate = true
        settleNudge.imagePosition = .imageLeading
        settleNudge.toolTip = "Settle this agent"
        settleNudge.target = self
        settleNudge.action = #selector(settleNudgeClicked)
        settleNudge.isHidden = true
        settleNudge.setAccessibilityLabel("Settle agent")
        settleNudge.setAccessibilityIdentifier("ContinuumAgentInboxSettleNudge")
        card.addSubview(settleNudge)
        for button in [hoverSnooze, hoverSettle, hoverShare] {
            button.target = self
            button.alphaValue = 0
            button.isHidden = true
            card.addSubview(button)
        }
        hoverSnooze.action = #selector(hoverSnoozeClicked)
        hoverSettle.action = #selector(hoverSettleClicked)
        hoverShare.action = #selector(hoverShareClicked)
        for button in [hoverPopOut, hoverStop] {
            button.target = self
            button.alphaValue = 0
            button.isHidden = true
            card.addSubview(button)
        }
        hoverPopOut.action = #selector(hoverPopOutClicked)
        hoverStop.action = #selector(hoverStopClicked)
        for (button, title, symbol) in [
            (hoverMoveHere, InboxExternalSessionAction.moveHere.title, "arrow.down.right.square"),
            (hoverCopy, InboxExternalSessionAction.copy.title, "plus.square.on.square"),
            (hoverHide, "", "xmark"),
        ] {
            button.title = title
            button.font = .systemFont(ofSize: metaSize, weight: .medium)
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: metaSize - 2, weight: .semibold))
            button.image?.isTemplate = true
            button.imagePosition = .imageLeading
            button.setAccessibilityLabel(title)
            button.target = self
            button.isHidden = true
            card.addSubview(button)
        }
        hoverMoveHere.action = #selector(hoverMoveHereClicked)
        hoverCopy.action = #selector(hoverCopyClicked)
        hoverHide.action = #selector(hoverHideClicked)
        hoverHide.setAccessibilityLabel("Hide")
        hoverHide.toolTip = "Hide from the sidebar"
        for label in [whereDot, whereLabel] {
            label.font = .token(.caption)
            label.lineBreakMode = .byTruncatingTail
            label.isHidden = true
            card.addSubview(label)
        }
        whereIcon.imageScaling = .scaleProportionallyDown
        whereIcon.setAccessibilityElement(false)
        whereIcon.isHidden = true
        card.addSubview(whereIcon)
        // An OVERLAY, never an arranged subview: a pill that joins the row's stack
        // pushes the status label out of the line. That regression has a name in
        // this codebase — holding ⌘ blanked out "Working".
        addSubview(jumpHint)

        setAccessibilityElement(true)
        setAccessibilityRole(.row)
        refreshInkMetrics()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshMetadataBackingScale()
        reconcileCharacterVisibility()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refreshMetadataBackingScale()
    }

    private func refreshMetadataBackingScale() {
        guard let scale = window?.backingScaleFactor else { return }
        guard scale != metadataRasterScale else { return }
        metadataRasterScale = scale
        refreshInkMetrics()
        needsLayout = true
        // The sprite's whole-device-pixel size depends on the display; posed at the
        // list's own clock, as every other re-apply is.
        if characterSize != nil, let now = shown?.now { applyCharacter(now: max(now, Date())) }
    }

    override var isFlipped: Bool { true }

    // MARK: Content

    func setLayoutWidth(_ width: Double) {
        guard layoutColumnWidth != width else { return }
        layoutColumnWidth = width
        needsLayout = true
    }

    // Ticket: .plans/0721-subagents-handoff.md
    /// Tell the row what the rows around it are. See `nesting`.
    func setNesting(_ nesting: InboxNesting) {
        guard nesting != self.nesting else { return }
        self.nesting = nesting
        needsLayout = true
    }

    // Plan: .plans/106-sidebar-ownership
    /// Tell the row where it sits in its lead's card. See `InboxOwnershipSlice`.
    func setOwnership(_ slice: InboxOwnershipSlice) {
        guard slice != ownership else { return }
        ownership = slice
        if proposal.isTwoLine, let shown { applyOwnershipContent(shown.row, now: shown.now) }
        needsLayout = true
    }

    /// Tell a child row how far its parent's disclosure control reaches — see
    /// `disclosureTrailing(for:childCount:)`. 0 for a root or an undrawn parent.
    func setParentDisclosureTrailing(_ trailing: CGFloat) {
        guard trailing != parentDisclosureTrailing else { return }
        parentDisclosureTrailing = trailing
        needsLayout = true
    }

    /// Where a row's fold control ends, in its own card's x: the lane, the
    /// glyph and the count, fixed by the count's digits. ONE function for the
    /// parent's own frame and for the clearance its children keep, so the two
    /// cannot disagree.
    /// Icons off: the room every lead keeps for its fold control.
    static var leadFoldColumn: CGFloat { InboxSwarmFoldControl.width(childCount: 99) }

    static func disclosureTrailing(for disclosure: RowDisclosure, childCount: Int) -> CGFloat {
        guard disclosure != .none else { return 0 }
        if leadPlateOn { return InboxSwarmFoldControl.glyphCentreX + InboxLeadIconPlate.side / 2 }
        return InboxSwarmFoldControl.width(childCount: childCount)
    }

    func apply(_ row: AgentInboxRow, emphasis: RowEmphasis, indent: Double,
               disclosure: RowDisclosure, rollup: ChildRollup?, isSelected: Bool,
               isInteracting: Bool, now: Date) {
        shown = (row, emphasis, indent, disclosure, rollup, isSelected, now)
        self.indent = indent
        card.indicatorReducesMotion = prefersReducedMotion()
        card.indicatorColour = row.identityColor.map(AgentInboxView.identityDotColour(named:))
        card.isSelected = isSelected

        // Measure metadata only when its content changes, outside layout.
        let workspaceName = row.workspaceName ?? "Workspace"
        if workspaceLabel.stringValue != workspaceName {
            workspaceLabel.stringValue = workspaceName
            workspaceLabel.toolTip = "Workspace: \(workspaceName)"
            workspaceLabelNaturalWidth = Self.width(of: workspaceLabel)
        }
        let fullPlacement = row.directoryName ?? row.projectName ?? ""
        // .plans/113: under its own project heading the chip only repeats it.
        let repeatsHeading = placementRepeatsHeading && !fullPlacement.isEmpty
            && fullPlacement == InboxSort.projectGroupName(for: row)
        placementSpokenOnly = repeatsHeading ? fullPlacement : nil
        let placement = repeatsHeading ? "" : fullPlacement
        placementLabel.stringValue = placement
        whereLabel.stringValue = row.whereMarker?.text ?? ""
        whereIcon.image = row.whereMarker.flatMap {
            Self.metadataSymbol($0.symbol, pointSize: Typography.style(for: .caption).size - 1)
        }
        for view in [whereDot, whereIcon, whereLabel] as [NSView] { view.isHidden = row.whereMarker == nil }
        projectIcon.image = !placement.isEmpty
            ? Self.metadataSymbol("folder") : nil
        titleLabel.stringValue = row.displayTitle
        let rollupSummary: String?
        if disclosure == .collapsed {
            rollupSummary = rollup?.summary
        } else {
            rollupSummary = rollup?.cappedAttentionSummary
        }
        // A folded parent has to speak for the rows it hides. The compact card has
        // no fourth metadata band, so that transient structural fact takes the
        // branch lane while folded; the exact branch remains in the hover card.
        branchLabel.stringValue = rollupSummary ?? row.branch ?? ""

        // The state word and its time context share one quiet telemetry lane.
        // Running rows show execution duration; a successful completion keeps
        // saying `Done` until it is read, then becomes a neutral relative finish
        // time. Those are different clocks and never reuse one another's stamp.
        updateStateLabel(for: row, now: now)

        // Mark or name, never a cipher.
        let model = row.model ?? ""
        decorations.mark = model.isEmpty ? nil : BrandMark96.mark(forModel: model)
        let showsName = anatomy.showsModelText || (decorations.mark == nil && !model.isEmpty)
        modelLabel.stringValue = showsName ? BrandMark96.fallbackName(forModel: model) : ""
        modelLabel.isHidden = modelLabel.stringValue.isEmpty
        // The exact model id stays reachable when the row does not print it — §4.3
        // requires that of every step of the sacrifice ladder.
        modelLabel.toolTip = model.isEmpty ? nil : model
        // The mark's tooltip covers the MARK, not the whole decoration layer —
        // that layer spans the card, so its tooltip popped over the title.
        markToolTip = model.isEmpty ? nil : model as NSString

        statusGlyph.symbol = Self.attentionSymbol(row, now: now)
        statusGlyph.alignment =
            anatomy.iconPlacement == .leading ? .leadingEdge : .centred
        // Nothing on a resting row moves. An earlier design pulsed the mark on a
        // finished row nobody had read; that motion is gone, because the thing it
        // was worried about is not an unread row (which is already coloured and
        // marked) but a row you read and then left lying there forever. That one is
        // the settle nudge's job, and it is a different row entirely.
        statusGlyph.setPulsing(false)
        applyThrobber(isWorking: Self.showsWorkingGlyph(row, rollup: rollup))
        // A folded parent's rollup keeps the lane; otherwise what the agent said
        // about this turn takes it from the branch.
        let line = rollupSummary == nil ? row.selfReportLine : nil
        selfReportLine = line
        selfReportLabel.isHidden = line == nil
        branchLabel.isHidden = line != nil
        decorations.detailSymbol = line.map(Self.selfReportSymbol) ?? Decorations.branchSymbol
        decorations.drawsBranchGlyph = line != nil
            || (rollupSummary == nil && !branchLabel.stringValue.isEmpty)
        refreshContentInk()

        disclosureButton.show(
            disclosure, childCount: rollup?.children ?? 0, workingChildren: rollup?.working ?? 0,
            seed: row.id, leadColour: row.identityColor.map(AgentInboxView.identityDotColour(named:)))
        if proposal.isTwoLine { applyOwnershipContent(row, now: now) }

        applyCharacter(now: now)
        applyColours()
        applyAccessibility()
        needsLayout = true
        decorations.needsDisplay = true
    }

    // MARK: Character (plan 110)

    /// Show this row's character for its state now. Cheap to repeat: the sprite
    /// installs an animation only when the plan changes. Never lays out, except
    /// when the slot appears or goes away.
    func applyCharacter(now: Date) {
        let controller = AgentCharacterController.shared
        let sprite = decorations.characterLayer
        guard let row = shown?.row,
              let atlas = controller.atlas(for: row.id, appearance: AgentCharacterController.appearance(of: self),
                                           name: row.characterName) else {
            releaseLeadPlate()
            if characterSize != nil {
                characterSize = nil
                sprite.clear()
                needsLayout = true
            }
            return
        }
        let snapshot = AgentCharacterSnapshot(
            state: Self.showsWorkingGlyph(row, rollup: shown?.rollup) ? .working : row.state,
            attention: row.attention, activity: row.characterActivity ?? .init(),
            title: row.title, allowsMotion: !prefersReducedMotion())
        let plan = controller.plan(for: snapshot, now: now)
        let plateOn = Self.leadPlateOn && !isSubagentRow
        if plateOn {
            // The plate's own working ring says working; the clock word says
            // the outcome. No gyro or status glyph beside it.
            applyThrobber(isWorking: false)
            statusGlyph.symbol = nil
            statusGlyph.isHidden = true
            sprite.clear()
            if !showsLeadPlate { showsLeadPlate = true; needsLayout = true }
            disclosureButton.alphaValue = 0
            let tint = row.identityColor.map(AgentInboxView.identityDotColour(named:))
            leadPlate.show(plan: plan, atlas: atlas, phase: controller.phase(for: row.id), now: now, tint: tint,
                           working: snapshot.state == .working, workingPhase: InboxOwnershipClock.phase(for: row.id),
                           reduceMotion: { [weak self] in self?.prefersReducedMotion() ?? false })
            leadPlate.setCount(shown?.disclosure == RowDisclosure.none ? 0 : (shown?.rollup?.children ?? 0))
            disclosureButton.onPointerChange = { [weak self] inside in
                self?.leadPlate.setHovered(inside, variant: InboxLeadIconVariant.current)
            }
            leadPlate.setExpanded(shown?.disclosure == .expanded, parent: row.id, variant: InboxLeadIconVariant.current,
                                  animated: !prefersReducedMotion())
            if characterSize != nil { characterSize = nil; needsLayout = true }
            return
        }
        releaseLeadPlate()
        sprite.show(plan, sprite: atlas,
                    phase: controller.phase(for: row.id), now: now)
        // Plan 110 › size: a lead's character takes the size setting, at a whole
        // number of device pixels per art pixel. A subagent's one-line 20 pt row
        // inside its lead's card keeps the small one, as transcript chips do.
        var size = controller.spriteSize(of: atlas, backingScale: metadataRasterScale,
                                         size: isSubagentRow ? .small : nil)
        if haloHelperIcon, size.height > 0 {
            let k = min(Self.haloHelperIconHeight / size.height, Self.haloHelperColumn / max(size.width, 1))
            size = NSSize(width: (size.width * k).rounded(), height: (size.height * k).rounded())
        }
        if characterSize != size {
            characterSize = size
            needsLayout = true
        }
        reconcileCharacterVisibility()
        applyHaloHelperMotion()
    }

    /// Halo: every helper row shows its character in its depth's leading
    /// column, working or resting, folding helpers of its own or not. A helper
    /// that folds subagents makes the character its fold control (as the lead's
    /// plate is), so the row never draws a fold glyph beside a character.
    private var haloHelperIcon: Bool { Self.leadPlateOn && isSubagentRow }
    private static let haloHelperIconHeight: CGFloat = 14
    /// Fixed leading column for a helper's icon, so every helper title starts at one x.
    private static let haloHelperColumn: CGFloat = 24

    /// Working = a soft bob and breath on the icon itself (no dots); failed = muted.
    /// Static under Reduce Motion, and still while the cell is paused or hidden.
    private func applyHaloHelperMotion() {
        let layer = decorations.characterLayer
        let key = "haloWorking"
        let state = shown?.row.state
        let on = haloHelperIcon && characterSize != nil
        layer.opacity = on && state == .failed ? 0.5 : 1
        let visible = window.map { AgentCharacterController.shared.windowIsVisible($0) } ?? false
        let moving = on && state == .working && !prefersReducedMotion() && visible && !isHiddenOrHasHiddenAncestor
        guard moving else { layer.removeAnimation(forKey: key); return }
        guard layer.animation(forKey: key) == nil else { return }
        let bob = CABasicAnimation(keyPath: "transform.translation.y")
        bob.fromValue = -1; bob.toValue = 1
        let breath = CABasicAnimation(keyPath: "opacity")
        breath.fromValue = 1; breath.toValue = 0.7
        let group = CAAnimationGroup()
        group.animations = [bob, breath]
        group.duration = 0.9
        group.autoreverses = true
        group.repeatCount = .infinity
        group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(group, forKey: key)
    }

    private func releaseLeadPlate() {
        guard showsLeadPlate || !leadPlate.isHidden || disclosureButton.alphaValue != 1 else { return }
        showsLeadPlate = false
        disclosureButton.onPointerChange = nil
        leadPlate.hide()
        disclosureButton.alphaValue = 1
        needsLayout = true
    }

    /// Hold the character still while nobody can see it: out of a window, under a
    /// hidden ancestor, or in an occluded window.
    func reconcileCharacterVisibility() {
        let visible = window.map { AgentCharacterController.shared.windowIsVisible($0) } ?? false
        decorations.characterLayer.setPaused(!visible || isHiddenOrHasHiddenAncestor)
        leadPlate.setPaused(!visible || isHiddenOrHasHiddenAncestor)
        applyHaloHelperMotion()
    }

    override func viewDidHide() {
        super.viewDidHide()
        reconcileCharacterVisibility()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        reconcileCharacterVisibility()
    }

    var characterLayerForQA: CharacterSpriteLayer { decorations.characterLayer }
    var characterRectForQA: NSRect? {
        decorations.characterLayer.isHidden || characterSize == nil
            ? nil : decorations.convert(decorations.characterLayer.frame, to: self)
    }
    var providerMarkRectForQA: NSRect? { decorations.markSlot.map { decorations.convert($0, to: self) } }
    /// What the character must never cover, in this cell's coordinates.
    var characterNeighboursForQA: [(name: String, frame: NSRect)] {
        var out: [(String, NSRect)] = []
        for (name, view) in [("title", titleLabel), ("branch", branchLabel), ("state", stateLabel),
                             ("model", modelLabel), ("placement", placementLabel), ("settle nudge", settleNudge),
                             ("move here", hoverMoveHere), ("copy", hoverCopy)] as [(String, NSView)]
        where !view.isHidden && view.frame.width > 0 {
            // Text frames are clipped to the text's own width: a label's frame is
            // the room it was given, not the ink it drew.
            var frame = view.convert(view.bounds, to: self)
            if let field = view as? NSTextField {
                frame.size.width = min(frame.width, ceil(field.attributedStringValue.size().width) + 4)
            }
            out.append((name, frame))
        }
        if let slot = decorations.branchSlot { out.append(("branch glyph", decorations.convert(slot, to: self))) }
        return out
    }
    var hoverActionsShownForQA: Bool { hoverActionsShown }
    var rowForQA: AgentInboxRow? { shown?.row }

    /// How long a finished row you have ALREADY READ sits before it asks to be put
    /// away. The close nudge's threshold, not a status change. Five minutes (Dylan,
    /// 2026-10-05): long enough to send a follow-up after reading it, short enough
    /// that the canvas is tidied the same hour.
    ///
    /// The row this protects against is not the unread one — that one is already
    /// coloured, marked, and sorted where you will see it. It is the one you read
    /// two hours ago, said "yep", and never closed. Forty of those and the list is
    /// a graveyard you have to read past to find live work.
    static let settleNudgeDelay: TimeInterval = 5 * 60

    /// Work that finished and nobody has looked at it.
    ///
    /// Both halves come off the existing model — nothing new is invented and nothing
    /// new is stored. `InboxState.ready` is a row with no live turn, and
    /// `InboxAttention.unread` is queue-94's own "you have not seen this", whose
    /// doc comment already says the thing this design needs: *"Unread is a MARK,
    /// not a word."*
    ///
    /// The whole lifecycle of a finished row is three steps and no vocabulary to
    /// learn: it says `Done` in mint with a check, you look at it and it goes
    /// quiet except for its neutral finish age, and if you leave it for long enough
    /// it asks to be closed.
    /// Earlier drafts spent two words (`Landed`, `Waiting`) and a pulsing mark on
    /// the first step alone, which was effort spent on the row that needed it
    /// least.
    static func isUnseen(_ row: AgentInboxRow) -> Bool {
        guard row.state == .ready, !row.isUnconfirmed else { return false }
        if let terminal = row.terminalEvent {
            return terminal.outcome == .succeeded && row.terminalIsUnread
        }
        return row.attention == .unread
    }

    /// A finished row you have read and left sitting. What the settle nudge asks
    /// about — see `settleNudgeDelay`.
    static func isSettleCandidate(_ row: AgentInboxRow, now: Date) -> Bool {
        guard row.state == .ready, !row.terminalIsUnread, !isUnseen(row), !row.isUnconfirmed,
              case .active = row.lifecycle, let since = row.lastActiveAt
        else { return false }
        // A finished TURN, not merely an idle record: an agent that was made and never
        // prompted has nothing to be done with, and its creation time read as "left
        // sitting" (a fresh ⌘K agent showed Close the moment it appeared).
        guard row.terminalEvent?.outcome == .succeeded else { return false }
        return now.timeIntervalSince(since) >= settleNudgeDelay
    }

    /// The word this row's state gets, or nil for a state that says nothing.
    ///
    /// `InboxState.label` is the shipped vocabulary, reused verbatim. What 96 adds is
    /// the resting case: queue-94 leaves `.ready` unlabelled, which is why P0.1 found
    /// three of five terminal outcomes rendering NO state at all. A finished agent
    /// should say it finished, and one nobody has looked at should say more than that.
    static func stateWord(_ row: AgentInboxRow, now: Date) -> String? {
        if let label = row.state.label { return label }
        guard !row.isUnconfirmed else { return nil }
        // `.ready` says `Done` until you look at it, and then drops the status word.
        //
        // Looking IS the acknowledgement, and the reward for it is a row that stops
        // talking — a settled row keeps its age, because "when did this land" is a
        // fair question, but it has no status left to report. What eventually gets
        // it off the list is the nudge to settle, not another word here.
        guard let terminal = row.terminalEvent else {
            return isUnseen(row) ? "Done" : nil
        }
        switch terminal.outcome {
        case .succeeded:
            return row.terminalIsUnread ? "Done" : nil
        case .failed, .runtimeError:
            return "Failed"
        case .interrupted:
            return "Interrupted"
        case .cancelled:
            return "Cancelled"
        }
    }

    /// The number beside a live word is current execution duration, never age since
    /// completion.
    static func stateAge(_ row: AgentInboxRow, now: Date) -> TimeInterval? {
        guard row.state == .working else { return nil }
        if let since = row.elapsedStartedAt {
            return max(0, now.timeIntervalSince(since))
        }
        return row.elapsed
    }

    /// A seen successful completion has no status left to announce, but still
    /// answers the useful question "when did this finish?". The durable terminal
    /// stamp is authoritative; new/idle rows without one must not acquire a
    /// fictional completion age merely because they are `.ready`.
    static func seenCompletionDate(_ row: AgentInboxRow) -> Date? {
        guard row.state == .ready, case .active = row.lifecycle,
              !row.isUnconfirmed, !row.terminalIsUnread,
              let terminal = row.terminalEvent, terminal.outcome == .succeeded
        else { return nil }
        return terminal.endedAt
    }

    static func relativeCompletionText(_ row: AgentInboxRow, now: Date) -> String? {
        guard let endedAt = seenCompletionDate(row) else { return nil }
        let age = max(0, now.timeIntervalSince(endedAt))
        if age < 60 { return "now" }
        let minutes = Int(age / 60)
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        return "\(hours / 24)d ago"
    }

    @discardableResult
    private func updateStateLabel(for row: AgentInboxRow, now: Date) -> Bool {
        let text: String
        let hidden: Bool
        if proposal.isTwoLine {
            let sub = row.depth > 0 || row.parentId != nil
            if let cause = SidebarRecovery.cause(for: row),
               !sub || (ledger == nil && cause == .usageLimit) {
                // Both layouts call known usage a pause. Ledger helpers keep
                // their compact icon/age column; Quiet keeps its status word.
                text = cause == .taskError && (renderedTally?.count(.failed) ?? 0) > 0
                    ? (Self.ledgerClock(row, now: now) ?? "")
                    : (sub && cause != .usageLimit ? cause.label(harness: row.harness) : cause.shortLabel)
            } else {
                text = (ledger != nil && sub ? Self.ledgerClock(row, now: now)
                        : Self.ownershipClock(row, isSubagent: sub, now: now)) ?? ""
            }
            hidden = text.isEmpty || reportPillText != nil
        } else {
            let word = Self.stateWord(row, now: now)
            let elapsed = AgentInboxCellView.elapsedText(Self.stateAge(row, now: now))
            let completion = word == nil && elapsed == nil
                ? Self.relativeCompletionText(row, now: now) : nil
            text = [word, elapsed, completion].compactMap { $0 }.joined(separator: " · ")
            hidden = text.isEmpty
        }
        let changed = stateLabel.stringValue != text || stateLabel.isHidden != hidden
        if stateLabel.stringValue != text { stateLabel.stringValue = text }
        if stateLabel.isHidden != hidden { stateLabel.isHidden = hidden }
        return changed
    }

    /// Called by the inbox's one shared clock. This changes and locally reflows
    /// only the status band; it does not rebuild the row or invalidate transcript/
    /// canvas layout. Only a running or seen-completed row participates.
    func updateElapsedClock(now: Date) {
        guard let row = shown?.row,
              row.state == .working || Self.seenCompletionDate(row) != nil
                || (proposal.isTwoLine && row.terminalEvent != nil) else { return }
        if updateStateLabel(for: row, now: now) {
            needsLayout = true
            applyAccessibility()
        }
        // Slowing at 40 s and dozing at 180 s are time alone; this tick is already
        // running for a working row, so no timer of the character's own.
        if row.state == .working { applyCharacter(now: now) }
    }

    /// Three glyphs, and most rows get none.
    ///
    /// The icon does not name the state — the word beside it does. It answers one
    /// question: is anything here that concerns me? Running, wants-you, broke, and
    /// (rule 2) finished-but-unseen. Everything else draws nothing, and the hole is
    /// information.
    ///
    /// Approval and input deliberately share the hand. That is NOT the P0.1 defect
    /// of the two sharing a word — the icon says "you are needed" and the word still
    /// says which kind.
    ///
    /// A finished row takes `checkmark.circle.fill` — it states the outcome, and it
    /// is square, which matters more than it sounds: the column scales each symbol
    /// by its LARGEST dimension, so a wide symbol lands visually smaller than its
    /// neighbours. Every glyph in this column is square for that reason.
    static func attentionSymbol(_ row: AgentInboxRow, now: Date) -> String? {
        if isUnseen(row) { return "checkmark.circle.fill" }
        switch row.state {
        // The throbber, not a symbol. 91d3128f swapped it for a static
        // `circle.dashed` because the gyro restarted on every reload and hover;
        // that restart was a timeline defect, since fixed, so the row shows the
        // same moving gyro as the agent's own tile.
        case .working: return nil
        case .approval, .input: return "questionmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .ready:
            guard row.terminalIsUnread, let outcome = row.terminalEvent?.outcome else { return nil }
            switch outcome {
            case .succeeded: return "checkmark.circle.fill"
            case .failed, .runtimeError: return "exclamationmark.triangle.fill"
            case .interrupted: return "stop.circle.fill"
            case .cancelled: return "xmark.circle.fill"
            }
        }
    }

    // Plan: .plans/113-sidebar-sort
    /// Whether the row shows the working gyro (and a working character): the
    /// agent's own turn, or, on a lead, any helper under it working, folded or
    /// not. That is the rollup the lead card's sweep reads
    /// (`AgentInboxView.ownershipSlices`), so the outline and the glyph come and
    /// go together.
    static func showsWorkingGlyph(_ row: AgentInboxRow, rollup: ChildRollup?) -> Bool {
        row.state == .working || (row.depth == 0 && (rollup?.working ?? 0) > 0)
    }

    /// Install, re-key or remove the row's throbber. Re-keying a recycled cell
    /// onto another agent re-anchors it to THAT agent's phase; re-applying the
    /// same agent changes nothing, so a reload never restarts it.
    private func applyThrobber(isWorking: Bool) {
        guard isWorking, let id = shown?.row.id else {
            throbber?.stopAnimating()
            throbber?.removeFromSuperview()
            throbber = nil
            return
        }
        if throbber == nil {
            let indicator = DualPlaneGyroTiltedThinkingIndicatorView(
                reducedMotion: prefersReducedMotion())
            indicator.translatesAutoresizingMaskIntoConstraints = true
            card.addSubview(indicator)
            throbber = indicator
        }
        throbber?.setPhaseOffset(DualPlaneGyroTiltedThinkingIndicatorView.phaseOffset(for: id))
        throbber?.setReducedMotion(prefersReducedMotion())
        throbber?.startAnimating()
    }

    private func applyColours() {
        guard let shown else { return }
        let row = shown.row
        placementLabel.textColor = workspaceTreatmentForQA == .projectText
            ? workspaceMarkColour.map(workspaceTextInk) ?? TextToken.textSecondary.color.nsColor(in: self)
            : TextToken.textSecondary.color.nsColor(in: self)
        if let colour = workspaceMarkColour { workspaceLabel.textColor = workspaceTextInk(colour) }
        projectIcon.contentTintColor = TextToken.textSecondary.color.nsColor(in: self)
        whereDot.textColor = TextToken.textSecondary.color.nsColor(in: self)
        whereLabel.textColor = TextToken.textSecondary.color.nsColor(in: self)
        whereIcon.contentTintColor = TextToken.textSecondary.color.nsColor(in: self)
        hoverMoveHere.applyTokens()
        hoverCopy.applyTokens()
        hoverHide.applyTokens()
        titleLabel.textColor = TextToken.textPrimary.color.nsColor(in: self)
        branchLabel.textColor = TextToken.textSecondary.color.nsColor(in: self)
        applySelfReportText()
        modelLabel.textColor = TextToken.textSecondary.color.nsColor(in: self)
        let accent = Self.accentColour(row, now: shown.now, in: self)
        stateLabel.textColor = accent
        if proposal.isTwoLine { applyOwnershipColours(row) }
        decorations.accent = accent
        statusGlyph.colour = accent
        if ledger != nil, row.depth == 0, row.parentId == nil, let cause = SidebarRecovery.cause(for: row),
           !cause.isBlocking || cause == .usageLimit, cause != .taskError, cause != .providerBusy {
            // A pause or an interruption is not a failure: quiet ink.
            stateLabel.textColor = TextToken.textSecondary.color.nsColor(in: self)
        }
        if SidebarRecovery.cause(for: row) == .usageLimit {
            stateLabel.textColor = TextToken.textSecondary.color.nsColor(in: self)
            statusGlyph.colour = TextToken.textSecondary.color.nsColor(in: self)
        }
        if ledger != nil, row.depth > 0 || row.parentId != nil {
            statusGlyph.colour = StatusChipPresenter.helperGlyphColour(for: SidebarRecovery.state(for: row))
                .nsColor(in: self)
            stateLabel.textColor = TextToken.textSecondary.color.nsColor(in: self)
        }
        decorations.muted = TextToken.textSecondary.color.nsColor(in: self)
        pinGlyph.colour = TextToken.textSecondary.color.nsColor(in: self)
        // Provider marks are silhouettes, not metadata text. Full-strength
        // Opaque black in Aqua and white in Dark Aqua gives the tiny 14pt artwork
        // maximum contrast without recolouring the vendor shape by status or row
        // recession.
        decorations.markColour = BrandMark96.foreground(in: self)
        settleNudge.applyTokens()
        for button in [hoverSnooze, hoverSettle] {
            button.applyTokens()
        }

        // Recession is the row's words, never its accent: `accentOpacity` paints the
        // state at full strength however far the row recedes, which is queue-94's
        // rule and not one to re-litigate here.
        let alpha = CGFloat(shown.emphasis.textOpacity) * contentDim
        for label in [placementLabel, titleLabel, branchLabel, modelLabel, selfReportLabel] {
            label.alphaValue = alpha
        }
        stateLabel.alphaValue = CGFloat(shown.emphasis.accentOpacity) * contentDim
        decorations.alphaValue = CGFloat(shown.emphasis.accentOpacity) * contentDim
    }

    // Plan: .plans/102-managed-agent-mode (P2b)
    static func selfReportSymbol(_ line: InboxSelfReportLine) -> String {
        switch line {
        case .needsYou: return "questionmark.circle.fill"
        case .now: return "text.bubble"
        case .checks: return "checklist"
        }
    }

    /// The words of the self-report line, in this appearance's tokens: the ask in
    /// the asking amber, the declared `now` and a report's results (passed or
    /// unconfirmed) in the row's secondary ink.
    static func selfReportText(_ line: InboxSelfReportLine, in view: NSView) -> NSAttributedString {
        let secondary = TextToken.textSecondary.color.nsColor(in: view)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        func run(_ text: String, _ colour: NSColor, _ font: NSFont = .token(.label)) -> NSAttributedString {
            NSAttributedString(string: text, attributes: [
                .font: font, .foregroundColor: colour, .paragraphStyle: paragraph,
            ])
        }
        switch line {
        case .needsYou(let ask):
            return run("Needs you: \(ask)", AccentToken.accentApproval.color.nsColor(in: view),
                       .systemFont(ofSize: Typography.style(for: .label).size, weight: .semibold))
        case .now(let now):
            return run(now, secondary)
        case let .checks(failed, total):
            let text = NSMutableAttributedString(attributedString: run("Done · ", secondary))
            let noun = total == 1 ? "check" : "checks"
            if failed > 0 {
                // A report check that did not pass is not the agent failing: a
                // succeeded agent's unconfirmed checks stay in quiet ink.
                text.append(run("\(failed) of \(total) \(noun) unconfirmed", secondary))
            } else {
                text.append(run(total == 1 ? "1 check passed" : "all \(total) checks passed", secondary))
            }
            return text
        }
    }

    private func applySelfReportText() {
        guard let line = selfReportLine else {
            selfReportLabel.stringValue = ""
            decorations.detailColour = nil
            return
        }
        selfReportLabel.attributedStringValue = Self.selfReportText(line, in: self)
        if case .needsYou = line {
            decorations.detailColour = AccentToken.accentApproval.color.nsColor(in: self)
        } else {
            decorations.detailColour = nil
        }
    }

    /// The self-report line as drawn: nil when the label is hidden.
    var selfReportTextForQA: NSAttributedString? {
        // Plan 106: the ownership card says it after the project, past a dot.
        if proposal.isTwoLine {
            guard !tailLabel.isHidden else { return nil }
            let text = tailLabel.attributedStringValue
            let lead = (text.string as NSString).range(of: "  ·  ")
            return lead.location == 0 ? text.attributedSubstring(from: NSRange(
                location: lead.length, length: text.length - lead.length)) : text
        }
        return selfReportLabel.isHidden ? nil : selfReportLabel.attributedStringValue
    }
    var selfReportFrameForQA: NSRect? {
        if proposal.isTwoLine { return tailLabel.isHidden ? nil : tailLabel.convert(tailLabel.bounds, to: self) }
        return selfReportLabel.isHidden ? nil : selfReportLabel.convert(selfReportLabel.bounds, to: self)
    }

    /// What a revealed hidden row multiplies its words by (.plans/87).
    private var contentDim: CGFloat { isRevealedHidden ? Self.revealedHiddenAlpha : 1 }

    /// One colour per meaning — with the two kinds of *asking* sharing one.
    ///
    /// Ruled 2026-08-14, after a first attempt collapsed the palette too far. The
    /// defect was never "too many colours", it was **two colours for one meaning**:
    /// the capability render showed `Needs attention` in amber directly above
    /// `Needs attention` in violet, same words and same glyph. Approval and input
    /// are one thing to a reader — a decision is wanted — so they take one colour.
    /// Everything else stays distinguishable, because a list where failure and
    /// success look alike is worse than one with five hues in it.
    ///
    /// | state | colour | why |
    /// |---|---|---|
    /// | working | blue, plus the moving glyph | in flight, wants nothing |
    /// | approval, input | amber | a decision is wanted — ONE colour for both |
    /// | failed | red | it broke |
    /// | unseen | mint | finished, and nobody has looked |
    /// | done, and you saw it | **no colour** | it went well, it is closed, it is over |
    ///
    /// Ruled 2026-08-14, round 8. Two changes, and the second is what makes the
    /// first legal.
    ///
    /// The rose that carried "unseen" was 21° of hue from the failure red, so a
    /// finished row and a broken one read as the same kind of event at a glance.
    /// Mint replaces it: `Unseen` is a *finished* state, nobody is blocked, and the
    /// green family says exactly that — the family resemblance to a row you already
    /// read is the point, since the only difference between them is whether you
    /// looked.
    ///
    /// Which is why **`.ready` returns nil**. Mint sits 25° from the old
    /// `accentDone` green — the same near-miss, one hue over. Retiring green from
    /// the row costs nothing (a settled row is the one row asking for nothing) and
    /// buys mint a 48° gap to its nearest neighbour, the widest in the palette.
    /// Colour on a row now means one thing and one thing only: this wants you.
    ///
    /// A done row is not left to rot, either — see the nudge pill, which is how it
    /// eventually asks to be put away.
    static func accentToken(_ row: AgentInboxRow, now: Date) -> AccentToken? {
        if isUnseen(row) { return .accentReview }
        switch row.state {
        case .working: return .accentWorking
        // ONE colour for the two kinds of asking. This deliberately drops
        // `accentInput`'s violet on a ROW; the status chip keeps it, because a chip
        // is read one at a time and a list is read as a column.
        case .approval, .input: return .accentApproval
        case .failed: return .accentFailed
        // Seen, finished, closed. `accentColour` routes nil to `textSecondary`.
        case .ready:
            guard row.terminalIsUnread, let outcome = row.terminalEvent?.outcome else { return nil }
            switch outcome {
            case .succeeded: return .accentReview
            case .failed, .runtimeError: return .accentFailed
            case .interrupted, .cancelled: return nil
            }
        }
    }

    static func accentColour(_ row: AgentInboxRow, now: Date, in view: NSView) -> NSColor {
        // An unconfirmed row is one whose state we are not sure of, and colour is a
        // claim. Grey until it is known.
        guard !row.isUnconfirmed, let token = accentToken(row, now: now) else {
            return TextToken.textSecondary.color.nsColor(in: view)
        }
        return token.color.nsColor(in: view)
    }

    private func applyAccessibility() {
        guard let shown else { return }
        // Everything the row paints, plus the model it deliberately does not print.
        let parts = [
            titleLabel.stringValue,
            stateLabel.isHidden ? nil : stateLabel.stringValue,
            placementLabel.stringValue.isEmpty ? placementSpokenOnly : placementLabel.stringValue,
            selfReportLabel.isHidden ? nil : selfReportLabel.stringValue,
            proposal.isTwoLine ? selfReportTextForQA?.string : nil,
            branchLabel.stringValue.isEmpty ? nil : "branch \(branchLabel.stringValue)",
            shown.row.model.map { "model \($0)" },
        ].compactMap { $0 }.filter { !$0.isEmpty }
        setAccessibilityLabel(parts.joined(separator: ", "))
    }

    // MARK: Ownership content (plan 106)

    /// What a row in the ownership layout is asking the user, in a few words, or
    /// nil. The asking row's own words when it declared them; otherwise its kind.
    nonisolated static func ask(_ row: AgentInboxRow) -> String? {
        if case .needsYou(let ask)? = row.selfReportLine { return ask }
        switch row.state {
        case .approval: return "approve a request"
        case .input: return "answer a question"
        case .working, .ready, .failed: return nil
        }
    }

    /// The right of line 1 on a lead, or the clock slot on a subagent row. A
    /// running agent shows how long it has run (its glyph says it is running);
    /// a finished subagent how long ago it finished; a subagent that asked reads
    /// "waiting", because the ask itself is raised on its lead.
    static func ownershipClock(_ row: AgentInboxRow, isSubagent: Bool, now: Date) -> String? {
        // A subagent that asks waits, even with its turn still open (a helper the
        // watchdog flagged); its lead carries the words.
        if isSubagent, ask(row) != nil { return "waiting" }
        if row.state == .working {
            return AgentInboxCellView.elapsedText(stateAge(row, now: now))
        }
        if ask(row) != nil { return nil }
        if let terminal = row.terminalEvent {
            switch terminal.outcome {
            case .failed, .runtimeError: return "Failed"
            case .interrupted: return "Interrupted"
            case .cancelled: return "Cancelled"
            case .succeeded:
                if !isSubagent, row.terminalIsUnread { return "Done" }
                let age = max(0, now.timeIntervalSince(terminal.endedAt))
                if age < 60 { return "now" }
                let minutes = Int(age / 60)
                if minutes < 60 { return "\(minutes)m ago" }
                let hours = minutes / 60
                return hours < 24 ? "\(hours)h ago" : "\(hours / 24)d ago"
            }
        }
        if row.state == .failed { return "Failed" }
        return relativeCompletionText(row, now: now)
    }

    /// Everything the ownership layout derives from the row and its slice:
    /// fonts, the clock, the tail, the shimmer and the dots.
    /// Hidden metadata and actions do not need to join every window transition
    /// of a recycled row. Their existing controls return as soon as they show.
    private func reconcileOptionalChrome() {
        guard proposal.isTwoLine else { return }
        let optional: [NSView] = [workspaceLabel, placementLabel, projectIcon,
            branchLabel, modelLabel, selfReportLabel, whereDot, whereLabel, whereIcon,
            settleNudge, hoverSnooze, hoverSettle, hoverShare, hoverMoveHere, hoverCopy,
            hoverHide, hoverPopOut, hoverStop, disclosureButton, tailLabel, titleShimmer, statusGlyph]
        for view in optional {
            if view.isHidden {
                if view.superview != nil { view.removeFromSuperview() }
            } else if view.superview == nil {
                card.addSubview(view)
            }
        }
    }

    private func applyOwnershipContent(_ row: AgentInboxRow, now: Date) {
        defer { reconcileOptionalChrome() }
        let sub = row.depth > 0 || row.parentId != nil
        titleLabel.font = sub ? Self.subagentTitleFont : .token(.title)
        placementLabel.font = .token(.label)
        // A report with checks that did not pass is a small neutral pill in the
        // clock's place. Only the agent's own outcome is ever red.
        // A helper that failed says so, in the pill's place and in red, whatever
        // its unconfirmed checks: the lead's "N need you" is made of these rows.
        if sub, row.state == .failed || row.selfReport?.reportedFailure == true {
            reportPillText = "Failed"
        } else if sub, case let .checks(failed, _)? = row.selfReportLine, failed > 0 {
            reportPillText = "\(failed) unconfirmed"
        } else {
            reportPillText = nil
        }
        updateStateLabel(for: row, now: now)
        // Colour is for attention only: no check, no hand. Failure keeps its mark.
        let symbol = Self.attentionSymbol(row, now: now)
        statusGlyph.symbol = symbol == "exclamationmark.triangle.fill" && !sub ? symbol : nil
        if ledger != nil, sub { statusGlyph.symbol = Self.ledgerSymbol(row) }
        if !sub, SidebarRecovery.cause(for: row) == .usageLimit { statusGlyph.symbol = "pause.circle" }
        // A lead's Halo plate is its one status signal (see `applyCharacter`).
        if !sub, Self.leadPlateOn { statusGlyph.symbol = nil }
        // VoiceOver hears the same reconciled numbers the chip draws.
        setAccessibilityHelp((sidebarTally ?? ledger?.tally).map(\.accessibilityLabel))
        // A subagent works under three dots, never the gyro.
        if sub { applyThrobber(isWorking: false) }
        // The self-report line and the rollup words are folded into the tail.
        selfReportLine = nil
        selfReportLabel.isHidden = true
        tailLabel.attributedStringValue = ownershipTail(row) ?? NSAttributedString()
        tailLabel.isHidden = tailLabel.stringValue.isEmpty
        branchLabel.stringValue = sub ? "" : (row.branch ?? "")
        branchLabel.isHidden = sub || !tailLabel.isHidden
        decorations.detailSymbol = Decorations.branchSymbol
        decorations.detailColour = nil
        decorations.drawsBranchGlyph = !branchLabel.isHidden && !branchLabel.stringValue.isEmpty
        placementLabel.isHidden = sub
        projectIcon.isHidden = sub
        refreshContentInk()
        applyOwnershipMotion()
    }

    /// The words after the project on a lead's line 2, or after a subagent's
    /// title. nil leaves a lead its branch.
    private func ownershipTail(_ row: AgentInboxRow) -> NSAttributedString? {
        let secondary = TextToken.textSecondary.color.nsColor(in: self)
        let font: NSFont = (row.depth > 0 || row.parentId != nil) ? Self.subagentTitleFont : .token(.label)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        func run(_ text: String, _ colour: NSColor, _ font: NSFont = font) -> NSAttributedString {
            NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: colour, .paragraphStyle: paragraph])
        }
        let text = NSMutableAttributedString(attributedString: run("  ·  ", secondary.withAlphaComponent(0.6)))
        if row.depth > 0 {
            guard case .now(let says)? = row.selfReportLine else { return nil }
            text.append(run(says, secondary))
            return text
        }
        let separator = run("  ·  ", secondary.withAlphaComponent(0.6))
        let failedInk = AccentToken.accentFailed.color.nsColor(in: self)
        var facts: [NSAttributedString] = []
        // Ledger: ONE count chip carries every family number, and says "failed"
        // once. The ask stays first: it is the lead's own question.
        // Quiet inbox: the count is its own line under the lead, so line 2 keeps
        // the project and the branch, and carries only the lead's own ask.
        if ledger == nil, let tally = sidebarTally, tally.total > 0, row.depth == 0,
           shown?.disclosure != .collapsed {
            guard let ask = ownership.raisedAsk ?? Self.ask(row) else { return nil }
            text.append(run("Needs you: \(ask)", AccentToken.accentApproval.color.nsColor(in: self)))
            if placementLabel.stringValue.isEmpty, whereLabel.isHidden {
                text.setAttributedString(run("Needs you: \(ask)", AccentToken.accentApproval.color.nsColor(in: self)))
            }
            return text
        }
        if let tally = renderedTally, tally.total > 0 {
            if let ask = ownership.raisedAsk ?? Self.ask(row) {
                facts.append(run("Needs you: \(ask)", AccentToken.accentApproval.color.nsColor(in: self)))
            }
            let chip = NSMutableAttributedString()
            // Quiet inbox: the same live-first summary as the open lead's line.
            let line = ledger == nil ? tally.liveLine : tally.countLine
            for (index, part) in line.components(separatedBy: " · ").enumerated() {
                if index > 0 { chip.append(run(" · ", secondary.withAlphaComponent(0.6))) }
                chip.append(run(part, part.hasSuffix(" failed") ? failedInk : secondary))
            }
            chip.addAttribute(.toolTip, value: tally.fullLine, range: NSRange(location: 0, length: chip.length))
            // An open lead keeps its branch in view, after the chip and last on
            // the line, so the tail truncation takes the branch before the chip.
            if row.depth == 0, shown?.disclosure != .collapsed,
               let branch = row.branch?.trimmingCharacters(in: .whitespacesAndNewlines), !branch.isEmpty {
                chip.append(run(" · ", secondary.withAlphaComponent(0.6)))
                chip.append(run(branch, secondary))
            }
            facts.append(chip)
            if placementLabel.stringValue.isEmpty, whereLabel.isHidden { text.setAttributedString(NSAttributedString()) }
            for (index, fact) in facts.enumerated() {
                if index > 0 { text.append(separator) }
                text.append(fact)
            }
            return text
        }
        if let ask = ownership.raisedAsk ?? Self.ask(row) {
            facts.append(run("Needs you: \(ask)", AccentToken.accentApproval.color.nsColor(in: self)))
        } else {
            switch row.selfReportLine {
            case .now(let says)?:
                facts.append(run(says, secondary))
            case let .checks(failed, total)? where failed > 0:
                facts.append(run("\(failed) of \(total) \(total == 1 ? "check" : "checks") unconfirmed", secondary))
            case let .checks(_, total)?:
                facts.append(run(total == 1 ? "1 check passed" : "all \(total) checks passed", secondary))
            default:
                break
            }
            // Live hidden work must remain visible even when the idle lead has
            // an older report of its own (for example, passed checks).
            if shown?.disclosure == .collapsed, let working = shown?.rollup?.working, working > 0 {
                facts.append(run("\(working) working", secondary))
            }
        }
        // Open or folded, a lead says "1 failed" until you have opened the
        // failed subagent, however long ago it folded.
        if let failed = shown?.rollup?.unopenedFailed, failed > 0 {
            facts.append(run("\(failed) failed", failedInk))
        }
        guard !facts.isEmpty else { return nil }
        // .plans/113: the leading dot separates the tail from the chip or where
        // marker before it; with neither (a heading names the project) it goes.
        if placementLabel.stringValue.isEmpty, whereLabel.isHidden { text.setAttributedString(NSAttributedString()) }
        for (index, fact) in facts.enumerated() {
            if index > 0 { text.append(separator) }
            text.append(fact)
        }
        return text
    }

    /// Colour is for attention only: the clock is quiet unless it failed, a
    /// finished subagent recedes, and working text is muted under its shimmer.
    private func applyOwnershipColours(_ row: AgentInboxRow) {
        let theme = effectiveTokenTheme
        let primary = TextToken.textPrimary.color.nsColor(in: self)
        let secondary = TextToken.textSecondary.color.nsColor(in: self)
        let failed = AccentToken.accentFailed.color.nsColor(in: self)
        let clock = stateLabel.stringValue
        stateLabel.textColor = clock == "Failed" ? failed : clock == "Done" ? primary : secondary
        decorations.dark = theme == .dark
        decorations.reportPillColour = reportPillText == "Failed" ? failed : nil
        let resting = isSubagentRow && row.state != .working && Self.ask(row) == nil
        if titleShimmerPhase != nil {
            // The muted base the band passes over.
            titleLabel.textColor = secondary
        } else {
            titleLabel.textColor = resting ? secondary : primary
        }
        tailLabel.textColor = secondary
        tailLabel.attributedStringValue = shown.flatMap { ownershipTail($0.row) } ?? NSAttributedString()
        if isSubagentRow { tailLabel.isHidden = tailLabel.stringValue.isEmpty || tailLabel.frame.width == 0 }
        hoverPopOut.applyTokens()
        hoverStop.applyTokens()
    }

    /// Start, re-key or stop the title shimmer and the dots.
    private func applyOwnershipMotion() {
        guard proposal.isTwoLine, let row = shown?.row else { return }
        // Waiting is not progress: a row that asks stops pulsing and shimmering.
        let working = row.state == .working && Self.ask(row) == nil
        let reduced = prefersReducedMotion() || activeIndicatorStyle != "current"
        let phase = InboxOwnershipClock.phase(for: row.id)
        let foldsHelpers = (shown?.disclosure ?? .none) != .none
        pulseDots.show(colour: TextToken.textSecondary.color.nsColor(in: self),
                       phase: isSubagentRow && working && !foldsHelpers ? phase : nil, reducedMotion: reduced)
        // The shimmer is laid over the title in `layout`, once its frame is known.
        titleShimmerPhase = working && !reduced ? phase : nil
    }
    private var titleShimmerPhase: Double?

    /// A subagent's hover actions; nil hides one. Set by the list.
    func configureSubagentActions(popOut: (() -> Void)?, stop: (() -> Void)?) {
        onHoverPopOut = popOut
        onHoverStop = stop
        setHoverActionsShown(hoverActionsHovered)
    }
    @objc private func hoverPopOutClicked() { onHoverPopOut?() }
    @objc private func hoverStopClicked() { onHoverStop?() }
    var subagentActionTitlesForQA: [String] {
        [hoverStop, hoverPopOut].filter { !$0.isHidden && $0.alphaValue > 0 }.compactMap { $0.accessibilityLabel() }
    }
    /// The stem's lanes as this row paints them, in this cell's x.
    var stemLanesForQA: [InboxOwnershipStemView.Lane] {
        ownershipChrome.stem.lanes.map { lane in
            var lane = lane
            lane.x = ownershipChrome.stem.convert(NSPoint(x: lane.x, y: 0), to: self).x
            return lane
        }
    }
    /// Where a subagent row's content begins: its dots (or its fold glyph).
    var subagentContentFrameForQA: NSRect { pulseDots.convert(pulseDots.bounds, to: self) }
    func subagentActionButtonForQA(_ label: String) -> NSView? {
        [hoverStop, hoverPopOut].first { $0.accessibilityLabel() == label && !$0.isHidden }
    }
    @discardableResult
    func clickSubagentActionForQA(_ label: String) -> Bool {
        guard let button = [hoverStop, hoverPopOut].first(where: { $0.accessibilityLabel() == label && !$0.isHidden })
        else { return false }
        button.performClick(nil)
        return true
    }
    var tailTextForQA: String? { tailLabel.isHidden ? nil : tailLabel.stringValue }
    /// The row grammar witness: the row's status signals as drawn now.
    var rowSignalsForQA: [String] {
        var out: [String] = []
        if characterRectForQA != nil { out.append("character") }
        if leadPlateShownForQA { out.append("plate") }
        if throbber != nil { out.append("gyro") }
        if pulseDots.frame.width > 0, !pulseDots.isHidden { out.append("dots") }
        if !statusGlyph.isHidden, statusGlyph.superview != nil, statusGlyph.frame.width > 0, let symbol = statusGlyph.symbol {
            out.append("status:\(symbol)")
        }
        if isSubagentRow, foldGlyphVisibleForQA, disclosureButton.frame.width > 0 { out.append("fold") }
        return out
    }
    /// A helper row's character column (card space), set by layout.
    private var characterColumn: NSRect?
    /// That column in this cell's coordinates; nil when the row has none.
    var characterColumnForQA: NSRect? {
        guard isSubagentRow, characterRectForQA != nil, let characterColumn else { return nil }
        return card.convert(inCard(characterColumn), to: self)
    }
    /// The title's drawn frame, in this cell's coordinates.
    var titleFrameForQA: NSRect { titleLabel.convert(titleLabel.bounds, to: self) }
    /// The title's natural width (what it needs to draw whole).
    var titleNaturalWidthForQA: CGFloat { Self.width(of: titleLabel) }
    /// The drawn tail's room, and the width its text needs from its start
    /// through the end of `text`: what fits that room is drawn untruncated.
    func tailFitForQA(through text: String) -> (room: CGFloat, needed: CGFloat)? {
        guard !tailLabel.isHidden, tailLabel.frame.width > 0 else { return nil }
        let drawn = tailLabel.attributedStringValue
        let range = (drawn.string as NSString).range(of: text)
        guard range.location != NSNotFound else { return nil }
        let prefix = drawn.attributedSubstring(from: NSRange(location: 0, length: NSMaxRange(range)))
        let inset = (tailLabel.cell?.titleRect(forBounds: tailLabel.bounds).width).map { tailLabel.bounds.width - $0 } ?? 0
        return (tailLabel.bounds.width - inset, ceil(prefix.size().width))
    }
    var clockTextForQA: String? { stateLabel.isHidden ? nil : stateLabel.stringValue }
    var reportPillForQA: String? { reportPillText }
    /// The drawn pill, in this cell's coordinates. nil when none is drawn.
    var reportPillFrameForQA: NSRect? { decorations.reportPill.map { decorations.convert($0.rect, to: self) } }
    var isTitleShimmeringForQA: Bool { titleShimmer.isShimmeringForQA }
    var isPulsingForQA: Bool { pulseDots.isPulsingForQA }
    var isSweepingForQA: Bool { ownershipChrome.sweep.isMovingForQA }
    var showsWorkingGlyphForQA: Bool { throbber != nil }
    var placementTextForQA: String { placementLabel.stringValue }
    var projectIconShownForQA: Bool { projectIcon.image != nil && projectIcon.frame.width > 0 }
    var titleTextForQA: String { titleLabel.stringValue }
    var visibleTextForQA: [String] {
        [titleLabel, stateLabel, placementLabel, tailLabel, branchLabel, modelLabel]
            .filter { !$0.isHidden && !$0.stringValue.isEmpty && $0.frame.width > 0 }
            .map(\.stringValue) + (disclosureButton.isHidden ? [] : [disclosureButton.countTextForQA])
            + (reportPillText.map { [$0] } ?? [])
    }

    // MARK: Ownership layout (plan 106)

    private func layoutOwnership() {
        defer { reconcileOptionalChrome() }
        let gutter = CGFloat(Self.outerGutter)
        let gap = proposal.gapBetweenRows
        let spacing = CGFloat(AgentInboxView.rowSpacing)
        clipsToBounds = false
        groupBackground.setDeck(nil, animated: false)
        spine.isHidden = true
        let sub = isSubagentRow
        // Ownership chrome paints through the spacing between native table slots.
        superview?.clipsToBounds = false
        card.indicatorStyle = activeIndicatorStyle
        card.sharesGroupLight = ownership.activeGroup && activeIndicatorStyle != "current"
        let pad = InboxOwnershipChrome.pad
        if sub {
            let left = gutter + InboxOwnershipChrome.subagentLeading - 6
            card.frame = NSRect(x: left, y: -spacing / 2,
                                width: max(0, bounds.width - gutter - 6 - left),
                                height: InboxOwnershipChrome.subagentHeight + spacing)
        } else {
            card.frame = NSRect(x: gutter, y: gap / 2, width: max(0, bounds.width - gutter * 2),
                                height: Self.leadCardHeight(for: proposal))
            card.hoverMarkRect = nil
        }
        decorations.frame = card.bounds
        card.underlayAlpha = groupBackground.alphaUnderCard
        let l1 = proposal.insetV + lineCentres.title
        ownershipChrome.layout(
            ownership, bounds: bounds, gutter: gutter, gap: gap, spacing: spacing,
            laneTop: gap / 2 + l1 + SwarmPose.stemBottom,
            rowMid: InboxOwnershipChrome.subagentHeight / 2, indicatorStyle: activeIndicatorStyle,
            helperLane: Self.helperLaneGeometry(iconsOn: Self.leadPlateOn))
        decorations.workspaceSlot = nil
        if !sub, workspaceMarkColour != nil,
           workspaceTreatmentForQA == .outline || workspaceTreatmentForQA == .wash {
            decorations.workspaceSlot = decorations.bounds.insetBy(dx: 0.5, dy: 0.5)
        }
        decorations.workspaceColour = workspaceMarkColour
        decorations.workspaceTreatment = workspaceTreatmentForQA
        decorations.paintsBorder = false
        decorations.removeAllToolTips()
        decorations.reportPill = nil
        for view in [whereDot, whereIcon, whereLabel, workspaceLabel, selfReportLabel] as [NSView] where sub {
            view.isHidden = true
        }
        pinGlyph.isHidden = true
        if sub { layoutSubagentLine() } else { layoutLeadLines(pad: pad, l1: l1) }
        if let slot = decorations.markSlot, let markToolTip {
            decorations.addToolTip(slot, owner: markToolTip, userData: nil)
            markToolTipRect = decorations.convert(slot, to: self)
        } else {
            markToolTipRect = nil
        }
        titleShimmer.cover(titleLabel, phase: titleShimmerPhase)
        decorations.needsDisplay = true
        let hintSize = jumpHint.fittingSize
        jumpHint.frame = NSRect(x: bounds.width - hintSize.width - 8,
                                y: (min(bounds.height, sub ? bounds.height : Self.leadCardHeight(for: proposal)) - hintSize.height) / 2,
                                width: hintSize.width, height: hintSize.height)
    }

    /// Place a label so its x-height centre sits on `centre` (top-down card y),
    /// and answer where it landed once on the backing grid.
    @discardableResult
    private func place(_ label: NSTextField, x: CGFloat, centre: CGFloat, width: CGFloat) -> CGFloat {
        let font = label.font ?? .token(.label)
        let height = ceil(font.ascender - font.descender) + 2
        let mid = InkProbe.xHeightCentre(font: font, height: height, scale: metadataRasterScale)
        let top = snapped(centre - mid)
        label.frame = inCard(NSRect(x: x, y: top, width: max(0, width), height: height))
        return top + mid
    }

    private func layoutLeadLines(pad: CGFloat, l1: CGFloat) {
        guard let shown else { return }
        let right = card.bounds.width - pad
        let lineExtra = Self.characterLineExtra(for: proposal)
        let l2 = proposal.insetV + proposal.bandTitle + proposal.gapBottom + lineCentres.detail + lineExtra / 2
        // Line 1: fold glyph and count, dot, title — running glyph and clock right.
        var x = pad
        if !disclosureButton.isHidden {
            let width = Self.disclosureTrailing(for: shown.disclosure, childCount: shown.rollup?.children ?? 0)
            // A generous target down both lines, inside the card's edges.
            let inset: CGFloat = 4
            disclosureButton.frame = inCard(NSRect(x: InboxOwnershipChrome.foldX, y: inset,
                                                   width: width, height: card.bounds.height - inset * 2))
            disclosureButton.glyphCentreY = l1 - inset
            // Icons off: the title starts after a two-digit fold control on
            // every lead, folding or not, so lead titles share one x.
            x = InboxOwnershipChrome.foldX + (showsLeadPlate ? width : max(width, Self.leadFoldColumn)) + 6
            if showsLeadPlate {
                // The icon is the control: centred on the connector lane, mid-card.
                let side = InboxLeadIconPlate.side
                leadPlate.frame = inCard(NSRect(x: InboxOwnershipChrome.laneX - side / 2,
                                                y: snapped((card.bounds.height - side) / 2),
                                                width: side, height: side))
                x += 2
            }
        } else if showsLeadPlate {
            // No helpers: the same gutter, so every title starts at one x.
            let trailing = InboxSwarmFoldControl.glyphCentreX + InboxLeadIconPlate.side / 2
            let side = InboxLeadIconPlate.side
            leadPlate.frame = inCard(NSRect(x: InboxOwnershipChrome.laneX - side / 2,
                                            y: snapped((card.bounds.height - side) / 2),
                                            width: side, height: side))
            x = InboxOwnershipChrome.foldX + trailing + 6 + 2
        } else {
            x = InboxOwnershipChrome.foldX + Self.leadFoldColumn + 6
        }
        if let name = shown.row.identityColor {
            let side = AgentInboxView.identityDotSide
            decorations.identityDot = NSRect(x: x, y: snapped(l1 - side / 2), width: side, height: side)
            decorations.identityDotColour = AgentInboxView.identityDotColour(named: name)
            x += side + CGFloat(Space.m)
        } else {
            // No colour: the dot's room stays, so every lead title starts at one x.
            decorations.identityDot = nil
            x += AgentInboxView.identityDotSide + CGFloat(Space.m)
        }
        let textX = x
        var r = right
        let clockWidth = stateLabel.isHidden ? 0 : Self.width(of: stateLabel)
        if !stateLabel.isHidden {
            place(stateLabel, x: r - clockWidth, centre: l1, width: clockWidth)
            r -= clockWidth + 4
        }
        pinGlyph.isHidden = !shown.row.isStanding
        if shown.row.isStanding {
            let side = anatomy.statusIconSide - 2
            pinGlyph.frame = inCard(NSRect(x: r - side, y: snapped(l1 - side / 2), width: side, height: side))
            r -= side + 4
        }
        if let throbber {
            let side: CGFloat = 16
            throbber.frame = inCard(NSRect(x: r - side, y: snapped(l1 - side / 2), width: side, height: side))
            r -= side + 4
            statusGlyph.isHidden = true
        } else if statusGlyph.symbol != nil {
            let side = anatomy.statusIconSide - 2
            statusGlyph.isHidden = false
            statusGlyph.frame = inCard(NSRect(x: r - side, y: snapped(l1 - side / 2), width: side, height: side))
            r -= side + 4
        } else {
            statusGlyph.isHidden = true
        }
        // The title gives way to the settle nudge below it, so the two never meet.
        if !settleNudge.isHidden { r = min(r, right - settleNudge.intrinsicContentSize.width - 6) }
        place(titleLabel, x: textX, centre: l1, width: r - 4 - textX)

        // Line 2, under the title: folder and project, then the tail or the branch;
        // the provider mark at the right. The mark grows with the character size.
        let markSide = (12 * AgentCharacterController.shared.layoutFactor).rounded()
        // The settle nudge takes the mark's place on line 2, as hover actions do.
        let hasMark = decorations.mark != nil && settleNudge.isHidden
        let modelWidth = modelLabel.isHidden ? 0 : min(card.bounds.width * 0.4, Self.width(of: modelLabel))
        let trailing = (hasMark ? markSide : 0) + (modelLabel.isHidden ? 0 : modelWidth + (hasMark ? 6 : 0))
        decorations.markSlot = hasMark
            ? NSRect(x: right - markSide, y: snapped(l2 - markSide / 2), width: markSide, height: markSide) : nil
        if !modelLabel.isHidden {
            place(modelLabel, x: right - trailing, centre: l2, width: modelWidth)
        }
        // Plan 110: the character sits just left of the mark (or the model name),
        // centred on line 2. The settle nudge takes the mark's place, and the
        // character's with it.
        let characterSize = settleNudge.isHidden ? self.characterSize : nil
        let characterWidth = characterSize.map { $0.width + (trailing > 0 ? Self.characterGap : 0) } ?? 0
        decorations.setCharacterSlot(characterSize.map { size in
            NSRect(x: right - trailing - characterWidth, y: snapped(l2 - size.height / 2),
                   width: size.width, height: size.height)
        })
        var lineRight = right - trailing - characterWidth - 8
        if !settleNudge.isHidden {
            let size = settleNudge.intrinsicContentSize
            let top = snapped(l2 - size.height / 2)
            settleNudge.opticalCentreY = l2 - top
            settleNudge.frame = inCard(NSRect(x: right - size.width, y: top, width: size.width, height: size.height))
            lineRight = min(lineRight, right - size.width - 8)
        } else {
            settleNudge.frame = .zero
        }
        // Hover actions take the mark's place, as they always have, and sit left of
        // the settle nudge while it shows: Share is offered on every row, and drawn
        // over the nudge it took the "All set?" click.
        let nudgeEdge = settleNudge.isHidden ? right : right - settleNudge.intrinsicContentSize.width - 6
        let actionEdge = (hoverActionsShown && (onHoverSnooze != nil || onHoverSettle != nil || onHoverShare != nil)) ? nudgeEdge : lineRight + 8
        var actionRight = actionEdge
        for button in [hoverSettle, hoverSnooze, hoverShare, hoverHide, hoverCopy, hoverMoveHere] where !button.isHidden {
            let size = button.intrinsicContentSize
            let top = snapped(l2 - size.height / 2)
            button.opticalCentreY = l2 - top
            button.frame = inCard(NSRect(x: actionRight - size.width, y: top, width: size.width, height: size.height))
            actionRight -= size.width + 6
        }
        // Hover never moves or narrows text: a label that runs under the actions
        // fades out beneath them instead of re-truncating (and flickering).
        let actionsLeft = actionRight + 6
        defer { fadeTextUnderActions(leftEdge: actionsLeft) }
        // The project's text lands first; its icon lines up on where it landed,
        // so the two round to the backing grid once, not twice.
        var x2 = textX
        workspaceLabel.isHidden = true
        // The QA-only workspace treatments, on the same line.
        if let colour = workspaceMarkColour, workspaceTreatmentForQA == .workspaceLabel {
            workspaceLabel.textColor = workspaceTextInk(colour)
            let width = min(workspaceLabelNaturalWidth, min(90, max(0, (lineRight - x2) * 0.4)))
            if width >= 24 {
                workspaceLabel.isHidden = false
                let centre = place(workspaceLabel, x: x2 + 5, centre: l2, width: width)
                decorations.workspaceSlot = NSRect(x: x2, y: snapped(centre - 8), width: width + 10, height: 16)
                x2 += width + 15
            }
        }
        let side = Self.metadataIconSide
        let badged = projectIcon.image != nil && workspaceMarkColour != nil && workspaceTreatmentForQA == .iconBadge
        let badgeSide: CGFloat = 18
        if projectIcon.image != nil { x2 += badged ? badgeSide + 4 : side + 3 }
        let placementWidth = min(Self.width(of: placementLabel), max(0, (lineRight - x2) * 0.5))
        let textCentre = place(placementLabel, x: x2, centre: l2, width: placementWidth)
        if projectIcon.image != nil {
            if badged {
                let badge = NSRect(x: textX, y: snapped(textCentre - badgeSide / 2), width: badgeSide, height: badgeSide)
                decorations.workspaceSlot = badge
                projectIcon.frame = inCard(NSRect(x: snapped(badge.midX - projectIconInkRect.midX),
                                                  y: snapped(textCentre - projectIconInkRect.midY), width: side, height: side))
            } else {
                projectIcon.frame = inCard(NSRect(x: textX, y: snapped(textCentre - side / 2),
                                                  width: side, height: side))
            }
        } else {
            projectIcon.frame = .zero
        }
        if let colour = workspaceMarkColour, workspaceTreatmentForQA == .projectText {
            placementLabel.textColor = workspaceTextInk(colour)
            decorations.workspaceSlot = decorations.convert(placementLabel.frame, from: card)
        }
        x2 += placementWidth
        if !whereLabel.isHidden {
            let dotWidth = Self.width(of: whereDot)
            place(whereDot, x: x2 + 2, centre: l2, width: dotWidth)
            x2 += dotWidth + 4
            whereIcon.frame = inCard(NSRect(x: x2, y: snapped(l2 - whereIconInkCenterY),
                                            width: Self.metadataIconSide, height: Self.metadataIconSide))
            x2 += Self.metadataIconSide + 3
            let width = min(Self.width(of: whereLabel), max(0, lineRight - x2))
            place(whereLabel, x: x2, centre: l2, width: width)
            x2 += width
        }
        if !tailLabel.isHidden {
            place(tailLabel, x: x2, centre: l2, width: lineRight - x2)
            decorations.branchSlot = nil
        } else if decorations.drawsBranchGlyph {
            x2 += 10
            let glyph = Self.branchGlyphSide
            decorations.branchSlot = NSRect(x: x2, y: snapped(l2 - branchInkMidY), width: glyph, height: glyph)
            x2 += glyph + 3
            place(branchLabel, x: x2, centre: l2, width: lineRight - x2)
        } else {
            decorations.branchSlot = nil
            branchLabel.frame = .zero
        }
    }

    // MARK: Helper row grammar
    //
    // One grammar for every helper and nested-subagent row:
    //
    //   [indent = (depth - 1) x step] [leading column] [title ...] [clock/pill] [provider]
    //
    // - The leading column holds the row's ONE status signal: its character
    //   (agent icons on), or its dots / fold glyph (icons off). A helper that
    //   folds subagents of its own keeps its character there and the character
    //   is the fold control; no second glyph, no character at the right.
    // - `step` is the distance from the leading column to the title, so a
    //   nested row's column starts exactly under its parent's title.
    // - The trailing column has one fixed width for the clock, the state word or
    //   the report pill, so every title truncates at the same x.
    // - The provider slot stays reserved at the right edge for every helper.
    //   Hover actions and the settle nudge replace the resting chrome there.

    /// Where a depth-1 helper's leading column starts in its card: the
    /// character's room with icons on, the dots' (closer to the stem) off.
    static func helperColumnX(iconsOn: Bool) -> CGFloat { iconsOn ? 8 : 4 }
    /// The leading column's width: the character's, or the dots' room.
    static func helperColumnWidth(iconsOn: Bool) -> CGFloat { iconsOn ? haloHelperColumn : 14 }
    /// Leading column to title.
    static func helperStep(iconsOn: Bool) -> CGFloat { helperColumnWidth(iconsOn: iconsOn) + 6 }
    /// The leading column of a helper at `depth` (card x).
    static func helperColumnMinX(depth: Int, iconsOn: Bool) -> CGFloat {
        helperColumnX(iconsOn: iconsOn) + CGFloat(max(0, depth - 1)) * helperStep(iconsOn: iconsOn)
    }
    /// The trailing column: the widest word or pill a helper row can draw.
    static var helperTrailingWidth: CGFloat {
        if let cached = cachedTrailingWidth { return cached }
        let clockFont = NSFont.monospacedSystemFont(ofSize: Typography.style(for: .caption).size, weight: .regular)
        let words = ["Interrupted", "Cancelled", "waiting", "59m ago", "23h 59m"].map {
            ceil(($0 as NSString).size(withAttributes: [.font: clockFont]).width) + CGFloat(Metrics.cellTextInset)
        }
        let pill = ceil(("9 unconfirmed" as NSString).size(withAttributes: [.font: pillFont]).width) + 12
        let width = max(pill, words.max() ?? 0)
        cachedTrailingWidth = width
        return width
    }
    private static var cachedTrailingWidth: CGFloat?
    /// The nested connector, in cell x from the gutter: from the centre of a
    /// depth-1 column to just short of a depth-2 column.
    static func helperLaneGeometry(iconsOn: Bool) -> (x: CGFloat, reach: CGFloat, clearance: CGFloat) {
        let card = InboxOwnershipChrome.subagentLeading - 6
        let width = helperColumnWidth(iconsOn: iconsOn)
        let centre = helperColumnX(iconsOn: iconsOn) + width / 2
        return (card + centre, helperStep(iconsOn: iconsOn) - width / 2 - 3, iconsOn ? 8 : 6)
    }
    static let helperTitleGap: CGFloat = 8

    private func layoutSubagentLine() {
        guard let row = shown?.row else { return }
        let mid = card.bounds.height / 2
        let iconsOn = Self.leadPlateOn
        let columnX = Self.helperColumnMinX(depth: row.depth, iconsOn: iconsOn)
        let columnWidth = Self.helperColumnWidth(iconsOn: iconsOn)
        let right = card.bounds.width - 6
        let leftIcon = haloHelperIcon && characterSize != nil
        let folds = (shown?.disclosure ?? .none) != .none
        // A helper that folds subagents: the fold control covers its leading
        // column. With a character there it is invisible (the character is the
        // control); with icons off its glyph IS the row's signal.
        if folds {
            disclosureButton.isHidden = false
            let glyphCentre = columnX + columnWidth / 2
            disclosureButton.frame = inCard(NSRect(
                x: glyphCentre - InboxSwarmFoldControl.glyphCentreX, y: 0,
                width: InboxSwarmFoldControl.glyphCentreX + max(SwarmPose.side, columnWidth) / 2,
                height: card.bounds.height))
            disclosureButton.glyphCentreY = mid
            disclosureButton.alphaValue = leftIcon ? 0 : 1
        } else {
            disclosureButton.frame = .zero
            disclosureButton.isHidden = true
        }
        decorations.identityDot = nil
        decorations.branchSlot = nil
        projectIcon.frame = .zero
        placementLabel.frame = .zero
        branchLabel.frame = .zero
        statusGlyph.isHidden = true
        let dots = InboxPulseDotsView.size
        pulseDots.frame = leftIcon || folds ? .zero
            : inCard(NSRect(x: columnX + (columnWidth - dots.width) / 2, y: snapped(mid - dots.height / 2),
                            width: dots.width, height: dots.height))
        var actionRight = right
        if settleNudge.isHidden {
            settleNudge.frame = .zero
        } else {
            let size = settleNudge.intrinsicContentSize
            let top = snapped(mid - size.height / 2)
            settleNudge.opticalCentreY = mid - top
            settleNudge.frame = inCard(NSRect(x: right - size.width, y: top, width: size.width, height: size.height))
            actionRight -= size.width + 6
        }
        for button in [hoverPopOut, hoverStop] where !button.isHidden {
            let size = button.intrinsicContentSize
            let top = snapped(mid - size.height / 2)
            button.opticalCentreY = mid - top
            button.frame = inCard(NSRect(x: actionRight - size.width, y: top, width: size.width, height: size.height))
            actionRight -= size.width + 4
        }
        let showsResting = hoverPopOut.isHidden && hoverStop.isHidden && settleNudge.isHidden
        let markSide = min((11 * AgentCharacterController.shared.layoutFactor).rounded(),
                           InboxOwnershipChrome.subagentHeight - 2)
        decorations.markSlot = showsResting && decorations.mark != nil
            ? NSRect(x: right - markSide, y: snapped(mid - markSide / 2), width: markSide, height: markSide) : nil
        // The clock/pill column has a fixed width and ends before the provider slot.
        let trailingRight = right - markSide - 7
        let trailing = Self.helperTrailingWidth
        if let pill = reportPillText {
            let width = min(trailing, ceil((pill as NSString).size(withAttributes: [.font: Self.pillFont]).width) + 12)
            decorations.reportPill = showsResting
                ? (NSRect(x: trailingRight - width, y: snapped(mid - 7.5), width: width, height: 15), pill) : nil
            stateLabel.frame = .zero
        } else if !stateLabel.isHidden {
            let width = min(trailing, Self.width(of: stateLabel))
            place(stateLabel, x: trailingRight - width, centre: mid, width: width)
        }
        stateLabel.alphaValue = showsResting ? CGFloat(shown?.emphasis.accentOpacity ?? 1) : 0
        var used = trailing
        // Ledger, icons off: a fixed status icon left of the trailing column.
        // With a character the character is the status.
        if ledger != nil, !leftIcon, reportPillText == nil, statusGlyph.symbol != nil {
            let side: CGFloat = 12
            if showsResting {
                statusGlyph.isHidden = false
                if statusGlyph.superview == nil { card.addSubview(statusGlyph) }
                statusGlyph.frame = inCard(NSRect(x: trailingRight - trailing - 6 - side, y: snapped(mid - side / 2),
                                                  width: side, height: side))
            }
            used += 6 + side
        }
        characterColumn = nil
        if leftIcon, let size = characterSize {
            characterColumn = NSRect(x: columnX, y: 0, width: columnWidth, height: card.bounds.height)
            decorations.setCharacterSlot(
                NSRect(x: columnX + ((columnWidth - size.width) / 2).rounded(),
                       y: snapped(mid - size.height / 2), width: size.width, height: size.height))
        } else {
            decorations.setCharacterSlot(nil)
        }
        defer { fadeTextUnderActions(leftEdge: actionRight + 4) }
        let inset = CGFloat(Metrics.cellTextInset)
        // The label's own inset sits before its glyphs: start the frame that much
        // early so the INK begins one step from the column.
        let titleX = columnX + Self.helperStep(iconsOn: iconsOn) - inset
        let titleMax = max(0, trailingRight - used - Self.helperTitleGap - titleX)
        let titleNatural = Self.width(of: titleLabel)
        place(titleLabel, x: titleX, centre: mid, width: min(titleNatural, titleMax))
        titleLabel.toolTip = row.model
        // The status after the title only shows when it fits whole.
        if !tailLabel.attributedStringValue.string.isEmpty {
            let need = ceil(tailLabel.attributedStringValue.size().width) + inset
            let fits = titleNatural + need <= titleMax
            tailLabel.isHidden = !fits
            if fits { place(tailLabel, x: titleX + titleNatural - inset, centre: mid, width: need) }
        }
        // Hover's pill hugs what the row SAYS — its leading signal, its title
        // and any status after it — with one even margin, never the clock or the
        // controls. A full-width capsule is the system's source-list selection;
        // a pill around the words cannot be read as one.
        let margin: CGFloat = 8
        let leadsWithMark = !pulseDots.isHidden || !disclosureButton.isHidden || leftIcon
        let start = leadsWithMark ? columnX - margin / 2 : titleLabel.frame.minX + inset - margin
        let words = (tailLabel.isHidden ? titleLabel.frame.maxX : tailLabel.frame.maxX) - inset
        let markHeight = InboxOwnershipChrome.subagentHeight
        card.hoverMarkRect = NSRect(
            x: max(0, start), y: snapped(mid - markHeight / 2),
            width: max(0, min(card.bounds.width, words + margin) - max(0, start)), height: markHeight)
    }

    static let pillFont = NSFont.monospacedDigitSystemFont(
        ofSize: Typography.style(for: .caption).size - 0.5, weight: .medium)

    // MARK: Layout

    /// Convert a band rectangle into the card's own coordinate space.
    ///
    /// The bands are computed TOP-DOWN, because that is how the anatomy is
    /// specified and how `SidebarDensityProposal` adds it up. `AgentInboxCardView`
    /// is NOT flipped, so handing it those rectangles directly puts band 1 at the
    /// bottom — which is exactly what the first render of this cell did: the model
    /// name appeared above the title and the placement below it. Caught by looking
    /// at the image, and the reason the live render is in the screenshot artifact.
    private func inCard(_ rect: NSRect) -> NSRect {
        guard !card.isFlipped else { return rect }
        return NSRect(x: rect.minX, y: card.bounds.height - rect.maxY,
                      width: rect.width, height: rect.height)
    }

    /// Width a label needs, measured the way the rest of this list measures.
    ///
    /// `+ Metrics.cellTextInset`, and that addend is the whole point. The string
    /// width alone is not the label's width: an `NSTextField` spends some of its
    /// frame on its own inset, so a box sized to the glyphs elides them. Measured
    /// here — `Done` came to 30.0 pt and rendered `Do…`.
    ///
    /// This is the same correction, for the same reason, that
    /// `AgentInboxCellView.minimumTextWidth` already carries: "a floor that
    /// ellipsises its own content is not a floor." Reusing the constant rather than
    /// picking a new fudge means one number moves both.
    private static func width(of label: NSTextField) -> CGFloat {
        guard let font = label.font, !label.stringValue.isEmpty else { return 0 }
        return ceil((label.stringValue as NSString)
            .size(withAttributes: [.font: font]).width) + CGFloat(Metrics.cellTextInset)
    }

    /// Every layout pass any 96 card runs: the sidebar character witness compares
    /// a scroll with characters on against the same scroll with them off.
    nonisolated(unsafe) static var qaLayoutPassCount = 0

    override func layout() {
        super.layout()
        Self.qaLayoutPassCount += 1
        if proposal.isTwoLine {
            layoutOwnership()
            return
        }
        let gutter = CGFloat(Self.outerGutter)
        let gap = proposal.gapBetweenRows
        // The last row of a group is TALLER than its card by `endGap`. Space is the
        // strongest grouping cue a list has and it costs no colour: without it, a
        // root drawn straight under a child is one more card in an unbroken column.
        // The card keeps the height it has everywhere else — the room goes below it.
        let groupEndGap = CGFloat(Self.trailingGap(for: nesting))
        card.frame = NSRect(
            x: gutter + CGFloat(indent), y: gap / 2,
            width: max(0, bounds.width - gutter * 2 - CGFloat(indent)),
            height: max(0, bounds.height - gap - groupEndGap))
        decorations.frame = card.bounds
        decorations.workspaceColour = workspaceMarkColour
        decorations.workspaceTreatment = workspaceTreatmentForQA
        decorations.workspaceSlot = nil
        workspaceLabel.isHidden = true
        if workspaceMarkColour != nil,
           workspaceTreatmentForQA == .outline || workspaceTreatmentForQA == .wash {
            decorations.workspaceSlot = decorations.bounds.insetBy(dx: 0.5, dy: 0.5)
        }
        // THE CONNECTOR BLEEDS INTO THE INTERCELL SPACING, by half of it at each
        // end, so the lanes of two stacked rows meet exactly. A cell owns its own
        // height and nothing between it and the next one; a lane confined to the
        // cell is broken every row by `AgentInboxView.rowSpacing`, and a lane you
        // cannot follow is not a lane. `clipsToBounds` is off on both views for the
        // same reason — the default flipped in the macOS 14 SDK.
        let bleed = CGFloat(AgentInboxView.rowSpacing) / 2
        clipsToBounds = false
        groupBackground.clipsToBounds = false
        groupBackground.frame = bounds.insetBy(dx: 0, dy: -bleed)
        // A folded parent shows the children it is holding as cards tucked
        // behind its own (launch polish, item Q): one edge for one child, two
        // for more. Decoration only — it draws in the row's own end gap, so the
        // row's height and hit area are what they were.
        let tucked = shown?.disclosure == .collapsed ? (shown?.rollup?.children ?? 0) : 0
        groupBackground.show(
            nesting, hasChildren: !disclosureButton.isHidden,
            metrics: Self.spineMetrics,
            rowHeight: bounds.height + bleed * 2, tuckedCards: tucked,
            cardRect: convert(card.frame, to: groupBackground),
            // To the next row's card: this row's room below its card, the
            // intercell spacing, and the next card's own inset.
            roomBelowCard: bounds.height - card.frame.maxY + CGFloat(AgentInboxView.rowSpacing) + gap / 2)
        card.underlayAlpha = groupBackground.alphaUnderCard
        spine.clipsToBounds = false
        spine.frame = bounds.insetBy(dx: 0, dy: -bleed)
        spine.show(
            nesting, metrics: Self.spineMetrics,
            cardTop: Double(card.frame.minY + bleed), cardHeight: Double(card.frame.height),
            rowHeight: Double(bounds.height + bleed * 2))

        let insetH: CGFloat = 10
        let metadataLeft = insetH + anatomy.leadingGutter
        var textLeft = metadataLeft
        let textRight = card.bounds.width - insetH

        // THE FOLD CONTROL LIVES IN THE CONNECTOR LANE, not in the text column.
        // It used to sit at `textLeft` inside an already-indented card, which put a
        // parent's control and its child's title within 2 pt of the same x — the
        // reported defect: the second group under the first read as nested inside
        // it. Centred on `spineX(depth)` instead, its glyph is the head of its own
        // descender. Its generous title/detail target clears the metadata band,
        // which uses the card's own leading inset; the glyph stays on the title.
        if !disclosureButton.isHidden, let shown {
            let trailing = Self.disclosureTrailing(
                for: shown.disclosure, childCount: shown.rollup?.children ?? 0)
            let titleTop = proposal.insetV + proposal.bandTop + proposal.gapTop
            disclosureButton.frame = inCard(NSRect(
                x: 0, y: titleTop, width: trailing, height: card.bounds.height - titleTop))
            disclosureButton.glyphCentreY = lineCentres.title
            textLeft = max(textLeft, trailing + CGFloat(Space.s))
        }
        // A CHILD'S TITLE CLEARS ITS PARENT'S CONTROL. One indent level is 16pt
        // and a counted control ("▾ 2") is wider than its lane, so without this a
        // child's words start within 5pt of the parent's count and read as part
        // of it. The parent's control ends at `parentDisclosureTrailing` in the
        // parent card's x, which is one indent to the left of this card's.
        if nesting.depth > 0, parentDisclosureTrailing > 0 {
            textLeft = max(textLeft, parentDisclosureTrailing + CGFloat(Space.m)
                - CGFloat(AgentInboxView.indentPerLevel))
        }

        var bandY = proposal.insetV
        var statusSlot: NSRect?
        let isWorking = throbber != nil
        let iconSide = isWorking ? anatomy.workingIconSide : anatomy.statusIconSide
        let hasIcon = statusGlyph.symbol != nil || isWorking
        let leadsWithIcon = anatomy.iconPlacement == .leading

        // Band 1 — placement left, state and time right, and the settle nudge
        // (when it shows) at the very end of the line. Everything else on the
        // line ends where the nudge begins, so it can never sit on a label.
        let nudgeSize = settleNudge.isHidden ? .zero : settleNudge.intrinsicContentSize
        let metaRight = settleNudge.isHidden ? textRight : textRight - nudgeSize.width - 6
        let stateWidth = stateLabel.isHidden
            ? 0 : min(card.bounds.width * 0.55, Self.width(of: stateLabel))
        var placementLeft = metadataLeft
        var trailingIconWidth: CGFloat = 0
        // Every icon on a line puts its measured INK on the line's x-height
        // centre, on the backing grid. The gyro is point-symmetric about its box.
        let topLine = bandY + lineCentres.top
        let statusY = snapped(topLine - (isWorking ? iconSide / 2 : statusInkMidY))
        if leadsWithIcon {
            statusSlot = hasIcon
                ? NSRect(x: metadataLeft, y: statusY, width: iconSide, height: iconSide)
                : nil
            // The slot is NOT reserved when nothing is drawn in it. The column is
            // made of the icons, which are pinned to one x and aligned to each
            // other; reserving the lane only indents band 1 away from the title and
            // branch below it on every row that has no glyph.
            if hasIcon { placementLeft += iconSide + 4 }
        } else if hasIcon {
            trailingIconWidth = iconSide + 4
            statusSlot = NSRect(
                x: metaRight - stateWidth - trailingIconWidth, y: statusY,
                width: iconSide, height: iconSide)
        } else {
            statusSlot = nil
        }
        // A workspace name uses the same metadata line and optical centre as
        // project text. It never occupies the sidebar gutter or title-dot slot.
        if let colour = workspaceMarkColour, workspaceTreatmentForQA == .workspaceLabel {
            workspaceLabel.textColor = workspaceTextInk(colour)
            let room = max(0, metaRight - stateWidth - trailingIconWidth - placementLeft - 48)
            let width = min(workspaceLabelNaturalWidth, min(90, room))
            if width >= 24 {
                workspaceLabel.isHidden = false
                let slot = NSRect(x: placementLeft + 5, y: bandY, width: width, height: proposal.bandTop)
                workspaceLabel.frame = inCard(slot)
                decorations.workspaceSlot = slot.insetBy(dx: -5, dy: -1)
                placementLeft += width + 15
            }
        }
        // The working/attention glyph and the directory icon are two distinct
        // leading slots. Directory identity used to be laid out first and then
        // `placementLeft` was reset to the status slot's trailing edge, putting
        // the throbber directly on top of the folder/favicon.
        var projectIconFrame: NSRect?
        if projectIcon.image != nil {
            let side = Self.metadataIconSide
            if workspaceMarkColour != nil, workspaceTreatmentForQA == .iconBadge {
                // The container owns the slot. Centre rendered ink in both
                // axes, including favicons whose transparent margins differ.
                let badgeSide: CGFloat = 18
                let badge = NSRect(x: snapped(placementLeft), y: snapped(topLine - badgeSide / 2),
                                   width: badgeSide, height: badgeSide)
                decorations.workspaceSlot = badge
                projectIconFrame = NSRect(
                    x: snapped(badge.midX - projectIconInkRect.midX),
                    y: snapped(badge.midY - projectIconInkRect.midY), width: side, height: side)
                placementLeft = badge.maxX + 4
            } else {
                projectIconFrame = NSRect(
                    x: placementLeft, y: snapped(topLine - projectIconInkCenterY),
                    width: side, height: side)
                placementLeft += side + 4
            }
        } else {
            projectIcon.frame = .zero
        }
        statusGlyph.isHidden = statusSlot == nil || isWorking
        if let slot = statusSlot {
            if let throbber { throbber.frame = inCard(slot) } else { statusGlyph.frame = inCard(slot) }
        }
        let placementRoom = max(0, metaRight - stateWidth - trailingIconWidth - 6 - placementLeft)
        // The where marker follows the project name at its natural width, and
        // the name gives way first: `· cmux` is what says the row is elsewhere.
        let markerGap: CGFloat = 4
        let markerIconSide = Self.metadataIconSide
        let markerWidth = whereLabel.isHidden ? 0
            : Self.width(of: whereDot) + markerGap + markerIconSide + 3 + Self.width(of: whereLabel)
        let placementWidth = whereLabel.isHidden ? placementRoom
            : min(Self.width(of: placementLabel), max(0, placementRoom - markerWidth - markerGap))
        let placementFrame = NSRect(
            x: placementLeft, y: bandY,
            width: placementWidth,
            height: proposal.bandTop)
        placementLabel.frame = inCard(placementFrame)
        if !whereLabel.isHidden {
            var x = placementFrame.maxX + markerGap
            let dotWidth = Self.width(of: whereDot)
            whereDot.frame = inCard(NSRect(x: x, y: bandY, width: dotWidth, height: proposal.bandTop))
            x += dotWidth
            let iconFrame = NSRect(
                x: x, y: snapped(topLine - whereIconInkCenterY),
                width: markerIconSide, height: markerIconSide)
            whereIcon.frame = inCard(iconFrame)
            x += markerIconSide + 3
            whereLabel.frame = inCard(NSRect(
                x: x, y: bandY,
                width: max(0, min(Self.width(of: whereLabel), placementLeft + placementRoom - x)),
                height: proposal.bandTop))
        }
        if let iconFrame = projectIconFrame {
            projectIcon.frame = inCard(iconFrame)
        }
        if let colour = workspaceMarkColour, workspaceTreatmentForQA == .projectText {
            placementLabel.textColor = workspaceTextInk(colour)
            decorations.workspaceSlot = placementFrame
        } else {
            placementLabel.textColor = TextToken.textSecondary.color.nsColor(in: self)
        }
        decorations.needsDisplay = true
        stateLabel.frame = inCard(NSRect(
            x: metaRight - stateWidth, y: bandY,
            width: stateWidth, height: proposal.bandTop))
        if !settleNudge.isHidden {
            let top = snapped(topLine - nudgeSize.height / 2)
            settleNudge.opticalCentreY = topLine - top
            settleNudge.frame = inCard(NSRect(
                x: textRight - nudgeSize.width, y: top,
                width: nudgeSize.width, height: nudgeSize.height))
        } else {
            settleNudge.frame = .zero
        }
        bandY += proposal.bandTop + proposal.gapTop

        // Band 2 — the subject. Never sacrificed, at any width. An identity
        // colour leads it as a small dot; with none, the title starts where it
        // always has — the slot is not reserved.
        var titleLeft = textLeft
        if let name = shown?.row.identityColor {
            let side = AgentInboxView.identityDotSide
            decorations.identityDot = NSRect(
                x: textLeft, y: snapped(bandY + lineCentres.title - side / 2),
                width: side, height: side)
            decorations.identityDotColour = AgentInboxView.identityDotColour(named: name)
            titleLeft += side + CGFloat(Space.s)
        } else {
            decorations.identityDot = nil
            decorations.identityDotColour = nil
        }
        titleLabel.frame = inCard(NSRect(
            x: titleLeft, y: bandY, width: max(0, textRight - titleLeft),
            height: proposal.bandTitle))
        bandY += proposal.bandTitle + proposal.gapBottom

        // Band 3 — branch left, provider mark right.
        let markSide = Self.markSide
        let detailLine = bandY + lineCentres.detail
        let modelWidth = modelLabel.isHidden
            ? 0 : min(card.bounds.width * 0.45, Self.width(of: modelLabel))
        let hasMark = decorations.mark != nil
        let trailing = (hasMark ? markSide : 0)
            + (modelLabel.isHidden ? 0 : modelWidth + (hasMark ? 6 : 0))
        // Plan 110: the character sits just left of the mark (or the model name),
        // centred on the line, and the branch gives up its width.
        let characterWidth = characterSize.map { $0.width + (trailing > 0 ? Self.characterGap : 0) } ?? 0
        decorations.setCharacterSlot(characterSize.map { size in
            NSRect(x: textRight - trailing - characterWidth, y: snapped(detailLine - size.height / 2),
                   width: size.width, height: size.height)
        })
        let branchGlyph: CGFloat = decorations.drawsBranchGlyph ? Self.branchGlyphSide : 0
        decorations.branchSlot = decorations.drawsBranchGlyph
            ? NSRect(x: textLeft, y: snapped(detailLine - branchInkMidY),
                     width: branchGlyph, height: branchGlyph)
            : nil
        let branchLeft = textLeft + branchGlyph + (branchGlyph > 0 ? 4 : 0)
        branchLabel.frame = inCard(NSRect(
            x: branchLeft, y: bandY,
            width: max(0, textRight - trailing - characterWidth - 6 - branchLeft),
            height: proposal.bandDetail))
        decorations.markSlot = hasMark
            ? NSRect(x: textRight - trailing, y: snapped(detailLine - markInkMidY),
                     width: markSide, height: markSide)
            : nil
        modelLabel.frame = inCard(NSRect(
            x: textRight - modelWidth, y: bandY,
            width: modelWidth, height: proposal.bandDetail))
        // Every trailing action shares the same control geometry and line.
        // Keep the provider lane available for external-session actions.
        let actionEdge = (hoverActionsShown && (onHoverSnooze != nil || onHoverSettle != nil))
            ? textRight : textRight - trailing - characterWidth - 6
        var actionRight = actionEdge
        for button in [hoverSettle, hoverSnooze, hoverHide, hoverCopy, hoverMoveHere] where !button.isHidden {
            let size = button.intrinsicContentSize
            let top = snapped(detailLine - size.height / 2)
            button.opticalCentreY = detailLine - top
            button.frame = inCard(NSRect(
                x: actionRight - size.width, y: top,
                width: size.width, height: size.height))
            actionRight -= size.width + 6
        }
        selfReportLabel.frame = branchLabel.frame
        fadeTextUnderActions(leftEdge: actionRight + 6)
        decorations.removeAllToolTips()
        markToolTipRect = nil
        if let slot = decorations.markSlot, let markToolTip {
            decorations.addToolTip(slot, owner: markToolTip, userData: nil)
            markToolTipRect = decorations.convert(slot, to: self)
        }

        decorations.border = anatomy.border
        decorations.borderWidth = anatomy.borderWidth
        decorations.paintsBorder = Self.isAttention(shown?.row, now: shown?.now ?? Date())
        decorations.needsDisplay = true

        // The pill sizes itself with constraints and defines no intrinsic size, so
        // `intrinsicContentSize` was -1 x -1: a 1 pt dot whose label constraints
        // AppKit broke on every layout (.plans/81-live-performance).
        let hintSize = jumpHint.fittingSize
        jumpHint.frame = NSRect(
            x: bounds.width - hintSize.width - 8,
            y: (bounds.height - hintSize.height) / 2,
            width: hintSize.width,
            height: hintSize.height)

    }

    /// Text that genuinely runs under the hover actions fades out beneath them.
    /// The labels keep their resting frames, so hovering never re-truncates; a
    /// mask (not a painted scrim) means the fade matches whatever fill the row
    /// has. `leftEdge` is the leftmost visible action's x, or past the card's
    /// width when none shows.
    private func fadeTextUnderActions(leftEdge: CGFloat) {
        let actions = [hoverSettle, hoverSnooze, hoverShare, hoverHide, hoverCopy, hoverMoveHere,
                       hoverPopOut, hoverStop].filter { !$0.isHidden }
        let band = actions.reduce(NSRect.null) { $0.union($1.frame) }
        let fade: CGFloat = 14
        for label in [titleLabel, branchLabel, tailLabel, workspaceLabel, placementLabel, whereLabel, selfReportLabel] {
            let frame = label.frame
            let under = !actions.isEmpty && !label.isHidden
                && frame.minY < band.maxY && frame.maxY > band.minY
                && frame.minX + min(frame.width, Self.width(of: label)) > leftEdge - fade
            guard under, frame.width > 0 else {
                label.layer?.mask = nil
                continue
            }
            label.wantsLayer = true
            let mask = (label.layer?.mask as? CAGradientLayer) ?? CAGradientLayer()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            mask.frame = label.layer?.bounds ?? .zero
            mask.startPoint = CGPoint(x: 0, y: 0.5)
            mask.endPoint = CGPoint(x: 1, y: 0.5)
            mask.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
            let end = min(1, max(0, (leftEdge - 2 - frame.minX) / frame.width))
            let start = min(end, max(0, (leftEdge - 2 - fade - frame.minX) / frame.width))
            mask.locations = [0, NSNumber(value: Double(start)), NSNumber(value: Double(end))]
            label.layer?.mask = mask
            CATransaction.commit()
        }
    }

    /// The states that are asking for a person, as opposed to reporting one. The
    /// card border and the attention glyph use ONE predicate, so a row can never
    /// have an edge treatment saying "look here" and no glyph, or the reverse.
    static func isAttention(_ row: AgentInboxRow?, now: Date) -> Bool {
        guard let row else { return false }
        if isUnseen(row) { return true }
        switch row.state {
        case .working, .approval, .input, .failed: return true
        case .ready: return false
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // `NSTextField.textColor` is a RESOLVED colour, so the cell repaints its own
        // text rather than the list reloading the table to fix it.
        applyColours()
        decorations.needsDisplay = true
        if characterSize != nil, let now = shown?.now { applyCharacter(now: max(now, Date())) }
    }

    @objc private func disclosureClicked() { onToggleDisclosure?() }
    @objc private func settleNudgeClicked() { onSettleNudge?() }

    var showsSettleNudge: Bool { !settleNudge.isHidden }
    var isSettleNudgeShownForQA: Bool { !settleNudge.isHidden && onSettleNudge != nil }
    #if ARRAY_FILM
    /// Film build only: the fold triangle a pointer clicks (nil while it is hidden).
    var filmDisclosureButton: NSView? { disclosureButton.isHidden ? nil : disclosureButton }
    var filmMoveHereButton: NSView? { hoverMoveHere.isHidden ? nil : hoverMoveHere }
    var filmWhereMarkerRect: NSRect? {
        guard !whereLabel.isHidden, !whereLabel.stringValue.isEmpty else { return nil }
        return whereIcon.convert(whereIcon.bounds, to: self).union(whereLabel.convert(whereLabel.bounds, to: self))
    }
    #endif
    /// The host label and its glyph (`⌸ tmux`), in this cell's coordinates: a
    /// right-click there opens the host's menu (.plans/87). nil without one.
    var whereMarkerRect: NSRect? {
        guard !whereLabel.isHidden, !whereLabel.stringValue.isEmpty else { return nil }
        return whereIcon.convert(whereIcon.bounds, to: self).union(whereLabel.convert(whereLabel.bounds, to: self))
    }
    var settleNudgeTitleForQA: String { settleNudge.title }
    @objc private func hoverSnoozeClicked() { onHoverSnooze?() }
    @objc private func hoverSettleClicked() { onHoverSettle?() }
    @objc private func hoverShareClicked() { onHoverShare?() }
    /// Hover witness: every text label's frame in the card, and which of them
    /// are faded under the actions. Hover must change neither the frames nor the
    /// truncation they imply.
    var qaTextFramesForQA: [String: NSRect] {
        var frames: [String: NSRect] = [:]
        for (name, label) in [("title", titleLabel), ("branch", branchLabel), ("tail", tailLabel),
                              ("workspace", workspaceLabel), ("placement", placementLabel),
                              ("where", whereLabel)] where !label.isHidden {
            frames[name] = label.frame
        }
        return frames
    }
    var qaFadedLabelsForQA: [String] {
        [("title", titleLabel), ("branch", branchLabel), ("tail", tailLabel),
         ("workspace", workspaceLabel), ("placement", placementLabel), ("where", whereLabel)]
            .filter { $0.1.layer?.mask != nil }.map { $0.0 }
    }
    var qaVisibleActionFramesForQA: [NSRect] {
        [hoverSettle, hoverSnooze, hoverShare, hoverHide, hoverCopy, hoverMoveHere, hoverPopOut, hoverStop]
            .filter { !$0.isHidden }.map { $0.frame }
    }
    var hoverShareButtonForQA: NSView? { hoverShare.isHidden ? nil : hoverShare }
    var settleNudgeViewForQA: NSView? { settleNudge.isHidden ? nil : settleNudge }
    @objc private func hoverMoveHereClicked() { onHoverMoveHere?() }
    @objc private func hoverCopyClicked() { onHoverCopy?() }
    @objc private func hoverHideClicked() { onHoverHide?() }

    /// A session from another app's hover actions; nil hides one.
    func configureExternalActions(moveHere: (() -> Void)?, copy: (() -> Void)?, hide: (() -> Void)?,
                                  hideHelp: String = "Hide from the sidebar") {
        onHoverMoveHere = moveHere
        onHoverCopy = copy
        onHoverHide = hide
        hoverHide.toolTip = hideHelp
        // A selected row keeps its × (.plans/87), so a change of action repaints it.
        setHoverActionsShown(hoverActionsHovered)
    }

    /// Dim a revealed hidden row and turn its × into an eye `Show` pill, or put
    /// both back. Touches nothing unless the state changes, so the peek's alpha
    /// and the list's row motion keep theirs.
    func setRevealedHidden(_ revealed: Bool) {
        guard revealed != isRevealedHidden else { return }
        isRevealedHidden = revealed
        let metaSize = Typography.style(for: .label).size
        hoverHide.image = NSImage(systemSymbolName: revealed ? "eye" : "xmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: metaSize - 2, weight: .semibold))
        hoverHide.image?.isTemplate = true
        hoverHide.title = revealed ? "Show" : ""
        hoverHide.setAccessibilityLabel(revealed ? "Show" : "Hide")
        let alpha = revealed ? Self.revealedHiddenAlpha : peekAlpha
        for view in subviews where view !== card { view.alphaValue = alpha }
        for view in card.subviews where view !== hoverHide { view.alphaValue = revealed ? alpha : 1 }
        // The words carry the row's emphasis; re-derive them with the dim folded in.
        if let emphasis = shown?.emphasis {
            let text = CGFloat(emphasis.textOpacity) * contentDim
            for label in [placementLabel, titleLabel, branchLabel, modelLabel, selfReportLabel] { label.alphaValue = text }
            stateLabel.alphaValue = CGFloat(emphasis.accentOpacity) * contentDim
            decorations.alphaValue = CGFloat(emphasis.accentOpacity) * contentDim
        }
        setHoverActionsShown(hoverActionsHovered)
        needsLayout = true
    }

    /// Presses the hover × through its own target/action.
    func clickHoverSnoozeForQA() -> Bool {
        guard !hoverSnooze.isHidden else { return false }
        hoverSnooze.performClick(nil)
        return true
    }

    func clickHoverHideForQA() -> Bool {
        guard !hoverHide.isHidden else { return false }
        hoverHide.performClick(nil)
        return true
    }

    /// Which hover actions this row offers; nil hides one. Set by the list, which
    /// owns the action predicates, after every `apply`.
    func configureHoverActions(snooze: (() -> Void)?, settle: (() -> Void)?, share: (() -> Void)? = nil) {
        configureHoverButton(hoverSnooze, symbol: "clock", label: "Snooze")
        configureHoverButton(hoverSettle, symbol: "tray.and.arrow.down", label: "Settle")
        onHoverSnooze = snooze
        onHoverSettle = settle
        onHoverShare = share
    }

    /// A closed tile retains the normal row and its existing action controls.
    /// Helpers already have Pop out/Stop; a lead uses these two card buttons.
    func configureClosedTileActions(bringBack: (() -> Void)?, stop: (() -> Void)?) {
        onHoverSnooze = stop
        onHoverSettle = bringBack
        onHoverShare = nil
        configureHoverButton(hoverSnooze, symbol: "stop.fill", label: "Stop")
        configureHoverButton(hoverSettle, symbol: "arrow.uturn.backward", label: "Bring back to canvas")
    }

    private func configureHoverButton(_ button: InboxRowHoverActionButton, symbol: String, label: String) {
        guard button.toolTip != label else { return }
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: Typography.style(for: .label).size - 2, weight: .semibold))
        button.image?.isTemplate = true
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }

    /// Cross-fade the status slot and the actions over 150ms (instant under Reduce
    /// Motion). Only the actions the row offers ever appear.
    private func setHoverActionsShown(_ shown: Bool) {
        defer { reconcileOptionalChrome() }
        if isSubagentRow {
            let popOn = shown && onHoverPopOut != nil
            let stopOn = shown && onHoverStop != nil
            hoverActionsShown = popOn || stopOn
            for (button, on) in [(hoverPopOut, popOn), (hoverStop, stopOn)] {
                button.isHidden = !on
                button.alphaValue = on ? 1 : 0
            }
            for button in [hoverSnooze, hoverSettle, hoverShare, hoverMoveHere, hoverCopy, hoverHide] {
                button.isHidden = true
            }
            needsLayout = true
            return
        }
        for button in [hoverPopOut, hoverStop] { button.isHidden = true }
        let snoozeOn = (shown || card.isSelected) && onHoverSnooze != nil
        // The nudge IS the settle action while it shows; a second one beside it
        // is the duplicate the first version drew.
        let settleOn = shown && onHoverSettle != nil && settleNudge.isHidden
        let shareOn = shown && onHoverShare != nil
        let any = snoozeOn || settleOn || shareOn
        let moveOn = shown && onHoverMoveHere != nil
        let copyOn = shown && onHoverCopy != nil
        // The × stays on a selected row as well as a hovered one, and a revealed
        // hidden row always shows its Show (.plans/87).
        let hideOn = (shown || card.isSelected || isRevealedHidden) && onHoverHide != nil
        if hoverMoveHere.isHidden == moveOn || hoverCopy.isHidden == copyOn || hoverHide.isHidden == hideOn {
            hoverMoveHere.isHidden = !moveOn
            hoverCopy.isHidden = !copyOn
            hoverHide.isHidden = !hideOn
            needsLayout = true
        }
        hoverActionsShown = any || moveOn || copyOn || hideOn
        let wasShown = !hoverSnooze.isHidden || !hoverSettle.isHidden || !hoverShare.isHidden
        // Shown before fading in; hidden only once faded out, so a leaving
        // pointer never blinks the corner empty.
        if snoozeOn { hoverSnooze.isHidden = false }
        if settleOn { hoverSettle.isHidden = false }
        if shareOn { hoverShare.isHidden = false }
        if any != wasShown { needsLayout = true }
        let apply = {
            self.hoverSnooze.alphaValue = snoozeOn ? 1 : 0
            self.hoverSettle.alphaValue = settleOn ? 1 : 0
            self.hoverShare.alphaValue = shareOn ? 1 : 0
            self.decorations.setMarkVisible(!any, animated: false)
        }
        if prefersReducedMotion() || window == nil {
            apply()
            if !any { finishHoverFade() }
        } else {
            decorations.setMarkVisible(!any, animated: true)
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = AgentInboxCardView.fillFadeDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                context.allowsImplicitAnimation = true
                self.hoverSnooze.animator().alphaValue = snoozeOn ? 1 : 0
                self.hoverSettle.animator().alphaValue = settleOn ? 1 : 0
                self.hoverShare.animator().alphaValue = shareOn ? 1 : 0
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated { if !any { self?.finishHoverFade() } }
            })
        }
    }

    /// Hide the actions once their fade-out lands, unless hover came back.
    private func finishHoverFade() {
        defer { reconcileOptionalChrome() }
        if !(hoverActionsShown && onHoverSnooze != nil) { hoverSnooze.isHidden = true }
        if !(hoverActionsShown && onHoverSettle != nil && settleNudge.isHidden) { hoverSettle.isHidden = true }
        if !(hoverActionsShown && onHoverShare != nil) { hoverShare.isHidden = true }
        needsLayout = true
    }

    func showSettleNudge(_ shown: Bool, onSettle: (() -> Void)?) {
        onSettleNudge = shown ? onSettle : nil
        guard settleNudge.isHidden == shown else { return }
        settleNudge.isHidden = !shown
        reconcileOptionalChrome()
        needsLayout = true
        guard shown, !prefersReducedMotion(), let layer = settleNudge.layer else { return }
        let slide = CABasicAnimation(keyPath: "transform.translation.x")
        slide.fromValue = 14
        slide.toValue = 0
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        let group = CAAnimationGroup()
        group.animations = [slide, fade]
        group.duration = 0.22
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(group, forKey: "settle-nudge-arrive")
    }

    func setProjectIcon(_ image: NSImage?, for rowID: UUID) {
        guard shown?.row.id == rowID, let image else { return }
        projectIcon.image = image
        projectIconInkRect = Self.metadataInkRect(of: image, scale: metadataRasterScale)
        projectIconInkCenterY = projectIconInkRect.midY
        projectIcon.contentTintColor = nil
        needsLayout = true
    }

    // MARK: AgentInboxRowCell

    func updateEmphasisInPlace(_ emphasis: RowEmphasis) -> Bool {
        guard let current = shown else { return false }
        guard current.emphasis != emphasis else { return true }
        shown?.emphasis = emphasis
        // The value lands now, so anything reading the row reads the new state;
        // only the presentation fades. The state word's alpha belongs to the
        // hover crossfade that follows.
        let fades = !prefersReducedMotion() && window != nil
        for label in [placementLabel, titleLabel, branchLabel, modelLabel, selfReportLabel] {
            Self.setAlpha(label, CGFloat(emphasis.textOpacity) * contentDim, fading: fades)
        }
        Self.setAlpha(decorations, CGFloat(emphasis.accentOpacity) * contentDim, fading: fades)
        return true
    }

    private static func setAlpha(_ view: NSView, _ alpha: CGFloat, fading: Bool) {
        let presented = view.layer?.presentation()?.opacity ?? Float(view.alphaValue)
        view.alphaValue = alpha
        guard fading, let layer = view.layer, presented != Float(alpha) else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = presented
        fade.toValue = Float(alpha)
        fade.duration = AgentInboxCardView.fillFadeDuration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(fade, forKey: "emphasis")
    }

    func contentPresentationForQA(in destination: CALayer, cardBounds: Bool = false) -> CGRect? {
        guard let presentation = (cardBounds ? card.layer : titleLabel.layer)?.presentation() else { return nil }
        var frame = presentation.convert(presentation.bounds, to: destination)
        if cardBounds {
            var ancestor = presentation.superlayer
            while let layer = ancestor, layer !== destination {
                if layer.masksToBounds { frame = frame.intersection(layer.convert(layer.bounds, to: destination)) }
                ancestor = layer.superlayer
            }
        }
        return frame
    }

    func clearSelectionForFold() {
        shown?.isSelected = false
        card.isSelected = false
    }

    func applyInteraction(_ interaction: RowInteraction) {
        card.isPressed = interaction.isPressed
        card.isHovered = interaction.isHovered
        card.isRouteActive = interaction.isRouteActive
        card.isIndicatorWorking = interaction.isIndicatorWorking
        card.indicatorMoves = interaction.indicatorMoves
        card.hasKeyboardFocus = interaction.hasKeyboardFocus
        hoverActionsHovered = interaction.isHovered
        setHoverActionsShown(interaction.isHovered)
        if interaction.isHovered != deckHovered {
            deckHovered = interaction.isHovered
            poseDeck(animated: window != nil)
        }
    }

    // MARK: Deck breathe

    /// Pose the card (a 1pt lift) and, for a folded parent, the deck behind it.
    /// Reduce Motion poses nothing: the fill's cross-fade is the whole answer.
    private func poseDeck(animated: Bool) {
        // Plan 106: a lead and its subagents are one flat card; nothing lifts.
        let moves = deckHovered && !reducesHoverMotion() && !proposal.isTwoLine
        let deck = moves ? shown.map { InboxGroupBackgroundView.Deck.pose(for: $0.row.id) } : nil
        if let layer = card.layer {
            // Up is -y in this flipped cell's layer space.
            InboxGroupBackgroundView.spring(
                layer, to: CATransform3DMakeTranslation(0, -(deck?.lift ?? 0), 0),
                rising: deck != nil, delay: 0, animated: animated && moves == deckHovered)
        }
        groupBackground.setDeck(deck, animated: animated && moves == deckHovered)
    }

    /// Land the deck on its current target now, without a spring — for a list
    /// scrolling under the pointer, and to re-read Reduce Motion.
    func snapDeck() { poseDeck(animated: false) }

    /// The resting pose, at once: what a fold photographs.
    func restDeck() {
        deckHovered = false
        poseDeck(animated: false)
    }


    /// Whether a hover transition is animating right now: the card's fill or the
    /// status slot's crossfade. False when the change snapped.
    /// Whether hover is animating rather than snapping: the card's fill, and —
    /// when the row has hover actions — their fade with the provider mark's.
    var qaHoverFadeInFlightForQA: Bool {
        let fill = card.layer?.animation(forKey: AgentInboxCardView.fillFadeKey) != nil
        let hasActions = onHoverSnooze != nil || (onHoverSettle != nil && settleNudge.isHidden)
        guard hasActions else { return fill }
        return fill && ([hoverSnooze, hoverSettle].contains { $0.layer?.animationKeys()?.isEmpty == false }
            || decorations.qaMarkFadingForQA)
    }
    /// Hover never touches the status slot: what the agent is doing stays read.
    var qaStatusAlphasForQA: [CGFloat] { [stateLabel.alphaValue, statusGlyph.alphaValue, throbber?.alphaValue ?? 1] }
    var qaFillFadeInFlightForQA: Bool {
        card.layer?.animation(forKey: AgentInboxCardView.fillFadeKey) != nil
    }
    /// Whether the hover actions are what the status slot shows right now.
    var qaHoverActionsShown: Bool { hoverActionsShown }
    var qaHoverActionTitles: [String] {
        [hoverSnooze, hoverSettle, hoverMoveHere, hoverCopy, hoverHide].filter { !$0.isHidden }
            .compactMap { $0.accessibilityLabel() }
    }
    /// The where marker as drawn: its text, and whether it sits clear of the
    /// project name on the same line.
    var qaWhereMarker: (text: String, frame: NSRect, placementFrame: NSRect, iconInkCenterDelta: CGFloat, projectIconOpticalCenterDelta: CGFloat)? {
        guard !whereLabel.isHidden else { return nil }
        let ink = qaMetadataInkGeometry
        let iconDelta = (ink["origin"]?.midY ?? .nan) - (ink["folder"]?.midY ?? .nan)
        return (whereLabel.stringValue, whereLabel.frame, placementLabel.frame,
                iconDelta, qaProjectOpticalCenterDeltaForQA)
    }
    /// Actual rendered ink in the card's native (bottom-up) coordinates.
    /// A declared NSImage baseline cannot establish alignment with visible text.
    var qaMetadataInkGeometry: [String: NSRect] {
        var result: [String: NSRect] = [:]
        for (key, view) in [("folder", projectIcon as NSView), ("project", placementLabel),
                            ("origin", whereIcon), ("originText", whereLabel)] {
            if let ink = qaRenderedInk(view) { result[key] = ink }
        }
        if let centre = qaLineCentre(of: placementLabel) {
            result["opticalCentre"] = NSRect(x: 0, y: centre, width: 0, height: 0)
        }
        return result
    }

    /// One icon on the card and the line it sits on, both read off the render.
    struct IconInkForQA {
        let name: String
        /// The icon's ink midY, card coordinates (bottom-up).
        let inkMidY: CGFloat
        /// The x-height centre of the line's RENDERED text, card coordinates.
        let lineCentreY: CGFloat
        let neighbour: String
        var horizontalDelta: CGFloat? = nil
        var delta: CGFloat { inkMidY - lineCentreY }
    }

    /// Every visible icon on the card against the rendered x-height of its own
    /// line's text — never the cached reference layout used. The gyro is the one
    /// icon read by its box: it is point-symmetric about its orbit centre and its
    /// nodes are mid-flight in any one frame.
    func qaIconAlignmentForQA() -> [IconInkForQA] {
        layoutSubtreeIfNeeded()
        func line(_ labels: [NSTextField]) -> (centre: CGFloat, text: String)? {
            for label in labels where !label.isHidden && !label.stringValue.isEmpty {
                if let centre = qaLineCentre(of: label) { return (centre, label.stringValue) }
            }
            return nil
        }
        var out: [IconInkForQA] = []
        func add(_ name: String, _ ink: CGFloat?, _ line: (centre: CGFloat, text: String)?) {
            guard let ink, let line else { return }
            out.append(IconInkForQA(name: name, inkMidY: ink, lineCentreY: line.centre, neighbour: line.text))
        }
        // Plan 106: two lines — the status glyph on the title's, the folder, the
        // where marker and the actions on the project's.
        let twoLine = proposal.isTwoLine
        let top = twoLine ? line([titleLabel, stateLabel]) : line([placementLabel, whereLabel, stateLabel])
        let title = line([titleLabel])
        let metadata = twoLine ? line([placementLabel, whereLabel, tailLabel, branchLabel]) : top
        let detail = twoLine ? metadata : line([selfReportLabel, branchLabel, modelLabel])
        if !statusGlyph.isHidden, statusGlyph.symbol != nil {
            add("status \(statusGlyph.symbol ?? "")", qaRenderedInk(statusGlyph)?.midY, top)
        }
        if let throbber { add("gyro (orbit centre)", throbber.frame.midY, top) }
        add("folder", projectIcon.image == nil ? nil : qaRenderedInk(projectIcon)?.midY, metadata)
        add("where", whereIcon.isHidden ? nil : qaRenderedInk(whereIcon)?.midY, metadata)
        func pillIcon(_ pill: InboxSettleNudgeButton) -> CGFloat? {
            guard !pill.isHidden, let rect = pill.cell?.imageRect(forBounds: pill.bounds) else { return nil }
            // The capsule's fill is ink too; measure the glyph without it.
            let fill = pill.layer?.backgroundColor
            pill.layer?.backgroundColor = nil
            defer { pill.layer?.backgroundColor = fill }
            guard let ink = InkProbe.ink(of: pill, scale: metadataRasterScale, in: rect.insetBy(dx: -1, dy: -1))
            else { return nil }
            return pill.frame.maxY - ink.midY
        }
        let actionIcons = [("hover snooze", hoverSnooze), ("hover settle", hoverSettle),
                           (isRevealedHidden ? "hover show" : "hover hide", hoverHide),
                           ("copy icon", hoverCopy), ("move icon", hoverMoveHere)]
        for (name, button) in actionIcons where !button.isHidden {
            add(name, pillIcon(button), detail)
            // Icon-only capsules centre on their hit target. Labelled capsules
            // centre the glyph within the image slot beside their text.
            let fill = button.layer?.backgroundColor
            button.layer?.backgroundColor = nil
            defer { button.layer?.backgroundColor = fill }
            guard let index = out.lastIndex(where: { $0.name == name }) else { continue }
            if button.title.isEmpty {
                if let ink = InkProbe.ink(of: button, scale: metadataRasterScale) {
                    out[index].horizontalDelta = ink.midX - button.bounds.midX
                }
            } else if let slot = button.cell?.imageRect(forBounds: button.bounds),
                      let ink = InkProbe.ink(of: button, scale: metadataRasterScale,
                                            in: slot.insetBy(dx: -1, dy: -1)) {
                out[index].horizontalDelta = ink.midX - slot.midX
            }
        }
        add("settle nudge icon", pillIcon(settleNudge), twoLine ? metadata : top)
        func decoration(_ slot: NSRect?) -> CGFloat? {
            guard let slot,
                  let ink = InkProbe.ink(of: decorations, scale: metadataRasterScale, in: slot.insetBy(dx: -1, dy: -1))
            else { return nil }
            return decorations.frame.maxY - ink.midY
        }
        add("identity dot", decoration(decorations.identityDot), title)
        add("branch", decorations.drawsBranchGlyph ? decoration(decorations.branchSlot) : nil, detail)
        add("provider mark", decorations.mark == nil ? nil : decoration(decorations.markSlot), detail)
        return out
    }

    private func qaRenderedInk(_ view: NSView) -> NSRect? {
        guard !view.isHidden, let ink = InkProbe.ink(of: view, scale: metadataRasterScale) else { return nil }
        return NSRect(x: view.frame.minX + ink.minX, y: view.frame.maxY - ink.maxY,
                      width: ink.width, height: ink.height)
    }

    /// The middle of a label's rendered x-height, card coordinates.
    private func qaLineCentre(of label: NSTextField) -> CGFloat? {
        guard let band = InkProbe.xHeightBand(of: label, scale: metadataRasterScale) else { return nil }
        return label.frame.maxY - (band.top + band.bottom) / 2
    }

    /// Presses a shown external action through its own target/action.
    func clickExternalActionForQA(_ action: InboxExternalSessionAction) -> Bool {
        let button: NSButton
        switch action {
        case .moveHere: button = hoverMoveHere
        case .copy: button = hoverCopy
        case .watch: return false
        }
        guard !button.isHidden else { return false }
        button.performClick(nil)
        return true
    }
    func clickHoverSettleForQA() -> Bool {
        guard !hoverSettle.isHidden else { return false }
        hoverSettle.performClick(nil)
        return true
    }

    /// Presses the "All set?" nudge through its own target/action.
    func clickSettleNudgeForQA() -> Bool {
        guard !settleNudge.isHidden else { return false }
        settleNudge.performClick(nil)
        return true
    }

    func setIncreasedContrast(_ enabled: Bool) { card.usesIncreasedContrast = enabled }

    var accessibilityStatusOwner: NSView { stateLabel }

    func showJumpHint(_ chord: String?) {
        jumpHint.show(chord)
        if chord == nil {
            jumpHint.removeFromSuperview()
        } else if jumpHint.superview == nil {
            addSubview(jumpHint)
        }
    }

    /// The agent this card last drew. A card lent from another row still shows
    /// that row's agent until it is applied again.
    var shownAgentID: UUID? { shown?.row.id }
    var pinFrameForQA: NSRect? { pinGlyph.isHidden ? nil : pinGlyph.convert(pinGlyph.bounds, to: self) }
    var qaAgentID: UUID? { shown?.row.id }
    var qaVariant: RowVariant? { shown?.row.variant }

    var qaGeometry: AgentInboxRowGeometryForQA {
        let labels = [
            inboxLabelGeometryForQA("project", label: placementLabel, in: self),
            inboxLabelGeometryForQA("title", label: titleLabel, in: self),
            inboxLabelGeometryForQA("state", label: stateLabel, in: self),
            inboxLabelGeometryForQA("branch", label: branchLabel, in: self),
            inboxLabelGeometryForQA("model", label: modelLabel, in: self),
        ]
        return AgentInboxRowGeometryForQA(
            agentID: shown?.row.id,
            state: shown?.row.state,
            variant: shown?.row.variant,
            elementFrames: [
                "cell": bounds,
                "card": card.convert(card.bounds, to: self),
                "project": labels[0].frame,
                "projectIcon": projectIcon.convert(projectIcon.bounds, to: self),
                "title": labels[1].frame,
                "state": labels[2].frame,
                "branch": labels[3].frame,
                "model": labels[4].frame,
                "bringBackAction": hoverSettle.convert(hoverSettle.bounds, to: self),
                "stopAction": hoverSnooze.convert(hoverSnooze.bounds, to: self),
                // Painted, so their frames come off the decoration layer rather
                // than off a view that does not exist.
                "statusGlyph": statusGlyph.isHidden
                    ? (throbber.map { $0.convert($0.bounds, to: self) } ?? .zero)
                    : statusGlyph.convert(statusGlyph.bounds, to: self),
                "providerMark": decorations.markSlot.map { decorations.convert($0, to: self) }
                    ?? .zero,
            ],
            labels: labels,
            paintedBorderWidth: card.layer.map { Double($0.borderWidth) },
            resolvedFill: card.layer?.backgroundColor,
            increasedContrast: card.qaUsesIncreasedContrast,
            surfaceRole: card.surfaceRole,
            paintedLines: card.qaPaintedLines,
            isFocusRingVisible: card.qaIsFocusRingVisible,
            accessibilityLabel: accessibilityLabel(),
            // 96 has no measured-fit tiers yet: every band is drawn at every width,
            // which is why the long-title rows in the review images truncate rather
            // than dropping their placement. That ladder is Phase 4, and reporting
            // a tier this cell does not implement would be a claim, not a fact.
            fitTier: nil,
            slimFitTier: nil
        )
    }

    var qaTitle: String { titleLabel.stringValue }
    var qaStateLabel: String { stateLabel.isHidden ? "" : stateLabel.stringValue }
    /// The compact card borrows the branch lane for a folded/capped child rollup.
    var qaMeta: String {
        guard let shown else { return "" }
        if shown.disclosure == .collapsed { return shown.rollup?.summary ?? "" }
        return shown.rollup?.cappedAttentionSummary ?? ""
    }
    var qaBranch: String { branchLabel.stringValue }
    /// Elapsed is part of the working state string, so there is no second label.
    var qaElapsed: String {
        guard let shown else { return "" }
        return AgentInboxCellView.elapsedText(Self.stateAge(shown.row, now: shown.now)) ?? ""
    }
    /// The status is a PAINTED glyph here, not a text label, so it is reported by
    /// its symbol name — the honest answer for a row that draws rather than writes.
    var qaGlyph: String { throbber != nil ? "throbber" : (statusGlyph.symbol ?? "") }
    /// Whether anything in this row is ANIMATING: a subview of the throbber's class
    /// or any layer carrying a `CAAnimation`. Only a working row's throbber may.
    /// Every view in the row whose layer carries an animation, with its keys.
    var qaAnimatingViewNames: [String] {
        var out: [String] = []
        func visit(_ view: NSView) {
            if let keys = view.layer?.animationKeys(), !keys.isEmpty { out.append("\(type(of: view)):\(keys)") }
            view.subviews.forEach(visit)
        }
        visit(self)
        return out
    }
    var qaAnimatingViewCount: Int {
        func count(_ view: NSView) -> Int {
            let own = (view is DualPlaneGyroTiltedThinkingIndicatorView ? 1 : 0)
                + ((view.layer?.animationKeys()?.isEmpty == false) ? 1 : 0)
            return own + view.subviews.reduce(0) { $0 + count($1) }
        }
        return count(self)
    }
    /// The row's throbber, read off the view it actually installed: nil / 0 when
    /// the row is not drawing one.
    var qaThrobberPhaseOffset: CGFloat? { qaThrobber?.qaPhaseOffset }
    var qaThrobberActiveAnimationCount: Int { qaThrobber?.qaActiveAnimationCount ?? 0 }
    func qaThrobberPresentedPhase(at time: CFTimeInterval) -> CGFloat? {
        qaThrobber?.qaPresentedPhase(at: time)
    }
    private var qaThrobber: DualPlaneGyroTiltedThinkingIndicatorView? {
        func find(_ view: NSView) -> DualPlaneGyroTiltedThinkingIndicatorView? {
            if let gyro = view as? DualPlaneGyroTiltedThinkingIndicatorView { return gyro }
            for subview in view.subviews { if let gyro = find(subview) { return gyro } }
            return nil
        }
        return find(self)
    }
    /// Whether the escalated review mark is actually animating right now — the one
    /// fact about rule 2 that a still image cannot carry.
    var qaIsPulsingForQA: Bool { statusGlyph.isPulsing }
    var qaProviderGlyph: String {
        if decorations.mark != nil { return "mark" }
        return modelLabel.isHidden ? "" : modelLabel.stringValue
    }
    var qaProject: String { placementLabel.stringValue }
    var qaProjectOpticalCenterDeltaForQA: CGFloat {
        guard let folder = qaMetadataInkGeometry["folder"],
              let cap = qaMetadataInkGeometry["opticalCentre"] else { return 0 }
        return folder.midY - cap.minY
    }
    var qaTextAlpha: Double { Double(titleLabel.alphaValue) }
    var qaAccentAlpha: Double { Double(stateLabel.alphaValue) }
    var qaGlyphAlpha: Double { Double(statusGlyph.alphaValue) }
    var qaIndent: Double { indent }
    // Ticket: .plans/0721-subagents-handoff.md
    /// The connector this row actually painted, and the rect the card actually got
    /// — both read off the laid-out views, so a witness measures the render.
    var qaSpineSegmentsForQA: [InboxSpineSegment] { spine.qaSegmentsForQA }
    var qaCardFrameForQA: NSRect { card.convert(card.bounds, to: self) }
    /// Hover's pill: its target opacity and its frame.
    var qaHoverMarkOpacity: Float { card.qaHoverMarkOpacity }
    var qaHoverMarkFrame: CGRect? { card.qaHoverMarkFrame.map { card.convert($0, to: self) } }
    var qaCardFill: CGColor? { card.layer?.backgroundColor }
    var qaCardSurfaceRole: SidebarSurfaceRole { card.surfaceRole }
    /// Everything selection and the style decide on this card, hover excluded.
    var qaStyleTruth: String { card.qaStyleTruth }
    var qaDisclosureFrameForQA: NSRect? {
        disclosureButton.isHidden
            ? nil : disclosureButton.convert(disclosureButton.bounds, to: self)
    }
    var qaTitleFrameForQA: NSRect { titleLabel.convert(titleLabel.bounds, to: self) }
    /// The actual metadata slots, in cell coordinates, for hit-target witnesses.
    var qaProjectIconImageForQA: NSImage? { projectIcon.image }

    var qaLeadingMetadataFramesForQA: [String: NSRect] {
        var frames = ["project": placementLabel.convert(placementLabel.bounds, to: self)]
        if projectIcon.image != nil { frames["project icon"] = projectIcon.convert(projectIcon.bounds, to: self) }
        if workspaceTreatmentForQA == .iconBadge, let slot = decorations.workspaceSlot {
            frames["project container"] = decorations.convert(slot, to: self)
        }
        // Plan 106: the running glyph sits at the end of line 1, not before the project.
        guard !proposal.isTwoLine else { return frames }
        if let throbber { frames["status"] = throbber.convert(throbber.bounds, to: self) }
        else if !statusGlyph.isHidden { frames["status"] = statusGlyph.convert(statusGlyph.bounds, to: self) }
        return frames
    }

    /// The identity dot as painted, in this cell's coordinates, or nil.
    var qaIdentityDotForQA: (frame: NSRect, colour: NSColor)? {
        guard let slot = decorations.identityDot, let colour = decorations.identityDotColour else { return nil }
        return (decorations.convert(slot, to: self), colour)
    }
    /// The model-id tooltips this row registers: the whole-layer one (must be
    /// nil — it spanned the title) and the provider-mark rect, in cell space.
    var qaDecorationsToolTipForQA: String? { decorations.toolTip }
    var qaMarkToolTipRectForQA: NSRect? { markToolTipRect }

    /// The settle nudge as drawn, and the fill it paints in each of its states —
    /// read by driving the button's own pointer and press inputs. nil when hidden.
    struct SettleNudgeForQA {
        let frame: NSRect
        let titleLabelFrame: NSRect
        let cardFrame: NSRect
        /// Band 1 — the placement/state line — in this cell's coordinates.
        let metaBand: NSRect
        /// The x-height centre of the meta line's RENDERED text, cell coordinates.
        let metaLineCentreY: CGFloat?
        let title: String
        let font: NSFont?
        let metaFont: NSFont?
        let bounds: NSRect
        let imageRect: NSRect
        let titleRect: NSRect
        let textWidth: CGFloat
        let restingFill: CGColor?
        let hoverFill: CGColor?
        let pressedFill: CGColor?
        let focusRingType: NSFocusRingType
        let accessibilityLabel: String?
    }

    func settleNudgeForQA() -> SettleNudgeForQA? {
        guard !settleNudge.isHidden else { return nil }
        let bounds = settleNudge.bounds
        let resting = settleNudge.layer?.backgroundColor
        settleNudge.isPointerInside = true
        let hover = settleNudge.layer?.backgroundColor
        settleNudge.isPointerInside = false
        settleNudge.highlight(true)
        let pressed = settleNudge.layer?.backgroundColor
        settleNudge.highlight(false)
        let cardFrame = card.convert(card.bounds, to: self)
        return SettleNudgeForQA(
            frame: settleNudge.convert(bounds, to: self),
            titleLabelFrame: titleLabel.convert(titleLabel.bounds, to: self),
            cardFrame: cardFrame,
            metaBand: NSRect(x: cardFrame.minX, y: cardFrame.minY + proposal.insetV,
                             width: cardFrame.width, height: proposal.bandTop),
            metaLineCentreY: [placementLabel, stateLabel]
                .first { !$0.isHidden && !$0.stringValue.isEmpty }
                .flatMap(qaLineCentre(of:))
                .map { card.convert(NSPoint(x: 0, y: $0), to: self).y },
            title: settleNudge.title,
            font: settleNudge.font,
            metaFont: stateLabel.font,
            bounds: bounds,
            imageRect: settleNudge.cell?.imageRect(forBounds: bounds) ?? .zero,
            titleRect: settleNudge.cell?.titleRect(forBounds: bounds) ?? .zero,
            textWidth: ceil(settleNudge.attributedTitle.size().width),
            restingFill: resting, hoverFill: hover, pressedFill: pressed,
            focusRingType: settleNudge.focusRingType,
            accessibilityLabel: settleNudge.accessibilityLabel())
    }
    var qaNestingForQA: InboxNesting { nesting }
    var qaGroupBackgroundVisibleForQA: Bool { groupBackground.qaIsVisibleForQA }
    /// The deck as posed: the card's model transform, the front sheet's and the
    /// tucked cards' (front to back), the tucked cards' on-screen boxes in this
    /// cell's coordinates, and how many of its layers are mid-spring.
    var qaDeckScaleForQA: CGFloat { groupBackground.deckScale }
    /// Whether any part of the deck is out of its resting pose, as a
    /// photograph of the layers would show it.
    var qaDeckIsPosedForQA: Bool {
        let deck = qaDeckForQA
        return !CATransform3DIsIdentity(deck.card) || !deck.sheets.allSatisfy(CATransform3DIsIdentity)
    }
    var qaDeckForQA: (card: CATransform3D, sheets: [CATransform3D], tuckedBoxes: [NSRect], springs: Int) {
        let springs = groupBackground.qaDeckAnimationCountForQA
            + (card.layer?.animation(forKey: InboxGroupBackgroundView.deckAnimationKey) == nil ? 0 : 1)
        return (card.layer?.transform ?? CATransform3DIdentity,
                groupBackground.qaDeckTransformsForQA,
                groupBackground.qaTuckedBoundingRectsForQA.map { groupBackground.convert($0, to: self) },
                springs)
    }
    /// The group wash as painted, in this cell's coordinates; nil when the row
    /// is not part of a group.
    var qaWashRectForQA: NSRect? {
        groupBackground.qaIsVisibleForQA
            ? groupBackground.convert(groupBackground.washRect, to: self) : nil
    }
    /// The tucked cards as drawn, in the CELL's coordinates, and the card's frame.
    var qaTuckedCardsForQA: (count: Int, rects: [NSRect], card: NSRect) {
        (groupBackground.qaTuckedCardsForQA,
         groupBackground.tuckedCardRects.map { groupBackground.convert($0, to: self) }, card.frame)
    }
    var qaGroupBackgroundCornersForQA: (top: Bool, bottom: Bool) {
        (groupBackground.qaRoundsTopForQA, groupBackground.qaRoundsBottomForQA)
    }
    /// The fold button, when this row is a parent.
    var qaFoldControlForQA: InboxSwarmFoldControl? { disclosureButton.isHidden ? nil : disclosureButton }
    var qaDisclosureGlyph: String { disclosureButton.qaGlyph }
    var qaDisclosureTitle: String { disclosureButton.qaTitle }
    var qaJumpHint: String { jumpHint.qaChord }
    var qaJumpHintGeometry: (pill: NSRect, label: NSRect) {
        layoutSubtreeIfNeeded()
        jumpHint.layoutSubtreeIfNeeded()
        return (jumpHint.frame, jumpHint.convert(jumpHint.qaLabelFrame, to: self))
    }
    var qaJumpHintHitTestPassesThrough: Bool {
        jumpHint.hitTest(NSPoint(x: jumpHint.bounds.midX, y: jumpHint.bounds.midY)) == nil
    }
    var qaStatusFrame: NSRect { stateLabel.convert(stateLabel.bounds, to: self) }
    var qaStatusFontForQA: NSFont? { stateLabel.font }
    var qaProviderMarkColourForQA: NSColor { decorations.markColour }
    var titleFrame: NSRect { titleLabel.convert(titleLabel.bounds, to: self) }

    func acceptsRenameDoubleClick(at point: NSPoint) -> Bool {
        guard bounds.contains(point) else { return false }
        if !settleNudge.isHidden,
           settleNudge.convert(settleNudge.bounds, to: self).contains(point) { return false }
        guard !disclosureButton.isHidden, disclosureButton.isDescendant(of: self) else {
            return true
        }
        return !disclosureButton.convert(disclosureButton.bounds, to: self).contains(point)
    }

    var renameNestedControlFrameForQA: NSRect? {
        guard !disclosureButton.isHidden else { return nil }
        return disclosureButton.convert(disclosureButton.bounds, to: self)
    }

    @discardableResult
    func clickDisclosureForQA() -> Bool {
        guard !disclosureButton.isHidden else { return false }
        disclosureButton.performClick(nil)
        return true
    }
}

// MARK: - The status glyph

/// The leading attention mark, and the only thing on a resting row that can move.
///
/// A view rather than another painted decoration for exactly one reason: rule 2's
/// escalation is a pulse, and you cannot animate a rectangle inside somebody else's
/// `draw(_:)`. Everything else the row decorates with — the branch glyph, the
/// provider mark, the card edge — stays painted.
///
/// THE PULSE IS DELIBERATELY SLOW. 2.0 s per cycle is about 0.5 Hz, far below the
/// 3 Hz where flashing becomes a seizure risk, and it bottoms out at 0.4 rather
/// than 0 so the mark never disappears — a glyph that vanishes reads as a
/// rendering fault, not as insistence. It is also rare by construction: only a
/// finished row nobody has looked at for ten minutes gets one.
@MainActor
final class StatusGlyphView: NSView {
    var symbol: String? { didSet { needsDisplay = true } }
    var colour = TextToken.textPrimary.color.nsColor(for: TokenTheme.light) {
        didSet { needsDisplay = true }
    }
    var inkFraction: CGFloat = InkAlignedSymbol.inkTargetFraction {
        didSet { needsDisplay = true }
    }
    var alignment: InkAlignedSymbol.Alignment = .leadingEdge {
        didSet { needsDisplay = true }
    }
    private(set) var isPulsing = false

    private static let animationKey = "reviewPulse"
    private static let period: CFTimeInterval = 2.0
    private static let floorOpacity: Float = 0.4

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    /// Decoration only — the click belongs to the row.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setPulsing(_ pulsing: Bool) {
        guard pulsing != isPulsing else { return }
        isPulsing = pulsing
        guard pulsing else {
            layer?.removeAnimation(forKey: Self.animationKey)
            layer?.opacity = 1
            return
        }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1.0
        pulse.toValue = Self.floorOpacity
        pulse.duration = Self.period / 2
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer?.add(pulse, forKey: Self.animationKey)
    }

    /// A recycled cell must not inherit the previous row's pulse.
    override func prepareForReuse() {
        super.prepareForReuse()
        setPulsing(false)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let symbol else { return }
        InkAlignedSymbol.draw(
            symbol, in: bounds, colour: colour, alignment: alignment,
            flipped: isFlipped, fraction: inkFraction)
    }
}

// MARK: - Painted decorations

/// The row's three small images and its card border, in one drawing pass.
///
/// One view, not four: this layer draws the status glyph, the branch glyph, the
/// provider mark and the card edge. Rows are recycled by `NSTableView`, so every
/// subview is one more thing to lay out and reset on reuse, and a view per content
/// item is precisely the pattern `docs/internals/performance.md` blames for the
/// Markdown tile freezing the app for three releases.
@MainActor
private final class Decorations: NSView {
    static let branchSymbol = "arrow.triangle.branch"
    /// The lane's glyph: the branch, or the self-report line's own.
    var detailSymbol = branchSymbol
    var detailColour: NSColor?
    var branchSlot: NSRect?
    var drawsBranchGlyph = false
    var markSlot: NSRect?
    var mark: NSImage?
    var accent = TextToken.textPrimary.color.nsColor(for: TokenTheme.light)
    var muted = TextToken.textSecondary.color.nsColor(for: TokenTheme.light)
    var markColour = BrandToken.providerForeground.nsColor(for: TokenTheme.light)
    var border: SidebarRowAnatomy.Border = .none
    var borderWidth: CGFloat = 0
    var paintsBorder = false
    /// The agent's identity colour dot, beside the name. nil draws nothing.
    var identityDot: NSRect?
    var identityDotColour: NSColor?
    var workspaceColour: NSColor?
    var workspaceSlot: NSRect?
    var workspaceTreatment: AgentInbox96CellView.WorkspaceTreatment = .workspaceLabel
    /// Plan 106: a subagent's report result, "1 unconfirmed", in a small quiet pill.
    var reportPill: (rect: NSRect, text: String)?
    /// The pill's ink when it names a failure; nil is the quiet neutral.
    var reportPillColour: NSColor?
    var dark = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // Its own layer from the start: the character is a sublayer framed in the
        // cell's first layout, before anything has asked this view to draw.
        wantsLayer = true
        characterLayer.hostIsFlipped = isFlipped
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    /// Decoration only — every click belongs to the row beneath it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        if let colour = workspaceColour, let slot = workspaceSlot {
            let shape = NSBezierPath(roundedRect: slot,
                xRadius: workspaceTreatment == .outline || workspaceTreatment == .wash ? CGFloat(Radius.card) : 4,
                yRadius: workspaceTreatment == .outline || workspaceTreatment == .wash ? CGFloat(Radius.card) : 4)
            switch workspaceTreatment {
            case .outline:
                colour.withAlphaComponent(0.45).setStroke()
                shape.lineWidth = 1
                shape.stroke()
            case .wash, .iconBadge, .workspaceLabel:
                colour.withAlphaComponent(workspaceTreatment == .wash ? 0.055 : 0.12).setFill()
                shape.fill()
            case .projectText: break
            }
        }
        if paintsBorder { drawBorder() }
        if let pill = reportPill {
            let ink = reportPillColour ?? muted
            ink.withAlphaComponent(dark ? 0.16 : 0.1).setFill()
            NSBezierPath(roundedRect: pill.rect, xRadius: pill.rect.height / 2, yRadius: pill.rect.height / 2).fill()
            let font = AgentInbox96CellView.pillFont
            let size = (pill.text as NSString).size(withAttributes: [.font: font])
            (pill.text as NSString).draw(
                at: NSPoint(x: pill.rect.midX - size.width / 2, y: pill.rect.midY - size.height / 2),
                withAttributes: [.font: font, .foregroundColor: ink])
        }
        if let slot = identityDot, let identityDotColour {
            identityDotColour.setFill()
            NSBezierPath(ovalIn: slot).fill()
        }
        if let slot = branchSlot, drawsBranchGlyph {
            InkAlignedSymbol.draw(
                detailSymbol, in: slot, colour: detailColour ?? muted,
                alignment: .centred, flipped: isFlipped)
        }
        // Full-strength black in Aqua, white in Dark Aqua. The old secondary
        // colour at 85% made already-tiny vendor silhouettes needlessly faint.
        // §4.5's trademark question remains open — `brand-marks/PROVENANCE.md`.
        // Drawn into its own layer so hover can fade it under the row actions.
        refreshMarkLayer()
    }

    private let markLayer = CALayer()
    private var markRendered: (mark: NSImage, colour: NSColor, size: NSSize, scale: CGFloat)?
    /// Plan 110: the agent's character, just left of the provider mark. A layer of
    /// this view's own layer, framed by the cell's layout only when its slot moves,
    /// and stepped by the render server: it never asks this view to draw.
    let characterLayer = CharacterSpriteLayer()

    /// Frame the character, or take it away. Called from the cell's `layout()`.
    func setCharacterSlot(_ slot: NSRect?) {
        guard let host = layer else { return }
        if characterLayer.superlayer !== host { host.addSublayer(characterLayer) }
        let hidden = slot == nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if characterLayer.isHidden != hidden { characterLayer.isHidden = hidden }
        if let slot, characterLayer.frame != slot { characterLayer.frame = slot }
        CATransaction.commit()
        if slot != nil { characterLayer.refreshOrientation() }
    }

    private func refreshMarkLayer() {
        guard let host = layer else { return }
        if markLayer.superlayer !== host { host.addSublayer(markLayer) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let slot = markSlot, let mark else {
            markLayer.contents = nil
            markRendered = nil
            return
        }
        markLayer.frame = slot
        let scale = window?.backingScaleFactor ?? 2
        if let done = markRendered, done.mark === mark, done.colour == markColour,
           done.size == slot.size, done.scale == scale { return }
        let colour = markColour
        let image = NSImage(size: slot.size, flipped: false) { rect in
            InkAlignedSymbol.drawTinted(mark, in: rect, colour: colour, flipped: false)
            return true
        }
        markLayer.contentsScale = scale
        markLayer.contents = image.layerContents(forContentsScale: scale)
        markRendered = (mark, colour, slot.size, scale)
    }

    /// Fade the provider mark out from under the hover actions, and back.
    func setMarkVisible(_ visible: Bool, animated: Bool) {
        let target: Float = visible ? 1 : 0
        guard markLayer.opacity != target else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // The character fades with the mark: the hover actions take both their places.
        for faded in [markLayer, characterLayer as CALayer] {
            if animated {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = faded.presentation()?.opacity ?? faded.opacity
                fade.toValue = target
                fade.duration = AgentInboxCardView.fillFadeDuration
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                faded.add(fade, forKey: "mark.fade")
            }
            faded.opacity = target
        }
        CATransaction.commit()
    }
    var markOpacityForQA: Float { markLayer.opacity }
    var qaMarkFadingForQA: Bool { markLayer.animation(forKey: "mark.fade") != nil }

    /// The card-edge treatments. The dashed variant quotes
    /// `FocusBorderOverlayView.lineWidth` and `.dashPattern` rather than inventing
    /// a dash — which is also the argument against choosing it: on the canvas that
    /// exact dash already means "focused tile", and both surfaces are on screen at
    /// once.
    private func drawBorder() {
        let radius: CGFloat = 6
        switch border {
        case .none:
            return
        case .rail, .railThin:
            let rail = NSRect(x: 3, y: 6, width: borderWidth,
                              height: max(0, bounds.height - 12))
            accent.setFill()
            NSBezierPath(roundedRect: rail, xRadius: borderWidth / 2,
                         yRadius: borderWidth / 2).fill()
        case .outline, .dashed:
            let rect = bounds.insetBy(dx: borderWidth / 2, dy: borderWidth / 2)
            let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            path.lineWidth = borderWidth
            if border == .dashed {
                var pattern = FocusBorderOverlayView.dashPattern
                    .map { CGFloat($0.doubleValue) }
                path.setLineDash(&pattern, count: pattern.count, phase: 0)
            }
            accent.setStroke()
            path.stroke()
        case .bracket:
            let rect = bounds.insetBy(dx: borderWidth / 2, dy: borderWidth / 2)
            let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            path.lineWidth = borderWidth
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: NSRect(
                x: -borderWidth, y: -borderWidth, width: radius + 8,
                height: bounds.height + borderWidth * 2)).setClip()
            accent.setStroke()
            path.stroke()
            NSGraphicsContext.restoreGraphicsState()
        }
    }
}


/// Icon-only action using the same capsule, tracking and pressed states as
/// the sidebar's labelled action pills. The owning row applies its tokens.
typealias InboxRowHoverActionButton = InboxSettleNudgeButton

extension InboxSettleNudgeButton {
    convenience init(symbol: String, label: String) {
        self.init(frame: .zero)
        isBordered = false
        title = ""
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: Typography.style(for: .label).size - 2, weight: .semibold))
        image?.isTemplate = true
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyDown
        toolTip = label
        setAccessibilityLabel(label)
    }
}
