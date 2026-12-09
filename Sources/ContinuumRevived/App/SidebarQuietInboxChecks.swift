import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

// Sidebar round, Quiet inbox (variants/A). `--sidebar-quiet-inbox-check [dir]`.
//
// Boots the production fixture, installs the sidebar the way boot does (its
// layout read from a throwaway suite, never the standard domain), makes real
// agents through the supervisor and finishes their turns through its own
// delivery path. Then, through `NSApp.sendEvent` on the drawn controls:
//
//  1. the setting re-renders the list live, Ledger <-> Quiet;
//  2. the head shows Clear N and only live requests from a lead;
//  3. working and done counts reconcile with shown and folded rows;
//  4. responding to a helper request reaches the host from the lead's incident;
//  5. Clear takes finished families and ⌘Z brings them back.
@MainActor
enum SidebarQuietInboxChecks {
    nonisolated static let flag = "--sidebar-quiet-inbox-check"
    typealias Q = QuickHideChecks
    struct Failure: Error, CustomStringConvertible { let description: String }

    static func expect(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) throws {
        if !condition() { throw Failure(description: message()) }
    }

    static let usageWords = "You've hit your 5-hour limit · resets 1:20 AM"
    static let taskWords = "Tests failed: 3 of 40 in RunLedgerChecks"

    /// Stills of a COPY of real records: `ARRAY_QUIET_STILLS_SUPPORT` names a
    /// /tmp copy of an app-support dir (agents + agent-transcripts); the PNGs
    /// go to the folder after the flag (`quiet-light.png`, `quiet-dark.png`). Never pass the real directory.
    static func runStills(support: URL) throws -> String {
        guard support.path.hasPrefix("/tmp/") || support.path.hasPrefix("/private/tmp/") else {
            throw Failure(description: "stills read a /tmp copy only — got \(support.path)")
        }
        guard let suite = QAIsolatedDefaults(isolatedSuiteName: "dev.arrayapp.qa.quiet-stills.\(UUID().uuidString)") else {
            throw Failure(description: "no isolated defaults suite")
        }
        suite.set(SidebarLayout.quietInbox.rawValue, forKey: SidebarLayout.defaultsKey)
        let delegate = AppDelegate()
        // The copy's registry and workspace documents, so a tile some document
        // holds is reachable (a nil store would derive every tile closed).
        delegate.registryStore = RegistryStore(applicationSupportDirectory: support)
        let supervisor = AgentSupervisor(
            store: AgentStore(applicationSupportDirectory: support),
            makeRunner: { _ in ScriptedAgentRunner(script: []) },
            transcriptStore: AgentTranscriptStore(root: support.appendingPathComponent("agent-transcripts", isDirectory: true)))
        delegate.agentSupervisor = supervisor
        _ = supervisor.restore()
        let height: CGFloat = 2_000
        let window = Q.KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: height),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
        let sidebar = WorkspaceSidebarView(frame: NSRect(x: 0, y: 0, width: 360, height: height), inboxDefaults: suite)
        window.contentView = sidebar
        window.orderFrontOffscreenForChecks()
        defer { window.orderOut(nil) }
        try delegate.reconciledManagedSessionSource.reconcile(
            registry: try RegistryStore(applicationSupportDirectory: support).loadOrEmpty(),
            reason: .continuumRestarted, now: Date())
        delegate.qaInstallWorkspaceSidebar(sidebar)
        supervisor.onFailureDetailsLoaded = { delegate.qaRefreshAgentSurfaces() }
        let inbox = sidebar.inboxForQA
        inbox.pinScrollerStyleForQA()
        inbox.prefersReducedMotion = { true }
        inbox.hoverCardEnabled = false
        inbox.setScope(.all)
        delegate.qaRefreshAgentSurfaces()
        // The failure words load from the transcripts off the main thread.
        for _ in 0..<10 {
            RunLoop.main.run(until: Date().addingTimeInterval(1.5))
            delegate.qaRefreshAgentSurfaces()
        }
        inbox.layoutForQA()
        if let scroll = inbox.tableForQA.enclosingScrollView {
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        inbox.layoutForQA()
        Q.photograph(sidebar, "quiet")
        // A cheap cost reading on the real-state copy: one full sidebar rebuild
        // (core, items, every row's cell), the median of five.
        var rebuilds: [Double] = []
        for _ in 0..<5 {
            let start = CFAbsoluteTimeGetCurrent()
            inbox.reload(rows: inbox.allRowsForQuietCheck)
            inbox.layoutForQA()
            rebuilds.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
        }
        let rebuildMs = rebuilds.sorted()[2]
        let head = inbox.itemsForQuietCheck.prefix(12).map { item -> String in
            switch item {
            case .sectionLabel(let label): return "[\(label.title)\(label.clearCount > 0 ? " · Clear \(label.clearCount)" : "")]"
            case .quietNeedsYou(let lines): return "{Needs you: " + lines.map { "\($0.title) — \($0.detail) → \($0.actionTitle)" }.joined(separator: "; ") + "}"
            case .incident(let incident): return "<\(incident.title): \(incident.detail) → \(incident.actionTitle)>"
            case .agent(let row): return row.displayTitle
            default: return "·\(String(describing: item).prefix(30))"
            }
        }
        return "Quiet stills from \(supervisor.records.count) records, rebuild \(String(format: "%.1f", rebuildMs)) ms median of 5, \(inbox.allRowsForQuietCheck.count) rows, layout \(inbox.sidebarLayout), incidents \(inbox.sidebarIncidents.count), clear \(inbox.sidebarClearIDs.count), active \(inbox.allRowsForQuietCheck.filter { $0.lifecycle == .active }.count), lifecycles \(Dictionary(grouping: inbox.allRowsForQuietCheck, by: { String(describing: $0.lifecycle).prefix(8) }).mapValues(\.count)), failed+detail \(inbox.allRowsForQuietCheck.filter { $0.lifecycle == .active && $0.failureDetail != nil }.count): " + head.joined(separator: " | ")
    }

