import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// Provider-driven completion presentation. The controller owns exactly one
/// request generation: text/selection changes cancel the previous task, and the
/// generation guard prevents an uncooperative stale provider from repainting the
/// surface after a newer query or detach.
@MainActor
final class CompletionPopoverController {
    private let popover = ChoicePopoverController()
    private var requestTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private weak var textView: ComposerTextView?
    private var insertionInProgress = false
    private var completionsByChoiceID: [String: AgentCompletion] = [:]
    /// The query on screen or in flight, and where it is anchored. A refresh
    /// that would ask the same thing again (a selection notification with no
    /// change, a context rebind) leaves it alone instead of hiding the rows and
    /// waiting on the provider a second time.
    private var currentQuery: AgentCompletionQuery?
    private var currentAnchor: NSRect?
    /// The generation still waiting on its provider, if any.
    private var pendingGeneration: UInt64?
    private(set) var qaRequestStartCount = 0
    /// Return/Tab arrived while a slash filter was still on its way: accept the
    /// new best match the moment it lands rather than a row of the old query.
    private var deferredAccept = false
    /// The trigger of the rows on screen: an in-place refresh never turns a
    /// slash menu into a file picker or back.
    private var presentedTrigger: Character?
    /// The query text of the rows on screen: a refresh for the same text (a
    /// catalogue change) keeps the highlighted row; a new text refocuses.
    private var presentedQueryText: String?

    /// WS5: the page zoom the completion panel draws at.
    ///
    /// The panel is NOT a subview of the tile, so `AgentPageZoomScaling.apply`
    /// never reaches it. The composer that owns this controller forwards its own
    /// rung here; the controller passes it straight to the popover it hosts.
    var pageZoom: AgentPageZoom = .default {
        didSet { popover.pageZoom = pageZoom }
    }

    var isPresented: Bool { popover.isPresented }
    var qaLastSelfDismissal: String? { popover.qaLastSelfDismissal }

    deinit {
        requestTask?.cancel()
        MainActor.assumeIsolated { popover.dismiss() }
    }

