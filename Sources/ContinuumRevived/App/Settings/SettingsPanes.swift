import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore
import SwiftUI

/// The card's content: the sidebar (search field on top, panes or results) and
/// the selected pane.
struct SettingsRootView: View {
    let model: SettingsModel
    @State private var theme = AppTheme.current

    @Environment(\.colorScheme) private var colorScheme
    private var themeToken: TokenTheme { colorScheme == .dark ? .dark : .light }

    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebar(model: model)
                .frame(width: 224)
            Divider()
            SettingsDetail(model: model)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(nsColor: SurfaceToken.panel.color(for: theme).nsColor(for: themeToken)))
        .tint(Color(nsColor: TextToken.textPrimary.color.nsColor(for: themeToken)))
        .onReceive(NotificationCenter.default.publisher(for: AppThemeController.didChangeNotification)) { _ in
            theme = AppTheme.current
        }
    }
}

// MARK: - Sidebar

private struct SettingsSidebar: View {
    let model: SettingsModel

    var body: some View {
        VStack(spacing: 0) {
            SettingsSearchField(model: model)
                .frame(height: 28)
                .padding(.horizontal, 12)
                .padding(.top, 16)
                .padding(.bottom, 10)
            if model.searchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
                SettingsPaneList(model: model)
            } else {
                SettingsResultsList(model: model)
            }
        }
        .background(Color(nsColor: .underPageBackgroundColor).opacity(0.55))
    }
}

private struct SettingsPaneList: View {
    let model: SettingsModel
    @State private var cornerStyle = CornerStyle.current

    /// Consecutive panes that share a sidebar heading, so the heading draws once.
    private var runs: [(heading: String?, panes: [SettingsSection])] {
        var result: [(String?, [SettingsSection])] = []
        for pane in model.visiblePanes {
            if let last = result.last, last.0 == pane.sidebarHeading {
                result[result.count - 1].1.append(pane)
            } else {
                result.append((pane.sidebarHeading, [pane]))
            }
        }
        return result
    }

    var body: some View {
        // Drawn rows rather than a source-list `List`: the source-list selection is
        // a visual-effect material, which renders as a black bar in every capture
        // (`cacheDisplay`) the witnesses and the UI tour take.
        ScrollView {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(Array(runs.enumerated()), id: \.offset) { index, run in
                    if let heading = run.heading {
                        Text(heading)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.top, index == 0 ? 0 : 12)
                            .padding(.bottom, 3)
                    } else if index > 0 {
                        Spacer().frame(height: 12)
                    }
                    ForEach(run.panes, id: \.id) { pane in
                        paneRow(pane)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 12)
        }
    }

    private func paneRow(_ pane: SettingsSection) -> some View {
        let selected = pane.id == model.selectedPaneID
        return Button {
            model.selectPane(pane.id)
        } label: {
            Label(pane.title, systemImage: pane.iconSystemName ?? "gearshape")
                .foregroundStyle(selected ? Color(nsColor: .windowBackgroundColor) : Color.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: cornerStyle.cgRadius(6), style: .continuous)
                    .fill(selected ? Color.primary : Color.clear)
                    .onCornerStyleChange($cornerStyle))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("ArraySettingsPane.\(pane.id)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct SettingsResultsList: View {
    let model: SettingsModel
    @State private var cornerStyle = CornerStyle.current

    var body: some View {
        let groups = model.groupedResults
        if groups.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.title2)
                    .foregroundStyle(.tertiary)
                Text("No settings match “\(model.searchQuery)”")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .accessibilityIdentifier("ArraySettingsSearchEmpty")
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(groups, id: \.paneID) { group in
                            Text(group.paneTitle)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.top, 10)
                                .padding(.bottom, 2)
                            ForEach(group.results, id: \.entry.id) { result in
                                resultRow(result)
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 12)
                }
                .onChange(of: model.selectedResultIndex) { _, index in
                    guard let index, model.searchResults.indices.contains(index) else { return }
                    proxy.scrollTo(model.searchResults[index].entry.id)
                }
            }
        }
    }

    private func resultRow(_ result: SettingsSearch.Result) -> some View {
        let index = model.searchResults.firstIndex { $0.entry.id == result.entry.id }
        let selected = index != nil && index == model.selectedResultIndex
        return Button {
            model.reveal(result.entry)
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(result.entry.label)
                    .foregroundStyle(selected ? Color(nsColor: .windowBackgroundColor) : Color.primary)
                if let group = result.entry.groupTitle, group != result.entry.label {
                    Text(group)
                        .font(.caption)
                        .foregroundStyle(selected ? Color(nsColor: .windowBackgroundColor).opacity(0.8) : Color.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: cornerStyle.cgRadius(6))
                .fill(selected ? Color.primary : Color.clear)
                .onCornerStyleChange($cornerStyle))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(result.entry.id)
        .accessibilityIdentifier("ArraySettingsResult.\(result.entry.id)")
    }
}

/// The real search field: an `NSSearchField`, so ⌘F and the witnesses can make it
/// first responder, and every keystroke lands in `SettingsModel.searchQuery`.
struct SettingsSearchField: NSViewRepresentable {
    static let identifier = "ArraySettingsSearch"
    let model: SettingsModel

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        let model: SettingsModel
        var focusToken = 0
        init(model: SettingsModel) { self.model = model }