    static func run() throws -> String {
        if let support = ProcessInfo.processInfo.environment["ARRAY_QUIET_STILLS_SUPPORT"] {
            return try runStills(support: URL(fileURLWithPath: support))
        }
        Q.acceptFirstMouseEverywhere()
        guard let suite = QAIsolatedDefaults(isolatedSuiteName: "dev.arrayapp.qa.quiet-inbox.\(UUID().uuidString)") else {
            throw Failure(description: "no isolated defaults suite")
        }
        let fixture = try WorkspaceAPIChecks.makeFixture(settings: suite, configureDelegate: {
            // The sidebar drives real agent activity with a local fixture.
            // Keep the scheduled companion push away from the Mac's Keychain.
            $0.qaStubCompanionPublish()
        })
        let delegate = fixture.delegate
        let supervisor = delegate.qaAgentSupervisor
        let window = Q.KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 1_100),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        let sidebar = WorkspaceSidebarView(frame: NSRect(x: 0, y: 0, width: 380, height: 1_100), inboxDefaults: suite)
        window.contentView = sidebar
        window.orderFrontOffscreenForChecks()
        window.makeKey()
        defer { window.orderOut(nil); try? FileManager.default.removeItem(at: fixture.tempRoot) }
        // As boot does (QuickHideChecks.makeHarness): the managed-session source
        // reconciles before the sidebar is installed.
        let appSupport = fixture.tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
        try delegate.reconciledManagedSessionSource.reconcile(
            registry: try RegistryStore(applicationSupportDirectory: appSupport).loadOrEmpty(),
            reason: .continuumRestarted, now: Date())
        delegate.qaInstallWorkspaceSidebar(sidebar)
        let inbox = sidebar.inboxForQA
        inbox.pinScrollerStyleForQA()
        inbox.prefersReducedMotion = { true }
        inbox.hoverCardEnabled = false
        inbox.setScope(.all)

