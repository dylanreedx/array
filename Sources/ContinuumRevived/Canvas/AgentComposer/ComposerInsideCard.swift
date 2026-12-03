import AppKit
import ContinuumRevivedAgentUI

/// Every agent composer as ONE object — the managed agent tile's and a shared
/// agent's guest strip alike (the "Inside" direction
/// Dylan picked in the 2026-12-01 composer bottom-row round, N1/N2/N4/N19):
/// the editor on top and its controls — harness, model and effort pickers,
/// the mic/Send/Stop slot and the busy Steer control — inside the same box,
/// along its bottom edge.
///
/// No outline at rest: the box lifts off the compose strip with a tight
/// contact shadow (light) and one step of fill (dark). Keyboard focus and a
/// reference drop draw the composer's existing focus ring, full and even,
/// around the whole box. Never a one-sided edge.
enum ComposerInside {
    /// One control height for every control on the row.
    static func controlHeight(zoom: AgentPageZoom) -> CGFloat { CGFloat(zoom.scaled(28)) }
    /// A picker's horizontal padding. With the row's 6 pt leading inset the
    /// harness mark lands under the editor's first glyph (12 pt in).
    static func triggerPadding(zoom: AgentPageZoom) -> CGFloat { CGFloat(zoom.scaled(6)) }
    static func chevronSide(zoom: AgentPageZoom) -> CGFloat { CGFloat(zoom.scaled(9)) }
    static func chevronGap(zoom: AgentPageZoom) -> CGFloat { CGFloat(zoom.scaled(Space.s)) }
    /// Between pickers, and between the row's trailing controls.
    static func controlGap(zoom: AgentPageZoom) -> CGFloat { CGFloat(zoom.scaled(Space.s)) }
    /// Between Stop and the busy Steer control: tighter than `controlGap`, so
    /// the two read as one group.
    static func stopSteerGap(zoom: AgentPageZoom) -> CGFloat { CGFloat(zoom.scaled(2)) }
    /// The provider mark's width (and its gap to the title) in a picker.
    static func markWidth(zoom: AgentPageZoom, hasTitle: Bool) -> CGFloat {
        CGFloat(zoom.scaled(hasTitle ? 20 : 14 + Space.s))
    }

    /// The row's insets inside the box. Top is 0: the editor's own bottom
    /// padding already separates the draft from the controls.
    static func rowInsets(zoom: AgentPageZoom) -> NSEdgeInsets {
        NSEdgeInsets(top: 0, left: CGFloat(zoom.scaled(6)),
                     bottom: CGFloat(zoom.scaled(Space.m)), right: CGFloat(zoom.scaled(Space.m)))
    }
    static func rowHorizontalInset(zoom: AgentPageZoom) -> CGFloat {
        let insets = rowInsets(zoom: zoom)
        return insets.left + insets.right
    }
}

/// The box itself. The editor (`AgentComposerView`, with `paintsShell` off)
/// and the controls row are its subviews; it paints the one shell for both.
@MainActor
final class ComposerInsideCardView: NSView, TokenThemed, AgentPageZoomScalable {
    private(set) var pageZoom: AgentPageZoom = .default
    private var rowLeading: NSLayoutConstraint?
    private var rowBottom: NSLayoutConstraint?
    /// The editor is focused or a reference is dragged over it: the box wears
    /// the focus ring.
    private(set) var isFocusRingShown = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        identifier = NSUserInterfaceItemIdentifier("agentTile.composerBox")
        layer?.masksToBounds = false
        layer?.cornerCurve = .continuous
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func install(composer: AgentComposerView, row: NSView) {
        composer.paintsShell = false
        composer.onShellEmphasisChange = { [weak self] shown in self?.setFocusRingShown(shown) }
        addSubview(composer)
        addSubview(row)
        let insets = ComposerInside.rowInsets(zoom: pageZoom)
        let leading = row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: insets.left)
        let bottom = bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: insets.bottom)
        rowLeading = leading
        rowBottom = bottom
        NSLayoutConstraint.activate([
            composer.topAnchor.constraint(equalTo: topAnchor),
            composer.leadingAnchor.constraint(equalTo: leadingAnchor),
            composer.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: composer.bottomAnchor, constant: insets.top),
            leading, bottom,
        ])
        applyTokens()
    }

    func applyPageZoom(_ zoom: AgentPageZoom) {
        pageZoom = zoom
        let insets = ComposerInside.rowInsets(zoom: zoom)
        rowLeading?.constant = insets.left
        rowBottom?.constant = insets.bottom
        applyTokens()
    }

    private func setFocusRingShown(_ shown: Bool) {
        guard shown != isFocusRingShown else { return }
        isFocusRingShown = shown
        applyTokens()
    }

    static func cornerRadius(zoom: AgentPageZoom) -> CGFloat {
        AgentComposerView.cornerRadius(zoom: zoom) + CGFloat(zoom.scaled(2))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTokens()
    }

    /// Only the shadow's path follows the size; colours are set in `applyTokens`.
    override func layout() {
        super.layout()
        let radius = Self.cornerRadius(zoom: pageZoom)
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    func applyTokens() {
        let theme = effectiveTokenTheme
        let radius = Self.cornerRadius(zoom: pageZoom)
        layer?.cornerRadius = radius
        layer?.backgroundColor = SurfaceToken.tileBody.color.cgColor(for: theme)
        layer?.borderWidth = isFocusRingShown ? AgentComposerView.focusedBorderWidth : 0
        layer?.borderColor = AgentLineRole.focusRing.color.cgColor(for: theme)
        // A tight contact shadow: it survives 60% canvas zoom, where a wide
        // soft one vanished and left the white box edgeless. In dark the box
        // is one fill step above the strip; the shadow only seats it.
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = theme == .dark ? 0.5 : 0.14
        layer?.shadowRadius = theme == .dark ? 4 : 3
        layer?.shadowOffset = CGSize(width: 0, height: -1)
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }
}
