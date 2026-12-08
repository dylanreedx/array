import ContinuumRevivedAgentUI
import ContinuumRevivedCore
import Foundation

// `.plans/119`, observable intent. An ASK is something Dylan asked a Managed
// lead for. Every message he sends a lead opens one; what the lead delegates
// attaches to the ask whose message started that turn (or to its `retryOf`'s
// ask). Work Array cannot place is UNFILED, never guessed. Only choices and
// links are stored: what an ask is doing is derived from its helpers on read.

/// One delegation made for an ask.
struct LeadAssignment: Codable, Equatable {
    var id: UUID
    var helperId: UUID
    /// The lead's delegate title. The namer's rename never reaches it.
    var title: String
    /// The `array_delegate` request that made it.
    var requestId: String
    var startedAt: Date
    var retryOf: UUID?
    /// A `retryOf` replacement took its place; it is not shown again.
    var superseded: Bool?
}

struct LeadAsk: Codable, Equatable {
    /// Also the id of the message's queue item when it was queued, so the turn
    /// that item starts, or its cancellation, finds the ask after a relaunch.
    var id: UUID
    var openedAt: Date
    /// Dylan's first 200 characters. Local only: never sent anywhere.
    var words: String
    var assignments: [LeadAssignment] = []
}

/// `<application support>/lead-asks/<leadId>.json`.
struct LeadAskFile: Codable, Equatable {
    var asks: [LeadAsk] = []
    var unfiled: [LeadAssignment] = []
    /// The ask of the lead's latest turn, nil when Dylan did not start it. A
    /// usage or stall continuation resumes it.
    var turnAsk: UUID?
}

/// The strip's and the popover's view of one ask, derived on read.
struct LeadAskLine: Equatable {
    enum Phase: Int, Equatable { case needsYou, working, waiting, quiet }
    struct Job: Equatable {
        var helper: AgentID
        var title: String
        var model: String
        var phase: PlanGlance.Phase
        /// The helper's own latest `array_status`, since this job began; for a
        /// job that is not running, why.
        var now: String?
        /// When a job that is over ended.
        var endedAt: Date?
    }
    var id: String
    var title: String
    var phase: Phase
    /// What is happening: "Benchmark zoom: pair 3 of 5".
    var line: String?
    var jobs: [Job]
    var unfiled = false
}

extension AgentSupervisor {
    /// Nothing closes an ask yet, so the oldest fall off the file.
    static let leadAskFileLimit = 100
    /// A settled ask stays in the popover this long. A job with no report that
    /// nothing will continue stays on the strip no longer than this.
    static let leadAskRecentWindow: TimeInterval = 24 * 3600
    static let leadAskPopoverLimit = 8

    private func leadAskURL(_ lead: AgentID) -> URL {
        leadAskDirectory.appendingPathComponent("\(lead.rawValue.uuidString).json")
    }

    func leadAskFile(for lead: AgentID) -> LeadAskFile {
        if let cached = leadAskFiles[lead] { return cached }
        let url = leadAskURL(lead)
        var loaded = LeadAskFile()
        if FileManager.default.fileExists(atPath: url.path) {
            do { loaded = try AtomicWriter(prettyPrint: false).read(at: url) }
            catch { warnLeadAsks("Lead asks could not be read for \(lead.rawValue.uuidString); starting empty.") }
        }
        leadAskFiles[lead] = loaded
        return loaded
    }

    /// The one writer.
    private func updateLeadAsks(_ lead: AgentID, _ body: (inout LeadAskFile) -> Void) {
        let before = leadAskFile(for: lead)
        var file = before
        body(&file)
        guard file != before else { return }
        file.asks = file.asks.suffix(Self.leadAskFileLimit)
        file.unfiled = file.unfiled.suffix(Self.leadAskFileLimit)
        leadAskFiles[lead] = file
        do {
            try FileManager.default.createDirectory(at: leadAskDirectory, withIntermediateDirectories: true)
            try AtomicWriter(prettyPrint: false).write(file, to: leadAskURL(lead))
        } catch { warnLeadAsks("Lead asks could not be saved; they last until Array quits.") }
        noteLeadPlanActivity(lead)
    }

