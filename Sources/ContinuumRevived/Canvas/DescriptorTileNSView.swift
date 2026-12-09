import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore
import Foundation

/// Tile view used when no live runtime is attached: a placeholder labeled with
/// the tile kind. Useful for descriptor-only tiles in Phase 3.
///
/// P1.11 retired the eleven per-`TileKind` fill literals. The packet asked to
/// "keep the eleven descriptor fills semantically distinct but derive them from
/// the token set", and the second half cannot be had with the first: the palette
/// declares eleven surfaces, but only `tileBody`/`tileChrome` are legal as a tile
/// body, and mapping tile kinds onto `canvas` or the six transcript-card tints
/// would paint a tile in a colour whose documented pairs it does not honour.
///
/// So the distinction moved off the fill and onto TYPE, which is where it was
/// already carried and where it is legible: the inherited title bar draws
/// `kind.displayName · title`, and the body label draws the title. The evidence
/// that this loses nothing is measured, not asserted by taste — the eleven
/// literals were mutually indistinguishable. The WIDEST pairwise WCAG ratio among
/// them is 1.13:1 and 46 of the 55 pairs are under 1.10:1, so nobody could ever
/// have named a tile's kind from its fill; and all eleven had a relative luminance
/// under 0.2, so under Aqua they were the shipped black-on-dark bug eleven times
/// over. Every one of those numbers, all eleven kinds' token fills in both
/// appearances, and the distinctness of the `displayName`s the distinction moved
/// ONTO are asserted by `UIProbeAppearance.runDescriptorTileFillCheck` — so this
/// reasoning cannot rot away from the code, and a future palette that grows a
/// family of legal tile-body tints has the numbers it has to beat.
@MainActor
final class DescriptorTileNSView: TileNSView {
    private final class BodyContainerView: NSView {
        nonisolated override var isFlipped: Bool { true }
        weak var bodyLabel: NSTextField?
        weak var detailLabel: NSTextField?
        weak var retryButton: NSButton?

        override func layout() {
            super.layout()
            guard let bodyLabel else { return }
            let bodySize = bodyLabel.fittingSize
            let maxLabelW = max(0, bounds.width - 16)
            let w = min(bodySize.width, maxLabelW)
            let h = bodySize.height
            if let detailLabel, detailLabel.superview === self,
               let retryButton, retryButton.superview === self {
                let maxDetailW = max(0, bounds.width - 32)
                detailLabel.preferredMaxLayoutWidth = maxDetailW
                let dSize = detailLabel.fittingSize
                let bSize = retryButton.fittingSize
                let btnW = max(80, bSize.width)
                let btnH: CGFloat = 28
                let totalH = h + 8 + dSize.height + 12 + btnH
                var y = floor((bounds.height - totalH) * 0.5)
                bodyLabel.frame = NSRect(x: floor((bounds.width - w) * 0.5), y: y, width: w, height: h)
                y += h + 8
                let dw = min(dSize.width, maxDetailW)
                detailLabel.frame = NSRect(x: floor((bounds.width - dw) * 0.5), y: y, width: dw, height: dSize.height)
                y += dSize.height + 12
                retryButton.frame = NSRect(x: floor((bounds.width - btnW) * 0.5), y: y, width: btnW, height: btnH)
            } else {
                bodyLabel.frame = NSRect(
                    x: floor((bounds.width - w) * 0.5),
                    y: floor((bounds.height - h) * 0.5),
                    width: w,
                    height: h
                )
            }
        }
    }

    private let bodyLabel: NSTextField
    private let body: BodyContainerView
    private var loadingEpoch: UInt64?
    private var startedLoading = false
    private(set) var waitsForLiveZone = false

    var isLoading: Bool { loadingEpoch != nil }

    func queueHydration(for epoch: UInt64) -> Bool {
        guard loadingEpoch != epoch || waitsForLiveZone else { return false }
        loadingEpoch = epoch
        startedLoading = false
        waitsForLiveZone = false
        bodyLabel.stringValue = "Loading…"
        body.needsLayout = true
        return true
    }

    func beginHydration(for epoch: UInt64, takingPriority: Bool = false) -> Bool {
        guard loadingEpoch == epoch, takingPriority || !startedLoading else { return false }
        startedLoading = true
        return true
    }

    func waitForLiveZone(for epoch: UInt64) {
        guard loadingEpoch == epoch else { return }
        waitsForLiveZone = true
    }