        // The agents: a release lead with two usage pauses, one failed and one
        // finished helper; a finished family whose helper failed; a finished
        // top-level agent. (A provider-busy failure is retried by the
        // supervisor, so it would read as working here.)
        func spawn(_ name: String, parent: AgentID? = nil, harness: AgentHarness = .pi) -> AgentID {
            supervisor.spawn(role: nil, prompt: nil, cwd: fixture.pbRoot, harness: harness,
                             model: "openai-codex/gpt-5.6-sol", thinking: "high",
                             projectId: fixture.projectPb, projectRoot: fixture.pbRoot,
                             parentAgentID: parent, displayName: name)
        }
        var turn = 0
        func finish(_ id: AgentID, failed words: String? = nil) {
            turn += 1
            let thread = AgentSupervisor.threadId(for: id)
            supervisor.qaDeliver(.turnStarted(threadId: thread, turnId: "t\(turn)"), to: id)
            supervisor.qaDeliver(.turnCompleted(threadId: thread, turnId: "t\(turn)",
                                                outcome: words == nil ? .completed : .failed,
                                                errorMessage: words), to: id)
        }
        // Hold recovery and automatic lead delivery still while reading each
        // completed turn through the mounted sidebar.
        supervisor.usageAutoResumeDefault = false
        supervisor.helperCompletionEnabled = { _ in false }
        let lead = spawn("Release lead")
        // The paused helpers run on Codex, whose usage is out LIVE with a second
        // login to switch to (old failure words alone are no longer a pause).
        try SidebarDogfoodChecks.makeUsageLive(supervisor, harness: .codex, root: fixture.tempRoot, secondLogin: true)
        let paused1 = spawn("Overnight helper", parent: lead, harness: .codex)
        let paused2 = spawn("Sidebar helper", parent: lead, harness: .codex)
        let failedHelper = spawn("Retry the bench", parent: lead)
        let doneHelper = spawn("Write the ledger row", parent: lead)
        let family = spawn("Assess app progress")
        let familyHelper = spawn("Count the launch blockers", parent: family)
        let solo = spawn("Draft the release notes")
        for id in [lead, doneHelper, family, solo] { finish(id) }
        finish(paused1, failed: usageWords)
        finish(paused2, failed: usageWords)
        // Each stop opened a real usage pause on the agent. Resume automatically
        // is off here (the tile's toggle), so a later success on the same
        // account does not resume the other helper mid-check.
        for id in [paused1, paused2] { supervisor.setUsageAutoResume(false, for: id) }
        finish(failedHelper, failed: taskWords)
        finish(familyHelper, failed: taskWords)
        // The fixture's own source agent has never run: settle it so the head
        // is only about the agents above.
        _ = supervisor.settle(agentID: fixture.agentId)
        delegate.qaRefreshAgentSurfaces()
        inbox.restoreParentFolds([lead.rawValue: true, family.rawValue: true])
        inbox.layoutForQA()

