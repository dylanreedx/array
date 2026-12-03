import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

// Plan: .plans/106-sidebar-ownership (helper priority)
//
// `--sidebar-fold-expand-check [dir]`: a lead with 3 recent subagents and 40
// finished ones folded into "40 more", on the production
// `AgentInboxView`, in both appearances. Every click goes through
// `NSApp.sendEvent`, on the words of the line itself. It asserts the line
// lights and presses like a subagent row, opens to all 43 in the visible rows'
// style and order, keeps "Show less" open through a sidebar refresh and live
// pushes — a folded subagent's change rebuilds nothing, a new subagent builds
// only what is on screen and leaves the row being read in place — reveals a
// formerly folded subagent on click, and folds back with the line under the
// pointer. It also clicks the words of the "Snoozed (1)" and "History (40)"
// headings and of History's "Show 25 more" footer, and asserts each opens or
// pages its rows. With a directory it writes the stills.
extension SidebarOwnershipChecks {
    static let foldLead = 0xA00
    static let foldRecent = [0xA01, 0xA02, 0xA03]
    static let foldFolded = Array(0xA10..<0xA38)
    static let foldArrival = 0xA40
    static let foldNeighbours = Array(0xB00..<0xB10)

    /// `arrival`: a 44th subagent, working (or, `arrivalDone`, just finished).
    /// `foldedFailure`: the 21st folded subagent's last turn failed.
    static func foldRows(arrival: Bool = false, arrivalDone: Bool = false,
                         foldedFailure: Bool = false) -> [AgentInboxRow] {
        func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        func row(_ n: Int, _ title: String, state: InboxState, parent: Int? = nil, spawned: Double,
                 ended: Double? = nil, outcome: AgentTerminalOutcome = .succeeded) -> AgentInboxRow {
            AgentInboxRow(
                id: uuid(n), title: title, projectName: "Array", projectId: uuid(0x805),
                workspaceName: "personal", workspaceId: workspaceId, state: state, lifecycle: .active,
                model: "claude-opus-5-5", branch: "array/integration",
                elapsed: state == .working ? 300 : nil,
                elapsedStartedAt: state == .working ? ago(5) : nil,
                lastActiveAt: ago(ended ?? 0), depth: 0, createdAt: ago(spawned),
                parentId: parent.map(uuid), harness: "Claude Code",
                terminalEvent: ended.map {
                    AgentTerminalEvent(sequence: 1, turnID: nil, outcome: outcome, endedAt: ago($0))
                },
                terminalIsUnread: false, identityColor: parent == nil ? "purple" : nil, selfReport: nil,
                hasTile: parent == nil, isPinned: false)
        }
        let topics = ["Read the relay diff", "Map the pairing seam", "List stale benches", "Draft the notes",
                      "Trace the board query", "Audit tile frames", "Probe the canvas ops", "Check the drag ghost"]
        var out = [row(foldLead, "Ship the sidebar release", state: .working, spawned: 400)]
        for (i, n) in foldRecent.enumerated() {
            out.append(row(n, "\(topics[i]) (recent)", state: .ready, parent: foldLead,
                           spawned: 60 + Double(i), ended: 2 + Double(i) * 2))
        }
        for (i, n) in foldFolded.enumerated() {
            let failed = foldedFailure && i == 20
            out.append(row(n, "\(topics[i % topics.count]) #\(i + 1)", state: failed ? .failed : .ready,
                           parent: foldLead, spawned: 390 - Double(i), ended: 40 + Double(i),
                           outcome: failed ? .failed : .succeeded))
        }
        if arrival {
            out.append(row(foldArrival, "Run the iOS build", state: arrivalDone ? .ready : .working,
                           parent: foldLead, spawned: 1, ended: arrivalDone ? 0 : nil))
        }
        // Newer leads above, so the open group runs far below the fold of the list.
        for (i, n) in foldNeighbours.enumerated() {
            out.append(row(n, "Review lead \(i + 1)", state: .ready, spawned: 30 - Double(i), ended: 20))
        }
        return out
    }

    static func runFoldExpansion(outputDirectory: URL?) throws -> String {
        // The user's app is active when they click; this one never is, and an
        // inactive app swallows a press on a row as an activation click.
        QuickHideChecks.acceptFirstMouseEverywhere()
        let background = try checkFoldBand(outputDirectory: outputDirectory)
        if ProcessInfo.processInfo.environment["CONTINUUM_FOLD_BAND_ONLY"] == "1" { return background }
        var report: [String] = []
        report.append(background)
        for dark in [true, false] {
            report.append(try checkFoldExpansion(dark: dark, outputDirectory: outputDirectory))
            report.append(try checkNestedFoldAccessibility(dark: dark, outputDirectory: outputDirectory))
            report.append(try checkNeedsYouNeverFolds(dark: dark))
            report.append(try checkDoneSaidOnce(dark: dark, outputDirectory: outputDirectory))
            report.append(try checkHistoryFooter(dark: dark))
        }
        return "SidebarFoldExpandChecks passed:\n" + report.joined(separator: "\n")
    }

