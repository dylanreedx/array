import AppKit
import ContinuumRevivedAgentContent
import ContinuumRevivedAgentUI

/// Fenced code remains an inert semantic artifact: selection and copy are native,
/// while parsing, execution, and future syntax classification stay elsewhere.
@MainActor
final class CodeBlockRenderer: AgentBlockRendering {
    let kind: AgentBlockKind = .fencedCode
    private let highlighter: any CodeHighlighting

    init(highlighter: any CodeHighlighting = PlainCodeHighlighter()) {
        self.highlighter = highlighter
    }

    func makeView() -> NSView {
        CodeBlockView(highlighter: highlighter)
    }

    func update(view: NSView, block: AgentBlock, context: AgentRenderContext) {
        guard let view = view as? CodeBlockView,
              case let .fencedCode(payload) = block.payload else { return }
        view.apply(blockID: block.id, payload: payload, context: context)
    }

    func measure(block: AgentBlock, width: CGFloat, context: AgentRenderContext) -> CGFloat {
        guard case let .fencedCode(payload) = block.payload else { return 0 }
        return CodeBlockView.measuredHeight(for: payload.code, zoom: context.pageZoom)
    }

    func updateAccessibility(view: NSView, block: AgentBlock, context: AgentRenderContext) {
        guard let view = view as? CodeBlockView,
              case let .fencedCode(payload) = block.payload else { return }
        view.applyAccessibility(language: payload.language, isComplete: payload.isComplete)
    }
}

@MainActor
final class CodeBlockView: NSView {
    static let headerHeight = CGFloat(Space.xxl + Space.s)
    static let maximumExpandedHeight: CGFloat = 320
    static let minimumCodeHeight = CGFloat(Metrics.lineHeight(for: .bodyMono)) + CGFloat(Space.m) * 2

    // WS5: the same three metrics at a tile's page zoom. The zero-argument
    // properties above are the 100% values other call sites (and the UI probes)
    // still read, so they stay exactly as they are.
    static func headerHeight(zoom: AgentPageZoom) -> CGFloat { CGFloat(zoom.scaled(Space.xxl + Space.s)) }
    static func maximumExpandedHeight(zoom: AgentPageZoom) -> CGFloat { CGFloat(zoom.scaled(320)) }
    static func minimumCodeHeight(zoom: AgentPageZoom) -> CGFloat {
        CGFloat(zoom.lineHeight(for: .bodyMono)) + CGFloat(zoom.scaled(Space.m)) * 2
    }

    private(set) var codeTextView: CodeTextView
    private(set) var scrollView = CodeBlockScrollView(frame: .zero)
    private(set) var languageLabel = NSTextField(labelWithString: "Code")
    private(set) var streamingLabel = NSTextField(labelWithString: "Streaming")
    private(set) var copyButton = CodeCopyButton(frame: .zero)

    private var blockID: AgentNodeID?
    private var context = AgentRenderContext(actions: .disabled, tokens: .transcript, appearance: .dark)

    /// The page zoom of the last `apply`. Every metric below reads it, so a
    /// recycled block re-derives rather than keeping the zoom it was built at.
    private var zoom: AgentPageZoom { context.pageZoom }

    init(highlighter: any CodeHighlighting = PlainCodeHighlighter()) {
        codeTextView = CodeTextView(highlighter: highlighter)
        super.init(frame: .zero)

        wantsLayer = true
        layer?.masksToBounds = true

        languageLabel.lineBreakMode = .byTruncatingTail
        streamingLabel.isHidden = true

        copyButton.target = self
        copyButton.action = #selector(copyEntireBlock(_:))

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        // Overlay scrollers do not shrink the viewport when a long line reveals
        // the horizontal bar. Without this, that lost height can falsely make a
        // one-line block appear to overflow vertically.
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = codeTextView

        addSubview(languageLabel)
        addSubview(streamingLabel)
        addSubview(copyButton)
        addSubview(scrollView)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        applyZoomMetrics()
        applyTokens()
    }