        func settings(_ layout: SidebarLayout) {
            suite.set(layout.rawValue, forKey: SidebarLayout.defaultsKey)
            SettingChangeEvent.post(SettingID(rawValue: SidebarLayout.defaultsKey))
            inbox.layoutForQA()
        }
        func needsYouBox() -> SidebarQuietNeedsYouView? {
            Q.views(in: inbox) { $0 is SidebarQuietNeedsYouView && !$0.isHiddenOrHasHiddenAncestor }.first
                as? SidebarQuietNeedsYouView
        }
        func boxItems() -> Int {
            inbox.itemsForQuietCheck.filter { if case .quietNeedsYou = $0 { return true } else { return false } }.count
        }
        func sectionCell(_ title: String) -> SidebarSectionLabelView? {
            Q.views(in: inbox) {
                ($0 as? SidebarSectionLabelView)?.titleForQA.hasPrefix(title) == true && !$0.isHiddenOrHasHiddenAncestor
            }.first as? SidebarSectionLabelView
        }
        func chipCells() -> [SidebarIncidentCellView] {
            Q.views(in: inbox) {
                ($0 as? SidebarIncidentCellView)?.incident?.id.hasPrefix("family:") == true && !$0.isHiddenOrHasHiddenAncestor
            }.compactMap { $0 as? SidebarIncidentCellView }
        }
        /// What Dylan asked of the Quiet sidebar (sidebar night fixes), read from
        /// the drawn tree: head actions are plain words, Clear has a checkmark,
        /// and family cards show only the summary of working and done helpers.
        func expectMinimalChrome(_ step: String) throws {
            inbox.layoutForQA()
            var actions: [InboxSettleNudgeButton] = []
            if let clear = sectionCell("Inbox")?.clearButton, !clear.isHidden { actions.append(clear) }
            actions += needsYouBox()?.lines.map(\.actionButton) ?? []
            try expect(!actions.isEmpty, "\(step): there are head actions to read")
            for action in actions {
                for hovered in [false, true] {
                    action.isPointerInside = hovered
                    action.layoutSubtreeIfNeeded()
                    try expect(action.isPlain && action.layer?.backgroundColor == nil && (action.layer?.cornerRadius ?? 0) == 0
                               && !action.isBordered,
                               "\(step): '\(action.title)' draws as a capsule or pill (hovered \(hovered)): fill \(String(describing: action.layer?.backgroundColor)), radius \(action.layer?.cornerRadius ?? 0)")
                }
                action.isPointerInside = false
            }
            try expect(SidebarSectionLabelView.clearSymbol == "checkmark" && sectionCell("Inbox")?.clearButton.image != nil,
                       "\(step): Clear's glyph is the plain checkmark")
            var symbols = inbox.sidebarIncidents.map(\.symbol)
            symbols += needsYouBox()?.lines.compactMap { $0.incident?.symbol } ?? []
            symbols += inbox.qaMaterializedRowCells.compactMap { ($0 as? AgentInbox96CellView)?.qaGlyph }
            symbols += SidebarTallyState.allCases.map(\.symbol) + AgentInbox96CellView.statusSymbolsInUse
            try expect(!symbols.contains { $0.contains("hand") }, "\(step): a hand symbol is drawn — \(symbols.filter { $0.contains("hand") })")
            let words = Q.views(in: inbox) { $0 is NSTextField && !$0.isHiddenOrHasHiddenAncestor }
                .compactMap { ($0 as? NSTextField)?.stringValue }
                + actions.map(\.title)
            let emoji = words.filter { $0.unicodeScalars.contains { $0.properties.isEmojiPresentation } }
            try expect(emoji.isEmpty, "\(step): emoji drawn in \(emoji)")
            for leadRow in inbox.allRowsForQuietCheck where leadRow.depth == 0 && leadRow.parentId == nil {
                guard let cell = inbox.cellForQA(id: leadRow.id) else { continue }
                let card = (cell.visibleTextForQA + [inbox.countLineTextForQA(id: leadRow.id) ?? ""]).joined(separator: " | ")
                try expect(!["failed", "paused", "interrupted", "stopped"].contains { card.localizedCaseInsensitiveContains($0) },
                           "\(step): '\(leadRow.displayTitle)' exposes a recovery state: \(card)")
                for fold in inbox.ownershipRemaindersForQA where fold.qaParentID == leadRow.id {
                    let title = fold.qaTitle
                    try expect(title == "Show less" || title.range(of: "^\\d+ folded$", options: .regularExpression) != nil,
                               "\(step): '\(leadRow.displayTitle)''s fold says more than what it folds: '\(title)'")
                }
            }
        }
        func drawnAgentIDs() -> Set<UUID> {
            inbox.layoutForQA()
            return Set(inbox.qaMaterializedRowCells.compactMap { cell -> UUID? in
                guard let view = cell as? NSView, !view.isHiddenOrHasHiddenAncestor else { return nil }
                return cell.qaAgentID
            })
        }

        // 1. Live switching: Ledger draws no box; the setting brings Quiet in
        // without any reload of the rows.
        settings(.ledger)
        try expect(inbox.sidebarLayout == .ledger && boxItems() == 0 && needsYouBox() == nil,
                   "Ledger draws no Quiet box")
        try expect(inbox.familyCauseCells.isEmpty, "Ledger must release the Quiet count-row cache")
        let rendersBefore = inbox.sidebarLayoutRenderCountForQA
        settings(.quietInbox)
        try expect(inbox.sidebarLayout == .quietInbox && inbox.sidebarLayoutRenderCountForQA == rendersBefore + 1,
                   "the Layout setting re-renders the list live")

