#if DEBUG
import AppKit
import ContinuumRevivedAgentUI
import ContinuumRevivedCore

/// Offscreen review of the ordinary sidebar using the same five families as the design round.
@MainActor
enum SidebarTruthfulRowsCapture {
    static let flag = "--sidebar-truthful-rows-capture"

    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private enum Scenario: String, CaseIterable {
        case working = "a-working"
        case usageHold = "b-usage-hold"
        case finishedCheck = "c-finished-check"
        case leadQuestion = "d-needs-you"
        case allDone = "e-all-done"

        var caption: String {
            switch self {
            case .working: "An idle Hours lead with five running helpers, one silent for an hour."
            case .usageHold: "Profiler is working while Diff lab codes waits on a usage reset that Array will resume."
            case .finishedCheck: "Check lab units finished two minutes ago and recorded a failed check in its report."
            case .leadQuestion: "The Hours lead asks about weekends while Plan week view keeps working."
            case .allDone: "The Array release lead and all three helpers have finished."
            }
        }

        private var family: (id: Int, title: String, project: String, projectID: Int, colour: String) {
            switch self {
            case .working: (0x7100, "Plan hours tracker for business suite", "Business Suite", 0x801, "blue")
            case .usageHold: (0x7200, "Profiler wrap up", "Harmony", 0x802, "mint")
            case .finishedCheck: (0x7300, "Profiler wrap up", "Harmony", 0x802, "mint")
            case .leadQuestion: (0x7400, "Plan hours tracker for business suite", "Business Suite", 0x801, "blue")
            case .allDone: (0x7500, "Array release lead", "Array", 0x803, "orange")
            }
        }

        @MainActor
        func rows() -> [AgentInboxRow] {
            let family = self.family
            let leadID = SidebarParityCapture.uuid(family.id)
            let projectID = SidebarParityCapture.uuid(family.projectID)
            func row(
                _ number: Int, _ title: String, harness: AgentHarness = .claudeCode,
                elapsed: TimeInterval? = nil, lastOutputAgo: TimeInterval = 0, watchdog: String? = nil,
                endedAgo: TimeInterval? = nil, failedCheck: Bool = false, held: Bool = false,
                question: String? = nil
            ) -> AgentInboxRow {
                let id = SidebarParityCapture.uuid(family.id + number)
                let parentID = number == 0 ? nil : leadID
                let model = harness == .codex ? "openai-codex/gpt-5.6-sol" : "anthropic/claude-opus-4-6"
                let activity = now.addingTimeInterval(-max(lastOutputAgo, endedAgo ?? 0))
                let created = now.addingTimeInterval(TimeInterval(-4500 + number * 60))
                let started = elapsed.map { now.addingTimeInterval(-$0) }
                let terminal = endedAgo.map {
                    AgentTerminalEvent(sequence: 1, turnID: nil, outcome: held ? .interrupted : .succeeded,
                                       endedAt: now.addingTimeInterval(-$0))
                }
                var record = AgentRecord(
                    id: AgentID(rawValue: id), displayName: title, harness: harness, model: model, thinking: "medium",
                    cwd: "/tmp", projectId: projectID, parentAgentID: parentID.map { AgentID(rawValue: $0) },
                    createdAt: created, lastActivityAt: activity, latestTurnAt: started ?? created,
                    latestTerminalEvent: terminal)
                record.helperWatchdogNeedsYou = watchdog
                if failedCheck {
                    record.lastReport = AgentFiledReport(
                        report: AgentReport(summary: "Checked the unit mappings.",
                                            checks: [.init(what: "Unit mapping validation", result: .fail)]),
                        filedAt: activity)
                }
                let state: InboxState = question != nil ? .input : (elapsed != nil && !held ? .working : .ready)
                var result = AgentInboxRow(
                    id: id, title: title, projectName: family.project, projectId: projectID,
                    workspaceName: "personal", workspaceId: SidebarParityCapture.uuid(0x701),
                    state: state, model: model, elapsed: elapsed, elapsedStartedAt: started,
                    lastActiveAt: activity, createdAt: created, parentId: parentID, harness: harness.rawValue,
                    terminalEvent: terminal, hasLiveRunner: state == .working || state == .input,
                    identityColor: number == 0 ? family.colour : nil,
                    selfReport: AgentInboxRowBuilder.selfReport(for: record, now: now), hasTile: number == 0)
                result.pendingHumanRequest = question
                if held {
                    result.failureDetail = "You've hit your 5-hour limit · resets 2pm (America/Toronto)"
                    result.usageExhaustedNow = true
                    result.usageWillResume = true
                }
                return result
            }
            switch self {
            case .working:
                return [
                    row(0, family.title),
                    row(1, "Map overtime", harness: .codex, elapsed: 381),
                    row(2, "Audit cutoffs", elapsed: 318),
                    row(3, "Design exports", harness: .codex, elapsed: 264),
                    row(4, "Link approvals", elapsed: 182),
                    row(5, "Review holidays", harness: .codex, elapsed: 3842, lastOutputAgo: 3600,
                        watchdog: "stalled, no progress for 60 min"),
                ]
            case .usageHold:
                return [
                    row(0, family.title, elapsed: 404),
                    row(1, "Diff lab codes", elapsed: 197, endedAgo: 197, held: true),
                    row(2, "Review units", harness: .codex, elapsed: 183),
                    row(3, "Check ranges", elapsed: 92),
                ]
            case .finishedCheck:
                return [
                    row(0, family.title, elapsed: 404),
                    row(1, "Check lab units", harness: .codex, endedAgo: 120, failedCheck: true),
                    row(2, "Scan lab names", elapsed: 173),
                    row(3, "Test value maps", harness: .codex, elapsed: 113),
                ]
            case .leadQuestion:
                return [
                    row(0, family.title, question: "Keep weekends in the timesheet?"),
                    row(1, "Plan week view", elapsed: 122),
                ]
            case .allDone:
                return [
                    row(0, family.title, endedAgo: 60),
                    row(1, "Check appcast", harness: .codex, endedAgo: 120),
                    row(2, "Verify signing", endedAgo: 180),
                    row(3, "Read QA notes", harness: .codex, endedAgo: 300),
                ]
            }
        }
    }