    func update(
        text: String,
        selection: NSRange,
        source: any AgentCompletionSuggestionSource,
        context: AgentCompletionContext?,
        navigationPath: String?,
        anchor: NSRect,
        relativeTo textView: ComposerTextView,
        onAccept: @escaping (AgentCompletion, NSRange) -> Void
    ) {
        let detectedQuery = insertionInProgress
            ? nil
            : AgentCompletionQueryDetector.activeQuery(in: text, selection: selection)
        let query = detectedQuery.map { detectedQuery in
            let fileNavigation = detectedQuery.trigger == "@"
                ? Self.fileNavigation(
                    queryText: detectedQuery.text,
                    navigationPath: navigationPath,
                    checkoutRoot: context?.checkoutRoot
                )
                : nil
            return AgentCompletionQuery(
                trigger: detectedQuery.trigger,
                text: fileNavigation?.queryText ?? detectedQuery.text,
                replacementRange: detectedQuery.replacementRange,
                context: context,
                navigationPath: fileNavigation?.navigationPath
            )
        }
        if let query, query == currentQuery, anchor == currentAnchor, self.textView === textView,
           popover.isPresented || pendingGeneration == generation {
            return
        }

        requestTask?.cancel()
        generation &+= 1
        let requestedGeneration = generation
        self.textView = textView

        // TextKit synchronously reports text/selection changes while a completion
        // replacement is being inserted. Do not immediately reopen the accepted
        // query from those callbacks.
        guard let query else {
            dismissSurface()
            return
        }
        currentQuery = query
        currentAnchor = anchor

        // A slash menu that is already open keeps its rows while the next
        // filter runs, so typing reads as one surface narrowing rather than a
        // panel blinking per keystroke. Those rows are inert in the meantime:
        // their selection handler is generation-guarded, and Return/Tab is
        // deferred to the new rows (`deferredAccept`). Any other surface still
        // hides old-query rows at once.
        let keepsOpenSlashMenu = popover.isPresented && popover.motion == .composer
            && presentedTrigger == query.trigger
        if !keepsOpenSlashMenu {
            popover.dismiss()
            textView.suggestionsAreVisible = false
        }
        deferredAccept = false
        pendingGeneration = requestedGeneration
        requestTask = Task { [weak self, weak textView] in
            defer {
                if self?.pendingGeneration == requestedGeneration { self?.pendingGeneration = nil }
            }
            self?.qaRequestStartCount += 1
            let suggestions = await source.suggestions(for: query)
            let staleWitness = ProcessInfo.processInfo.environment[
                "CONTINUUM_P4_9_STALE_NEGATIVE_WITNESS"
            ] == "1"
            guard !Task.isCancelled || staleWitness,
                  let self,
                  let textView,
                  (self.generation == requestedGeneration || staleWitness),
                  textView.window != nil else { return }
            var displayedSuggestions = suggestions
            if query.trigger == "@", query.text.isEmpty,
               let root = query.context?.checkoutRoot.standardizedFileURL,
               let current = Self.fileScopeURL(
                   navigationPath: query.navigationPath,
                   checkoutRoot: root
               ),
               current.path != "/" {
                let parent = current.deletingLastPathComponent().standardizedFileURL
                let parentDetail: String
                if parent.path == root.path {
                    parentDetail = root.lastPathComponent
                } else if parent.path.hasPrefix(root.path + "/") {
                    parentDetail = String(parent.path.dropFirst(root.path.count + 1))
                } else {
                    parentDetail = parent.path
                }
                displayedSuggestions.insert(AgentCompletion(
                    id: "completion-parent-directory",
                    title: "../",
                    detail: parentDetail,
                    insertionText: "@",
                    score: Int.max,
                    payload: .directory(DirectoryNavigationTarget(directoryURL: parent)),
                    provenance: AgentCompletionProvenance(
                        backend: query.context?.backend,
                        scope: .project,
                        sourceIdentifier: parent.path,
                        invocationName: "../"
                    )
                ), at: 0)
            }
            // A nested directory can legitimately contain no referenceable
            // children. The synthetic parent row is still actionable in that
            // state, so decide whether to dismiss only after adding it.
            let slashEmptyState = query.trigger == "/" && displayedSuggestions.isEmpty && !query.text.isEmpty
            guard !displayedSuggestions.isEmpty || slashEmptyState else {
                self.dismissSurface()
                return
            }
            // A row is its completion's own identity, not its position: a
            // same-query catalogue refresh keeps the user's highlighted row,
            // and same-named commands from two sources stay two rows.
            var seenKeys = Set<String>()
            let keyed = displayedSuggestions.map { completion in
                var key = completion.id
                var suffix = 1
                while !seenKeys.insert(key).inserted { suffix += 1; key = "\(completion.id)#\(suffix)" }
                return (key: key, completion: completion)
            }
            let byKey = Dictionary(uniqueKeysWithValues: keyed.map { ($0.key, $0.completion) })
            self.completionsByChoiceID = byKey
            var items = keyed.map {
                var item = ChoiceItem(
                    id: $0.key,
                    title: Self.rowTitle(for: $0.completion),
                    detail: query.trigger == "@" ? Self.fileRowDetail(for: $0.completion) : $0.completion.detail,
                    icon: query.trigger == "@" ? Self.fileRowIcon(for: $0.completion) : Self.commandRowIcon(for: $0.completion),
                    enabled: $0.completion.isEnabled,
                    destructive: Self.isDestructive($0.completion)
                )
                if query.trigger == "/" {
                    item.trailing = Self.commandSourceLabel(for: $0.completion)
                    item.titleEmphasis = Self.matchedRanges(of: query.text, in: item.title)
                }
                return item
            }
            if slashEmptyState {
                // Disabled, so it is never focused or accepted: Return falls
                // through to the composer and sends the text as typed.
                items = [ChoiceItem(
                    id: Self.emptyStateID,
                    title: "No commands match \u{201C}/\(query.text)\u{201D}",
                    detail: "Keep typing, or press Esc to close",
                    enabled: false
                )]
            }
            let popoverLayout: ChoicePopoverLayout
            let listPresentation: ChoiceListPresentation
            if query.trigger == "@" {
                let breadcrumb = Self.fileBreadcrumb(
                    navigationPath: query.navigationPath,
                    checkoutRoot: query.context?.checkoutRoot
                )
                popoverLayout = .completion(CompletionPopoverLayout(
                    breadcrumb: breadcrumb,
                    footer: "Type to fuzzy find   ↑↓ Choose   Tab/→ Open folder   ↵ Add"
                ))
                listPresentation = .completions
            } else {
                popoverLayout = .commands(CommandPopoverLayout())
                listPresentation = .slashCommands
            }
            self.popover.pageZoom = self.pageZoom
            let accepts: (ChoiceItem) -> Bool = { [weak self] item in
                guard let self else { return false }
                return self.generation == requestedGeneration && byKey[item.id] != nil
            }
            let accept: (ChoiceItem) -> Void = { [weak self, weak textView] item in
                guard let self,
                      let textView,
                      accepts(item),
                      let completion = byKey[item.id] else { return }
                textView.suggestionsAreVisible = false
                self.insertionInProgress = true
                if case let .insertText(text) = completion.payload {
                    textView.insertCompletion(text, replacementRange: query.replacementRange)
                } else {
                    onAccept(completion, query.replacementRange)
                }
                self.insertionInProgress = false
            }
            let completionLayout: CompletionPopoverLayout?
            if case let .completion(layout) = popoverLayout { completionLayout = layout } else { completionLayout = nil }
            if self.presentedTrigger == query.trigger,
               self.popover.motion == .composer,
               self.popover.refresh(
                   items: items, completionLayout: completionLayout, anchor: anchor,
                   refocusFirst: self.presentedQueryText != query.text,
                   accepts: accepts, onSelection: accept) {
                self.presentedQueryText = query.text
                textView.suggestionsAreVisible = true
                self.flushDeferredAccept()
                return
            }
            // Every composer completion surface shares the composer layer.
            self.popover.motion = .composer
            self.presentedTrigger = query.trigger
            self.presentedQueryText = query.text
            self.popover.present(
                items: items,
                selectedID: nil,
                presentation: listPresentation,
                layout: popoverLayout,
                anchor: anchor,
                relativeTo: textView,
                takesFocus: false,
                onSelection: accept,
                // The panel closed itself (outside click, Escape, window
                // change): nothing still pending may accept after it.
                onDismiss: { [weak self] in self?.dismiss() }
            )
            self.popover.acceptsSelection = accepts
            textView.suggestionsAreVisible = self.popover.isPresented
            self.flushDeferredAccept()
        }
    }

