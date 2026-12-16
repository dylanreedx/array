import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// Compact next-turn settings for the custom composer. The footer owns presentation
/// and emits a partial write; the tile/supervisor remains the owner of agent state.
/// Keeping the write partial is load-bearing for records created by an older build:
/// changing effort must not resubmit (and therefore reject) an off-catalog model.
@MainActor
final class AgentComposerFooterView: NSView, TokenThemed, AgentPageZoomScalable {
    typealias SettingsWriter = (_ model: String?, _ thinking: String?) -> Bool
    typealias LaunchSelectionWriter = (_ harness: AgentHarness, _ model: String, _ thinking: String) -> Bool

    // The model trigger presents the provider>model picker (t3code-style two
    // pane surface); items/selection/QA seams are plain ChoiceButton.
    let harnessButton = ChoiceButton(title: "Harness")
    let modelButton: ChoiceButton = ProviderModelButton(title: "Model")
    let effortButton = ChoiceButton(title: "Effort")
    private var settings = AgentModelConfig.resolvedFromDefaults()
    private var recordHarness = AgentHarnessConfig.resolved()
    private var selectedHarness = AgentHarnessConfig.resolved()
    private var fitTier: FitTier = .full
    /// True only while `layout()` is installing the tier it just decided on, so
    /// that rebuild does not ask for the very layout pass it is running inside.
    private var isInstallingFitDecision = false
    private var contrastObservations: [NSKeyValueObservation] = []
    /// WS5: the tile's page-zoom rung, delivered by the subtree walk.
    private(set) var pageZoom: AgentPageZoom = .default
    private var buttonRow: NSStackView?
    private var buttonHeightConstraints: [NSLayoutConstraint] = []

    /// Every host puts this row inside its composer box
    /// (`ComposerInsideCardView`): the pickers are unfilled, carry a single
    /// provider mark (on the harness), and the harness collapses to that mark
    /// before the model loses its name. One composer everywhere.
    private var pickerGap: CGFloat { ComposerInside.controlGap(zoom: pageZoom) }

    var onSettingsWrite: SettingsWriter?
    var onLaunchSelectionWrite: LaunchSelectionWriter?

    static let height = ChoiceButton.controlHeight

    /// `height` at a page-zoom rung. An exact identity with `height` at 100%.
    static func height(zoom: AgentPageZoom) -> CGFloat {
        ChoiceButton.controlHeight(zoom: zoom)
    }

    /// This footer's row height at the rung it is currently showing.
    var rowHeight: CGFloat { ComposerInside.controlHeight(zoom: pageZoom) }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        for button in [harnessButton, modelButton, effortButton] { button.insideComposer = true }

        harnessButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        harnessButton.setContentHuggingPriority(.required, for: .horizontal)
        modelButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        modelButton.setContentHuggingPriority(.defaultLow, for: .horizontal)
        effortButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        effortButton.setContentHuggingPriority(.required, for: .horizontal)
        // The footer has no intrinsic width (it sizes to its host row), so when it
        // shares a row with the Send button it must actively want to FILL the
        // remainder — otherwise the enclosing stack sizes it to its collapsed
        // minimum and the model/effort buttons truncate while free space sits
        // before Send (the recurring effort-picker truncation). A near-zero
        // hugging priority makes the row hand it all the surplus.
        setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        harnessButton.setAccessibilityLabel("Agent harness, next turn")
        modelButton.setAccessibilityLabel("Model, next turn")
        modelButton.setAccessibilityHelp("Choose the model for this agent's next turn")
        effortButton.setAccessibilityLabel("Reasoning effort, next turn")
        effortButton.setAccessibilityHelp("Choose the reasoning effort for this agent's next turn")
        modelButton.toolTip = "Model for the next turn"
        effortButton.toolTip = "Reasoning effort for the next turn"