        @MainActor func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSSearchField else { return }
            model.searchQuery = field.stringValue
        }

        @MainActor @objc func searchChanged(_ sender: NSSearchField) {
            model.searchQuery = sender.stringValue
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = "Search"
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.searchChanged(_:))
        field.sendsSearchStringImmediately = true
        field.setAccessibilityIdentifier(Self.identifier)
        field.setAccessibilityLabel("Search settings")
        context.coordinator.focusToken = model.searchFocusToken
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        if field.stringValue != model.searchQuery { field.stringValue = model.searchQuery }
        if context.coordinator.focusToken != model.searchFocusToken {
            context.coordinator.focusToken = model.searchFocusToken
            DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        }
    }
}

// MARK: - Detail

private struct SettingsDetail: View {
    let model: SettingsModel

    var body: some View {
        if let pane = model.selectedPane {
            VStack(alignment: .leading, spacing: 0) {
                Text(pane.title)
                    .font(.title2.weight(.semibold))
                    .padding(.leading, 28)
                    .padding(.trailing, 56)
                    .padding(.top, 18)
                    .padding(.bottom, 2)
                    .accessibilityAddTraits(.isHeader)
                SettingsPaneForm(model: model, pane: pane)
                    .environment(\.settingsPaneID, pane.id)
                    .id(pane.id)
            }
        }
    }
}

private struct SettingsPaneForm: View {
    let model: SettingsModel
    let pane: SettingsSection
    @State private var handledScrollToken = 0