    private func flushDeferredAccept() {
        guard deferredAccept else { return }
        deferredAccept = false
        popover.perform(.accept)
    }

    /// Routes keyboard navigation while the passive panel leaves the native
    /// editor first responder so typing and IME continue through TextKit.
    @discardableResult
    func perform(_ command: ChoiceListCommand) -> Bool {
        let accepting = command == .accept || command == .complete
        // The rows on screen answer an older query; the new ones are a
        // provider hop away. Accept those, not these. This comes first: an
        // empty state on screen says nothing about the results in flight, so
        // Return must never fall through and send the draft meanwhile.
        if accepting, popover.isPresented, popover.motion == .composer,
           pendingGeneration == generation {
            deferredAccept = true
            return true
        }
        // Nothing actionable (the slash empty state): Return and Tab belong to
        // the composer again, so the draft sends as typed.
        if accepting, popover.isPresented,
           popover.listView?.items.contains(where: \.enabled) == false {
            return false
        }
        let focused = popover.listView?.focusedID.flatMap { completionsByChoiceID[$0] }
        let focusedIsDirectory: Bool = {
            if case .directory? = focused?.payload { return true }
            return false
        }()
        switch command {
        case .open:
            // Right opens a focused folder; on any other row it is the editor's
            // key and moves the caret.
            guard popover.isPresented, focusedIsDirectory else { return false }
            return popover.perform(.open)
        case .complete:
            // Tab completes the row, as in a shell; on a folder it opens it.
            return popover.perform(focusedIsDirectory ? .open : .accept)
        default:
            return popover.perform(command)
        }
    }

    /// Called for Escape, caret movement that has no active query, and tile
    /// detach. Cancellation is immediate even if a provider ignores it.
    func dismiss() {
        requestTask?.cancel()
        requestTask = nil
        generation &+= 1
        pendingGeneration = nil
        deferredAccept = false
        dismissSurface()
    }

    private func dismissSurface() {
        popover.dismiss()
        presentedTrigger = nil
        presentedQueryText = nil
        textView?.suggestionsAreVisible = false
        textView = nil
        completionsByChoiceID = [:]
        currentQuery = nil
        currentAnchor = nil
    }

    private static func fileRowIcon(for completion: AgentCompletion) -> ChoiceIcon {
        if case .directory = completion.payload { return .system("folder") }
        return .system("doc.text")
    }