        harnessButton.onSelection = { [weak self] item in self?.pick(harness: AgentHarness(rawValue: item.id)) }
        modelButton.onSelection = { [weak self] item in self?.pick(model: item.id) }
        effortButton.onSelection = { [weak self] item in self?.pick(thinking: item.id) }
        if let providerButton = modelButton as? ProviderModelButton {
            providerButton.explicitGroupsProvider = { [weak self] in
                guard let self else { return ([], AgentHarnessConfig.defaultHarness.rawValue) }
                return (self.providerGroupsForPicker(), self.selectedHarness.rawValue)
            }
            providerButton.onGroupModelSelection = { [weak self] groupID, item in
                guard let self else { return }
                if let harness = AgentHarness(rawValue: groupID) {
                    self.pick(harness: harness, model: item.id)
                } else {
                    self.pick(model: item.id)
                }
            }
        }
        // Unified dual-menu: the provider logo rail now lives inside the
        // model picker popover and the active provider logo rides on
        // `modelButton`, leaving two clean controls: [Logo Model] [Effort].
        harnessButton.isHidden = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(modelCatalogDidRefresh(_:)),
            name: AgentModelCatalog.didRefreshNotification,
            object: AgentModelCatalog.shared)

        // A bare spacer absorbs the row's surplus (the header-row convention), so
        // the buttons hold their intrinsic width instead of stretching — and so
        // free space can never mask an under-measured title again (P5.5 defect 4).
        // The old required `model ≥ 1.45 × effort` ratio is gone with it: it was a
        // magic number that could force the effort button BELOW its intrinsic
        // width; the buttons' natural title widths already order them.
        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        let stack = NSStackView(views: [harnessButton, modelButton, effortButton, spacer])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = pickerGap
        stack.setCustomSpacing(0, after: harnessButton)
        // The trailing spacer is not a control, so it gets no gap: with one the
        // row costs THREE gaps while `requiredWidth`/`qaFitsCurrentTitles` cost
        // two, and the fit decision approves a tier that is exactly one gap too
        // wide — the stack then takes that 8pt out of the flexible model trigger,
        // which elides with the spacer sitting at zero width beside it.
        stack.setCustomSpacing(0, after: effortButton)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        buttonRow = stack
        // Held so `applyPageZoom` can rescale them: a constant baked into an
        // activated anchor cannot be re-derived any other way.
        buttonHeightConstraints = [
            harnessButton.heightAnchor.constraint(equalToConstant: Self.height(zoom: pageZoom)),
            modelButton.heightAnchor.constraint(equalToConstant: Self.height(zoom: pageZoom)),
            effortButton.heightAnchor.constraint(equalToConstant: Self.height(zoom: pageZoom)),
        ]
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ] + buttonHeightConstraints)

        installContrastObservers()
        apply(settings)
        applyTokens()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func modelCatalogDidRefresh(_ notification: Notification) {
        rebuildChoices()
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: rowHeight)
    }

    func applyPageZoom(_ zoom: AgentPageZoom) {
        pageZoom = zoom
        buttonRow?.spacing = pickerGap
        buttonRow?.setCustomSpacing(effortButton.isHidden ? 0 : pickerGap, after: modelButton)
        buttonRow?.setCustomSpacing(0, after: effortButton)
        for constraint in buttonHeightConstraints {
            constraint.constant = rowHeight
        }
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    /// How far the CLOSED triggers shorten to fit the row, least lossy first.
    /// Each rung shortens one more control, so a row a few points short of the
    /// full titles loses one word, not all three. The popover rows never
    /// shorten: a menu is sized to its own content, not to this row.
    ///
    /// The provider/harness control must remain reachable at every supported
    /// tile width (hiding it made a Pi agent impossible to switch away from Pi).
    /// At the 320pt tile floor the footer cannot physically hold three custom
    /// popup controls, so effort yields first; then the model trigger reads
    /// "Model"; then the harness keeps only its mark. Accessibility values keep
    /// the exact selection throughout.
    enum FitTier: Int, CaseIterable, Comparable {
        case full, shortHarness, shortEffort, shortModel, hiddenEffort, condensedModel, iconOnlyHarness

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0 else { return }
        // Measured fit, not a guessed threshold (P5.5 defect 4): the first rung
        // whose titles fit the width this row actually has.
        let tier = FitTier.allCases.first { requiredWidth(for: $0) <= bounds.width } ?? .iconOnlyHarness
        if tier != fitTier {
            fitTier = tier
            isInstallingFitDecision = true
            rebuildChoices()
            isInstallingFitDecision = false
        }
    }

    /// One resolution for what a model id is CALLED on this row: compact mode
    /// keeps the short id tail (it exists to fit), full mode prefers the human
    /// name from pi's synced catalog ("Claude Fable 5") and falls back to the
    /// id. QA has no display names unless a check injects them, so pinned
    /// titles are unchanged there.
    static func displayTitle(forModel model: String, compact: Bool) -> String {
        compact
            ? abbreviatedModel(model)
            : (AgentModelCatalog.shared.displayName(for: model) ?? model)
    }

    /// What each closed trigger reads at `tier`; nil is the selected item's own
    /// (full) title.
    private func triggerOverrides(for tier: FitTier) -> (harness: String?, model: String?, effort: String?) {
        // The model's name is the one thing a reader needs: the harness
        // collapses to its mark before the model ever reads "Model", and the
        // model keeps the shorter of its name and its id tail.
        let harness = tier >= .condensedModel ? ""
            : tier >= .shortHarness ? Self.abbreviatedHarness(selectedHarness) : nil
        let display = AgentModelCatalog.shared.snapshot(for: selectedHarness).displayNames[settings.model] ?? settings.model
        let tail = Self.abbreviatedModel(settings.model)
        let model = tier >= .iconOnlyHarness ? "Model"
            : tier >= .shortModel ? (tail.count < display.count ? tail : display) : nil
        let effort = tier >= .shortEffort ? Self.abbreviatedEffort(settings.thinking) : nil
        return (harness, model, effort)
    }

    /// The row's fitting width for the CURRENT selection's titles at `tier`: the
    /// same per-button expression `ChoiceButton` measures itself with, so this
    /// cannot drift from what the buttons actually need.
    private func requiredWidth(for tier: FitTier) -> CGFloat {
        // `selectedHarness`, not `recordHarness`: `rebuildChoices` installs the
        // titles from `snapshot(for: selectedHarness)` and shows that harness on
        // the trigger, so measuring the other one sizes the row against a string
        // it never draws.
        let snapshot = AgentModelCatalog.shared.snapshot(for: selectedHarness)
        let overrides = triggerOverrides(for: tier)
        let modelTitle = overrides.model ?? (snapshot.displayNames[settings.model] ?? settings.model)
        let effortTitle = overrides.effort ?? settings.thinking.capitalized
        let gap = pickerGap
        let providerAndModel = ChoiceButton.insideFittingWidth(forTitle: modelTitle, zoom: pageZoom)
            + ComposerInside.markWidth(zoom: pageZoom, hasTitle: !modelTitle.isEmpty)
        return tier >= .hiddenEffort || !Self.hasEffortPicker(selectedHarness, model: settings.model)
            ? providerAndModel
            : providerAndModel + gap + ChoiceButton.insideFittingWidth(forTitle: effortTitle, zoom: pageZoom)
    }

    var controlsEnabled: Bool {
        get { harnessButton.isEnabled && modelButton.isEnabled && effortButton.isEnabled }
        set {
            // Set on every streamed event; repaint only when it changes.
            guard harnessButton.isEnabled != newValue || modelButton.isEnabled != newValue
                    || effortButton.isEnabled != newValue else { return }
            harnessButton.isEnabled = newValue
            modelButton.isEnabled = newValue
            effortButton.isEnabled = newValue
            applyTokens()
        }
    }

    /// Shows the record's exact values. An old off-catalog value stays visible;
    /// silently replacing it would misdescribe what the next turn will run.
    func apply(_ settings: AgentModelConfig.Resolution) {
        self.settings = settings
        rebuildChoices()
    }

    func apply(_ selection: AgentLaunchSelection) {
        recordHarness = selection.harness
        selectedHarness = selection.harness
        settings = AgentModelConfig.Resolution(model: selection.model, thinking: selection.thinking)
        rebuildChoices()
    }

    func applyTokens() {
        harnessButton.applyTokens()
        modelButton.applyTokens()
        effortButton.applyTokens()
        preserveDisabledContrast()
    }

    /// `ChoiceButton` normally fades a disabled control. In this footer the
    /// background is already very light under Aqua, so compositing the semantic
    /// line/text tokens at 58% drops them below their asserted floors. Keep the
    /// real token colors opaque; secondary text plus NSControl/accessibility state
    /// still communicates unavailability without inventing a new color role.
    private func installContrastObservers() {
        for button in [harnessButton, modelButton, effortButton] {
            contrastObservations.append(button.observe(\.alphaValue, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.preserveDisabledContrast() }
            })
        }
    }

    private func preserveDisabledContrast() {
        for button in [harnessButton, modelButton, effortButton]
        where !button.isEnabled && button.alphaValue != 1 {
            button.alphaValue = 1
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTokens()
    }

    /// Whether the effort dropdown should appear for `harness` (and `model`,
    /// when known). Gemini models with effort variants (`gemini-4-neon`,
    /// `gemini-4-carbon`, `gemini-4-hydrogen`) share the same effort picker as
    /// Claude Code and Codex; standalone Gemini models without variants
    /// (`Orchestrator`) hide it.
    static func hasEffortPicker(_ harness: AgentHarness, model: String? = nil) -> Bool {
        if harness == .gemini, let model, !model.isEmpty {
            return !AgentModelConfig.thinkingOptions(for: model, harness: .gemini).isEmpty
        }
        return true
    }

    private static func providerIconKey(for harness: AgentHarness) -> String {
        switch harness {
        case .claudeCode: return "anthropic/"
        case .codex: return "openai/"
        case .gemini: return "google/"
        case .pi: return "pi"
        }
    }

    private func rebuildChoices() {
        harnessButton.selectedIcon = .provider(Self.providerIconKey(for: selectedHarness))
        harnessButton.items = AgentHarness.allCases.map { harness in
            ChoiceItem(id: harness.rawValue, title: harness.rawValue, icon: .provider(Self.providerIconKey(for: harness)))
        }
        harnessButton.selectedID = selectedHarness.rawValue
        let overrides = triggerOverrides(for: fitTier)
        harnessButton.selectedTitleOverride = overrides.harness
        harnessButton.toolTip = selectedHarness.rawValue
        let snapshot = AgentModelCatalog.shared.snapshot(for: selectedHarness)
        var models = snapshot.models
        if selectedHarness == recordHarness, !models.contains(settings.model) { models.append(settings.model) }
        modelButton.items = models.map { model in
            ChoiceItem(id: model, title: snapshot.displayNames[model] ?? model, icon: .provider(model))
        }
        modelButton.selectedTitleOverride = overrides.model
        let efforts = AgentModelConfig.thinkingOptions(for: settings.model, harness: selectedHarness)
        effortButton.isHidden = fitTier >= .hiddenEffort || !Self.hasEffortPicker(selectedHarness, model: settings.model)
        buttonRow?.setCustomSpacing(effortButton.isHidden ? 0 : pickerGap, after: modelButton)
        // Each level wears rising bars, filled to its place in the CLI's own order.
        effortButton.items = efforts.enumerated().map { index, effort in
            ChoiceItem(id: effort, title: effort.capitalized, icon: .level(index + 1, of: efforts.count))
        }
        effortButton.selectedTitleOverride = overrides.effort ?? (efforts.contains(settings.thinking) ? nil : settings.thinking.capitalized)
        // One provider mark on the unified model trigger; its popover rail
        // lists every harness by logo + tooltip on the left and models on the right.
        modelButton.selectedIcon = .provider(Self.providerIconKey(for: selectedHarness))
        modelButton.toolTip = "\(selectedHarness.rawValue) · Model for the next turn"
        modelButton.selectedID = selectedHarness == recordHarness ? settings.model : nil
        effortButton.selectedID = settings.thinking
        // Installing titles changes what the row NEEDS, so the fit decision owes
        // a re-run. The async catalogue refresh arrives long after the row last
        // laid out, and a settings/launch apply can carry a longer or shorter
        // model name too; without this the footer keeps the tier it chose for the
        // previous strings — abbreviating on a row that now has room, or drawing
        // full titles on a row that no longer does.
        if !isInstallingFitDecision {
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    /// Builds the left-rail harness groups for the unified two-pane picker:
    /// each harness appears as its provider logo (with its name as tooltip) on
    /// the left rail, and its models appear in the right pane.
    private func providerGroupsForPicker() -> [ProviderModelGrouping.Group] {
        var groups: [ProviderModelGrouping.Group] = []
        for harness in AgentHarness.allCases {
            let snapshot = AgentModelCatalog.shared.snapshot(for: harness)
            var modelIDs = snapshot.models
            if harness == recordHarness, !settings.model.isEmpty, !modelIDs.contains(settings.model) {
                modelIDs.append(settings.model)
            }
            guard !modelIDs.isEmpty else { continue }
            let rows = modelIDs.map { id -> ChoiceItem in
                let tail = id.contains("/")
                    ? id.split(separator: "/", maxSplits: 1).last.map(String.init) ?? id
                    : id
                let nice = snapshot.displayNames[id]
                return ChoiceItem(
                    id: id,
                    title: nice ?? tail,
                    detail: nice != nil ? tail : nil,
                    icon: .provider(id))
            }
            groups.append(ProviderModelGrouping.Group(
                id: harness.rawValue,
                title: harness.rawValue,
                iconKey: Self.providerIconKey(for: harness),
                models: rows))
        }
        return groups
    }

    private func pick(harness: AgentHarness? = nil, model: String? = nil, thinking: String? = nil) {
        if let harness {
            if harness == recordHarness {
                selectedHarness = recordHarness
                if let model {
                    pick(model: model, thinking: thinking)
                } else {
                    rebuildChoices()
                }
                return
            }

            // A harness choice is a complete next-turn choice, not the first half
            // of a hidden two-step transaction. In particular, Anthropic model IDs
            // can appear in both Pi and Claude Code. The old path changed only
            // `selectedHarness`, left the record on Pi, and kept showing the same
            // "Claude Opus" model title; Send then ran Pi even though the footer
            // visibly said Claude Code. Preserve the current model when the new
            // harness owns it, otherwise choose that harness's first runnable model,
            // and persist the pair atomically through the same writer as a model pick.
            let previousHarness = recordHarness
            let previousSettings = settings
            let snapshot = AgentModelCatalog.shared.snapshot(for: harness)
            let compatibleModels = snapshot.models.filter {
                AgentHarnessConfig.isProviderCompatible(model: $0, harness: harness)
            }
            let nextModel: String
            if let explicitModel = model, compatibleModels.contains(explicitModel) {
                nextModel = explicitModel
            } else if compatibleModels.contains(settings.model) {
                nextModel = settings.model
            } else if let first = compatibleModels.first {
                nextModel = first
            } else {
                selectedHarness = previousHarness
                rebuildChoices()
                return
            }
            let nextEfforts = AgentModelConfig.thinkingOptions(for: nextModel, harness: harness)
            let nextThinking: String
            if !nextEfforts.isEmpty, !nextEfforts.contains(settings.thinking) {
                nextThinking = nextEfforts.contains(AgentModelConfig.defaultThinking)
                    ? AgentModelConfig.defaultThinking
                    : nextEfforts[0]
            } else {
                nextThinking = settings.thinking
            }
            let next = AgentModelConfig.Resolution(model: nextModel, thinking: nextThinking)
            let accepted = onLaunchSelectionWrite?(harness, next.model, next.thinking) ?? true
            guard accepted else {
                recordHarness = previousHarness
                selectedHarness = previousHarness
                settings = previousSettings
                rebuildChoices()
                return
            }
            recordHarness = harness
            selectedHarness = harness
            settings = next
            rebuildChoices()
            return
        }
        var effectiveThinking = thinking
        // Only Gemini replaces an effort on a model-only change: its effort is part
        // of the launched model id. Elsewhere the stored value stays as the
        // preference and the runner drops an unlisted one at launch.
        if let model, thinking == nil, selectedHarness == .gemini {
            let nextEfforts = AgentModelConfig.thinkingOptions(for: model, harness: selectedHarness)
            if !nextEfforts.isEmpty, !nextEfforts.contains(settings.thinking) {
                effectiveThinking = nextEfforts.contains(AgentModelConfig.defaultThinking)
                    ? AgentModelConfig.defaultThinking
                    : nextEfforts[0]
            }
        }
        let next = AgentModelConfig.Resolution(model: model ?? settings.model, thinking: effectiveThinking ?? settings.thinking)
        let priorHarness = recordHarness
        let previous = settings
        let accepted: Bool
        if selectedHarness != recordHarness {
            guard model != nil else { return }
            accepted = onLaunchSelectionWrite?(selectedHarness, next.model, next.thinking) ?? false
        } else if let writer = onSettingsWrite {
            // Same-harness picks carry only the field that moved. Re-submitting
            // the full launch selection would make an effort-only change fail
            // for a restored agent whose model has left the live catalogue.
            accepted = writer(model, effectiveThinking)
        } else if let writer = onLaunchSelectionWrite {
            accepted = writer(recordHarness, next.model, next.thinking)
        } else {
            accepted = true
        }
        guard accepted else {
            recordHarness = priorHarness
            selectedHarness = priorHarness
            settings = previous
            rebuildChoices()
            return
        }
        recordHarness = selectedHarness
        settings = next
        rebuildChoices()
    }

    static func abbreviatedHarness(_ harness: AgentHarness) -> String {
        switch harness {
        case .claudeCode: return "Claude"
        case .codex: return "Codex"
        case .gemini: return "Gemini"
        case .pi: return "Pi"
        }
    }

    static func abbreviatedModel(_ model: String) -> String {
        model.split(separator: "/").last.map(String.init) ?? model
    }

    static func abbreviatedEffort(_ effort: String) -> String {
        switch effort {
        case "minimal": return "Min"
        case "medium": return "Med"
        case "xhigh": return "X-high"
        default: return effort.capitalized
        }
    }

    // Deterministic probes read the installed controls and use the same selection
    // path after the popover chooses. The context seams remain for the tile's older
    // QA wrapper, but the footer no longer installs a visible Next turn label.
    var qaSettings: AgentModelConfig.Resolution { settings }
    var qaLaunchSelection: AgentLaunchSelection {
        AgentLaunchSelection(harness: recordHarness, model: settings.model, thinking: settings.thinking)
    }
    var qaContextText: String { "" }
    var qaContextIsActionable: Bool { false }
    var qaHasVisibleContextLabel: Bool {
        func containsVisibleContext(_ view: NSView) -> Bool {
            if let label = view as? NSTextField,
               !label.isHidden,
               label.stringValue == "Next turn" { return true }
            return view.subviews.contains(where: containsVisibleContext)
        }
        return containsVisibleContext(self)
    }
    var qaFitTiersDescription: String {
        "tier=\(fitTier) width=\(bounds.width) " + FitTier.allCases.map { "\($0)=\(requiredWidth(for: $0))" }.joined(separator: " ")
    }
    var qaFitTier: FitTier { fitTier }
    func qaRequiredWidth(for tier: FitTier) -> CGFloat { requiredWidth(for: tier) }
    var qaModelItems: [ChoiceItem] { modelButton.items }
    var qaModelTitles: [String] { modelButton.items.map(\.title) }
    var qaEffortTitles: [String] { effortButton.items.map(\.title) }
    /// The row's own measured-fit verdict for what is currently installed: when
    /// true, both buttons must sit at (or above) their intrinsic width and render
    /// their selected titles without ellipsis — the truncation gate's precondition.
    /// The narrowest width at which this row still shows a titled harness, a
    /// "Model" trigger and no effort. A sibling control that would push the
    /// row below this yields instead (the dictation mic).
    var condensedFittingWidth: CGFloat {
        requiredWidth(for: .condensedModel)
    }

    var qaFitsCurrentTitles: Bool {
        let gap = pickerGap
        let needed = (harnessButton.isHidden ? 0 : harnessButton.intrinsicContentSize.width + gap)
            + modelButton.intrinsicContentSize.width
            + (effortButton.isHidden ? 0 : gap + effortButton.intrinsicContentSize.width)
        return bounds.width > 0 && needed <= bounds.width + 0.5
    }
    @discardableResult func qaPickModel(_ value: String) -> Bool {
        guard modelButton.items.contains(where: { $0.id == value && $0.enabled }), controlsEnabled else { return false }
        let before = settings
        pick(model: value)
        return settings != before
    }
    @discardableResult func qaPickHarness(_ value: AgentHarness) -> Bool {
        guard harnessButton.items.contains(where: { $0.id == value.rawValue && $0.enabled }), controlsEnabled else { return false }
        let before = qaLaunchSelection
        pick(harness: value)
        return qaLaunchSelection != before
    }
    @discardableResult func qaPickThinking(_ value: String) -> Bool {
        guard effortButton.items.contains(where: { $0.id == value && $0.enabled }), controlsEnabled else { return false }
        let before = settings
        pick(thinking: value)
        return settings != before
    }

    /// Exercises the real mouse-down path and returns the fill the control
    /// holds while the button is down. The press used to be an alpha dip set
    /// and cleared inside one call, which this seam could see and no user could.
    func qaPressModel(with event: NSEvent) -> CGColor? {
        modelButton.mouseDown(with: event)
        return modelButton.qaIsPressed ? modelButton.layer?.backgroundColor : nil
    }
}
