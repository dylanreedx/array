import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// Behavioral witness for the production sidebar. All expectations are about
/// the mounted list, its row labels, and its running Core Animation layers.
@MainActor
enum SidebarTruthfulRowsChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    private static let now = Date(timeIntervalSince1970: 1_795_790_000)
    private static let lead = SidebarParityCapture.uuid(0x7100)
    private static let helper = SidebarParityCapture.uuid(0x7101)
    private static let replacement = SidebarParityCapture.uuid(0x7102)
    private static let worker = SidebarParityCapture.uuid(0x7103)
    private static let question = "Keep weekends in the timesheet?"
    private static let providerQuestion = "Answer a question."

    private enum Helper: String, CaseIterable {
        case working, usageHeld, stalled, failedTurn, failedCheck, interrupted, stopped, replaced, asking

        var isWorking: Bool {
            switch self {
            case .working, .usageHeld, .stalled: true
            case .failedTurn, .failedCheck, .interrupted, .stopped, .replaced, .asking: false
            }
        }

        var summary: String {
            if isWorking { return "1 working" }
            return self == .asking ? "" : "1 done"
        }

        var expectedClock: String? {
            if isWorking { return "1m 30s" }
            return self == .asking ? nil : "2m ago"
        }
    }

    private static func row(_ id: UUID, parent: UUID? = nil, state: InboxState, elapsed: TimeInterval? = nil,
                            outcome: AgentTerminalOutcome? = nil, report: InboxSelfReport? = nil) -> AgentInboxRow {
        let ended = now.addingTimeInterval(-120)
        return AgentInboxRow(id: id, title: id == lead ? "Plan hours tracker" : "Review time entries",
                             projectName: "Array", state: state, model: "openai-codex/gpt-5.6-sol",
                             elapsed: elapsed, elapsedStartedAt: elapsed.map { now.addingTimeInterval(-$0) },
                             lastActiveAt: ended, createdAt: ended,
                             parentId: parent, harness: "Codex", terminalEvent: outcome.map {
                                 AgentTerminalEvent(sequence: 1, turnID: "test-turn", outcome: $0, endedAt: ended)
                             }, terminalIsUnread: outcome != nil && outcome != .succeeded,
                             hasLiveRunner: state == .working, identityColor: "blue", selfReport: report,
                             hasTile: parent == nil)
    }

    private static func helperRows(_ scenario: Helper, parent: UUID = lead) -> [AgentInboxRow] {
        switch scenario {
        case .working:
            return [row(helper, parent: parent, state: .working, elapsed: 90)]
        case .usageHeld:
            var held = row(helper, parent: parent, state: .ready, elapsed: 90, outcome: .interrupted)
            held.failureDetail = "You've hit your 5-hour limit · resets 2pm (America/Toronto)"
            held.usageExhaustedNow = true
            return [held]
        case .stalled:
            // Exercise the same stale watchdog text that older sidebar rows
            // received. A real working turn continues through a quiet spell.
            return [row(helper, parent: parent, state: .working, elapsed: 90,
                        report: InboxSelfReport(needsYou: "No progress for 60 minutes"))]
        case .failedTurn:
            var failed = row(helper, parent: parent, state: .failed, outcome: .runtimeError)
            failed.failureDetail = "Could not start: worker returned an error"
            return [failed]
        case .failedCheck:
            return [row(helper, parent: parent, state: .ready, outcome: .succeeded,
                        report: InboxSelfReport(checksPassed: 2, checksFailed: 1, reportedFailure: true))]
        case .interrupted:
            return [row(helper, parent: parent, state: .ready, outcome: .interrupted)]
        case .stopped:
            return [row(helper, parent: parent, state: .ready, outcome: .cancelled)]
        case .replaced:
            var retry = row(replacement, parent: parent, state: .ready, outcome: .succeeded)
            retry.retryOf = helper
            return [row(helper, parent: parent, state: .failed, outcome: .failed), retry]
        case .asking:
            return [row(helper, parent: parent, state: .input)]
        }
    }

    private static func light(in cell: AgentInbox96CellView, style: SidebarActiveIndicatorStyle) -> Bool {
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if style == .classic {
            return SidebarIndicatorTruthTableChecks.descendants(cell, InboxSweepBorderView.self)
                .contains { !$0.isHidden && (reduced || $0.isMovingForQA) }
        }
        let groups = SidebarIndicatorTruthTableChecks.descendants(cell, InboxExpandedGroupLight.self)
        if groups.contains(where: { !$0.isHidden && (reduced || $0.renderedLayersForChecks.contains {
            !($0.animationKeys() ?? []).isEmpty
        }) }) { return true }
        return SidebarIndicatorTruthTableChecks.descendants(cell, AgentInboxCardView.self).contains {
            let layers = $0.qaIndicatorLayers
            return !layers.wash.isHidden && layers.wash.superlayer != nil
                && (reduced || !(layers.wash.animationKeys() ?? []).isEmpty || !(layers.sheen.animationKeys() ?? []).isEmpty)
        }
    }

    private static func summary(in inbox: AgentInboxView) -> String {
        // Folded summaries live in the lead's metadata band after its project.
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·"))
        return (inbox.countLineTextForQA(id: lead) ?? "").trimmingCharacters(in: separators)
    }

    private static func needsYou(in inbox: AgentInboxView) -> [SidebarIncident] {
        // Count the lines the Quiet Inbox is actually showing.
        inbox.itemsForQA.flatMap {
            guard case .quietNeedsYou(let lines) = $0 else { return [SidebarIncident]() }
            return lines
        }
    }

    static func run() throws -> String {
        var failures: [String] = []
        var passed = 0
        var total = 0
        for style in [SidebarActiveIndicatorStyle.classic, .duplex] {
            for scope in SidebarActiveIndicatorScope.allCases {
                let suite = "dev.arrayapp.qa.sidebar-truthful-rows.\(UUID().uuidString)"
                guard let defaults = QAIsolatedDefaults(isolatedSuiteName: suite) else {
                    throw Failure(description: "Could not isolate sidebar preferences")
                }
                defaults.set(style.rawValue, forKey: SidebarActiveIndicatorStyle.defaultsKey)
                defaults.set(scope.rawValue, forKey: SidebarActiveIndicatorScope.defaultsKey)
                defaults.set(SidebarLayout.quietInbox.rawValue, forKey: SidebarLayout.defaultsKey)
                let frame = NSRect(x: 0, y: 0, width: WorkspaceSidebarConfig.defaultWidth, height: 560)
                let inbox = AgentInboxView(frame: frame, indicatorDefaults: defaults)
                inbox.foldsUntouchedGroups = false
                inbox.prefersReducedMotion = { false }
                inbox.clock = { now }
                inbox.setScope(.all)
                let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: .aqua)
                window.contentView = inbox
                window.orderFrontOffscreenForChecks()
                defer {
                    inbox.foldMotionForQA.cancel()
                    window.orderOut(nil)
                    window.contentView = nil
                    window.close()
                    defaults.removePersistentDomain(forName: suite)
                }
                func record(_ label: String, verify: () -> [String]) {
                    total += 1
                    let issues = verify()
                    if issues.isEmpty { passed += 1 }
                    else { failures.append("\(style.title)/\(scope.rawValue)/\(label): \(issues.joined(separator: ", "))") }
                }
                func present(_ rows: [AgentInboxRow], open: Bool) {
                    inbox.foldMotionForQA.cancel()
                    inbox.openAgentId = nil
                    inbox.restoreParentFolds([lead: open, helper: open])
                    inbox.reload(rows: rows)
                    if scope == .selected { inbox.openAgentId = lead }
                    inbox.scrollToTopForQA()
                    inbox.layoutForQA()
                }
                func inspect(working: Bool, leadClock: String?, expectedSummary: String,
                             ask: String?) -> [String] {
                    guard let cell = inbox.cellForQA(id: lead) else { return ["lead did not render"] }
                    var issues: [String] = []
                    if light(in: cell, style: style) != working { issues.append("expected activity light \(working)") }
                    let actualSummary = summary(in: inbox)
                    if actualSummary != expectedSummary {
                        issues.append("summary '\(actualSummary)', expected '\(expectedSummary)'")
                    }
                    if cell.clockTextForQA != leadClock {
                        issues.append("lead clock \(cell.clockTextForQA ?? "none"), expected \(leadClock ?? "none")")
                    }
                    let leadAsk = cell.visibleTextForQA.first { $0.contains("Needs you") }
                    if let ask {
                        if leadAsk?.contains(ask) != true { issues.append("lead question should read '\(ask)'") }
                    } else if leadAsk != nil {
                        issues.append("lead renders an unexpected question '\(leadAsk ?? "")'")
                    }
                    let lines = needsYou(in: inbox)
                    if lines.count != (ask == nil ? 0 : 1) || lines.contains(where: {
                        $0.kind != .needsYou || $0.familyIDs != [lead] || $0.title != cell.titleTextForQA
                    }) {
                        issues.append("Needs you lines \(lines.map(\.title)), expected \(ask == nil ? 0 : 1) owned by the lead")
                    }
                    if inbox.familyCauseCells.values.contains(where: { $0.window != nil && $0.causeIncidentForQA != nil }) {
                        issues.append("a recovery cause surfaced in the sidebar")
                    }
                    return issues
                }
                for scenario in Helper.allCases {
                    for leadWorking in [false, true] {
                        for open in [false, true] {
                            autoreleasepool {
                                let label = "\(scenario.rawValue)/\(leadWorking ? "lead-working" : "lead-idle")/\(open ? "open" : "folded")"
                                let top = row(lead, state: leadWorking ? .working : .ready,
                                              elapsed: leadWorking ? 180 : nil,
                                              outcome: leadWorking ? nil : .succeeded)
                                present([top] + helperRows(scenario), open: open)
                                record(label) {
                                    let completionClock: String? = scenario.isWorking || scenario == .asking ? nil : "2m ago"
                                    var issues = inspect(working: leadWorking || scenario.isWorking,
                                                         leadClock: leadWorking ? "3m" : completionClock,
                                                         expectedSummary: scenario.summary,
                                                         ask: scenario == .asking ? providerQuestion : nil)
                                    let shown = scenario == .replaced ? replacement : helper
                                    let cell = inbox.cellForQA(id: shown)
                                    if (cell != nil) != open { issues.append("helper visibility does not follow the fold") }
                                    if open, let cell {
                                        if cell.clockTextForQA != scenario.expectedClock {
                                            issues.append("helper clock \(cell.clockTextForQA ?? "none"), expected \(scenario.expectedClock ?? "none")")
                                        }
                                        if cell.reportPillForQA != nil { issues.append("helper shows a report pill") }
                                        if cell.visibleTextForQA.contains(where: { $0.contains(question) || $0.contains("Needs you") }) {
                                            issues.append("helper renders its own ask")
                                        }
                                    }
                                    if scenario == .replaced, inbox.rowIdsForQA.contains(helper) {
                                        issues.append("superseded helper is visible")
                                    }
                                    if scope == .selected {
                                        inbox.openAgentId = nil
                                        inbox.layoutForQA()
                                        if let unfocused = inbox.cellForQA(id: lead), light(in: unfocused, style: style) {
                                            issues.append("selected-scope light remains after clearing the open agent")
                                        }
                                    }
                                    return issues
                                }
                            }
                        }
                    }
                }
                present([row(lead, state: .working, elapsed: 180, report: InboxSelfReport(needsYou: question))]
                        + helperRows(.working), open: true)
                record("lead-declared-ask") {
                    inspect(working: true, leadClock: "3m", expectedSummary: "1 working", ask: question)
                }
                present([row(lead, state: .ready, outcome: .succeeded)]
                        + helperRows(.asking) + [row(worker, parent: helper, state: .working, elapsed: 90)], open: false)
                record("folded-nested-worker-and-ask") {
                    inspect(working: true, leadClock: nil, expectedSummary: "1 working", ask: providerQuestion)
                }
                var failedLead = row(lead, state: .failed, outcome: .failed)
                failedLead.failureDetail = "Tests returned exit 1"
                present([failedLead] + helperRows(.failedTurn), open: true)
                record("lead-failed-turn") {
                    inspect(working: false, leadClock: "2m ago", expectedSummary: "1 done", ask: nil)
                }
            }
        }
        print("SidebarTruthfulRowsChecks: \(passed)/\(total) cases passed")
        if !failures.isEmpty { throw Failure(description: failures.prefix(20).joined(separator: "\n")) }
        return "sidebar truthful rows: lead-owned asks, live work, neutral clocks, and superseded retries"
    }
}