    /// Every construction-time metric, re-derived from the CURRENT context's
    /// zoom. A recycled block runs this again from `apply`.
    private func applyZoomMetrics() {
        let zoom = self.zoom
        layer?.applyCorner(.artifact, zoom: zoom)
        languageLabel.font = NSFont.token(.label, zoom: zoom)
        streamingLabel.font = NSFont.token(.caption, zoom: zoom)
        copyButton.applyZoom(zoom)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func apply(blockID: AgentNodeID, payload: AgentCodePayload, context: AgentRenderContext) {
        self.blockID = blockID
        self.context = context
        let language = Self.displayLanguage(payload.language)
        languageLabel.stringValue = language ?? "Code"
        streamingLabel.isHidden = payload.isComplete
        codeTextView.apply(code: payload.code, language: language, context: context)
        identifier = NSUserInterfaceItemIdentifier("agent.codeBlock.\(blockID.rawValue)")
        applyAccessibility(language: language, isComplete: payload.isComplete)
        applyZoomMetrics()
        applyTokens()
        needsLayout = true
    }

    func applyAccessibility(language: String?, isComplete: Bool) {
        let name = Self.displayLanguage(language).map { "\($0) code block" } ?? "Code block"
        setAccessibilityLabel(isComplete ? name : "\(name), streaming")
        var children: [NSView] = [languageLabel]
        if !isComplete { children.append(streamingLabel) }
        children.append(contentsOf: [copyButton, codeTextView])
        setAccessibilityChildren(children)
    }

    override func layout() {
        super.layout()
        let zoom = self.zoom
        let headerHeight = Self.headerHeight(zoom: zoom)
        let side = CGFloat(zoom.scaled(Space.l))
        let copyWidth = copyButton.intrinsicContentSize.width
        let copyFrame = NSRect(
            x: max(side, bounds.maxX - side - copyWidth), y: CGFloat(zoom.scaled(Space.s)),
            width: copyWidth, height: headerHeight - CGFloat(zoom.scaled(Space.m))
        )
        if copyButton.frame != copyFrame { copyButton.frame = copyFrame }
        let streamingWidth = streamingLabel.isHidden ? 0 : streamingLabel.intrinsicContentSize.width
        let streamingFrame = NSRect(
            x: max(side, copyButton.frame.minX - CGFloat(zoom.scaled(Space.m)) - streamingWidth),
            y: CGFloat(zoom.scaled(Space.m)), width: streamingWidth,
            height: streamingLabel.intrinsicContentSize.height
        )
        if streamingLabel.frame != streamingFrame { streamingLabel.frame = streamingFrame }
        let languageFrame = NSRect(
            x: side, y: CGFloat(zoom.scaled(Space.m)),
            width: max(1, streamingLabel.frame.minX - side - CGFloat(zoom.scaled(Space.m))),
            height: languageLabel.intrinsicContentSize.height
        )
        if languageLabel.frame != languageFrame { languageLabel.frame = languageFrame }
        let scrollFrame = NSRect(
            x: 0, y: headerHeight, width: bounds.width,
            height: max(0, bounds.height - headerHeight)
        )
        if scrollView.frame != scrollFrame { scrollView.frame = scrollFrame }
        scrollView.layoutSubtreeIfNeeded()
        let measuredCodeSize = codeTextView.measuredCodeSize()
        let needsVerticalScroll = measuredCodeSize.height > scrollView.contentSize.height + 0.5
        if scrollView.hasVerticalScroller != needsVerticalScroll {
            scrollView.hasVerticalScroller = needsVerticalScroll
            scrollView.layoutSubtreeIfNeeded()
        }
        codeTextView.sizeDocument(toFit: scrollView.contentSize)
    }

    static func measuredHeight(for code: String, zoom: AgentPageZoom = .default) -> CGFloat {
        min(
            maximumExpandedHeight(zoom: zoom),
            headerHeight(zoom: zoom)
                + max(minimumCodeHeight(zoom: zoom), CodeTextView.measuredCodeSize(code, zoom: zoom).height)
        )
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTokens()
    }

    func applyTokens() {
        let theme = effectiveTokenTheme
        layer?.backgroundColor = context.tokens.codeSurface.color.cgColor(for: theme)
        languageLabel.textColor = context.tokens.secondaryText.color.nsColor(for: theme)
        streamingLabel.textColor = context.tokens.secondaryText.color.nsColor(for: theme)
        copyButton.contentTintColor = context.tokens.secondaryText.color.nsColor(for: theme)
        copyButton.syncStableTitleColour()
        codeTextView.applyTheme(theme)
    }

    @objc private func copyEntireBlock(_ sender: Any?) {
        codeTextView.writeEntireCode(to: .general)
        if let blockID { context.actions.perform(.copy(blockID: blockID)) }
    }

    func copyEntireBlock(to pasteboard: NSPasteboard) {
        codeTextView.writeEntireCode(to: pasteboard)
    }

    private static func displayLanguage(_ language: String?) -> String? {
        guard let language else { return nil }
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// A fenced-code block is nested inside the transcript or Markdown document
/// scroller. When the code fits vertically, a vertical trackpad gesture belongs
/// to that outer owner; retaining it here makes even a one-line snippet feel like
/// a dead patch in the document. Horizontal gestures remain local for long lines,
/// and capped multiline blocks keep their own vertical scrolling.
@MainActor
final class CodeBlockScrollView: NSScrollView {
    /// What `tile()` lays out from. A zoom step changes none of these — every
    /// value is in this view's own (world) units — yet AppKit retiles every scroll
    /// view on every step, because the backing-properties cascade moves the
    /// device-pixel grid its clip view is snapped to. That re-snap nudges the clip
    /// by a fraction of a point, which reflows the document and the scrollers: 128
    /// retiles per zoom step in the motion workload's four visible Markdown tiles.
    private struct TileInputs: Equatable {
        let size: NSSize
        let documentSize: NSSize?
        let contentInsets: NSEdgeInsets
        let scrollerStyle: NSScroller.Style
        let hasHorizontalScroller: Bool
        let hasVerticalScroller: Bool
        let autohidesScrollers: Bool

        static func == (lhs: TileInputs, rhs: TileInputs) -> Bool {
            lhs.size == rhs.size && lhs.documentSize == rhs.documentSize
                && NSEdgeInsetsEqual(lhs.contentInsets, rhs.contentInsets)
                && lhs.scrollerStyle == rhs.scrollerStyle
                && lhs.hasHorizontalScroller == rhs.hasHorizontalScroller
                && lhs.hasVerticalScroller == rhs.hasVerticalScroller
                && lhs.autohidesScrollers == rhs.autohidesScrollers
        }
    }

    private var lastTiledInputs: TileInputs?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        contentView = CodeBlockClipView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// While a camera gesture moves, a retile whose inputs are unchanged only
    /// re-snaps to the moving pixel grid, so it waits: the canvas retiles every
    /// deferred scroll view once at settle, which is when the grid stops moving and
    /// resting text must sit on whole device pixels again. Anything that really
    /// changed (a resize, new content, a scroller change) tiles at once.
    override func tile() {
        let inputs = TileInputs(size: bounds.size, documentSize: documentView?.frame.size,
                                contentInsets: contentInsets, scrollerStyle: scrollerStyle,
                                hasHorizontalScroller: hasHorizontalScroller,
                                hasVerticalScroller: hasVerticalScroller,
                                autohidesScrollers: autohidesScrollers)
        if inputs == lastTiledInputs, let canvas = CanvasNSView.enclosing(self), canvas.defersPixelGridRetile {
            canvas.deferPixelGridRetile(self)
            return
        }
        super.tile()
        lastTiledInputs = inputs
    }

    override func scrollWheel(with event: NSEvent) {
        let vertical = abs(event.scrollingDeltaY)
        let horizontal = abs(event.scrollingDeltaX)
        if !hasVerticalScroller, vertical > 0, vertical >= horizontal,
           let nextResponder {
            nextResponder.scrollWheel(with: event)
            return
        }
        super.scrollWheel(with: event)
    }
}

/// The same moving pixel grid reaches the clip view directly: the backing-
/// properties cascade re-snaps its bounds origin on every zoom step, a write of
/// less than one device pixel that re-reflects the scroll view, its scrollers and
/// every geometry observer. 128 per step in the motion workload. While a driver
/// gesture moves, a sub-pixel origin write waits for the settle, where the canvas
/// re-applies the constrained origin. A real scroll moves by more than a pixel and
/// happens at once; nothing scrolls a code block mid-zoom anyway.
@MainActor
final class CodeBlockClipView: NSClipView {
    override func setBoundsOrigin(_ newOrigin: NSPoint) {
        let pixel = convertFromBacking(NSRect(x: 0, y: 0, width: 1, height: 1)).size
        if newOrigin != bounds.origin,
           abs(newOrigin.x - bounds.origin.x) < abs(pixel.width),
           abs(newOrigin.y - bounds.origin.y) < abs(pixel.height),
           let canvas = CanvasNSView.enclosing(self), canvas.defersPixelGridRetile {
            canvas.deferPixelGridRetile(self)
            return
        }
        super.setBoundsOrigin(newOrigin)
    }
}

/// The label is purely visual; the enclosing native button owns the hit target.
@MainActor
private final class StableCopyTitle: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Borderless native hit testing and keyboard behavior with no Aqua bezel.
@MainActor
final class CodeCopyButton: NSButton {
    private var stableLabel: NSTextField?
    private var stableIntrinsicSize: NSSize?

    /// A remounted Markdown row can make AppKit place its internal label at
    /// a different subpixel origin. Keep a locally positioned title at rest;
    /// the native title still supplies AppKit's highlighted appearance.
    func useStableTitle() {
        guard stableLabel == nil else { return }
        stableIntrinsicSize = super.intrinsicContentSize
        let label = StableCopyTitle(labelWithString: title)
        label.font = font
        label.textColor = contentTintColor
        label.alignment = .center
        label.isSelectable = false
        title = ""
        stableLabel = label
        addSubview(label)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    func syncStableTitleColour() { stableLabel?.textColor = contentTintColor }

    override func highlight(_ flag: Bool) {
        if let label = stableLabel {
            label.isHidden = flag
            title = flag ? label.stringValue : ""
        }
        super.highlight(flag)
    }

    override var intrinsicContentSize: NSSize { stableIntrinsicSize ?? super.intrinsicContentSize }

    override func layout() {
        super.layout()
        guard let label = stableLabel else { return }
        let height = label.intrinsicContentSize.height
        // Match the native borderless button label's horizontal text inset.
        let frame = NSRect(x: -4, y: (bounds.height - height) / 2, width: bounds.width + 8, height: height)
        if label.frame != frame { label.frame = frame }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title = "Copy"
        font = NSFont.token(.label)
        isBordered = false
        bezelStyle = .inline
        focusRingType = .exterior
        setButtonType(.momentaryChange)
        identifier = NSUserInterfaceItemIdentifier("agent.codeBlock.copy")
        setAccessibilityRole(.button)
        setAccessibilityLabel("Copy code")
        toolTip = "Copy code"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// WS5: re-derived on every `apply`, because the button outlives the zoom it
    /// was constructed at.
    func applyZoom(_ zoom: AgentPageZoom) {
        font = NSFont.token(.label, zoom: zoom)
        if let label = stableLabel {
            let previousTitle = title
            title = label.stringValue
            stableIntrinsicSize = super.intrinsicContentSize
            title = previousTitle
            label.font = font
            needsLayout = true
        }
        invalidateIntrinsicContentSize()
    }

    override func accessibilityPerformPress() -> Bool {
        guard stableLabel != nil else { return super.accessibilityPerformPress() }
        guard isEnabled else { return false }
        performClick(nil)
        return true
    }

    override func accessibilityChildren() -> [Any]? { [] }
}