    /// The real fold button counts the complete hidden subtree, including while
    /// expanded as Show less. Its target/action must fold that same subtree.
    static func checkNestedFoldAccessibility(dark: Bool, outputDirectory: URL?) throws -> String {
        let lead = uuid(0xD80), sublead = uuid(0xD81)
        func row(_ id: UUID, parent: UUID? = nil, failed: Bool = false) -> AgentInboxRow {
            let ended = now.addingTimeInterval(-3_600)
            return AgentInboxRow(
                id: id, title: parent == nil ? "Nested fold accessibility" : "Helper \(id.uuidString.suffix(3))",
                state: failed ? .failed : .ready,
                createdAt: ended.addingTimeInterval(-300), parentId: parent,
                terminalEvent: parent.map { _ in AgentTerminalEvent(
                    sequence: 1, turnID: nil, outcome: failed ? .failed : .succeeded, endedAt: ended) })
        }
        let children = (1...16).map { row(uuid(0xD80 + $0), parent: lead, failed: $0 == 2) }
        let fixture = [row(lead)] + children
            + [row(uuid(0xDA1), parent: sublead), row(uuid(0xDA2), parent: sublead)]
        let (inbox, window) = build(
            dark: dark, height: 720, rows: fixture, folds: [lead: true, sublead: true]) { _, _ in }
        defer { window.orderOut(nil) }
        inbox.prefersReducedMotion = { true }
        (window as? KeyWindow)?.reportsKey = true
        func fold() throws -> AgentInboxRemainderView {
            guard inbox.scrollToFanoutRemainderForQA(parentId: lead),
                  let line = inbox.ownershipRemaindersForQA.first(where: { $0.qaParentID == lead }) else {
                throw Failure(description: "nested fold AX: lead remainder is not visible")
            }
            line.layoutSubtreeIfNeeded()
            return line
        }
        func click(_ line: AgentInboxRemainderView) throws {
            let words = line.qaLabelFrameInWindow
            let point = NSPoint(x: words.midX, y: words.midY)
            guard let hit = window.contentView?.hitTest(point), hit === line || hit.isDescendant(of: line) else {
                throw Failure(description: "nested fold AX: the words do not reach the real button")
            }
            NSApp.postEvent(try mouse(.leftMouseUp, at: point, window: window), atStart: false)
            NSApp.sendEvent(try mouse(.leftMouseDown, at: point, window: window))
            while let up = NSApp.nextEvent(matching: [.leftMouseUp], until: Date(), inMode: .default, dequeue: true) {
                NSApp.sendEvent(up)
            }
            inbox.layoutViewportForQA()
        }
        // All 18 hidden helpers are finished, which the lead's count line already
        // says, so both layouts draw "Show done" and speak "Show done agents".
        let words = "done agents"
        let collapsed = try fold()
        guard collapsed.qaTitle == "Show done",
              collapsed.qaAccessibilityLabel == "Show \(words)" else {
            throw Failure(description: "nested fold AX: collapsed label \(collapsed.qaAccessibilityLabel ?? "nil")")
        }
        try click(collapsed)
        let expanded = try fold()
        guard expanded.qaTitle == "Show less", expanded.qaAccessibilityLabel == "Hide 18 agents" else {
            throw Failure(description: "nested fold AX: Show less must expose Hide 18 agents, got \(expanded.qaAccessibilityLabel ?? "nil")")
        }
        if let outputDirectory {
            try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
            try write(inbox, to: outputDirectory.appendingPathComponent("nested-fold-ax-\(dark ? "dark" : "light").png"))
        }
        try click(expanded)
        let closed = try fold()
        guard inbox.rowIdsForQA == [lead], closed.qaAccessibilityLabel == "Show \(words)" else {
            throw Failure(description: "nested fold AX: pressing Show less did not fold the nested subtree")
        }
        return "\(dark ? "dark" : "light") nested fold AX: 16 direct + 2 nested; Show \(words) → Hide 18 agents on Show less → collapsed through the real button"
    }