        // A manual usage hold and a failure stay in the supervisor. Both
        // completed turns appear as done in the sidebar.
        try expect(needsYouBox() == nil && boxItems() == 0 && inbox.sidebarIncidents.isEmpty,
                   "a manual usage hold or failed turn drew an incident: \(inbox.sidebarIncidents.map(\.title))")
        guard let inboxLabel = sectionCell("Inbox") else { throw Failure(description: "no Inbox heading") }
        let clearIDs = inbox.sidebarClearIDs
        try expect(!inboxLabel.clearButton.isHidden && inboxLabel.clearButton.title == "Clear \(clearIDs.count)",
                   "Inbox carries Clear N — got '\(inboxLabel.clearButton.title)'")
        let expectedClear: Set<UUID> = [lead.rawValue, family.rawValue, solo.rawValue]
        try expect(Set(clearIDs) == expectedClear,
                   "Clear offers one row per finished family and the finished solo agent, got \(clearIDs)")
        try expect(chipCells().isEmpty, "no recovery cards appear in the head")
        for id in [paused1, paused2] {
            try expect(supervisor.usagePause(for: id) != nil, "the fixture must keep its private usage hold")
        }

        // Both family count lines are real rows inside their own cards.
        for (leadID, summary) in [(lead.rawValue, "4 done"), (family.rawValue, "1 done")] {
            let items = inbox.itemsForQuietCheck
            guard let at = items.firstIndex(where: { $0.agentRow?.id == leadID }), at + 1 < items.count,
                  case .leadCount(let tally) = items[at + 1], tally.leadId == leadID else {
                let actual = inbox.sidebarTallies[leadID]?.accessibilityLabel ?? "no tally"
                throw Failure(description: "family with expected '\(summary)' has no count line in the list (\(actual), order \(inbox.drawnSequenceForQA))")
            }
            inbox.scrollItemToVisibleForQA(at + 1)
            inbox.layoutForQA()
            guard let countRow = inbox.cellForQA(atItem: at + 1) as? AgentInboxRemainderView,
                  let leadCell = inbox.cellForQA(id: leadID) else {
                throw Failure(description: "could not materialize the '\(summary)' count line and its lead")
            }
            let leadFrame = leadCell.convert(leadCell.bounds, to: nil)
            let countFrame = countRow.convert(countRow.bounds, to: nil)
            countRow.layoutSubtreeIfNeeded()
            try expect(countRow.titleForQA == summary && countRow.labelFitsForQA, "count line draws '\(countRow.titleForQA)'")
            try expect(abs(leadFrame.minY - countFrame.maxY - CGFloat(AgentInboxView.rowSpacing)) < 0.5,
                       "count line sits immediately below the lead")
        }
        try expectMinimalChrome("head")
        guard let failed = inbox.cellForQA(id: failedHelper.rawValue) else {
            throw Failure(description: "a recent failed helper did not render as a finished row")
        }
        try expect(failed.reportPillForQA == nil && (failed.clockTextForQA == "now" || failed.clockTextForQA?.hasSuffix(" ago") == true),
                   "a failed turn must draw only its completion age")
        Q.photograph(sidebar, "quiet-1-head")

        guard let tally = inbox.sidebarTallies[lead.rawValue] else { throw Failure(description: "no tally for the lead") }
        try expect(tally.total == 4 && tally.count(.done) == 4 && tally.reconciles, "the lead reconciles four done helpers")
        let members = Set([paused1, paused2, failedHelper, doneHelper].map(\.rawValue))
        let drawnMembers = drawnAgentIDs().intersection(members).count
        try expect(drawnMembers + tally.folded == tally.total && drawnMembers == tally.shown,
                   "drawn helper rows + folded = total — \(drawnMembers) + \(tally.folded) vs \(tally.total)")