    private func scroll(_ proxy: ScrollViewProxy) {
        guard let request = model.scrollRequest, request.token > handledScrollToken else { return }
        handledScrollToken = request.token
        DispatchQueue.main.async {
            proxy.scrollTo(request.anchor, anchor: .center)
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                if pane.id == "activityAndNotifications" {
                    SettingsNotificationPermissionSection(model: model)
                }
                ForEach(pane.groups.filter { group in
                    let _ = model.revision
                    return group.rows.contains { $0.field.isVisible(in: model.defaults) }
                }, id: \.id) { group in
                    if group.rows.count == 1, case .shortcuts = group.rows[0].field {
                        SettingsShortcutSections(model: model)
                    } else if group.rows.count == 1, case .custom("canvasBackground", _) = group.rows[0].field {
                        if let editor = model.canvasBackground {
                            CanvasBackgroundSections(editor: editor, model: model)
                        } else {
                            Section(group.title ?? "") { InfoRow(text: "The canvas background is not available here.") }
                        }
                    } else if group.rows.count == 1, case .custom("usage", _) = group.rows[0].field {
                        SettingsUsageSections(settings: model, field: group.rows[0].field)
                    } else if group.id == SettingsSchema.usageRecordingGroupID {
                        // Drawn by the Usage sections, under the report it feeds.
                        EmptyView()
                    } else if group.id == SettingsModel.phoneNotificationsGroupID, model.hiddenGroupIDs.contains(group.id) {
                        let _ = model.revision
                        Section {
                            InfoRow(text: "Pair an iPhone to choose its notifications.")
                        } header: {
                            if let title = group.title { Text(title) }
                        }
                    } else if group.rows.count == 1, case .custom("agentCharacters", _) = group.rows[0].field {
                        AgentCharacterSections(model: model.agentCharacters, settings: model, field: group.rows[0].field)
                    } else {
                        Section {
                            ForEach(Array(group.rows.enumerated()), id: \.offset) { _, row in
                                SettingsFieldRow(model: model, row: row)
                            }
                        } header: {
                            if let title = group.title {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(title)
                                    if let subheading = group.subheading {
                                        SettingsGroupSubheading(text: subheading, learnMore: group.learnMore)
                                    }
                                }
                            }
                        } footer: {
                            let _ = model.revision
                            let hint = group.rows.compactMap(\.requires).first { !$0.isMet(in: model.defaults) }?.hint
                            let footer = [hint, group.footer].compactMap { $0 }.joined(separator: " ")
                            if !footer.isEmpty {
                                Text(footer)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .coordinateSpace(name: SettingsCoordinateSpace.pane)
            .background(GeometryReader { geometry in
                Color.clear
                    .onAppear { model.viewportSize = geometry.size }
                    .onChange(of: geometry.size) { _, size in model.viewportSize = size }
            })
            .onPreferenceChange(SettingsAnchorFrameKey.self) { frames in
                MainActor.assumeIsolated { model.noteFrames(frames) }
            }
            .onChange(of: model.scrollRequest) { _, _ in scroll(proxy) }
            .onAppear { scroll(proxy) }
        }
    }
}

/// What a group is, directly under its title; the docs link ends the sentence.
struct SettingsGroupSubheading: View {
    let text: String
    let learnMore: SettingsLearnMore?

    private var attributed: AttributedString {
        var result = AttributedString(text)
        if let learnMore, URL(string: learnMore.url) != nil,
           var link = try? AttributedString(markdown: "[\(learnMore.title)](\(learnMore.url))") {
            link.foregroundColor = .accentColor
            result.append(AttributedString(" "))
            result.append(link)
        }
        return result
    }

    var body: some View {
        Text(attributed)
            .font(.callout)
            .fontWeight(.regular)
            .textCase(nil)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One schema row, drawn by its kind.
struct SettingsFieldRow: View {
    let model: SettingsModel
    let row: SettingsRow

    var body: some View {
        let field = row.field
        let _ = model.revision
        if row.isVisible(in: model.defaults) {
            switch field {
            case .agentSounds:
                SettingsSoundRows(model: model)
            case .custom("harnessStatus", _):
                SettingsHarnessRows(model: model)
            case .custom("agentAccounts", _):
                SettingsAccountRows(model: model)
            case .shortcuts:
                EmptyView()
            default:
                let unmet = !(row.requires?.isMet(in: model.defaults) ?? true)
                rowContent(field)
                    .disabled(unmet)
                    .opacity(unmet ? 0.5 : 1)
                    .settingsAnchor(SettingsRegistry.anchor(for: field) ?? field.label, model: model)
                    .settingsResettable(field, model: model)
            }
        }
    }

    /// Short choices drawn side by side instead of as a menu.
    private static let segmentedKeys: Set<String> = [
        "array.updateChannel", SidebarLayout.defaultsKey, SidebarActiveIndicatorScope.defaultsKey,
        CanvasAutoLayoutConfig.activationKey, CanvasAutoLayoutConfig.growthKey,
        AgentCharacterConfig.iconScaleKey, AgentCharacterConfig.sizeKey, NavKeymap.leaderHoldDefaultsKey,
    ]

    @ViewBuilder
    private func rowContent(_ field: SettingsField) -> some View {
        switch field {
        case _ where row.optionalNumber != nil:
            OptionalNumberRow(row: row, spec: row.optionalNumber!, model: model)
        case .toggle where row.toggleTitles != nil:
            SegmentedToggleRow(row: row, titles: row.toggleTitles!, model: model)
        case .choice where row.segmented:
            PickerRow(row: row, model: model, segmented: true)
        case let .toggle(key, _, _) where key == PersonalRulesConfig.enabledKey:
            PersonalRulesToggleRow(row: row, model: model)
        case let .toggle(key, _, _) where key == ReplyStandard.enabledKey:
            ReplyRulesToggleRow(row: row, model: model)
        case .toggle:
            ToggleRow(row: row, model: model)
        case let .choice(key, _, _, _, _) where key == AgentContextAutoCompactionPolicy.modeKey:
            CompactionModeRow(row: row, model: model)
        case let .choice(key, _, _, _, _) where key == AgentContextAutoCompactionPolicy.compactAtKey:
            CompactionSizeRow(row: row, model: model)
        case let .choice(key, _, _, _, _) where key == DeleteConfirmPolicy.userDefaultsKey:
            CloseConfirmRow(row: row, model: model)
        case let .choice(key, _, _, _, _) where key == AgentCharacterConfig.motionKey:
            MotionSwitchRow(row: row, model: model)
        case let .choice(key, _, _, _, _) where Self.segmentedKeys.contains(key):
            SegmentedChoiceRow(row: row, model: model)
        case let .number(key, _, _, _, _, _) where NumberSliderRow.tracks.keys.contains(key):
            NumberSliderRow(row: row, model: model)
        case .custom("toolbarButtons", _):
            ToolbarButtonsRow(row: row, model: model)
        case let .choice(key, _, _, _, _) where key == AgentModelConfig.modelKey:
            SettingsModelPickerRow(model: model, row: row)
        case let .choice(key, _, _, _, _) where key == AgentBackendConfig.key:
            SettingsChoiceButtonRow(model: model, row: row, identifier: "settings.agentCLI")
        case let .choice(key, _, _, _, _) where key == AgentModelConfig.thinkingKey:
            if AgentComposerFooterView.hasEffortPicker(
                model.currentHarness,
                model: model.storedModel
            ) {
                SettingsChoiceButtonRow(model: model, row: row, identifier: "settings.agentEffort")
            }
        case let .choice(key, _, _, _, _) where key == AppTheme.defaultsKey:
            NeutralThemePickerRow(model: model, row: row)
        case let .choice(key, _, _, _, _) where key == SidebarHeaderBackground.defaultsKey:
            SidebarHeaderBackgroundSettingsRow(model: model, row: row)
        case let .choice(key, _, _, _, _) where key == SidebarActiveIndicatorStyle.defaultsKey:
            SidebarActiveIndicatorSettingsRow(model: model, row: row)
        case let .choice(key, _, _, _, _) where key == AgentCharacterConfig.bubbleStyleKey:
            TileAgentIconSettingsRow(model: model, row: row)
        case let .choice(key, _, _, _, _) where key == CornerStyle.defaultsKey:
            PickerRow(row: row, model: model, segmented: true)
        case .choice:
            PickerRow(row: row, model: model)
        case .slider:
            SliderRow(row: row, model: model)
        case .number:
            NumberRow(row: row, model: model)
        case let .text(key, _, _) where key == EditorPreferences.fontFamilyKey:
            SettingsFontFamilyRow(model: model, row: row)
        case .text:
            TextRow(row: row, model: model)
        case .url:
            TextRow(row: row, model: model, validatesURL: true)
        case .directory:
            PathRow(row: row, model: model)
        case let .info(text):
            InfoRow(text: text)
        case let .action(id, label, buttonTitle):
            let enabled = model.canPerform(action: id)
            ButtonRow(title: label, buttonTitle: buttonTitle,
                      help: enabled || id != "checkForUpdates" ? row.help : "Updates are checked in the released app only.",
                      enabled: enabled) { model.perform(action: id) }
        case let .custom(id, label):
            if let make = model.customViews[id] {
                EmbeddedAppKitView(make: make)
            } else if id == "companion" {
                InfoRow(text: "Not paired")
            } else {
                InfoRow(text: "\(label) is not available here.")
            }
        case .agentSounds, .shortcuts:
            EmptyView()
        }
    }
}

/// The personal-rules switch with the outcome of the last launch's read
/// beside it. Reading state only: the file is read at launch, never here.
struct PersonalRulesToggleRow: View {
    let row: SettingsRow
    let model: SettingsModel

    var body: some View {
        let binding = model.binding(for: row.field)
        let status = binding.bool ? PersonalRulesToggleRow.status() : nil
        Toggle(isOn: Binding(get: { binding.bool }, set: { binding.set(.bool($0)) })) {
            SettingsRowLabel(title: row.field.label, help: [row.help, status].compactMap { $0 }.joined(separator: " "))
        }
        .toggleStyle(.switch)
    }

    static func status(source: PersonalRulesSource = .shared,
                       instructions: HostLaunchInstructions = .shared) -> String {
        guard let outcome = source.lastOutcome else { return "Not read yet: it is read when the next Codex or Pi agent starts." }
        return [outcome.summary, instructions.codexNote.value.map { $0 + "." }].compactMap { $0 }.joined(separator: " ")
    }
}

/// The reply-rules switch with why the last Codex launch went without host
/// text, when it did. Reading state only.
struct ReplyRulesToggleRow: View {
    let row: SettingsRow
    let model: SettingsModel

    var body: some View {
        let binding = model.binding(for: row.field)
        let status = binding.bool ? ReplyRulesToggleRow.status() : nil
        Toggle(isOn: Binding(get: { binding.bool }, set: { binding.set(.bool($0)) })) {
            SettingsRowLabel(title: row.field.label, help: [row.help, status].compactMap { $0 }.joined(separator: " "))
        }
        .toggleStyle(.switch)
    }

    static func status(instructions: HostLaunchInstructions = .shared) -> String? {
        instructions.codexNote.value.map { $0 + "." }
    }
}

// MARK: - Model picker

private struct SettingsModelPickerRow: View {
    let model: SettingsModel
    let row: SettingsRow

    var body: some View {
        let items = model.modelPickerItems()
        let missing = items.first { !$0.offered }
        VStack(alignment: .leading, spacing: 6) {
            let selectedTitle = items.first { $0.id == model.storedModel }.map { $0.offered ? $0.title : "\($0.id) (not offered)" }
                ?? model.storedModel
            SettingsChoiceLine(
                label: row.field.label,
                help: items.isEmpty ? "Waiting for \(model.currentHarness.rawValue) to list its models." : row.help,
                identifier: "settings.agentModel",
                items: items.map { ChoiceItem(id: $0.id, title: $0.offered ? $0.title : "\($0.id) (not offered)", detail: nil, icon: nil,
                                              enabled: $0.offered, destructive: false, toolTip: nil) },
                selectedID: model.storedModel, selectedTitle: selectedTitle,
                onSelect: { model.write(.string($0), to: row.field) })
            if let missing {
                Label("\(model.currentHarness.rawValue) does not offer \(missing.id). Choose one of its models.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("ArraySettingsModelWarning")
            }
        }
    }
}

/// A plain choice (Agent CLI, Reasoning effort) on the same button as Model.
struct SettingsChoiceButtonRow: View {
    let model: SettingsModel
    let row: SettingsRow
    let identifier: String

    var body: some View {
        if case let .choice(key, label, schemaOptions, _, _) = row.field {
            let options = key == AgentModelConfig.thinkingKey
                ? AgentModelConfig.thinkingOptions(for: model.storedModel, harness: model.currentHarness) : schemaOptions
            let current = model.binding(for: row.field).string
            // A stored value this CLI/model no longer lists still has to name itself.
            let items = (options.contains(current) ? options : [current] + options).map {
                ChoiceItem(id: $0, title: row.field.displayTitle(forOption: $0), detail: nil, icon: nil,
                           enabled: true, destructive: false, toolTip: nil)
            }
            SettingsChoiceLine(
                label: label, help: row.help, identifier: identifier, items: items, selectedID: current,
                selectedTitle: items.first { $0.id == current }?.title ?? row.field.displayTitle(forOption: current),
                onSelect: { model.write(.string($0), to: row.field) })
        }
    }
}

/// The label on the left and a ChoiceButton on the right, the button's title
/// in the row label's font and on its baseline, its chevron on the trailing edge.
private struct SettingsChoiceLine: View {
    let label: String
    let help: String?
    let identifier: String
    let items: [ChoiceItem]
    let selectedID: String
    let selectedTitle: String
    let onSelect: (String) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            SettingsRowLabel(title: label, help: help)
            Spacer()
            SettingsChoiceControl(label: label, identifier: identifier, items: items, selectedID: selectedID, onSelect: onSelect)
                .frame(width: ChoiceButton.fittingWidth(forTitle: selectedTitle, font: SettingsChoiceControl.titleFont),
                       height: ChoiceButton.controlHeight)
                // The button's own inset would pull its chevron in from the row's trailing edge.
                .padding(.trailing, -ChoiceButton.horizontalPadding(zoom: .default))
                .alignmentGuide(.firstTextBaseline) { _ in
                    SettingsChoiceControl.baselineFromTop
                }
        }
    }
}

/// The settings choice button: Array's shared surface, painting nothing at
/// rest, titled in the row label's 13 pt regular.
private struct SettingsChoiceControl: NSViewRepresentable {
    let label: String
    let identifier: String
    let items: [ChoiceItem]
    let selectedID: String
    let onSelect: (String) -> Void

    static let titleFont = NSFont.systemFont(ofSize: 13, weight: .regular)
    @MainActor static var baselineFromTop: CGFloat {
        let probe = ChoiceButton(title: "Probe")
        probe.titleFont = titleFont
        return probe.titleBaselineFromTop
    }

    func makeNSView(context: Context) -> ChoiceButton {
        let button = ChoiceButton(title: label)
        button.setAccessibilityLabel(label)
        button.setAccessibilityIdentifier(identifier)
        button.restingFillsComposer = false
        button.titleFont = Self.titleFont
        return button
    }

    func updateNSView(_ button: ChoiceButton, context: Context) {
        button.items = items
        button.selectedID = selectedID
        button.onSelection = { item in onSelect(item.id) }
    }
}

// MARK: - Editor font

private enum MonospacedFontFamilies {
    /// Computed once: checking every installed family for fixed pitch is not free.
    @MainActor static let all: [String] = {
        NSFontManager.shared.availableFontFamilies.filter { family in
            guard let font = NSFont(name: family, size: 12) else { return false }
            return font.isFixedPitch || font.fontDescriptor.symbolicTraits.contains(.monoSpace)
        }
    }()
}

private struct SettingsFontFamilyRow: View {
    let model: SettingsModel
    let row: SettingsRow

    var body: some View {
        let binding = model.binding(for: row.field)
        let current = binding.string
        var families = [EditorPreferences.defaultFontFamily] + MonospacedFontFamilies.all
        if !families.contains(current) { families.insert(current, at: 1) }
        return Picker(selection: Binding(get: { current }, set: { binding.set(.string($0)) })) {
            ForEach(families, id: \.self) { family in
                Text(family).tag(family)
            }
        } label: {
            SettingsRowLabel(title: row.field.label, help: row.help)
        }
        .pickerStyle(.menu)
    }
}

// MARK: - Accounts (.plans/101)

/// One saved login as Settings lists it.
struct SettingsAccountRow: Equatable {
    let id: String
    let harness: AgentHarness
    /// `Personal`, `Work`.
    let title: String
    /// `personal@example.com · Max`, or why there is none.
    let detail: String
    /// The account every agent of this CLI uses now.
    let isActive: Bool
    /// The CLI is switching TO this account: running turns are finishing.
    let switchingDetail: String?
    /// The CLI answered that this account has no login.
    let signedOut: Bool
    /// Another saved account of this CLI holds the SAME login (organisation):
    /// its label. A switch between the two would change nothing.
    var sameLoginAs: String? = nil
    /// The switch has waited past its deadline: offer "Move now".
    var switchStalled = false
    /// The account being left while turns finish on it: switching back is allowed.
    var leaving = false
    /// Offer the CLI's own sign-in for this account.
    var canSignIn: Bool { signedOut || sameLoginAs != nil }
    var canSwitch: Bool { !canSignIn && (!isActive || leaving) && switchingDetail == nil }

    /// The one button a row offers: what its title says and what pressing runs.
    enum PrimaryAction: Equatable { case signIn, moveNow, switchTo }
    var primaryAction: PrimaryAction? {
        if canSignIn { return .signIn }
        if switchStalled { return .moveNow }
        return canSwitch ? .switchTo : nil
    }
}

/// Settings ▸ Agents ▸ Accounts: per CLI, the account in use first, then the
/// other saved logins with Switch, then Add. One login per CLI for the app.
private struct SettingsAccountRows: View {
    let model: SettingsModel
    @State private var renameTarget: SettingsAccountRow?
    @State private var renameText = ""

    static func accountName(_ harness: AgentHarness) -> String {
        switch harness {
        case .claudeCode: return "Claude"
        case .codex: return "Codex"
        case .gemini: return "Gemini"
        case .pi: return "Pi"
        }
    }

    var body: some View {
        let _ = model.revision
        let rows = model.accountRows?() ?? []
        VStack(alignment: .leading, spacing: 10) {
            ForEach(AgentHarness.allCases.filter { $0.supports(.accountSwitching) }, id: \.self) { harness in
                let mine = rows.filter { $0.harness == harness }
                if !mine.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(Self.accountName(harness))
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(mine, id: \.id) { row in
                            StatusRow(
                                title: row.title,
                                status: status(row),
                                symbol: symbol(row),
                                tone: row.sameLoginAs != nil || row.signedOut ? .warning : (row.isActive && !row.switchStalled ? .good : .neutral),
                                detail: row.switchingDetail ?? row.detail,
                                actionTitle: actionTitle(row),
                                action: { action(row) })
                            .settingsRenderedText("account.\(row.id)", "\(row.title): \(status(row)) · \(row.switchingDetail ?? row.detail)", model: model)
                            manageLine(row)
                        }
                        if mine.count >= 2, let isOn = model.accountFallbackEnabled, let set = model.onSetAccountFallback {
                            Toggle(isOn: Binding(get: { isOn() }, set: { set($0) })) {
                                SettingsRowLabel(
                                    title: "Move to another account when one runs out",
                                    help: "If the selected account reaches its limit, Array picks the signed-in account with the most room for every \(Self.accountName(harness)) agent. Running turns finish on their original account.")
                            }
                            .toggleStyle(.switch)
                            .settingsRenderedText("account.fallback.\(harness.rawValue)", isOn() ? "fallback on" : "fallback off", model: model)
                        }
                        if let add = model.onAddAccount {
                            Button("Add \(Self.accountName(harness)) account…") { add(harness) }
                                .settingsRenderedText("account.add.\(harness.rawValue)", "add", model: model)
                        }
                    }
                }
            }
        }
        .settingsAnchor("agentAccounts.list", model: model)
        .alert("Rename account", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                if let target = renameTarget { model.onRenameAccount?(target.id, renameText) }
                renameTarget = nil
            }
            .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { renameTarget = nil }
        } message: {
            Text("Only the name changes. The login stays where it is.")
        }
    }

    /// Rename, and the CLI's own sign-in again in this account's folder: the
    /// two ways to fix a label that names the wrong login.
    @ViewBuilder
    private func manageLine(_ row: SettingsAccountRow) -> some View {
        let rename = model.onRenameAccount != nil
        // "Sign In…" is already the row's action when it is signed out or a duplicate.
        let signInAgain = model.onSignInAccount != nil && !row.canSignIn
        if rename || signInAgain {
            HStack(spacing: 12) {
                if rename {
                    Button("Rename…") { renameTarget = row; renameText = row.title }
                        .buttonStyle(.link)
                }
                if signInAgain {
                    Button("Sign in again…") { model.onSignInAccount?(row.id) }
                        .buttonStyle(.link)
                }
            }
            .font(.callout)
            .settingsRenderedText(
                "account.manage.\(row.id)",
                [rename ? "Rename…" : nil, signInAgain ? "Sign in again…" : nil].compactMap { $0 }.joined(separator: " "),
                model: model)
        }
    }

    private func status(_ row: SettingsAccountRow) -> String {
        if let other = row.sameLoginAs { return "Same login as \(other)" }
        if row.switchingDetail != nil { return row.switchStalled ? "Waiting" : "Switching…" }
        if row.isActive { return "In use" }
        return row.signedOut ? "Not signed in" : "Saved"
    }

    private func symbol(_ row: SettingsAccountRow) -> String {
        if row.sameLoginAs != nil { return "exclamationmark.triangle" }
        if row.switchingDetail != nil { return row.switchStalled ? "clock" : "arrow.triangle.2.circlepath" }
        if row.isActive { return "checkmark.circle.fill" }
        return row.signedOut ? "person.crop.circle.badge.exclamationmark" : "person.crop.circle"
    }

    private func actionTitle(_ row: SettingsAccountRow) -> String? {
        switch row.primaryAction {
        case .signIn?: return model.onSignInAccount != nil ? "Sign In…" : nil
        case .moveNow?: return model.onFinishAccountSwitch != nil ? "Move now" : nil
        case .switchTo?: return model.onSwitchAccount != nil ? "Switch to \(row.title)" : nil
        case nil: return nil
        }
    }

    private func action(_ row: SettingsAccountRow) {
        model.performAccountAction(row)
    }
}

// MARK: - Agent CLIs

private struct SettingsHarnessRows: View {
    let model: SettingsModel