    /// Resolve the directory portion of a typed file path exactly as a shell
    /// resolves a path relative to its current directory, while leaving the
    /// composer text untouched until the user accepts a result. The final,
    /// unfinished component remains the fuzzy query. For example, from
    /// `/Users/me/workspace`, `@../personal/Arr` browses `/Users/me/personal`
    /// and fuzzy-matches `Arr` there. Traversal is not clamped to the checkout;
    /// the checkout is merely the initial Home and `/` is the only upper bound.
    private static func fileNavigation(
        queryText: String,
        navigationPath: String?,
        checkoutRoot: URL?
    ) -> (queryText: String, navigationPath: String?) {
        guard let checkoutRoot = checkoutRoot?.standardizedFileURL,
              var directory = fileScopeURL(
                  navigationPath: navigationPath,
                  checkoutRoot: checkoutRoot
              ) else {
            return (queryText, navigationPath)
        }
        guard let finalSlash = queryText.lastIndex(of: "/") else {
            return (queryText, navigationPath)
        }

        let directoryText = String(queryText[...finalSlash])
        let remainder = String(queryText[queryText.index(after: finalSlash)...])
        if directoryText.hasPrefix("/") {
            directory = URL(fileURLWithPath: directoryText, isDirectory: true)
                .standardizedFileURL
        } else {
            directory = directory.appendingPathComponent(
                directoryText,
                isDirectory: true
            ).standardizedFileURL
        }
        return (
            queryText: remainder,
            navigationPath: fileNavigationPath(
                for: directory,
                checkoutRoot: checkoutRoot
            )
        )
    }

    private static func fileScopeURL(
        navigationPath: String?,
        checkoutRoot: URL
    ) -> URL? {
        guard let navigationPath, !navigationPath.isEmpty else {
            return checkoutRoot.standardizedFileURL
        }
        if navigationPath.hasPrefix("/") {
            return URL(fileURLWithPath: navigationPath, isDirectory: true).standardizedFileURL
        }
        return checkoutRoot.appendingPathComponent(
            navigationPath,
            isDirectory: true
        ).standardizedFileURL
    }

    private static func fileNavigationPath(
        for directory: URL,
        checkoutRoot: URL
    ) -> String? {
        let directory = directory.standardizedFileURL
        let checkoutRoot = checkoutRoot.standardizedFileURL
        if directory.path == checkoutRoot.path { return nil }
        if directory.path.hasPrefix(checkoutRoot.path + "/") {
            return String(directory.path.dropFirst(checkoutRoot.path.count + 1))
        }
        return directory.path
    }

    private static func fileBreadcrumb(
        navigationPath: String?,
        checkoutRoot: URL?
    ) -> String {
        guard let checkoutRoot = checkoutRoot?.standardizedFileURL,
              let directory = fileScopeURL(
                  navigationPath: navigationPath,
                  checkoutRoot: checkoutRoot
              ) else { return "checkout" }
        if directory.path == checkoutRoot.path
            || directory.path.hasPrefix(checkoutRoot.path + "/") {
            let relative = directory.path == checkoutRoot.path
                ? ""
                : String(directory.path.dropFirst(checkoutRoot.path.count + 1))
            return ([checkoutRoot.lastPathComponent] + relative
                .split(separator: "/").map(String.init)).joined(separator: "  ›  ")
        }

        let homeComponents = checkoutRoot.pathComponents
        let directoryComponents = directory.pathComponents
        var commonCount = 0
        while commonCount < min(homeComponents.count, directoryComponents.count),
              homeComponents[commonCount] == directoryComponents[commonCount] {
            commonCount += 1
        }
        let ascents = Array(
            repeating: "..",
            count: max(0, homeComponents.count - commonCount)
        )
        let descendants = directoryComponents.dropFirst(commonCount)
            .filter { $0 != "/" }
        return ([checkoutRoot.lastPathComponent] + ascents + descendants).joined(separator: "  ›  ")
    }

    private static func commandRowIcon(for completion: AgentCompletion) -> ChoiceIcon? {
        guard case let .command(invocation) = completion.payload else { return nil }
        switch invocation.surface {
        case .array: return .system("sparkles")
        case .skill, .promptTemplate: return .system("wand.and.stars")
        case .cli, .extensionCommand: return .system("terminal")
        case .providerSlash: return .system("command")
        }
    }

    static let emptyStateID = "completion-empty-state"