    /// A helper that needs you is never folded away (sidebar night fixes).
    /// Nine helpers ask, one more than the eight-row cap, beside five long-done
    /// ones. Before, the ninth asker went into the fold and only the For you
    /// head named it. All nine helpers are drawn under their lead, and the lead
    /// owns a single incident while the fold holds only the five completed turns.
    static func checkNeedsYouNeverFolds(dark: Bool) throws -> String {
        let label = "\(dark ? "dark" : "light") needs you never folds"
        func fail(_ message: String) -> Failure { Failure(description: "\(label): \(message)") }
        let lead = uuid(0xE00)
        let askers = (1...9).map { uuid(0xE00 + $0) }
        let done = (1...5).map { uuid(0xE20 + $0) }
        func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        func row(_ id: UUID, _ title: String, state: InboxState, parent: UUID?, spawned: Double,
                 ended: Double? = nil) -> AgentInboxRow {
            AgentInboxRow(
                id: id, title: title, projectName: "Array", projectId: uuid(0x805),
                workspaceName: "personal", workspaceId: workspaceId, state: state, lifecycle: .active,
                model: "claude-opus-5-5", branch: "array/integration",
                lastActiveAt: ago(ended ?? 0), depth: 0, createdAt: ago(spawned), parentId: parent,
                harness: "Claude Code",
                terminalEvent: ended.map { AgentTerminalEvent(sequence: 1, turnID: nil, outcome: .succeeded, endedAt: ago($0)) },
                terminalIsUnread: false, identityColor: parent == nil ? "purple" : nil, selfReport: nil,
                hasTile: parent == nil, isPinned: false)
        }
        let fixture = [row(lead, "Ship the asking release", state: .working, parent: nil, spawned: 300)]
            + askers.enumerated().map { i, id in
                row(id, "Asking helper \(i + 1)", state: .input, parent: lead, spawned: 100 - Double(i)) }
            + done.enumerated().map { i, id in
                row(id, "Done helper \(i + 1)", state: .ready, parent: lead, spawned: 200 - Double(i), ended: 120 + Double(i)) }
        let (inbox, window) = build(dark: dark, height: 720, rows: fixture, folds: [lead: true]) { _, _ in }
        defer { window.orderOut(nil) }
        inbox.layoutViewportForQA()

        // Every asker is a drawn row under the lead, on screen, saying its title.
        var drawnAskers = 0
        for (i, id) in askers.enumerated() {
            guard inbox.visibleAgentIdsForQA.contains(id), let cell = inbox.ownershipCellForQA(id: id) else {
                throw fail("Asking helper \(i + 1) is not a drawn row (rows \(inbox.rowIdsForQA.count), fold \(inbox.ownershipRemaindersForQA.first?.qaTitle ?? "none"))")
            }
            cell.layoutSubtreeIfNeeded()
            guard cell.qaTitle == "Asking helper \(i + 1)", cell.accessibilityLabel()?.contains("Asking helper \(i + 1)") == true else {
                throw fail("Asking helper \(i + 1) draws \"\(cell.qaTitle)\", AX \(cell.accessibilityLabel() ?? "nil")")
            }
            drawnAskers += 1
        }
        // The fold holds only what is folded: the five done helpers, none that asks.
        guard let fold = inbox.ownershipRemaindersForQA.first(where: { $0.qaParentID == lead }),
              let remainder = inbox.fanoutRemaindersByParentForQA[lead] else {
            throw fail("the five done helpers have no fold line")
        }
        fold.layoutSubtreeIfNeeded()
        let words = "Show done"
        guard Set(remainder.hiddenDescendantIDs) == Set(done), remainder.hiddenNeedsYou == 0,
              fold.qaTitle == words, fold.qaAccessibilityLabel?.contains("need") == false else {
            throw fail("the fold draws \"\(fold.qaTitle)\" (AX \(fold.qaAccessibilityLabel ?? "nil")), holding \(remainder.hiddenDescendantCount) with \(remainder.hiddenNeedsYou) asking")
        }
        // The lead owns the question and one Quiet Inbox incident. Its summary
        // counts only the completed turns.
        guard let tally = inbox.sidebarTallies[lead], let leadCell = inbox.ownershipCellForQA(id: lead) else {
            throw fail("the lead has no tally or is not drawn")
        }
        leadCell.layoutSubtreeIfNeeded()
        let drawnHelpers = inbox.rowIdsForQA.filter { Set(askers + done).contains($0) }.count
        guard inbox.countLineTextForQA(id: lead)?.contains("5 done") == true,
              leadCell.leadQuestionTextForQA?.hasPrefix("Needs you\n") == true,
              inbox.sidebarIncidents.filter({ $0.kind == .needsYou }).count == 1 else {
            throw fail("the lead should have one incident, one lead question, and a 5 done summary")
        }
        guard tally.reconciles, tally.total == 14, tally.count(.needsYou) == 9,
              tally.shown == drawnHelpers, drawnHelpers == 9,
              tally.folded == remainder.hiddenDescendantCount, tally.shown + tally.folded == tally.total else {
            throw fail("counts do not reconcile: \(tally.accessibilityLabel) drawn \(drawnHelpers), fold \(remainder.hiddenDescendantCount)")
        }
        return "\(label): \(drawnAskers) asking helpers drawn under the lead (cap 8); fold \"\(fold.qaTitle)\" holds the 5 done; "
            + "lead owns the only incident and reads \"\(tally.countLine)\". \(tally.total) = \(tally.shown) drawn + \(tally.folded) folded"
    }