    private func describe(_ readiness: HarnessReadiness) -> (String, String, StatusRow.Tone, Bool) {
        switch readiness {
        case .ready: return ("Ready", "checkmark.circle.fill", .good, false)
        case .checking: return ("Checking…", "clock", .neutral, false)
        case .missing: return ("Not installed", "xmark.circle", .warning, false)
        case .loggedOut: return ("Signed out", "person.crop.circle.badge.exclamationmark", .warning, true)
        case let .unavailable(reason): return (reason.isEmpty ? "Unavailable" : reason, "exclamationmark.triangle", .warning, true)
        }
    }

    private func detail(_ harness: AgentHarness, _ readiness: HarnessReadiness) -> String {
        if readiness == .missing {
            return "Not found on this Mac. Install it, then reopen Settings."
        }
        switch harness {
        case .claudeCode: return "Signs in with your Claude account."
        case .codex: return "Signs in with your ChatGPT account."
        case .gemini: return "Signs in with your Google account through Antigravity's agy."
        case .pi: return "Signs in per provider with pi's /login."
        }
    }

    var body: some View {
        ForEach(AgentHarness.allCases, id: \.self) { harness in
            let readiness = model.readiness(of: harness)
            let (status, symbol, tone, canSignIn) = describe(readiness)
            VStack(alignment: .leading, spacing: 6) {
                StatusRow(title: harness.rawValue, status: status, symbol: symbol, tone: tone,
                          detail: detail(harness, readiness),
                          actionTitle: canSignIn && model.onSignIn != nil ? "Sign In…" : nil,
                          action: { model.onSignIn?(harness) })
                if let center = model.cliUpdates, readiness != .missing {
                    SettingsCLIUpdateLine(harness: harness, center: center, model: model)
                }
            }
            .settingsAnchor("harness.\(harness.rawValue)", model: model)
        }
    }
}

/// Under each CLI row: the installed version, "→ newer" with Update when Array
/// may run the update, the live output while it runs, then the result. When
/// Array may not run it (unknown, mise, unwritable) it says why and shows the
/// command to run instead.
struct SettingsCLIUpdateLine: View {
    let harness: AgentHarness
    let center: AgentCLIUpdateCenter
    let model: SettingsModel
    @State private var cornerStyle = CornerStyle.current