        for layout in SidebarLayout.allCases {
            settings(layout)
            try expect(inbox.countLineTextForQA(id: lead.rawValue)?.contains("4 done") == true,
                       "\(layout.title) must show the same family summary")
        }
        settings(.quietInbox)

        // Clear parks the finished families. Undo restores them.
        guard let inboxSection = sectionCell("Inbox") else { throw Failure(description: "no Clear") }
        let clearButton = inboxSection.clearButton
        // Clear is this window's first press, and AppKit dropped it: the down
        // reached NSWindow.sendEvent with the sidebar's search field editing
        // and no view's mouseDown ran, so the leg failed though Clear is wired.
        // Press the section's blank corner first, through the same event path,
        // as a person's first click lands in the list before they use it.
        try Q.click(inboxSection, at: NSPoint(x: 4, y: 4))
        try expect(!(clearButton.window?.firstResponder is NSTextView),
                   "the first press into the list must take focus from the search field")
        try Q.click(clearButton)
        inbox.layoutForQA()
        try expect(supervisor.records[lead] != nil && [family, solo, failedHelper, doneHelper].allSatisfy { supervisor.records[$0] != nil },
                   "Clear deletes nothing (never archive)")
        try expect(Set(inbox.sidebarClearIDs).isDisjoint(with: expectedClear),
                   "the cleared rows are no longer offered to Clear")
        let afterClear = drawnAgentIDs()
        try expect(afterClear.isDisjoint(with: expectedClear), "cleared families leave the live list")
        try expect([paused1, paused2].allSatisfy { supervisor.usagePause(for: $0) != nil },
                   "sidebar Clear preserves the supervisor's usage holds")
        try expect(inbox.undoToastTextForQA.hasPrefix("Cleared \(expectedClear.count)"),
                   "one Undo for the batch — got '\(inbox.undoToastTextForQA)'")
        try expect(sectionCell(AgentInboxView.quietHistoryNote) != nil, "the History footnote sits under the shelf")
        Q.photograph(sidebar, "quiet-2-cleared")
        // The toast's drawn Undo, pressed through the window's real event path.
        let undo = inbox.undoButtonForQA
        let undoPoint = undo.convert(NSPoint(x: undo.bounds.midX, y: undo.bounds.midY), to: nil)
        guard let undoHit = window.contentView?.hitTest(undoPoint), undoHit === undo || undoHit.isDescendant(of: undo) else {
            throw Failure(description: "the window does not hit the drawn Undo button")
        }
        try Q.click(undo)
        inbox.layoutForQA()
        try expect(Set(inbox.sidebarClearIDs) == expectedClear, "the Undo button brings every cleared row back to Clear's reach")
        try expect(drawnAgentIDs().isSuperset(of: [family.rawValue, solo.rawValue]), "the rows return to the list")
        // ⌘Z undoes the same batch.
        guard let clearAgain = sectionCell("Inbox")?.clearButton else { throw Failure(description: "no Clear after Undo") }
        try Q.click(clearAgain)
        inbox.layoutForQA()
        try expect(!drawnAgentIDs().contains(family.rawValue), "a second Clear leaves the live list")
        try Q.pressUndo(inbox)
        try expect(Set(inbox.sidebarClearIDs) == expectedClear, "⌘Z brings every cleared row back to Clear's reach")
        try expect(drawnAgentIDs().isSuperset(of: [family.rawValue, solo.rawValue]), "the rows return to the list")