    /// One number per set of helpers. When the fold holds exactly the finished
    /// helpers the lead's count line already counts, the card said "6 done" and
    /// then "6 more" about the same six rows. The line reads "Show done" then,
    /// and "N more" again once the two numbers describe different rows. Opening
    /// it outlives a push, a workspace switch and folding the lead.
    static func checkDoneSaidOnce(dark: Bool, outputDirectory: URL?) throws -> String {
        let label = "\(dark ? "dark" : "light") done said once"
        func fail(_ message: String) -> Failure { Failure(description: "\(label): \(message)") }
        let lead = uuid(0xF00)
        let done = (1...6).map { uuid(0xF00 + $0) }
        let working = [uuid(0xF10), uuid(0xF11)]
        let recent = uuid(0xF20)
        func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        func row(_ id: UUID, _ title: String, state: InboxState = .ready, parent: UUID? = nil,
                 ended: Double? = nil) -> AgentInboxRow {
            AgentInboxRow(
                id: id, title: title, projectName: "Array", projectId: uuid(0x805),
                workspaceName: "personal", workspaceId: workspaceId, state: state, lifecycle: .active,
                model: "claude-opus-5-5", branch: "array/integration",
                lastActiveAt: ago(ended ?? 0), depth: 0, createdAt: ago(300), parentId: parent,
                harness: "Claude Code",
                terminalEvent: ended.map { AgentTerminalEvent(sequence: 1, turnID: nil, outcome: .succeeded, endedAt: ago($0)) },
                terminalIsUnread: false, identityColor: parent == nil ? "purple" : nil, selfReport: nil,
                hasTile: parent == nil, isPinned: false)
        }
        func family(working live: [UUID] = [], recentDone: Bool = false) -> [AgentInboxRow] {
            var out = [row(lead, "Ship the counted release", state: .working)]
            out += done.enumerated().map { i, id in row(id, "Done helper \(i + 1)", parent: lead, ended: 60 + Double(i)) }
            out += live.enumerated().map { i, id in row(id, "Live helper \(i + 1)", state: .working, parent: lead) }
            if recentDone { out.append(row(recent, "Just finished", parent: lead, ended: 2)) }
            return out
        }
        let (inbox, window) = build(dark: dark, height: 720, rows: family(), folds: [lead: true]) { _, _ in }
        defer { window.orderOut(nil) }
        inbox.prefersReducedMotion = { true }
        func line() throws -> AgentInboxRemainderView {
            inbox.layoutViewportForQA()
            guard inbox.scrollToFanoutRemainderForQA(parentId: lead),
                  let line = inbox.ownershipRemaindersForQA.first(where: { $0.qaParentID == lead }) else {
                throw fail("the lead has no fold line")
            }
            line.layoutSubtreeIfNeeded()
            return line
        }
        func press() throws {
            guard let button = try line().buttonForQA as? NSButton else { throw fail("the fold line has no button") }
            button.performClick(nil)
            inbox.layoutViewportForQA()
        }
        func shown() -> [UUID] { inbox.rowIdsForQA.filter { $0 != lead } }
        func expect(_ step: String, count: String, fold: String, rows: Int) throws {
            let title = try line().qaTitle
            let counted = inbox.countLineTextForQA(id: lead)
            guard counted == count, title == fold, shown().count == rows else {
                throw fail("\(step): count line \"\(counted ?? "nil")\", fold \"\(title)\", \(shown().count) helpers; "
                    + "wanted \"\(count)\", \"\(fold)\", \(rows)")
            }
        }
        func still(_ name: String) throws {
            guard let outputDirectory else { return }
            try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
            try write(inbox, to: outputDirectory.appendingPathComponent("done-once-\(name)-\(dark ? "dark" : "light").png"))
        }

        try expect("all finished", count: "6 done", fold: "Show done", rows: 0)
        guard try line().qaAccessibilityLabel == "Show done agents" else {
            throw fail("the line speaks \(try line().qaAccessibilityLabel ?? "nil")")
        }
        try still("all-finished")
        try press()
        try expect("opened", count: "6 done", fold: "Show less", rows: 6)

        inbox.reload(rows: family(working: working))
        try expect("a push while open", count: "2 working · 6 done", fold: "Show less", rows: 8)
        inbox.setScope(.workspace("elsewhere"))
        inbox.layoutViewportForQA()
        inbox.setScope(.all)
        try expect("after a workspace switch", count: "2 working · 6 done", fold: "Show less", rows: 8)
        inbox.toggleCollapse(parentId: lead)
        inbox.toggleCollapse(parentId: lead)
        try expect("after folding the lead", count: "2 working · 6 done", fold: "Show less", rows: 8)

        try press()
        try expect("two working", count: "2 working · 6 done", fold: "Show done", rows: 2)
        try still("two-working")
        // A shown finished helper makes the two numbers different sets again.
        inbox.reload(rows: family(working: working, recentDone: true))
        try expect("one just finished", count: "2 working · 7 done", fold: "6 more", rows: 3)
        inbox.reload(rows: family(working: working))
        try expect("it is gone again", count: "2 working · 6 done", fold: "Show done", rows: 2)
        return "\(label): 6 finished read \"6 done\" + \"Show done\"; open holds through a push, a workspace switch "
            + "and a folded lead; \"6 more\" returns when one finished helper is drawn"
    }

    static let historyLead = 0xC00
    static let historyClosed = Array(0xC01..<0xC29)
    static let historySnoozed = 0xC80

    /// One live lead, one snoozed agent and forty settled agents in History.
    static func historyRows() -> [AgentInboxRow] {
        func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        func row(_ n: Int, _ title: String, lifecycle: InboxLifecycle, spawned: Double) -> AgentInboxRow {
            AgentInboxRow(
                id: uuid(n), title: title, projectName: "Array", projectId: uuid(0x805),
                workspaceName: "personal", workspaceId: workspaceId, state: .ready, lifecycle: lifecycle,
                model: "claude-opus-5-5", branch: "array/integration", elapsed: nil, elapsedStartedAt: nil,
                lastActiveAt: ago(spawned - 5), depth: 0, createdAt: ago(spawned), parentId: nil,
                harness: "Claude Code", terminalEvent: nil, terminalIsUnread: false, identityColor: "blue",
                selfReport: nil, hasTile: false, isPinned: false)
        }
        return [row(historyLead, "Ship the sidebar release", lifecycle: .active, spawned: 30),
                row(historySnoozed, "Wait for the relay deploy", lifecycle: .snoozed(until: now.addingTimeInterval(3600)),
                    spawned: 40)]
            + historyClosed.enumerated().map { i, n in
                // Each did a real turn: an agent opened and never used is not
                // History (dogfood fix).
                var closed = row(n, "Closed review \(i + 1)", lifecycle: .settled(at: ago(60 + Double(i))), spawned: 120 + Double(i))
                closed.lastTurnAt = ago(115 + Double(i))
                return closed
            }
    }