    private func isAskLead(_ id: AgentID) -> Bool {
        records[id].map { $0.parentAgentID == nil } == true && effectiveMode(for: id) == .managed
    }

    // MARK: Opening

    /// What Dylan typed, or nil for a control or anything another agent or
    /// Array wrote (a helper's result, an alert, a teammate's prompt).
    static func askWords(of intent: AgentComposerIntent) -> String? {
        let prompt: AgentPrompt
        switch intent {
        case .send(let text): prompt = AgentPrompt(text)
        case .sendPrompt(let p), .queue(let p), .steer(let p), .forceSend(let p): prompt = p
        case .stop, .command, .providerCommand, .compact: return nil
        }
        guard AgentMessageEnvelope.classify(prompt.text) == .prompt else { return nil }
        let text = prompt.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return prompt.isEmpty ? nil : "Attached files" }
        return String(text.prefix(200))
    }

    /// One line, cut at a word.
    static func askExcerpt(_ text: String, limit: Int) -> String {
        let first = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let line = first.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard line.count > limit else { return line }
        let head = line.prefix(limit - 1)
        let cut = head.lastIndex(of: " ").map { head[..<$0] } ?? head
        return cut.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters)) + "…"
    }

    /// Opened before the message is admitted, so the turn it starts finds it;
    /// a refused message takes it back.
    func openLeadAsk(_ intent: AgentComposerIntent, for lead: AgentID) -> UUID? {
        guard isAskLead(lead), let words = Self.askWords(of: intent) else { return nil }
        let id = UUID()
        updateLeadAsks(lead) { $0.asks.append(LeadAsk(id: id, openedAt: Date(), words: words)) }
        return id
    }

    /// The message was refused, cancelled or withdrawn before any work began.
    func withdrawLeadAsks(_ ids: [UUID], for lead: AgentID) {
        guard isAskLead(lead) else { return }
        updateLeadAsks(lead) { file in
            file.asks.removeAll { ids.contains($0.id) && $0.assignments.isEmpty }
            if let turn = file.turnAsk, !file.asks.contains(where: { $0.id == turn }) { file.turnAsk = nil }
        }
    }

    // MARK: Turns

    /// A lead's turn starts. `ask` is the id its prompt carries. A continuation
    /// Array writes for a paused or stalled turn goes on with that turn's ask;
    /// every other turn (a result, an alert, a schedule) has none.
    func noteLeadTurnStart(_ lead: AgentID, ask: UUID?, text: String) {
        guard isAskLead(lead) else { return }
        let continues = text.hasPrefix(Self.usageContinuationPrompt) || text == Self.stalledContinuationPrompt
        updateLeadAsks(lead) { file in
            if let ask, file.asks.contains(where: { $0.id == ask }) { file.turnAsk = ask }
            else if !continues { file.turnAsk = nil }
        }
        leadsOnAskTurn.insert(lead)
    }

    /// A message steered into the running turn: the turn now answers it.
    func noteLeadSteer(_ lead: AgentID, ask: UUID) {
        guard isAskLead(lead), leadAskFile(for: lead).asks.contains(where: { $0.id == ask }) else { return }
        updateLeadAsks(lead) { $0.turnAsk = ask }
        leadsOnAskTurn.insert(lead)
    }

    /// The CLI can start its next turn by itself (a background task ended), and
    /// that turn is not Dylan's.
    func noteLeadTurnEnd(_ lead: AgentID) { leadsOnAskTurn.remove(lead) }

    private func currentLeadAsk(_ lead: AgentID) -> UUID? {
        leadsOnAskTurn.contains(lead) ? leadAskFile(for: lead).turnAsk : nil
    }

    // MARK: Assignments

    /// Where a delegation made now belongs: its `retryOf`'s ask, else the ask
    /// of the turn it runs in, else nil.
    func leadAskForDelegation(lead: AgentID, retryOf: AgentID?) -> UUID? {
        guard isAskLead(lead) else { return nil }
        if let retryOf {
            let file = leadAskFile(for: lead)
            if let ask = file.asks.last(where: { $0.assignments.contains { $0.helperId == retryOf.rawValue } }) { return ask.id }
            // A retry of unfiled work is the same unfiled work.
            if file.unfiled.contains(where: { $0.helperId == retryOf.rawValue }) { return nil }
        }
        return currentLeadAsk(lead)
    }

    func recordLeadAssignment(lead: AgentID, helper: AgentID, title: String?, task: String, requestId: String, retryOf: AgentID?, askId: UUID?) {
        guard isAskLead(lead) else { return }
        // An untitled retry is the same job under the same name.
        let file = leadAskFile(for: lead)
        let retried = retryOf.flatMap { old in (file.asks.flatMap(\.assignments) + file.unfiled).last { $0.helperId == old.rawValue }?.title }
        let title = title ?? retried ?? Self.askExcerpt(task, limit: 60)
        let made = LeadAssignment(id: UUID(), helperId: helper.rawValue, title: title, requestId: requestId,
                                  startedAt: Date(), retryOf: retryOf?.rawValue)
        updateLeadAsks(lead) { file in
            func supersede(_ list: inout [LeadAssignment]) {
                for i in list.indices where list[i].helperId == retryOf?.rawValue { list[i].superseded = true }
            }
            for i in file.asks.indices { supersede(&file.asks[i].assignments) }
            supersede(&file.unfiled)
            if let i = file.asks.firstIndex(where: { $0.id == askId }) { file.asks[i].assignments.append(made) }
            else { file.unfiled.append(made) }
        }
    }

    // MARK: Deriving

    private func leadAskJob(_ a: LeadAssignment, lead: AgentRecord, now: Date) -> LeadAskLine.Job? {
        guard let helper = records[AgentID(rawValue: a.helperId)], a.superseded != true, helper.archivedAt == nil else { return nil }
        return leadAskJob(helper, title: a.title, since: a.startedAt, lead: lead, now: now)
    }

    private func leadAskJob(_ helper: AgentRecord, title: String, since: Date, lead: AgentRecord, now: Date) -> LeadAskLine.Job {
        let state = liveLeadPlanState(of: helper)
        let reported = helper.lastReport.flatMap { $0.filedAt >= since ? $0.filedAt : nil }
        let phase: PlanGlance.Phase
        var why: String?, endedAt: Date?
        switch leadPlanBucket(of: helper, state: state, lead: lead, now: now) {
        case .needsYou: phase = state == .failed ? .failed : .needsYou
        case .working:
            phase = .working
            // Array resumes it by itself, so it counts as working, as in the sidebar.
            if usagePauses[helper.id] != nil { why = "paused for usage" }
        case .waiting, .finished:
            // A report ends the job. A later turn that ends without one (an
            // acknowledgement) does not reopen it.
            if let reported { phase = .done; endedAt = reported }
            else if let ended = endedWithoutReport(helper, since: since, lead: lead, now: now) {
                phase = .ended; endedAt = ended
                why = switch helper.latestTerminalEvent?.outcome {
                case .failed, .runtimeError: "failed, no report"
                case .interrupted, .cancelled: "stopped, no report"
                default: "no report"
                }
            } else {
                phase = .idle
                why = usagePauses[helper.id] != nil ? "paused for usage"
                    : idleWaitingFact(for: helper.id, now: now) != nil ? "waiting on a background command" : "no report yet"
            }
        }
        let status = helper.declaredStatus.flatMap { $0.declaredAt >= since ? $0 : nil }
        let model = helper.harness.flatMap { AgentModelCatalog.shared.displayName(for: helper.model, harness: $0) } ?? helper.model
        return .init(helper: helper.id, title: title, model: model, phase: phase,
                     now: phase == .needsYou ? status?.needsYou : why ?? (phase == .working ? status?.now : nil), endedAt: endedAt)
    }

    /// When a job with no report ended, once nothing will continue it and the
    /// lead has ended a turn since (its chance to retry), or a day has passed.
    /// Nil while it is still open. The job is over, not done.
    private func endedWithoutReport(_ helper: AgentRecord, since: Date, lead: AgentRecord, now: Date) -> Date? {
        // A turn cut off by a quit has a start and no end.
        let ended = [helper.runCompletedAt, helper.failedAt, helper.latestTurnAt].compactMap { $0 }.max().flatMap { $0 >= since ? $0 : nil }
        let leadSince = ended.flatMap { e in lead.runCompletedAt.map { $0 > e } } ?? false
        guard leadSince || now.timeIntervalSince(ended ?? since) > Self.leadAskRecentWindow,
              !helperMayContinue(helper.id, now: now) else { return nil }
        return ended ?? since
    }

    private static func leadAskLine(id: String, title: String, jobs: [LeadAskLine.Job], leadLine: String?, unfiled: Bool = false) -> LeadAskLine {
        func text(_ j: LeadAskLine.Job) -> String {
            switch j.phase {
            case .failed: "\(j.title) failed"
            case .idle: "\(j.title), \(j.now ?? "no report yet")"
            default: j.now.map { "\(j.title): \($0)" } ?? j.title
            }
        }
        let ranked = PlanGlance.pressing(jobs, phase: \.phase)
        func line(_ phase: LeadAskLine.Phase, _ text: String?) -> LeadAskLine {
            .init(id: id, title: title, phase: phase, line: text, jobs: ranked, unfiled: unfiled)
        }
        if let j = ranked.first, PlanGlance.isAttention(j.phase) { return line(.needsYou, text(j)) }
        if let j = jobs.last(where: { $0.phase == .working }) { return line(.working, text(j)) }
        if let leadLine { return line(.working, leadLine) }
        if let j = jobs.last(where: { $0.phase == .idle }) { return line(.waiting, text(j)) }
        return line(.quiet, nil)
    }

    /// This lead's asks, most pressing first, then newest. Never a count.
    func leadAskLines(for id: AgentID, now: Date = Date()) -> [LeadAskLine] {
        guard let lead = records[id], isAskLead(id) else { return [] }
        let file = leadAskFile(for: id)
        let current = isRunning(id) ? currentLeadAsk(id) : nil
        var lines = file.asks.reversed().compactMap { ask -> LeadAskLine? in
            let said = lead.declaredStatus.flatMap { $0.declaredAt >= ask.openedAt ? $0.now : nil }
            let line = Self.leadAskLine(id: ask.id.uuidString, title: Self.askExcerpt(ask.words, limit: 60),
                                        jobs: ask.assignments.compactMap { leadAskJob($0, lead: lead, now: now) },
                                        leadLine: current == ask.id ? said ?? "lead is on it" : nil)
            let settled = line.jobs.compactMap(\.endedAt).max().map { max($0, ask.openedAt) } ?? ask.openedAt
            return line.phase == .quiet && now.timeIntervalSince(settled) > Self.leadAskRecentWindow ? nil : line
        }
        // Live helpers on no ask: unfiled work, and helpers from before asks.
        let filed = Set(file.asks.flatMap(\.assignments).map(\.helperId))
        let loose = records.values
            .filter { $0.parentAgentID == id && $0.archivedAt == nil && !filed.contains($0.id.rawValue) }
            .sorted { ($0.createdAt, $0.id.rawValue.uuidString) < ($1.createdAt, $1.id.rawValue.uuidString) }
            .map { helper -> LeadAskLine.Job in
                let a = file.unfiled.last { $0.helperId == helper.id.rawValue }
                return leadAskJob(helper, title: a?.title ?? helper.humanDisplayName, since: a?.startedAt ?? helper.createdAt, lead: lead, now: now)
            }
            .filter { $0.phase == .working || PlanGlance.isAttention($0.phase) }
        if !loose.isEmpty { lines.append(Self.leadAskLine(id: "unfiled", title: "Unfiled", jobs: loose, leadLine: nil, unfiled: true)) }
        lines = lines.enumerated().sorted { ($0.element.phase.rawValue, $0.offset) < ($1.element.phase.rawValue, $1.offset) }.map(\.element)
        // Settled asks fill what room the open ones leave.
        let open = lines.filter { $0.phase != .quiet }
        return open + lines.filter { $0.phase == .quiet }.prefix(max(0, Self.leadAskPopoverLimit - open.count))
    }
}