    static func identifier(_ part: String, _ harness: AgentHarness) -> String {
        "cliUpdate.\(part).\(harness.rawValue)"
    }

    var body: some View {
        let status = center.status(harness)
        if let installed = status.installed {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    versionText(installed: installed, status: status)
                    if let owner = status.plan?.owner, owner != .unknown {
                        Text("· \(owner.label)").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if status.isRunning {
                        ProgressView().controlSize(.small)
                        Text("Updating…").font(.callout).foregroundStyle(.secondary)
                            .settingsRenderedText(Self.identifier("spinner", harness), "Updating…", model: model)
                    } else if status.canUpdate {
                        Button("Update") { center.update(harness) }
                            .settingsRenderedText(Self.identifier("button", harness), "Update", model: model)
                    }
                }
                if case let .running(log) = status.phase {
                    logView(log.isEmpty ? "Starting…" : log)
                } else if case let .finished(result) = status.phase {
                    resultView(result)
                } else if status.hasNewer, let plan = status.plan, !plan.isRunnable {
                    manualView(plan)
                }
            }
        }
    }

    private func versionText(installed: String, status: AgentCLIUpdateCenter.Status) -> some View {
        let text = status.hasNewer ? "\(installed) → \(status.latest ?? "")" : installed
        return Text(text)
            .font(.callout.monospacedDigit())
            .foregroundStyle(status.hasNewer ? Color.primary : Color.secondary)
            .accessibilityValue(text)
            .settingsRenderedText(Self.identifier("version", harness), text, model: model)
    }