    /// The shelf headings and History's "Show 25 more" footer, each clicked on
    /// its words through the window: "Snoozed (1)" opens its shelf, "History (40)"
    /// opens History, and the footer pages 25 more closed agents in.
    static func checkHistoryFooter(dark: Bool) throws -> String {
        let label = "\(dark ? "dark" : "light") shelves"
        func fail(_ message: String) -> Failure { Failure(description: "\(label): \(message)") }
        let (inbox, window) = build(dark: dark, height: 720, rows: historyRows(), folds: [:]) { _, _ in }
        defer { window.orderOut(nil) }
        // The app's sidebar layout: History is a folded shelf at the bottom.
        inbox.foldsHistoryIntoShelf = true
        inbox.layoutViewportForQA()
        func clickWords(_ view: NSView, _ words: NSRect, _ what: String) throws {
            let point = NSPoint(x: words.midX, y: words.midY)
            guard let hit = window.contentView?.hitTest(point), hit === view || hit.isDescendant(of: view) else {
                throw fail("the words of \(what) are not on screen to click")
            }
            NSApp.postEvent(try mouse(.leftMouseUp, at: point, window: window), atStart: false)
            NSApp.sendEvent(try mouse(.leftMouseDown, at: point, window: window))
            while let pending = NSApp.nextEvent(matching: [.leftMouseUp], until: Date(), inMode: .default, dequeue: true) {
                NSApp.sendEvent(pending)
            }
            inbox.layoutViewportForQA()
        }
        let closed = Set(historyClosed.map(uuid))
        func shownClosed() -> Int { inbox.rowIdsForQA.filter(closed.contains).count }

        // "Snoozed (1)": its words open the shelf.
        guard let snoozed = inbox.snoozedHeaderViewForQA, !inbox.rowIdsForQA.contains(uuid(historySnoozed)) else {
            throw fail("no closed Snoozed heading")
        }
        try clickWords(snoozed, snoozed.qaLabelFrameInWindow, "\"\(snoozed.qaTitle)\"")
        guard inbox.rowIdsForQA.contains(uuid(historySnoozed)) else {
            throw fail("clicking \"\(snoozed.qaTitle)\" did not open the Snoozed shelf")
        }

        // "History (40)": its words open History, showing the first page.
        guard let history = inbox.historyHeaderViewForQA, shownClosed() == 0 else {
            throw fail("no closed History heading (\(shownClosed()) closed agents shown)")
        }
        try clickWords(history, history.qaLabelFrameInWindow, "\"\(history.qaTitle)\"")
        let first = InboxSort.settledPageSize
        guard shownClosed() == first else {
            throw fail("clicking \"\(history.qaTitle)\" showed \(shownClosed()) closed agents, wanted \(first)")
        }
        inbox.scrollToBottomForQA(materializeAll: false)
        guard let footer = inbox.settledMoreViewForQA,
              footer.qaTitle == AgentInboxSettledMoreView.title(hidden: historyClosed.count - first) else {
            throw fail("open History shows \(shownClosed()) closed agents, footer \(inbox.settledMoreTitleForQA ?? "none")")
        }
        try clickWords(footer, footer.qaLabelFrameInWindow, "the footer")
        let paged = first + InboxSort.settledPageStep
        guard shownClosed() == paged, inbox.settledLimitForQA == paged else {
            throw fail("clicking \"\(footer.qaTitle)\" left \(shownClosed()) closed agents shown, wanted \(paged)")
        }
        return "\(label): clicking the words \"Snoozed (1)\" opens its shelf, \"History (\(historyClosed.count))\" "
            + "shows \(first) closed agents, and \"\(AgentInboxSettledMoreView.title(hidden: historyClosed.count - first))\" "
            + "pages \(first) → \(paged)"
    }