    /// Where a command comes from, in a word or two: the row's trailing caption.
    static func commandSourceLabel(for completion: AgentCompletion) -> String? {
        guard case let .command(invocation) = completion.payload else { return nil }
        let scope: String?
        switch completion.provenance.scope {
        case .project: scope = "Project"
        case .personal: scope = "Personal"
        case .plugin: scope = "Plugin"
        case .package: scope = "Package"
        default: scope = nil
        }
        switch invocation.surface {
        case .array: return "Array"
        case .skill: return scope.map { "\($0) skill" } ?? "Skill"
        case .promptTemplate: return scope.map { "\($0) prompt" } ?? "Prompt"
        case .extensionCommand: return scope.map { "\($0) extension" } ?? "Extension"
        case .cli: return "Shell"
        // Two same-named commands from different sources must read differently.
        case .providerSlash: return scope.map { "\($0) command" } ?? "CLI"
        }
    }

    /// The characters of `query` found in order in `title`, case-insensitively,
    /// as UTF-16 ranges (runs merged). A prefix match comes out as one run; a
    /// fuzzy one as several. An unmatched query returns no ranges at all, so a
    /// row the provider kept for another reason is drawn plainly.
    static func matchedRanges(of query: String, in title: String) -> [NSRange] {
        let needle = Array(query.lowercased().utf16)
        guard !needle.isEmpty else { return [] }
        let haystack = Array(title.lowercased().utf16)
        guard haystack.count == title.utf16.count else { return [] }
        // Prefer a contiguous run (after the leading slash) over scattered hits.
        if let range = title.lowercased().range(of: query.lowercased()) {
            var match = NSRange(range, in: title)
            // `/re` in `/review`: the typed slash is part of what matched.
            if match.location == 1, title.hasPrefix("/") { match = NSRange(location: 0, length: match.length + 1) }
            return [match]
        }
        var ranges: [NSRange] = []
        var index = 0
        for (position, unit) in haystack.enumerated() where index < needle.count {
            guard unit == needle[index] else { continue }
            if let last = ranges.last, NSMaxRange(last) == position {
                ranges[ranges.count - 1].length += 1
            } else {
                ranges.append(NSRange(location: position, length: 1))
            }
            index += 1
        }
        return index == needle.count ? ranges : []
    }

    private static func rowTitle(for completion: AgentCompletion) -> String {
        if case .command = completion.payload { return completion.insertionText }
        return completion.title
    }

    private static func isDestructive(_ completion: AgentCompletion) -> Bool {
        guard case let .command(invocation) = completion.payload else { return false }
        return completion.detail?.localizedCaseInsensitiveContains("destructive") == true
            || ["delete", "logout", "exit", "quit", "archive"].contains(invocation.name)
    }

    private static func fileRowDetail(for completion: AgentCompletion) -> String? {
        if completion.id == "completion-parent-directory" {
            return "Go to \(completion.detail ?? "checkout")"
        }
        guard let rawPath = completion.detail, !rawPath.isEmpty else { return "./" }
        let isAbsolute = rawPath.hasPrefix("/")
        let cleanPath = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let parent = (cleanPath as NSString).deletingLastPathComponent
        if parent == "." || parent.isEmpty { return isAbsolute ? "/" : "./" }
        return (isAbsolute ? "/" : "") + parent + "/"
    }

    // Deterministic AppKit probes inspect the real presented list and panel.
    var qaTitles: [String] { popover.listView?.items.map(\.title) ?? [] }
    var qaDetails: [String?] { popover.listView?.items.map(\.detail) ?? [] }
    var qaFocusedTitle: String? {
        guard let list = popover.listView else { return nil }
        return list.items.first(where: { $0.id == list.focusedID })?.title
    }
    var qaPanelFrame: NSRect? { popover.surfaceFrame }
    var qaBreadcrumb: String? { popover.qaCompletionBreadcrumb }
    var qaFooter: String? { popover.qaCompletionFooter }
    var qaFocusedRowIsVisible: Bool { popover.listView?.qaFocusedRowIsVisible ?? false }
    var qaPanel: NSPanel? { popover.panel }
    var qaList: ChoiceListView? { popover.listView }
    var qaEmphasis: [[NSRange]] { popover.listView?.items.map(\.titleEmphasis) ?? [] }
    var qaTrailing: [String?] { popover.listView?.items.map(\.trailing) ?? [] }
}