    private func logView(_ text: String) -> some View {
        ScrollView {
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .settingsRenderedText(Self.identifier("log", harness), text, model: model)
        }
        .defaultScrollAnchor(.bottom)
        .frame(height: 96)
        .padding(6)
        .background(RoundedRectangle(cornerRadius: cornerStyle.cgRadius(6), style: .continuous)
            .fill(Color.secondary.opacity(0.12))
            .onCornerStyleChange($cornerStyle))
    }

    @ViewBuilder
    private func resultView(_ result: AgentCLIUpdateResult) -> some View {
        let good: Bool = {
            switch result {
            case .updated, .unchanged: return true
            default: return false
            }
        }()
        Label(result.summary, systemImage: good ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            .font(.callout)
            .foregroundStyle(good ? Color.green : Color.orange)
            .settingsRenderedText(Self.identifier("result", harness), result.summary, model: model)
        if !good, !result.output.isEmpty {
            logView(result.output)
        }
    }

    @ViewBuilder
    private func manualView(_ plan: AgentCLIUpdatePlan) -> some View {
        if let guidance = plan.guidance {
            Text(guidance)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .settingsRenderedText(Self.identifier("guidance", harness), guidance, model: model)
        }
        if let command = plan.manualCommand {
            Text(command)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .settingsRenderedText(Self.identifier("command", harness), command, model: model)
        }
    }
}

// MARK: - Sounds

private struct SettingsSoundRows: View {
    let model: SettingsModel
    @State private var renameTarget: AgentSoundManifestEntry?
    @State private var renameText = ""