        // Folding removes the lead's count row incrementally and preserves
        // the other family's mounted count row.
        func expectCachedFamilies(_ ids: Set<UUID>, _ step: String) throws {
            let lines = Array(inbox.familyCauseCells.values)
            let counts = lines.compactMap { $0.countTallyForQA?.leadId }
            try expect(lines.count == ids.count && Set(counts) == ids,
                       "\(step): the cache must own exactly one count view per open family, got \(lines.count)")
        }
        try expectCachedFamilies([lead.rawValue, family.rawValue], "before folding")
        let otherLines = inbox.familyCauseCells.values.filter {
            $0.countTallyForQA?.leadId == family.rawValue
        }
        let reloadsBeforeFold = inbox.qaFullReloadCount
        try expect(inbox.clickDisclosureForQA(id: lead.rawValue), "the lead's real fold control must press")
        inbox.layoutForQA()
        try expect(inbox.qaFullReloadCount == reloadsBeforeFold && inbox.collapsedParentsForQA.contains(lead.rawValue),
                   "the family cache witness must exercise an incremental collapse")
        try expectCachedFamilies([family.rawValue], "after folding")
        try expect(otherLines.count == 1 && otherLines.allSatisfy { previous in
            inbox.familyCauseCells.values.contains { $0 === previous }
        }, "folding one lead must preserve the other family's actual line views")
        try expect(inbox.clickDisclosureForQA(id: lead.rawValue), "the lead's real fold control must reopen")
        inbox.layoutForQA()
        try expect(inbox.qaFullReloadCount == reloadsBeforeFold && !inbox.collapsedParentsForQA.contains(lead.rawValue),
                   "the family cache witness must exercise an incremental reopen")
        try expectCachedFamilies([lead.rawValue, family.rawValue], "after reopening")

        // A real request is attributed to the lead and its action keeps the
        // original helper as the response target.
        let thread = AgentSupervisor.threadId(for: familyHelper)
        supervisor.qaDeliver(.turnStarted(threadId: thread, turnId: "approval-turn"), to: familyHelper)
        supervisor.qaDeliver(.requestOpened(threadId: thread, requestId: "approve-build", kind: .commandExecutionApproval),
                             to: familyHelper)
        delegate.qaRefreshAgentSurfaces()
        inbox.layoutForQA()
        var pressed: [SidebarIncident] = []
        inbox.onIncidentAction = { pressed.append($0) }
        inbox.reload(rows: inbox.allRowsForQuietCheck)
        inbox.scrollToTopForQA()
        inbox.layoutForQA()
        guard let line = needsYouBox()?.lines.first, let ask = line.incident else {
            throw Failure(description: "the real request did not mount a Needs you line")
        }
        try expect(boxItems() == 1 && inbox.sidebarIncidents.count == 1 && ask.kind == .needsYou
                   && ask.familyIDs == [family.rawValue] && ask.agentIDs == [familyHelper.rawValue],
                   "Needs you belongs to the lead and keeps the helper's request target: \(ask)")
        try expect(inbox.cellForQA(id: family.rawValue)?.visibleTextForQA.contains { $0.hasPrefix("Needs you") } == true,
                   "the real request is visible on its lead")
        try expectMinimalChrome("with a request")
        try Q.click(line.actionButton)
        try expect(pressed == [ask], "Respond must send the mounted incident to the host")
        supervisor.qaDeliver(.requestResolved(threadId: thread, requestId: "approve-build", decision: "approve"), to: familyHelper)
        finish(familyHelper)
        delegate.qaRefreshAgentSurfaces()
        inbox.layoutForQA()
        try expect(boxItems() == 0 && needsYouBox() == nil, "resolving the request removes the Needs you box")
        try expect(!Q.views(in: inbox, where: { ($0.accessibilityLabel() ?? "").hasPrefix("Needs you") }).contains { !$0.isHiddenOrHasHiddenAncestor },
                   "the resolved request leaves no Needs you row")

        // And back to Ledger, live.
        settings(.ledger)
        try expect(chipCells().isEmpty && sectionCell(AgentInboxView.quietHistoryNote) == nil,
                   "switching to Ledger takes the Quiet head away live")
        try expect(inbox.familyCauseCells.isEmpty, "switching to Ledger releases every Quiet count view")