    static func checkFoldExpansion(dark: Bool, outputDirectory: URL?) throws -> String {
        let label = "\(dark ? "dark" : "light") fold expansion"
        func fail(_ message: String) -> Failure { Failure(description: "\(label): \(message)") }
        var pushed = foldRows()
        let (inbox, window) = build(dark: dark, height: 720, rows: pushed, folds: [uuid(foldLead): true]) { _, _ in }
        window.acceptsMouseMovedEvents = true
        // An untouched lead opens, but its helpers stay under the eight-row cap
        // until the remainder is pressed (P6.5); never all of them at once.
        guard !inbox.expandedFanoutParentsForQA.contains(uuid(foldLead)),
              !inbox.rowIdsForQA.contains(uuid(foldFolded.last!)),
              inbox.fanoutRemaindersByParentForQA[uuid(foldLead)] != nil else {
            throw fail("untouched helpers must start under the eight-row cap with a remainder")
        }
        inbox.toggleCollapse(parentId: uuid(foldLead))
        inbox.toggleCollapse(parentId: uuid(foldLead))
        guard inbox.retainsOverlayScrollerForQA else {
            throw fail("a system legacy-style rewrite replaced the sidebar overlay")
        }
        let reloadsBeforeFocus = inbox.qaFullReloadCount
        let buildsBeforeFocus = inbox.cellBuildCountForQA
        inbox.openAgentId = uuid(foldLead)
        inbox.openAgentId = nil
        guard inbox.qaFullReloadCount == reloadsBeforeFocus,
              inbox.cellBuildCountForQA == buildsBeforeFocus else {
            throw fail("focus changes rebuilt sidebar cards")
        }
        defer { window.orderOut(nil) }
        var revealed: [UUID] = []
        inbox.onRevealRow = { revealed.append($0) }
        func push(_ rows: [AgentInboxRow], added: [Int] = [], updated: [Int] = []) {
            pushed = rows
            inbox.apply(rows: rows, changed: AgentsBoardChangeSet(
                added: Set(added.map(uuid)), updated: Set(updated.map(uuid)), removed: []))
            // The viewport only: what a push builds is what is on screen, and
            // `layoutForQA` would build every offscreen row on the witness's behalf.
            inbox.layoutViewportForQA()
        }
        push(pushed)
        let helperIDs = Set((foldRecent + foldFolded + [foldArrival]).map(uuid))
        func helpers() -> [UUID] { inbox.rowIdsForQA.filter(helperIDs.contains) }
        func name(_ id: UUID) -> String { pushed.first { $0.id == id }?.title ?? id.uuidString }
        // Only rows a user could see are read. Forcing offscreen rows into being
        // (`layoutForQA`) in an offscreen window repositions row views on its own
        // and would make the geometry below describe the harness, not the list.
        // What the list's fold line says, on screen or not.
        func lineTitles() -> [String] { inbox.fanoutRemainderTitlesForQA }
        func fold() throws -> AgentInboxRemainderView {
            inbox.layoutViewportForQA()
            guard let row = inbox.ownershipRemaindersForQA.first(where: { $0.qaParentID == uuid(foldLead) }) else {
                throw fail("the lead's fold line is not on screen")
            }
            row.layoutSubtreeIfNeeded()
            return row
        }
        func cell(_ n: Int) throws -> AgentInbox96CellView {
            guard inbox.visibleAgentIdsForQA.contains(uuid(n)), let cell = inbox.ownershipCellForQA(id: uuid(n)) else {
                throw fail("\(name(uuid(n))) is not on screen")
            }
            cell.layoutSubtreeIfNeeded()
            return cell
        }
        func windowY(_ view: NSView) -> CGFloat { view.convert(view.bounds, to: nil).maxY }
        // A real pointer at the row's centre lands in it: on screen and in the
        // list's viewport, not under its header or past its end.
        func isOnScreen(_ view: NSView) -> Bool {
            let centre = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            guard let hit = window.contentView?.hitTest(centre) else { return false }
            return hit === view || hit.isDescendant(of: view)
        }
        // Through the window, the way a click arrives: on the words themselves.
        func click(at point: NSPoint) throws {
            NSApp.postEvent(try mouse(.leftMouseUp, at: point, window: window), atStart: false)
            NSApp.sendEvent(try mouse(.leftMouseDown, at: point, window: window))
            while let pending = NSApp.nextEvent(matching: [.leftMouseUp], until: Date(), inMode: .default, dequeue: true) {
                NSApp.sendEvent(pending)
            }
            inbox.layoutViewportForQA()
        }
        func clickFold() throws -> AgentInboxRemainderView {
            let line = try fold()
            guard isOnScreen(line) else { throw fail("the line is not on screen to click") }
            let words = line.qaLabelFrameInWindow
            try click(at: NSPoint(x: words.midX, y: words.midY))
            return line
        }
        func still(_ name: String) throws {
            guard let outputDirectory else { return }
            try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
            try write(inbox, to: outputDirectory.appendingPathComponent("fold-expand-\(name)-\(dark ? "dark" : "light").png"))
        }

        // 1. At rest: three recent subagents, then one line for the other forty.
        let resting = foldRecent.map(uuid)
        guard helpers() == resting else { throw fail("at rest the card shows \(helpers().map(name))") }
        let restingWords = "40 more"
        guard lineTitles() == [restingWords] else { throw fail("the line reads \(lineTitles())") }
        // The card is the list's last: its foot, the line, sits at the viewport's bottom.
        inbox.scrollToBottomForQA(materializeAll: false)
        guard try isOnScreen(fold()), try isOnScreen(cell(foldRecent[2])) else {
            throw fail("the card's foot is not on screen to point at")
        }
        guard try fold().qaTitle == restingWords else {
            throw fail("the card's foot draws \"\(try fold().qaTitle)\", wanted \"\(restingWords)\"")
        }

        // Hover travels through the application, and paints only the content pill.
        // The helper-row redesign deliberately leaves the underlying card at rest.
        func move(to point: NSPoint) throws {
            NSApp.sendEvent(try mouse(.mouseMoved, at: point, window: window))
        }
        func expectPill(_ row: AgentInbox96CellView) throws {
            guard row.qaHoverMarkOpacity > 0.5,
                  let pill = row.qaHoverMarkFrame, pill.width > 0, pill.height > 0 else {
                throw fail("the hovered helper has no visible pill")
            }
        }
        let neighbour = try cell(foldRecent[2])
        let neighbourCentre = neighbour.convert(NSPoint(x: neighbour.bounds.midX, y: neighbour.isFlipped ? 9 : neighbour.bounds.height - 9), to: nil)
        let rowFill = neighbour.qaGeometry.resolvedFill
        inbox.updateTrackingAreas()
        SidebarParityCapture.pump()
        try SidebarHelperHoverChecks.crossing(.mouseEntered, at: neighbourCentre, inbox: inbox, window: window)
        try move(to: neighbourCentre)
        try expectPill(neighbour)
        guard neighbour.qaGeometry.resolvedFill == rowFill else {
            throw fail("helper hover changed the underlying card fill")
        }
        let lineWords = try fold().qaLabelFrameInWindow
        let lineFill = try fold().qaFillColor
        try move(to: NSPoint(x: lineWords.midX, y: lineWords.midY))
        let lit = try fold()
        guard lit.qaHoverMarkOpacity > 0.5, let pill = lit.qaHoverMarkFrame,
              pill.width > 0, pill.height > 0, lit.qaFillColor == lineFill,
              neighbour.qaHoverMarkOpacity == 0 else {
            throw fail("the remainder pill did not appear alone over its resting card")
        }
        try still("hover")

        // 3. Clicking the words opens all 43, recent first, then the folded newest
        // first, as the same rows. The table rebuilds what is on screen, never the
        // whole list.
        let builtBefore = inbox.cellBuildCountForQA
        let pressed = try clickFold()
        let openedBuilt = inbox.cellBuildCountForQA - builtBefore
        let onScreen = inbox.visibleAgentIdsForQA.count
        guard pressed.qaPressCount == 1, pressed.qaPressedRole == .selected else {
            throw fail("the click did not press the line (presses \(pressed.qaPressCount), fill \(String(describing: pressed.qaPressedRole)))")
        }
        let open = resting + foldFolded.map(uuid)
        guard helpers() == open else {
            throw fail("open, the card shows \(helpers().count) subagents: \(helpers().prefix(6).map(name))…")
        }
        guard lineTitles() == ["Show less"],
              inbox.fanoutRemaindersByParentForQA[uuid(foldLead)]?.afterRowID == uuid(foldFolded.last!) else {
            throw fail("open, the line reads \(lineTitles()) and does not end the card")
        }
        guard openedBuilt <= onScreen + 1, openedBuilt < inbox.rowIdsForQA.count / 2 else {
            throw fail("opening built \(openedBuilt) rows with \(onScreen) on screen of \(inbox.rowIdsForQA.count)")
        }
        let visibleStyle = try cell(foldRecent[1])
        let styleCard = visibleStyle.qaCardFrameForQA
        let styleHeight = visibleStyle.frame.height
        let expandedFill = visibleStyle.qaGeometry.resolvedFill
        try move(to: visibleStyle.convert(NSPoint(x: visibleStyle.bounds.midX, y: visibleStyle.isFlipped ? 9 : visibleStyle.bounds.height - 9), to: nil))
        try expectPill(visibleStyle)
        guard visibleStyle.qaGeometry.resolvedFill == expandedFill else {
            throw fail("expanded helper hover changed the underlying card fill")
        }
        try move(to: NSPoint(x: -100, y: -100))
        guard visibleStyle.qaHoverMarkOpacity == 0 else {
            throw fail("expanded helper pill survived pointer exit")
        }
        try still("open")
        for n in [foldFolded[0], foldFolded[20], foldFolded[39]] {
            // Through the table's own scroll, as a user reaches them.
            guard inbox.scrollToAgentForQA(id: uuid(n)) else { throw fail("could not scroll to \(name(uuid(n)))") }
            let opened = try cell(n)
            try move(to: opened.convert(NSPoint(x: opened.bounds.midX, y: opened.isFlipped ? 9 : opened.bounds.height - 9), to: nil))
            try expectPill(opened)
            guard opened.isSubagentRow, opened.frame.height == styleHeight,
                  abs(opened.qaCardFrameForQA.minX - styleCard.minX) < 0.5,
                  abs(opened.qaCardFrameForQA.width - styleCard.width) < 0.5 else {
                throw fail("\(name(uuid(n))) is not drawn as a subagent row (\(opened.frame.height) vs \(styleHeight))")
            }
        }

        // 4. A sidebar refresh keeps it open.
        inbox.reload(rows: pushed)
        inbox.layoutViewportForQA()
        guard helpers() == open, lineTitles() == ["Show less"] else {
            throw fail("a refresh folded the card (\(helpers().count) subagents)")
        }

        // 5. Live pushes while open. Measured as the user sees the list: straight
        // after the push and once the run loop has settled.
        try move(to: NSPoint(x: -100, y: -100))
        inbox.scrollToBottomForQA(materializeAll: false)
        func readerY() throws -> CGFloat { windowY(try cell(foldFolded[30])) }

        // 5a. A folded subagent fails: one row changes, nothing is rebuilt. Its
        // count used to be part of the open line's identity, so this reloaded
        // the whole list.
        let failReloads = inbox.qaFullReloadCount
        let failBuilt = inbox.cellBuildCountForQA
        let readerBeforeFailure = try readerY()
        let oldest = try cell(foldFolded.last!)
        let oldestClock = oldest.clockTextForQA
        guard oldestClock == "1h ago", oldest.providerMarkRectForQA != nil, !oldest.showsSettleNudge else {
            throw fail("the oldest completed helper needs its clock and provider mark")
        }
        var rebuilt: [UUID] = []
        inbox.onCellBuildForQA = { rebuilt.append($0) }
        push(foldRows(foldedFailure: true), updated: [foldFolded[20]])
        inbox.onCellBuildForQA = nil
        let failedBuilt = inbox.cellBuildCountForQA - failBuilt
        guard abs(try readerY() - readerBeforeFailure) <= 0.5 else {
            throw fail("a terminal failure moved the row being read")
        }
        guard helpers() == open, lineTitles() == ["Show less"],
              inbox.qaFullReloadCount == failReloads, failedBuilt <= 1 else {
            throw fail("a folded subagent failing rebuilt the open card (\(inbox.qaFullReloadCount - failReloads) "
                + "full reloads, \(failedBuilt) rows built \(rebuilt.map(name)), line \(lineTitles()))")
        }

        let oldestAfter = try cell(foldFolded.last!)
        guard oldestAfter.clockTextForQA == oldestClock, oldestAfter.providerMarkRectForQA != nil,
              !oldestAfter.showsSettleNudge else {
            throw fail("a helper's failure changed another helper's resting completion chrome")
        }

        // 5b. A new live subagent at the top of the card: still open, the row
        // being read stays put, and only what is on screen is built.
        let before = try readerY()
        let liveBuilt = inbox.cellBuildCountForQA
        push(foldRows(arrival: true, foldedFailure: true), added: [foldArrival])
        let arrivalBuilt = inbox.cellBuildCountForQA - liveBuilt
        let arrivalOnScreen = inbox.visibleAgentIdsForQA.count
        let arrivalTotal = inbox.rowIdsForQA.count
        let afterPush = try readerY()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        inbox.layoutViewportForQA()
        let settled = try readerY()
        guard abs(afterPush - before) < 0.5, abs(settled - before) < 0.5 else {
            throw fail("a new subagent moved the row being read from y \(before) to \(afterPush) (settled \(settled))")
        }
        guard helpers() == [uuid(foldArrival)] + open, lineTitles() == ["Show less"],
              inbox.expandedFanoutParentsForQA.contains(uuid(foldLead)) else {
            throw fail("a new subagent left \(helpers().count) rows, line \(lineTitles())")
        }
        guard arrivalBuilt <= arrivalOnScreen + 1 else {
            throw fail("a new subagent built \(arrivalBuilt) rows with \(arrivalOnScreen) on screen of \(inbox.rowIdsForQA.count)")
        }

        // 5c. ...and it finishing changes one row.
        let finishReloads = inbox.qaFullReloadCount
        let finishBuilt = inbox.cellBuildCountForQA
        push(foldRows(arrival: true, arrivalDone: true, foldedFailure: true), updated: [foldArrival])
        let finished = inbox.cellBuildCountForQA - finishBuilt
        guard helpers() == [uuid(foldArrival)] + open, lineTitles() == ["Show less"],
              inbox.qaFullReloadCount == finishReloads, finished <= 1, abs(try readerY() - before) < 0.5 else {
            throw fail("a subagent finishing folded, rebuilt or moved the open card (\(helpers().count) rows, "
                + "\(finished) built)")
        }
        try still("live")

        // 6. A formerly folded subagent reveals its agent like any other row.
        (window as? KeyWindow)?.reportsKey = true
        let target = try cell(foldFolded[25])
        guard isOnScreen(target) else { throw fail("\(name(uuid(foldFolded[25]))) is not on screen to click") }
        let targetCentre = target.convert(NSPoint(x: target.bounds.midX, y: target.bounds.midY), to: nil)
        try click(at: targetCentre)
        guard revealed.last == uuid(foldFolded[25]) else {
            throw fail("clicking \(name(uuid(foldFolded[25]))) revealed \(revealed.map(name))")
        }
        (window as? KeyWindow)?.reportsKey = false
        inbox.clearSelectionForQA()

        // 7. "Show less", at the foot of the card, folds back under the same pointer.
        inbox.scrollToBottomForQA(materializeAll: false)
        guard try fold().qaTitle == "Show less" else { throw fail("the open card's foot reads \(try fold().qaTitle)") }
        let lineY = windowY(try fold())
        _ = try clickFold()
        let folded = [foldArrival] + foldRecent
        guard helpers() == folded.map(uuid), try fold().qaTitle.hasPrefix("40 more"),
              !inbox.expandedFanoutParentsForQA.contains(uuid(foldLead)) else {
            throw fail("Show less left \(helpers().map(name)), line \(try fold().qaTitle)")
        }
        guard abs(windowY(try fold()) - lineY) < 0.5, try isOnScreen(cell(foldLead)) else {
            throw fail("folding back moved the line from y \(lineY) to \(windowY(try fold())) or hid its lead")
        }
        // A folded helper's failed turn still counts as a completion.
        let countLine = inbox.countLineTextForQA(id: uuid(foldLead)) ?? ""
        let card = (try cell(foldLead).visibleTextForQA + [try fold().qaTitle]
            + (inbox.sidebarLayout == .quietInbox ? [countLine] : [])).joined(separator: " | ")
        guard countLine.contains("44 done"), !card.lowercased().contains("need"),
              inbox.sidebarIncidents.isEmpty else {
            throw fail("the family must show 44 done and no incident: \(card)")
        }
        try still("folded")
        return "\(label): \"\(restingWords)\" lights and presses like a subagent row; clicking its words opens "
            + "43 rows in the visible rows' style and order (\(openedBuilt) rows built, \(onScreen) on screen); "
            + "\"Show less\" holds through a refresh; a folded subagent failing rebuilds nothing (\(failedBuilt) built); "
            + "a new live subagent keeps the read row still (\(arrivalBuilt) built, \(arrivalOnScreen) on screen of \(arrivalTotal)); its "
            + "finish rebuilds \(finished); a folded subagent reveals on click; Show less folds back under the pointer"
    }
}