    var body: some View {
        let _ = model.revision
        Toggle(isOn: Binding(get: { model.soundsEnabled }, set: { model.soundsEnabled = $0 })) {
            SettingsRowLabel(title: "Play agent sounds", help: nil)
        }
        .toggleStyle(.switch)
        .settingsAnchor("sounds.master", model: model)
        .alert("Rename sound", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                if let target = renameTarget { model.renameSound(target.id, to: renameText) }
                renameTarget = nil
            }
            Button("Cancel", role: .cancel) { renameTarget = nil }
        }

        if model.soundsEnabled {
            LabeledContent {
                HStack(spacing: 10) {
                    Slider(value: Binding(get: { model.soundVolume }, set: { model.soundVolume = $0 }), in: 0...1) { editing in
                        if !editing { model.playSample() }
                    }
                    .frame(minWidth: 160, maxWidth: 240)
                    Text(SettingsValueFormat.percent.string(for: model.soundVolume))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .trailing)
                }
            } label: {
                SettingsRowLabel(title: "Volume", help: nil)
            }
            .settingsAnchor("sounds.volume", model: model)

            ForEach(AgentSignalKind.allCases.sorted(by: { $0.priority > $1.priority }), id: \.self) { kind in
                soundRuleRow(kind)
                    .settingsAnchor("sounds.kind.\(kind.rawValue)", model: model)
            }