        return "Quiet inbox: live layout switching, shared working and done summaries, one mounted lead request with Respond, reconciled fold counts and incremental count-row cache, Clear and Undo preserved private usage holds"
    }

    static func checkHistoryFootnote() throws {
        let suiteName = "dev.arrayapp.qa.history-footnote.\(UUID().uuidString)"
        guard let suite = QAIsolatedDefaults(isolatedSuiteName: suiteName) else {
            throw Failure(description: "could not isolate the History footnote settings")
        }
        defer { suite.removePersistentDomain(forName: suiteName) }
        suite.set(SidebarLayout.quietInbox.rawValue, forKey: SidebarLayout.defaultsKey)
        let now = Date(timeIntervalSince1970: 1_763_000_000)
        let ended = now.addingTimeInterval(-600)
        let finished = AgentInboxRow(
            id: UUID(), title: "Map labels", state: .ready, lifecycle: .settled(at: ended),
            lastActiveAt: ended, createdAt: ended,
            terminalEvent: AgentTerminalEvent(sequence: 1, turnID: "labels", outcome: .succeeded, endedAt: ended))
        let active = AgentInboxRow(id: UUID(), title: "Offline maps", state: .ready, createdAt: now)
        var failures: [String] = []
        for width in [240, 260, 280] {
            let frame = NSRect(x: 0, y: 0, width: CGFloat(width), height: 280)
            let sidebar = WorkspaceSidebarView(frame: frame, inboxDefaults: suite)
            let window = Q.KeyWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = sidebar
            window.orderFrontOffscreenForChecks()
            defer { window.orderOut(nil) }
            let inbox = sidebar.inboxForQA
            inbox.clock = { now }
            inbox.foldsHistoryIntoShelf = true
            inbox.prefersReducedMotion = { true }
            inbox.setScope(.all)
            inbox.reload(rows: [active, finished])
            inbox.layoutForQA()
            try expect(abs(sidebar.bounds.width - frame.width) < 0.5,
                       "History footnote host measured \(sidebar.bounds.width)pt at \(width)pt")
            guard let index = inbox.itemsForQuietCheck.firstIndex(where: {
                if case .sectionLabel(let section) = $0 { return section.kind == .historyNote }
                return false
            }), let footer = inbox.cellForQA(atItem: index) as? SidebarSectionLabelView,
               let label = footer.subviews.compactMap({ $0 as? NSTextField }).first,
               let viewport = inbox.tableForQA.enclosingScrollView?.contentView else {
                throw Failure(description: "History footnote did not materialize at \(width)pt")
            }
            inbox.scrollItemToVisibleForQA(index)
            inbox.layoutForQA()
            Q.photograph(sidebar, "history-footer-\(width)")
            for (appearance, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
                window.appearance = NSAppearance(named: appearance)
                sidebar.layoutSubtreeIfNeeded()
                footer.layoutSubtreeIfNeeded()
                let text = label.attributedStringValue
                let needed = ceil(text.size().width)
                let lane = label.cell?.drawingRect(forBounds: label.bounds) ?? .zero
                let reference = NSTextField(labelWithString: "")
                reference.font = label.font
                reference.lineBreakMode = label.lineBreakMode
                reference.attributedStringValue = text
                reference.frame.size = NSSize(width: max(needed + 8, label.bounds.width), height: label.bounds.height)
                let scale = window.backingScaleFactor
                let ink = InkProbe.ink(of: label, scale: scale)
                let fullInk = InkProbe.ink(of: reference, scale: scale)
                let inkInViewport = ink.map { rect in
                    let local = label.isFlipped ? rect : NSRect(
                        x: rect.minX, y: label.bounds.maxY - rect.maxY, width: rect.width, height: rect.height)
                    return label.convert(local, to: viewport)
                }
                let detail = "History footnote \(width)pt \(name): \(lane.width)pt available, \(needed)pt needed, ink \(ink?.width ?? 0)/\(fullInk?.width ?? 0)pt"
                if let ink, let fullInk, let inkInViewport, needed <= lane.width,
                   abs(ink.width - fullInk.width) <= 1,
                   viewport.bounds.insetBy(dx: -0.5, dy: -0.5).contains(inkInViewport) {
                    print("PASS \(detail)")
                } else {
                    failures.append(detail)
                }
            }
        }
        try expect(failures.isEmpty, failures.joined(separator: "\n"))
    }
}