    private static let now = Date(timeIntervalSince1970: 1_795_803_360)

    static func run(output: URL) throws -> String {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let previousIcon = InboxLeadIconVariant.current
        InboxLeadIconVariant.current = .halo
        defer { InboxLeadIconVariant.current = previousIcon }
        let width = CGFloat(WorkspaceSidebarConfig.defaultWidth)
        let appearances: [(NSAppearance.Name, String)] = [(.aqua, "light"), (.darkAqua, "dark")]
        let styles: [SidebarActiveIndicatorStyle] = [.classic, .duplex]
        var entries: [String] = []
        for scenario in Scenario.allCases {
            let rows = scenario.rows()
            for style in styles {
                for (appearance, tone) in appearances {
                    let file = "\(scenario.rawValue)-after-\(style.title.lowercased())-\(tone).png"
                    try capture(rows, folded: scenario == .allDone, style: style, appearance: appearance,
                                width: width, to: output.appendingPathComponent(file))
                    entries.append("- [\(file)](\(file)) — \(scenario.caption)")
                }
            }
        }
        let index = """
        # Truthful sidebar rows

        Five families captured from Array Dev’s \(Int(width))-point sidebar in Classic and Duplex, light and dark.

        \(entries.joined(separator: "\n"))

        """
        try index.write(to: output.appendingPathComponent("index.md"), atomically: true, encoding: .utf8)
        return "Captured \(entries.count) truthful sidebar images in \(output.path)"
    }