    func finishHydration(for epoch: UInt64) {
        guard loadingEpoch == epoch else { return }
        loadingEpoch = nil
        waitsForLiveZone = false
        bodyLabel.stringValue = tile.title
        body.needsLayout = true
    }

    private var detailLabel: NSTextField?
    private var retryButton: AgentRequestChoiceButton?
    private var onRetry: (() -> Void)?

    override init(tile: Tile) {
        let container = BodyContainerView(frame: .zero)
        container.wantsLayer = true
        container.layerContentsRedrawPolicy = .never
        self.body = container

        let label = NSTextField(labelWithString: tile.title)
        label.font = NSFont.token(.body)
        label.translatesAutoresizingMaskIntoConstraints = true
        container.bodyLabel = label
        self.bodyLabel = label

        super.init(tile: tile)

        container.addSubview(label)
        setContentView(container)
    }

    /// What a tile waiting on its runtime says about itself, so it never reads as
    /// a picture of a live terminal.
    func showRestoreStatus(_ status: String) {
        isReconnecting = false
        heldKeys = []
        bodyLabel.stringValue = "\(tile.title) \u{00B7} \(status)"
        detailLabel?.removeFromSuperview()
        retryButton?.removeFromSuperview()
        body.detailLabel = nil
        body.retryButton = nil
        body.needsLayout = true
        (detailLabel, retryButton, onRetry) = (nil, nil, nil)
    }

    // MARK: - Keys typed before the terminal is there

    private var isReconnecting = false
    private var heldKeys: [NSEvent] = []

    /// The terminal is on its way: keys typed here are kept for it rather than
    /// falling through to the canvas.
    func showReconnecting() {
        showRestoreStatus("reconnecting\u{2026}")
        if getenv("CONTINUUM_LEGACY_PLACEHOLDER_KEYS") != nil { return }
        isReconnecting = true
        if let responder = window?.firstResponder as? NSView, responder.isDescendant(of: self) {
            window?.makeFirstResponder(self)
        }
    }

    func takeHeldKeys() -> [NSEvent] {
        defer { heldKeys = [] }
        return heldKeys
    }

    override var acceptsFirstResponder: Bool { isReconnecting }

    override func acquireFocus(reason: FocusRequest) -> Bool {
        let acquired = super.acquireFocus(reason: reason)
        if isReconnecting { window?.makeFirstResponder(self) }
        return acquired
    }

    override func keyDown(with event: NSEvent) {
        guard isReconnecting else { return super.keyDown(with: event) }
        if heldKeys.count < 1000 { heldKeys.append(event) }
    }

    /// A restore that gave up: says why and offers to try again.
    func showRestoreFailure(reason: String, retry: @escaping () -> Void) {
        showRestoreStatus("could not reconnect")
        if getenv("CONTINUUM_LEGACY_RESTORE_RETRY") != nil { return }
        let detail = NSTextField(wrappingLabelWithString: reason)
        detail.font = NSFont.token(.caption)
        detail.alignment = .center
        detail.isSelectable = false
        let button = AgentRequestChoiceButton(title: "Retry")
        button.target = self
        button.action = #selector(retryRestore)
        for view in [detail, button] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = true
            body.addSubview(view)
        }
        body.detailLabel = detail
        body.retryButton = button
        body.needsLayout = true
        (detailLabel, retryButton, onRetry) = (detail, button, retry)
        applyTokens()
    }

    @objc private func retryRestore() { onRetry?() }

    var qaBodyText: String { bodyLabel.stringValue }
    var qaRestoreDetail: String? { detailLabel?.stringValue }
    var qaRetryButton: NSButton? { retryButton }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// The body is a plain `NSView`, so `UIProbeAppearance`'s owned-layer rule
    /// cannot attribute its fill to this tile — handed over the same way P1.10
    /// handed over the managed tile's backdrops.
    var qaTokenPaintedLayers: [(label: String, layer: CALayer)] {
        body.layer.map { [(label: "body", layer: $0)] } ?? []
    }

    override func applyTokens() {
        super.applyTokens()
        // Safe from `super.init`'s own `applyTokens()` call: Swift requires this
        // subclass's stored properties to be assigned BEFORE `super.init`, so both
        // are already in place when the override first runs.
        body.layer?.backgroundColor = SurfaceToken.tileBody.color.cgColor(in: self)
        bodyLabel.textColor = TextToken.textSecondary.color.nsColor(in: self)
        detailLabel?.textColor = TextToken.textSecondary.color.nsColor(in: self)
        retryButton?.applyTokens(theme: effectiveAppearance.tokenTheme)
    }
}