            Toggle(isOn: Binding(get: { model.characterSoundsEnabled }, set: { model.characterSoundsEnabled = $0 })) {
                SettingsRowLabel(title: AgentCharacterCopy.sounds,
                                 help: "Agent icons make their own sounds instead of the ones above.")
            }
            .toggleStyle(.switch)
            .accessibilityIdentifier("ArraySettingsCharacterSounds")
            .settingsAnchor("sounds.characters", model: model)

            LabeledContent {
                HStack {
                    Button("Import…") { model.importSounds() }
                }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    SettingsRowLabel(title: "Custom sounds", help: model.importedSounds.isEmpty ? "Add your own audio files to choose them above." : nil)
                    ForEach(model.importedSounds) { entry in
                        HStack(spacing: 8) {
                            Text(entry.name)
                            Spacer(minLength: 8)
                            Button("Rename…") { renameTarget = entry; renameText = entry.name }
                                .buttonStyle(.link)
                            Button("Remove") { model.removeSound(entry.id) }
                                .buttonStyle(.link)
                        }
                        .font(.callout)
                    }
                }
            }
            .settingsAnchor("sounds.library", model: model)
        }
    }

    private func soundRuleRow(_ kind: AgentSignalKind) -> some View {
        let rule = model.soundRule(kind)
        return LabeledContent {
            HStack(spacing: 8) {
                SoundChoice(model: model, kind: kind)
                    .frame(width: 140, height: 28)
                    .disabled(!rule.enabled)
                    .opacity(rule.enabled ? 1 : 0.5)
                Button {
                    model.playSample(rule.sound)
                } label: {
                    Image(systemName: "play.fill")
                }
                .buttonStyle(.borderless)
                .disabled(!rule.enabled)
                .accessibilityLabel("Play \(kind.settingsTitle) sound")
                Toggle("", isOn: Binding(get: { rule.enabled }, set: { model.setSoundEnabled($0, for: kind) }))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .accessibilityLabel("Play a sound when \(kind.settingsTitle.lowercased())")
            }
        } label: {
            SettingsRowLabel(title: kind.settingsTitle, help: kind.settingsHelp)
        }
    }
}

/// An event's sound, chosen in the app's own choice popover rather than a stock
/// pop-up button.
private struct SoundChoice: NSViewRepresentable {
    let model: SettingsModel
    let kind: AgentSignalKind

    func makeNSView(context: Context) -> ChoiceButton {
        let button = ChoiceButton(title: "")
        button.setAccessibilityLabel("\(kind.settingsTitle) sound")
        return button
    }

    func updateNSView(_ button: ChoiceButton, context: Context) {
        let kind = kind
        let model = model
        button.items = model.soundEntries.map { ChoiceItem(id: $0.id.rawValue, title: $0.name) }
        button.selectedID = model.soundRule(kind).sound.rawValue
        button.onSelection = { item in model.setSound(AgentSoundReference(rawValue: item.id), for: kind) }
    }
}

// MARK: - Keyboard shortcuts

private struct SettingsShortcutSections: View {
    let model: SettingsModel

    var body: some View {
        ForEach(model.shortcutGroups) { group in
            Section(group.title) {
                ForEach(group.entries, id: \.id) { entry in
                    SettingsShortcutRow(model: model, entry: entry)
                        .settingsAnchor("shortcut.\(entry.id)", model: model)
                }
            }
        }
    }
}

private struct SettingsShortcutRow: View {
    let model: SettingsModel
    let entry: ShortcutCatalogEntry

    var body: some View {
        let recording = model.recordingEntryID == entry.id
        LabeledContent {
            HStack(spacing: 8) {
                if recording {
                    ChordCaptureRepresentable(model: model, entryID: entry.id)
                        .frame(width: 250, height: 22)
                } else {
                    Text(entry.chordDisplay.isEmpty ? "None" : entry.chordDisplay)
                        .font(.body.monospaced())
                        .foregroundStyle(entry.chordDisplay.isEmpty ? .tertiary : .secondary)
                }
                if entry.configurable, entry.editTarget != nil {
                    Button(recording ? "Cancel" : "Record") {
                        recording ? model.cancelRecording() : model.beginRecording(entry.id)
                    }
                    .controlSize(.small)
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.label)
                if let message = model.captureMessages[entry.id] {
                    Text(message).font(.callout).foregroundStyle(.red)
                }
            }
        }
        .contextMenu {
            if entry.configurable, entry.editTarget != nil {
                Button("Reset to Default") { model.resetShortcut(entry.id) }
                if model.canUnassign(entry) {
                    Button("Remove Shortcut") { model.unassignShortcut(entry.id) }
                }
            }
        }
    }
}

/// The existing AppKit chord capture, hosted in the row while recording.
private struct ChordCaptureRepresentable: NSViewRepresentable {
    let model: SettingsModel
    let entryID: String

    func makeNSView(context: Context) -> ChordCaptureView {
        let view = ChordCaptureView()
        view.onCapture = { keyCode, modifiers, character in
            model.finishCapture(entryID: entryID, keyCode: keyCode, modifiers: modifiers, character: character)
            if let message = model.captureMessages[entryID] { view.showValidationError(message) }
        }
        view.onCancel = { model.cancelRecording() }
        DispatchQueue.main.async { view.beginCapture() }
        return view
    }

    func updateNSView(_ nsView: ChordCaptureView, context: Context) {}
}