    private static func capture(
        _ rows: [AgentInboxRow], folded: Bool, style: SidebarActiveIndicatorStyle, appearance: NSAppearance.Name,
        width: CGFloat, to url: URL
    ) throws {
        let suite = "dev.arrayapp.qa.truthful-sidebar.\(UUID().uuidString)"
        guard let defaults = QAIsolatedDefaults(isolatedSuiteName: suite), let lead = rows.first else {
            throw Failure(description: "Could not prepare \(url.lastPathComponent)")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(style.rawValue, forKey: SidebarActiveIndicatorStyle.defaultsKey)
        defaults.set(SidebarActiveIndicatorScope.working.rawValue, forKey: SidebarActiveIndicatorScope.defaultsKey)
        defaults.set(SidebarLayout.quietInbox.rawValue, forKey: SidebarLayout.defaultsKey)
        defaults.set(true, forKey: AgentCharacterConfig.enabledKey)

        let characters = AgentCharacterController.shared
        characters.windowIsVisible = { _ in true }
        characters.reduceMotion = { true }
        characters.adopt(defaults: defaults)
        characters.reload()

        let frame = NSRect(x: 0, y: 0, width: width, height: 600)
        let sidebar = WorkspaceSidebarView(frame: frame, inboxDefaults: defaults)
        let window = SidebarParityCapture.KeyWindow(contentRect: frame, styleMask: [.borderless],
                                                    backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = sidebar
        window.contentMinSize = frame.size
        window.contentMaxSize = frame.size
        window.setContentSize(frame.size)
        window.orderFrontOffscreenForChecks()
        defer { window.orderOut(nil); window.contentView = nil }

        let inbox = sidebar.inboxForQA
        inbox.clock = { now }
        inbox.pinScrollerStyleForQA()
        inbox.prefersReducedMotion = { false }
        inbox.prefersIncreasedContrast = { false }
        inbox.hoverCardEnabled = false
        inbox.setSortMode(WorkspaceSidebarConfig.defaultSortMode)
        sidebar.setInboxCurrentWorkspace(id: lead.workspaceId, name: lead.workspaceName)
        inbox.setScope(WorkspaceSidebarConfig.defaultScope)
        inbox.restoreParentFolds([lead.id: !folded])
        inbox.reload(rows: rows)
        inbox.scrollToTopForQA()
        sidebar.layoutSubtreeIfNeeded()
        inbox.layoutForQA()
        window.display()
        SidebarParityCapture.pump()
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        guard abs(sidebar.bounds.width - width) < 0.1 else {
            throw Failure(description: "Unexpected sidebar width \(sidebar.bounds.width)")
        }

        var familyBounds = NSRect.null
        for row in folded ? [lead] : rows {
            guard let cell = inbox.cellForQA(id: row.id) else {
                throw Failure(description: "No rendered cell for \(row.title) in \(url.lastPathComponent)")
            }
            familyBounds = familyBounds.union(cell.convert(cell.bounds, to: sidebar))
        }
        let band = familyBounds.insetBy(dx: 0, dy: -3).integral
        let crop = NSRect(x: 0, y: band.minY, width: width, height: band.height).intersection(sidebar.bounds)
        guard let image = CGWindowListCreateImage(
            .null, .optionIncludingWindow, CGWindowID(window.windowNumber), [.boundsIgnoreFraming, .bestResolution]
        ) else {
            throw Failure(description: "No offscreen window image for \(url.lastPathComponent)")
        }
        let scaleX = CGFloat(image.width) / sidebar.bounds.width
        let scaleY = CGFloat(image.height) / sidebar.bounds.height
        let pixels = CGRect(x: crop.minX * scaleX, y: (sidebar.bounds.maxY - crop.maxY) * scaleY,
                            width: crop.width * scaleX, height: crop.height * scaleY).integral
        guard let cropped = image.cropping(to: pixels),
              let png = NSBitmapImageRep(cgImage: cropped).representation(using: .png, properties: [:]) else {
            throw Failure(description: "Could not encode \(url.lastPathComponent)")
        }
        try png.write(to: url, options: .atomic)
    }
}
#endif
