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
    /// The helper was handed other work (S5): this job ended then, and its
    /// report, if any, was in by then. It no longer follows the helper.
    var endedAt: Date?
    var reportedAt: Date?
}

struct LeadAsk: Codable, Equatable {
    /// Also the id of the message's queue item when it was queued, so the turn
    /// that item starts, or its cancellation, finds the ask after a relaunch.
    var id: UUID
    var openedAt: Date
    /// Dylan's first 200 characters. Local only: never sent anywhere.
    var words: String
    var assignments: [LeadAssignment] = []
    /// What the lead said it understood and will do (`array_status ask`).
    var intent: LeadAskIntent?
    /// Dylan's correction of that intent, until the lead states it again.
    var correction: LeadAskCorrection?
    /// A question the lead needs Dylan to answer, until he does or the lead moves on.
    var decision: LeadAskDecision?
    var closed: LeadAskClose?
    /// The messages this ask came from besides its own: merged into it, or
    /// split to make it.
    var anchors: [UUID]?
    /// A turn of the lead's that answered it ended well.
    var answeredAt: Date?
    /// The companion tasks its lead's turns ran in (S6). Each stays unfinished
    /// on the phone until this ask closes.
    var tasks: [UUID]?
    /// When the lead last completed a turn that was about this ask.
    var workedAt: Date?
    /// The lead's scheduled wakeups made while it worked on this ask.
    var wakeups: [UUID]?
    /// The one of `tasks` the phone was told about. Never another for this ask.
    var phoneTask: UUID?
    /// Those released because the lead's own turn failed: "failed", not finished.
    var failedTasks: [UUID]?
    /// Dylan's correction or answer, accepted and still waiting for its turn.
    /// Cancelling it puts the ask back as it was.
    var followUp: LeadAskFollowUp?
}

extension LeadAsk {
    /// Newest last.
    mutating func serve(_ task: UUID) { tasks = Array(((tasks ?? []).filter { $0 != task } + [task]).suffix(32)) }
}

struct LeadAskFollowUp: Codable, Equatable {
    var decision: LeadAskDecision?
    var correction: LeadAskCorrection?
    var answeredAt: Date?

    init(_ ask: LeadAsk) { (decision, correction, answeredAt) = (ask.decision, ask.correction, ask.answeredAt) }
}

struct LeadAskIntent: Codable, Equatable {
    var understood: String
    var doing: [String]
    var doneWhen: String
    var statedAt: Date
}

struct LeadAskCorrection: Codable, Equatable {
    var words: String
    var at: Date
}

struct LeadAskDecision: Codable, Equatable {
    var question: String
    var options: [String]
    var at: Date
}

struct LeadAskClose: Codable, Equatable {
    /// `ended` is the rule's: a job of it never reported, so nobody can say done.
    enum How: String, Codable { case done, notMet, dropped, merged, ended }
    var how: How
    var reason: String?
    var into: UUID?
    var at: Date
    var by: String

    /// 0.7.68 refuses a whole file with a `how` it does not know, so `ended` is
    /// written as the nearest one it does, with a field it skips.
    private enum CodingKeys: String, CodingKey { case how, endedByRule, reason, into, at, by }
    init(how: How, reason: String? = nil, into: UUID? = nil, at: Date, by: String) {
        (self.how, self.reason, self.into, self.at, self.by) = (how, reason, into, at, by)
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        how = try c.decodeIfPresent(Bool.self, forKey: .endedByRule) == true ? .ended : c.decode(How.self, forKey: .how)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        into = try c.decodeIfPresent(UUID.self, forKey: .into)
        at = try c.decode(Date.self, forKey: .at)
        by = try c.decode(String.self, forKey: .by)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(how == .ended ? How.notMet : how, forKey: .how)
        if how == .ended { try c.encode(true, forKey: .endedByRule) }
        try c.encodeIfPresent(reason, forKey: .reason)
        try c.encodeIfPresent(into, forKey: .into)
        try c.encode(at, forKey: .at)
        try c.encode(by, forKey: .by)
    }
}

/// `<application support>/lead-asks/<leadId>.json`.
struct LeadAskFile: Codable, Equatable {
    /// 2 since asks close by themselves. Nil: 0.7.68 wrote it last.
    var version: Int?
    /// When the lead last completed a turn. A stopped or failed one is no chance to act.
    var leadCompletedAt: Date?
    var asks: [LeadAsk] = []
    var unfiled: [LeadAssignment] = []
    /// The ask of the lead's latest turn, nil when Dylan did not start it. A
    /// usage or stall continuation resumes it.
    var turnAsk: UUID?
    /// Helpers Dylan brought back from History: not archived until a new job.
    var kept: [UUID]?
    /// The lead's latest `needsYou`, when it was filed on an ask: that ask
    /// shows it, and it is no longer a question about the lead as a whole.
    var filedQuestion: String?
}

extension LeadAskFile {
    /// A helper can have had jobs on several asks (S5): the one it has now, or
    /// had last, and its ask, nil when unfiled.
    func latestJob(of helper: UUID) -> (job: LeadAssignment, ask: UUID?)? {
        (asks.flatMap { ask in ask.assignments.map { ($0, Optional(ask.id)) } } + unfiled.map { ($0, nil) })
            .filter { $0.0.helperId == helper }
            .max { a, b in
                func current(_ j: LeadAssignment) -> Int { j.endedAt == nil && j.superseded != true ? 1 : 0 }
                return (current(a.0), a.0.startedAt) < (current(b.0), b.0.startedAt)
            }
            .map { (job: $0.0, ask: $0.1) }
    }

    /// The ask a merged one ended up in, however many merges later.
    func joined(_ id: UUID) -> UUID {
        var id = id, seen: Set<UUID> = []
        while seen.insert(id).inserted, let into = asks.first(where: { $0.id == id })?.closed?.into { id = into }
        return id
    }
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
        /// When it was handed over, and when its live line was said.
        var startedAt: Date? = nil
        var nowAt: Date? = nil
        /// What its report said, once it reported.
        var report: String? = nil

        var text: String {
            switch phase {
            case .failed: "\(title) \(now ?? "failed")"
            case .idle: "\(title), \(now ?? "no report yet")"
            default: now.map { "\(title): \($0)" } ?? title
            }
        }
    }
    /// `line` when its helpers reported and the lead has not read it yet.
    static let resultsIn = "results are in"
    var id: String
    var title: String
    var phase: Phase
    /// What is happening: "Benchmark zoom: pair 3 of 5".
    var line: String?
    var jobs: [Job]
    var unfiled = false
    var intent: LeadAskIntent? = nil
    /// Dylan's correction, until the lead states the ask again.
    var correction: String? = nil
    /// "Done", "Not met" or "Dropped" once closed.
    var closedWord: String? = nil
    var closedReason: String? = nil
    var decision: LeadAskDecision? = nil
    /// Closed a moment ago and not seen since: the strip says so.
    var freshlyClosed = false
    /// What Dylan typed, and when; when the lead stated it, asked, and closed it.
    var words: String? = nil
    var openedAt: Date? = nil
    var closedAt: Date? = nil
}

extension AgentSupervisor {
    /// Past this the oldest closed asks, and the oldest unfiled jobs, fall off the file.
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
            catch {
                // Never written over: it may be a newer build's. Kept beside the new one.
                let aside = url.deletingPathExtension().appendingPathExtension("unreadable-\(UUID().uuidString.prefix(8)).json")
                do {
                    try FileManager.default.moveItem(at: url, to: aside)
                    warnLeadAsks("Lead asks could not be read for \(lead.rawValue.uuidString); kept as \(aside.lastPathComponent), starting empty.")
                } catch {
                    leadAsksUnwritable.insert(lead)
                    warnLeadAsks("Lead asks could not be read or moved for \(lead.rawValue.uuidString); new ones last until Array quits.")
                }
            }
        }
        if loaded.version == nil { adoptLeadAsks(&loaded, of: lead) }
        leadAskFiles[lead] = loaded
        return loaded
    }

    /// What 0.7.68 did not record. An ask with no job was answered by the lead's
    /// own turn, if the lead has completed one since; one still queued is kept
    /// open by the rule. A wakeup the lead set then may be for any open ask.
    private func adoptLeadAsks(_ file: inout LeadAskFile, of lead: AgentID) {
        file.version = 2
        guard let record = records[lead] else { return }
        let last = record.latestTerminalEvent.flatMap { $0.outcome == .succeeded ? $0.endedAt : nil }
        let completed = [last, file.leadCompletedAt].compactMap { $0 }.max()
        let finishedLast = last.map { $0 >= record.latestTurnAt ?? .distantPast } ?? false
        let wakeups = pendingWakeups(of: lead).filter { $0.intervalSeconds == nil }.map(\.id)
        for i in file.asks.indices where file.asks[i].closed == nil {
            let ask = file.asks[i]
            if !wakeups.isEmpty { file.asks[i].wakeups = wakeups }
            if ask.assignments.isEmpty, ask.answeredAt == nil, let completed, completed > ask.openedAt, ask.id != file.turnAsk || finishedLast {
                file.asks[i].answeredAt = completed
            }
        }
    }

    /// The one writer.
    private func updateLeadAsks(_ lead: AgentID, recheck: Set<UUID> = [], _ body: (inout LeadAskFile) -> Void) {
        let before = leadAskFile(for: lead)
        var file = before
        body(&file)
        // S6: an ask that changed may release or hold its tasks, and so may one that is gone.
        let old = Dictionary(before.asks.map { ($0.id, $0) }) { a, _ in a }, left = Dictionary(file.asks.map { ($0.id, $0) }) { a, _ in a }
        let changed = file.asks.filter { old[$0.id] != $0 } + before.asks.filter { left[$0.id] != $0 }
        syncLeadTasks(recheck.union(changed.flatMap { $0.tasks ?? [] }), lead: lead, in: &file)
        guard file != before else { return }
        var extra = file.asks.count - Self.leadAskFileLimit
        if extra > 0 { file.asks.removeAll { ask in
            guard extra > 0, ask.closed != nil else { return false }
            extra -= 1
            return true
        } }
        file.unfiled = file.unfiled.suffix(Self.leadAskFileLimit)
        leadAskFiles[lead] = file
        defer { noteLeadPlanActivity(lead) }
        guard !leadAsksUnwritable.contains(lead) else { return }
        do {
            try FileManager.default.createDirectory(at: leadAskDirectory, withIntermediateDirectories: true)
            try AtomicWriter(prettyPrint: false).write(file, to: leadAskURL(lead))
        } catch { warnLeadAsks("Lead asks could not be saved; they last until Array quits.") }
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

    /// The message was refused, cancelled or withdrawn before any work began. Only
    /// the message that opened an ask takes it along. A correction or an answer
    /// shares its ask's id, and leaves the ask and its question as they were.
    func withdrawLeadAsks(_ ids: [UUID], for lead: AgentID) {
        guard isAskLead(lead) else { return }
        updateLeadAsks(lead) { file in
            for i in file.asks.indices where ids.contains(file.asks[i].id) {
                guard let before = file.asks[i].followUp else { continue }
                file.asks[i].followUp = nil
                file.asks[i].correction = before.correction
                file.asks[i].answeredAt = before.answeredAt
                if file.asks[i].decision == nil { file.asks[i].decision = before.decision }
            }
            let kept = Set(leadAskFile(for: lead).asks.filter { $0.followUp != nil }.map(\.id))
            file.asks.removeAll { ids.contains($0.id) && !kept.contains($0.id) && $0.assignments.isEmpty && $0.intent == nil }
            if let turn = file.turnAsk, !file.asks.contains(where: { $0.id == turn }) { file.turnAsk = nil }
        }
    }

    // MARK: Turns

    /// A helper put in History is working again: it belongs in the sidebar.
    private func returnLeadHelper(_ id: AgentID) {
        guard let record = records[id], record.archivedAt != nil, let lead = record.parentAgentID, isAskLead(lead) else { return }
        if reopen(agentID: id, keep: false) { onLeadHelpersMoved?() }
    }

    /// A lead's turn starts. `ask` is the id its prompt carries. A continuation
    /// Array writes for a paused or stalled turn goes on with that turn's ask;
    /// every other turn (a result, an alert, a schedule) has none.
    func noteLeadTurnStart(_ lead: AgentID, ask: UUID?, text: String) {
        returnLeadHelper(lead)
        guard isAskLead(lead) else { return }
        let continues = text.hasPrefix(Self.usageContinuationPrompt) || text == Self.stalledContinuationPrompt
        noteLeadWorksOn(lead, ask: ask)
        updateLeadAsks(lead) { file in
            if let ask, let i = file.asks.firstIndex(where: { $0.id == ask }) { file.turnAsk = ask; file.asks[i].followUp = nil }
            else if !continues { file.turnAsk = nil }
        }
        leadsOnAskTurn.insert(lead)
    }

    /// The asks the lead is busy with, for the strip only (a delegation is never
    /// placed by this): the one Dylan's message opened, else the ones whose
    /// helpers reported since the lead's last turn. A turn with neither (its own
    /// background command ended) goes on with what it was on.
    private func noteLeadWorksOn(_ lead: AgentID, ask: UUID?) {
        let asks = leadAskFile(for: lead).asks
        // A queued helper result has a queue id too, and no ask.
        if let ask, asks.contains(where: { $0.id == ask }) { leadWorksOn[lead] = [ask]; return }
        // A helper that ended without a report starts the lead's turn too, and
        // so does a wakeup the lead scheduled for an ask.
        let senders = ask.map(helperWakeHelpers) ?? []
        let woke = ask.flatMap { wakeup(delivering: $0) }
        let handed = asks.filter { a in
            leadHasResults(of: a, lead: lead)
                || (a.closed == nil && a.assignments.contains { senders.contains($0.helperId) && $0.superseded != true && $0.endedAt == nil })
                || woke.map { a.wakeups?.contains($0) == true } == true
        }.map(\.id)
        if !handed.isEmpty { leadWorksOn[lead] = Set(handed) }
    }

    /// The lead scheduled its own wakeup: the ask it is for is not over before it.
    func noteLeadWakeup(_ schedule: UUID, for lead: AgentID) {
        guard isAskLead(lead) else { return }
        let open = leadAskFile(for: lead).asks.filter { $0.closed == nil }.map(\.id)
        let about = currentLeadAsk(lead).map { [$0] } ?? leadWorksOn[lead].map(Array.init) ?? (open.count == 1 ? open : [])
        updateLeadAsks(lead) { f in
            for i in f.asks.indices where about.contains(f.asks[i].id) { f.asks[i].wakeups = (f.asks[i].wakeups ?? []) + [schedule] }
        }
    }

    /// A wakeup the lead scheduled for this ask is still to come, or its turn is.
    private func pendingWakeup(for ask: LeadAsk, lead: AgentID) -> AgentWakeupSchedule? {
        guard let made = ask.wakeups else { return nil }
        return pendingWakeups(of: lead).first { made.contains($0.id) }
    }

    /// When the lead last completed a turn. Quitting stops the lead and its
    /// helpers in any order, so a stopped turn's end says nothing about theirs.
    private func leadCompletedAt(_ lead: AgentRecord) -> Date? {
        let latest = lead.latestTerminalEvent.flatMap { $0.outcome == .succeeded ? $0.endedAt : nil }
        return [latest, leadAskFile(for: lead.id).leadCompletedAt].compactMap { $0 }.max()
    }

    /// A helper of this ask reported and the lead has not completed a turn since.
    /// A report older than a day no longer counts: a lead stopped, failed or
    /// quit after it may never complete another turn.
    private func leadHasResults(of ask: LeadAsk, lead: AgentID, now: Date = Date()) -> Bool {
        let ended = records[lead].flatMap(leadCompletedAt) ?? .distantPast
        return ask.closed == nil && ask.assignments.contains { a in
            guard a.superseded != true, let at = records[AgentID(rawValue: a.helperId)]?.lastReport?.filedAt else { return false }
            return at >= a.startedAt && at > ended && now.timeIntervalSince(at) <= Self.leadAskRecentWindow
        }
    }

    /// What the lead itself is doing for an ask with no helper running.
    private func leadLine(for ask: LeadAsk, lead: AgentRecord, current: UUID?, now: Date) -> String? {
        let running = isRunning(lead.id)
        if running, current == ask.id {
            return lead.declaredStatus.flatMap { $0.declaredAt >= ask.openedAt ? $0.now : nil } ?? "lead is on it"
        }
        if leadHasResults(of: ask, lead: lead.id, now: now) { return running ? "lead is on the results" : LeadAskLine.resultsIn }
        if !running, ask.closed == nil, let wake = pendingWakeup(for: ask, lead: lead.id) {
            return wake.nextFireAt.map { $0 > now ? "lead checks back " + Self.clockTime($0, now: now) : "lead checks back now" } ?? "lead checks back now"
        }
        guard leadWorksOn[lead.id]?.contains(ask.id) == true else { return nil }
        if running { return "lead is on the results" }
        return leadHasOwnBackgroundWork(lead.id, now: now) ? "lead is " + processWait(lead.id) : nil
    }

    /// A message steered into the running turn: the turn now answers it.
    func noteLeadSteer(_ lead: AgentID, ask: UUID) {
        guard isAskLead(lead), leadAskFile(for: lead).asks.contains(where: { $0.id == ask }) else { return }
        noteLeadWorksOn(lead, ask: ask)
        updateLeadAsks(lead) { f in
            f.turnAsk = ask
            guard let i = f.asks.firstIndex(where: { $0.id == ask }) else { return }
            f.asks[i].followUp = nil
            if let task = companionTask(of: lead) { f.asks[i].serve(task) }
        }
        leadsOnAskTurn.insert(lead)
    }

    /// The CLI can start its next turn by itself (a background task ended), and
    /// that turn is not Dylan's.
    func noteLeadTurnEnd(_ lead: AgentID, completed: Bool) {
        guard isAskLead(lead) else { return }
        if completed {
            let about = leadWorksOn[lead] ?? [], turn = currentLeadAsk(lead)
            updateLeadAsks(lead) { f in
                let now = Date()
                if !f.asks.isEmpty || !f.unfiled.isEmpty { f.leadCompletedAt = now }
                for i in f.asks.indices where about.contains(f.asks[i].id) { f.asks[i].workedAt = now }
                // The turn answered its ask and the ones split from the same message.
                guard let turn else { return }
                var answered: Set<UUID> = [turn], next = [turn]
                while let id = next.popLast() {
                    for other in f.asks.first(where: { $0.id == id })?.anchors ?? [] where answered.insert(other).inserted { next.append(other) }
                }
                for i in f.asks.indices where answered.contains(f.asks[i].id) { f.asks[i].answeredAt = now }
            }
        }
        leadsOnAskTurn.remove(lead)
        // The record learns of the ended turn later in this same delivery.
        DispatchQueue.main.async { [weak self] in self?.sweepLeadAsks(of: lead) }
    }

    private func currentLeadAsk(_ lead: AgentID) -> UUID? {
        leadsOnAskTurn.contains(lead) ? leadAskFile(for: lead).turnAsk : nil
    }

    // MARK: Phone (S6)

    /// A lead's turn began in a companion task. Its ask holds the task: the
    /// phone hears once, when the ask closes. A turn a helper's result, an alert
    /// or a wakeup started works for the open asks it is about: the work often
    /// ends there, after an earlier task failed or was cut off. One about no open
    /// ask stays quiet.
    func noteLeadTaskRun(_ lead: AgentID, task: UUID, isRoot: Bool) {
        guard isAskLead(lead) else { return }
        let about: Set<UUID> = currentLeadAsk(lead).map { [$0] } ?? (leadWorksOn[lead] ?? []).filter { isOpenLeadAsk($0, of: lead) }
        if !about.isEmpty {
            updateLeadAsks(lead, recheck: [task]) { f in
                for i in f.asks.indices where about.contains(f.asks[i].id) { f.asks[i].serve(task) }
            }
        } else if isRoot { holdCompanionTask(task, true) }
    }

    /// The lead's own turn failed. If its asks have no job left to go on with,
    /// nothing else would reach the phone: that task says "failed" now. The ask
    /// stays open, and what Dylan does about it can still finish, once.
    func noteLeadTurnFailed(_ lead: AgentID) {
        // A message or a result waiting for the lead goes on with it.
        guard isAskLead(lead), let record = records[lead], let task = companionTask(of: lead),
              queuedMessages(for: lead).isEmpty, !helperResultsWaiting(lead) else { return }
        let now = Date()
        let serving = leadAskFile(for: lead).asks.filter { $0.closed == nil && $0.tasks?.contains(task) == true }
        guard !serving.isEmpty, serving.allSatisfy({ ask in
            let newest = ask.assignments.map(\.startedAt).max()
            return ask.phoneTask != task && ask.assignments.allSatisfy { a in
                guard let job = leadAskJob(a, lead: record, newest: newest, worked: ask.workedAt, now: now) else { return true }
                // A helper that failed or was cut off brings no result either.
                return [.done, .ended].contains(job.phase)
                    || (job.phase != .needsYou && !helperMayContinue(job.helper, now: now) && !isQueueHydrating(job.helper))
            }
        }) else { return }
        updateLeadAsks(lead) { f in
            for i in f.asks.indices where f.asks[i].tasks?.contains(task) == true { f.asks[i].failedTasks = (f.asks[i].failedTasks ?? []) + [task] }
        }
        holdCompanionTask(task, false)
    }

    /// The one task that speaks for a closed ask. Newest first, and one that no
    /// other open ask also waits on before one that is shared. A Done ask speaks
    /// through a task without a failure in it, if it has one: a retry that worked
    /// is not "failed". A task whose run was stopped or cut off can say nothing.
    private func leadPhoneTask(of ask: LeadAsk, in file: LeadAskFile) -> UUID? {
        if let told = ask.phoneTask { return told }
        let tasks = (ask.tasks ?? []).filter { ask.failedTasks?.contains($0) != true }
        // The phone already heard "failed": only Done is news.
        let toldFailed = ask.failedTasks?.isEmpty == false
        guard ask.closed?.how == .done || !toldFailed else { return nil }
        let phases = Dictionary(uniqueKeysWithValues: tasks.map { ($0, companionTaskPhase($0)) })
        func free(_ task: UUID) -> Bool { !file.asks.contains { $0.closed == nil && $0.tasks?.contains(task) == true } }
        func newest(_ fits: (UUID) -> Bool) -> UUID? { tasks.last { free($0) && fits($0) } ?? tasks.last(where: fits) }
        if ask.closed?.how == .done {
            if let clean = newest({ phases[$0]?.mute == false && phases[$0]?.failed == false }) { return clean }
            if toldFailed { return nil }
        }
        return newest { phases[$0]?.mute == false } ?? tasks.last
    }

    /// Held while an ask it served is open, and then while those asks' work or
    /// its own runs settle. Then each ask releases one task and no other, so the
    /// phone says "finished" once however many messages the ask took.
    private func syncLeadTasks(_ touched: Set<UUID>, lead: AgentID, in file: inout LeadAskFile) {
        guard !touched.isEmpty else { return }
        // Which task speaks can change for the others of the same ask.
        let asks = file.asks.filter { $0.tasks?.contains(where: touched.contains) == true }
        var speakers: [UUID: UUID] = [:]
        for ask in file.asks where ask.closed != nil && ask.tasks?.isEmpty == false && asks.contains(where: { !Set($0.tasks ?? []).isDisjoint(with: ask.tasks ?? []) }) {
            speakers[ask.id] = leadPhoneTask(of: ask, in: file)
        }
        for task in touched.union(asks.flatMap { $0.tasks ?? [] }) {
            let serving = file.asks.indices.filter { file.asks[$0].tasks?.contains(task) == true }
            if serving.contains(where: { file.asks[$0].phoneTask == task || file.asks[$0].failedTasks?.contains(task) == true }) { continue }
            var speaksFor: [Int] = []
            // A dropped ask never alerts.
            if serving.allSatisfy({ file.asks[$0].closed != nil }) {
                speaksFor = serving.filter { file.asks[$0].closed?.how != .dropped && speakers[file.asks[$0].id] == task }
            }
            let settling = !speaksFor.isEmpty
                && (companionTaskPhase(task).active || leadAsksHaveLiveWork(serving.map { file.asks[$0] }, lead: lead))
            settlingLeadTasks[lead, default: []].remove(task)
            if settling { settlingLeadTasks[lead, default: []].insert(task) }
            if settlingLeadTasks[lead]?.isEmpty == true { settlingLeadTasks[lead] = nil }
            let held = speaksFor.isEmpty || settling
            holdCompanionTask(task, held, settlingFor: settling ? lead : nil)
            if !held { for i in speaksFor { file.asks[i].phoneTask = task } }
        }
    }

    /// A job of these asks still runs or needs Dylan: the strip's test. A queue
    /// still being read may hold work.
    private func leadAsksHaveLiveWork(_ asks: [LeadAsk], lead: AgentID) -> Bool {
        guard let record = records[lead] else { return false }
        let now = Date()
        return asks.contains { ask in
            let newest = ask.assignments.map(\.startedAt).max()
            return ask.assignments.contains { a in
                guard let job = leadAskJob(a, lead: record, newest: newest, worked: ask.workedAt, now: now) else { return false }
                return job.phase == .working || job.phase == .needsYou || isQueueHydrating(job.helper)
            }
        }
    }

    /// A helper's or the lead's state changed, or a relaunch read them back: a
    /// closed ask's task whose last job has settled is released now. It only
    /// releases, so later work cannot make the phone say "finished" again.
    /// Coalesced; runs with no tile open; reads nothing for any other lead.
    func noteLeadTaskWork(_ id: AgentID) {
        let lead = records[id]?.parentAgentID ?? id
        guard settlingLeadTasks[lead] != nil else { return }
        let wasIdle = leadTaskSyncPending.isEmpty
        leadTaskSyncPending.insert(lead)
        guard wasIdle else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.leadPlanActivityCadence))
            guard let self else { return }
            let leads = self.leadTaskSyncPending
            self.leadTaskSyncPending = []
            for lead in leads { self.updateLeadAsks(lead, recheck: self.settlingLeadTasks[lead] ?? []) { _ in } }
        }
    }

    // MARK: Assignments

    /// Where a delegation made now belongs: its `retryOf`'s ask, else the ask
    /// of the turn it runs in, else the lead's only open ask, else nil.
    func leadAskForDelegation(lead: AgentID, retryOf: AgentID?) -> UUID? {
        guard isAskLead(lead) else { return nil }
        let file = leadAskFile(for: lead)
        if let retryOf {
            // A retry of unfiled work is the same unfiled work.
            if let (_, ask) = file.latestJob(of: retryOf.rawValue) { return ask }
        }
        if let current = currentLeadAsk(lead) { return current }
        let open = file.asks.filter { $0.closed == nil }
        return open.count == 1 ? open[0].id : nil
    }

    /// An `askId` the lead passed (S5): one of its open asks, or a refusal
    /// that lists them. A merged ask files into the one it joined.
    func leadAskNamed(_ raw: String, lead: AgentID) -> Result<UUID, WorkspaceAPIError> {
        let file = leadAskFile(for: lead)
        let open = openLeadAskSummary(for: lead).compactMap { o in (o["askId"] as? String).map { "\($0) (\((o["understood"] ?? o["words"]) as? String ?? ""))" } }
        let listed = open.isEmpty ? "You have no open asks." : "Your open asks: " + open.joined(separator: "; ") + "."
        guard isAskLead(lead) else {
            return .failure(WorkspaceAPIError(code: .invalidRequest, message: "askId is for a Managed lead's asks, and this agent has none. Nothing was done."))
        }
        guard let id = UUID(uuidString: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let ask = file.asks.first(where: { $0.id == id }) else {
            return .failure(WorkspaceAPIError(code: .invalidRequest, message: "askId \(raw) is not one of your asks. \(listed) Nothing was done."))
        }
        let into = file.joined(id)
        if into != id, isOpenLeadAsk(into, of: lead) { return .success(into) }
        guard ask.closed == nil else {
            return .failure(WorkspaceAPIError(code: .invalidRequest, message: "That ask is closed. Restate it with array_status ask to reopen it, or pick an open one. \(listed) Nothing was done."))
        }
        return .success(id)
    }

    /// The open asks, for a delegation Array filed as unfiled.
    func unfiledNote(lead: AgentID) -> String? {
        guard isAskLead(lead) else { return nil }
        let open = openLeadAskSummary(for: lead).compactMap { o in (o["askId"] as? String).map { "\($0) (\((o["understood"] ?? o["words"]) as? String ?? ""))" } }
        guard !open.isEmpty else { return nil }
        return "Filed as unfiled: the user did not start this turn. Pass askId to file work on one of your open asks: " + open.joined(separator: "; ")
    }

    /// The helper's current job, still open: it has not reported since it
    /// began. Handing it other work now would blur whose report is whose.
    func leadHelperBusyJob(_ helper: AgentID, lead: AgentID) -> String? {
        // Its turn may be over while a build or a helper of its own still runs.
        guard isAskLead(lead), helperMayContinue(helper, now: Date()) || !queuedMessages(for: helper).isEmpty || isQueueHydrating(helper),
              let job = leadAskFile(for: lead).latestJob(of: helper.rawValue)?.job, job.superseded != true, job.endedAt == nil else { return nil }
        return records[helper]?.lastReport.map { $0.filedAt >= job.startedAt } == true ? nil : job.title
    }

    func recordLeadAssignment(lead: AgentID, helper: AgentID, title: String?, task: String, requestId: String, retryOf: AgentID?, askId: UUID?) {
        guard isAskLead(lead) else { return }
        // An untitled retry is the same job under the same name.
        let file = leadAskFile(for: lead)
        let retried = retryOf.flatMap { file.latestJob(of: $0.rawValue)?.job }
        let title = title ?? retried?.title ?? Self.askExcerpt(task, limit: 60)
        let made = LeadAssignment(id: UUID(), helperId: helper.rawValue, title: title, requestId: requestId,
                                  startedAt: Date(), retryOf: retryOf?.rawValue)
        let report = records[helper]?.lastReport?.filedAt
        let now = made.startedAt
        updateLeadAsks(lead) { file in
            func supersede(_ list: inout [LeadAssignment]) {
                // The one job the retry repeats, not what the helper did for other asks.
                for i in list.indices where list[i].id == retried?.id { list[i].superseded = true }
                // New work for a helper ends its earlier job, on any ask.
                for i in list.indices where list[i].helperId == helper.rawValue && list[i].superseded != true && list[i].endedAt == nil {
                    list[i].endedAt = now
                    list[i].reportedAt = report.flatMap { $0 >= list[i].startedAt ? $0 : nil }
                }
            }
            for i in file.asks.indices { supersede(&file.asks[i].assignments) }
            supersede(&file.unfiled)
            file.kept?.removeAll { $0 == helper.rawValue }
            // New work on an ask that was closed reopens it; on a merged one it
            // belongs to the ask it joined.
            let joined = askId.map(file.joined)
            if let i = file.asks.firstIndex(where: { $0.id == joined }) {
                file.asks[i].assignments.append(made)
                file.asks[i].closed = nil
            }
            else { file.unfiled.append(made) }
        }
    }

    // MARK: Intent (S2)

    /// `array_status ask`, validated before anything is recorded.
    struct LeadAskStatement: Equatable {
        var askId: UUID?
        var understood: String?
        var doing: [String] = []
        var doneWhen: String?
        var mergeInto: UUID?
        var close: LeadAskClose.How?
        var reason: String?
    }

    static let askLineMax = 140

    static func leadAskStatement(_ raw: Any?) -> Result<LeadAskStatement?, WorkspaceAPIError> {
        func refuse(_ m: String) -> Result<LeadAskStatement?, WorkspaceAPIError> {
            .failure(WorkspaceAPIError(code: .invalidRequest, message: "ask: " + m + " Nothing was recorded."))
        }
        guard let raw else { return .success(nil) }
        guard let o = raw as? [String: Any] else { return refuse("ask is an object {askId?, understood, doing, doneWhen, mergeInto?, close?, reason?}.") }
        func line(_ key: String) -> Result<String?, WorkspaceAPIError> {
            guard let v = o[key] else { return .success(nil) }
            guard let t = v as? String else { return .failure(WorkspaceAPIError(code: .invalidRequest, message: "ask: \(key) is text. Nothing was recorded.")) }
            let folded = AgentReport.oneLine(t)
            guard folded.count <= askLineMax else {
                return .failure(WorkspaceAPIError(code: .invalidRequest, message: "ask: \(key) must be one line of at most \(askLineMax) characters. Nothing was recorded."))
            }
            return .success(folded.isEmpty ? nil : folded)
        }
        func id(_ key: String) -> Result<UUID?, WorkspaceAPIError> {
            guard let v = o[key] else { return .success(nil) }
            guard let t = v as? String, let u = UUID(uuidString: t) else {
                return .failure(WorkspaceAPIError(code: .invalidRequest, message: "ask: \(key) must be an askId from an earlier array_status reply. Nothing was recorded."))
            }
            return .success(u)
        }
        var st = LeadAskStatement()
        do {
            st.askId = try id("askId").get()
            st.mergeInto = try id("mergeInto").get()
            st.understood = try line("understood").get()
            st.doneWhen = try line("doneWhen").get()
            st.reason = try line("reason").get()
        } catch let e as WorkspaceAPIError { return .failure(e) } catch { return refuse("unreadable.") }
        if let v = o["close"] {
            guard let t = v as? String, let how = LeadAskClose.How(rawValue: t), how != .merged, how != .ended else {
                return refuse("close is done, notMet or dropped.")
            }
            st.close = how
        }
        if let v = o["doing"] {
            guard let list = v as? [String] else { return refuse("doing is a list of 1–4 short lines.") }
            st.doing = list.map(AgentReport.oneLine).filter { !$0.isEmpty }
            guard (1...4).contains(st.doing.count), st.doing.allSatisfy({ $0.count <= askLineMax }) else {
                return refuse("doing is a list of 1–4 lines of at most \(askLineMax) characters.")
            }
        }
        let states = st.understood != nil || !st.doing.isEmpty || st.doneWhen != nil
        if st.mergeInto != nil, st.close != nil { return refuse("merge or close, not both.") }
        if st.close == .notMet, st.reason == nil { return refuse("notMet needs a reason.") }
        if st.mergeInto == nil, st.close == nil, !(st.understood != nil && !st.doing.isEmpty && st.doneWhen != nil) {
            return refuse(states ? "state understood, doing and doneWhen together." : "say what you understood (understood, doing, doneWhen), or mergeInto an open ask, or close it.")
        }
        return .success(st)
    }

    /// Applies a statement. Without `askId` it is about the message this turn
    /// answers; stated already this turn, it SPLITS: a new ask from the same
    /// message, unless Dylan corrected that ask, when it restates it. Later delegations in the turn go to the ask stated last.
    func stateLeadAsk(_ st: LeadAskStatement, for lead: AgentID, now: Date = Date()) -> Result<UUID, WorkspaceAPIError> {
        func refuse(_ m: String) -> Result<UUID, WorkspaceAPIError> {
            .failure(WorkspaceAPIError(code: .invalidRequest, message: "ask: " + m + " Nothing was recorded."))
        }
        guard isAskLead(lead) else { return refuse("only a Managed lead keeps asks.") }
        let file = leadAskFile(for: lead)
        func open(_ id: UUID) -> LeadAsk? { file.asks.first { $0.id == id && $0.closed == nil } }
        var target: UUID
        var split = false
        if let askId = st.askId {
            guard file.asks.contains(where: { $0.id == askId && $0.closed?.how != .merged }) else { return refuse("no ask \(askId.uuidString) of yours.") }
            target = askId
        } else {
            guard let turn = currentLeadAsk(lead), let ask = open(turn) else {
                return refuse("no message from the user is being handled; pass askId (one of: \(file.asks.filter { $0.closed == nil }.map(\.id.uuidString).joined(separator: ", "))).")
            }
            target = ask.id
            // After Dylan's correction the statement answers it; it splits nothing.
            split = ask.intent != nil && ask.correction == nil && st.mergeInto == nil && st.close == nil
        }
        if let into = st.mergeInto {
            guard into != target, open(into) != nil else { return refuse("mergeInto must name another open ask of yours.") }
        }
        let intent = st.understood.map { LeadAskIntent(understood: $0, doing: st.doing, doneWhen: st.doneWhen ?? "", statedAt: now) }
        if split, let words = file.asks.first(where: { $0.id == target })?.words {
            // One message, two asks: the phone hears of it once both have closed.
            let fresh = LeadAsk(id: UUID(), openedAt: now, words: words, intent: intent, anchors: [target], tasks: companionTask(of: lead).map { [$0] })
            updateLeadAsks(lead) { f in
                f.asks.append(fresh)
                f.turnAsk = fresh.id
            }
            leadWorksOn[lead, default: []].insert(fresh.id)
            return .success(fresh.id)
        }
        updateLeadAsks(lead) { f in
            guard let i = f.asks.firstIndex(where: { $0.id == target }) else { return }
            if let intent { f.asks[i].intent = intent; f.asks[i].correction = nil; f.asks[i].closed = nil }
            if let into = st.mergeInto, let j = f.asks.firstIndex(where: { $0.id == into }) {
                f.asks[j].assignments += f.asks[i].assignments
                f.asks[j].anchors = (f.asks[j].anchors ?? []) + [target] + (f.asks[i].anchors ?? [])
                f.asks[i].assignments = []
                // Its question and its phone tasks go along.
                f.asks[j].decision = f.asks[j].decision ?? f.asks[i].decision
                for task in f.asks[i].tasks ?? [] { f.asks[j].serve(task) }
                f.asks[j].failedTasks = (f.asks[j].failedTasks ?? []) + (f.asks[i].failedTasks ?? [])
                f.asks[j].phoneTask = f.asks[j].phoneTask ?? f.asks[i].phoneTask
                f.asks[i].tasks = nil
                f.asks[i].closed = LeadAskClose(how: .merged, into: into, at: now, by: "lead")
                if f.turnAsk == target { f.turnAsk = into }
            } else if let how = st.close {
                f.asks[i].closed = LeadAskClose(how: how, reason: st.reason, at: now, by: "lead")
            }
        }
        if let into = st.mergeInto { leadWorksOn[lead, default: []].insert(into) }
        return .success(st.mergeInto ?? target)
    }

    /// Correct, in the popover: the next message Dylan sends this lead that
    /// starts with `prefix` corrects that ask instead of opening one.
    func armLeadAskCorrection(_ ask: UUID, prefix: String, for lead: AgentID) {
        guard isAskLead(lead) else { return }
        leadAskCorrections[lead] = (ask, prefix)
    }

    static func correctionPrefix(for title: String) -> String { "About \u{201C}\(askExcerpt(title, limit: 40))\u{201D}:" }

    /// The ask a send corrects, or nil when it corrects none.
    func leadAskCorrected(by intent: AgentComposerIntent, for lead: AgentID) -> UUID? {
        guard let (ask, prefix) = leadAskCorrections[lead], let words = Self.askWords(of: intent) else { return nil }
        guard words.hasPrefix(prefix), leadAskFile(for: lead).asks.contains(where: { $0.id == ask && $0.closed == nil }),
              !queuedMessages(for: lead).contains(where: { $0.id == ask }) else { return nil }
        return ask
    }

    /// The message was accepted: it is the ask's correction now.
    func recordLeadAskCorrection(_ intent: AgentComposerIntent, ask: UUID, for lead: AgentID) {
        guard let prefix = leadAskCorrections.removeValue(forKey: lead)?.1, let words = Self.askWords(of: intent) else { return }
        let said = words.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        updateLeadAsks(lead) { f in
            guard let i = f.asks.firstIndex(where: { $0.id == ask }) else { return }
            if isWaitingToStart(ask, for: lead) { f.asks[i].followUp = LeadAskFollowUp(f.asks[i]) }
            f.asks[i].correction = LeadAskCorrection(words: said.isEmpty ? words : said, at: Date())
        }
    }

    /// The message with this id was accepted and no turn has taken it: queued,
    /// or held for a CLI that is still starting.
    private func isWaitingToStart(_ item: UUID, for lead: AgentID) -> Bool {
        queuedMessages(for: lead).contains { $0.id == item } || isHeldForReadiness(ask: item, for: lead)
    }

    /// The reply's list: every open ask, so the lead can name one.
    func openLeadAskSummary(for lead: AgentID) -> [[String: Any]] {
        leadAskFile(for: lead).asks.filter { $0.closed == nil }.map { a in
            var o: [String: Any] = ["askId": a.id.uuidString, "words": Self.askExcerpt(a.words, limit: 80)]
            if let i = a.intent { o["understood"] = i.understood }
            if let c = a.correction { o["correction"] = c.words }
            if let d = a.decision { o["needsYou"] = d.question }
            return o
        }
    }

    // MARK: Questions (S4)

    func isOpenLeadAsk(_ ask: UUID, of lead: AgentID) -> Bool {
        isAskLead(lead) && leadAskFile(for: lead).asks.contains { $0.id == ask && $0.closed == nil }
    }

    func hasLeadDecisions(_ lead: AgentID) -> Bool { leadAskFile(for: lead).asks.contains { $0.closed == nil && $0.decision != nil } }

    /// `array_status needsYou` is about one ask: the one named, the one this turn
    /// answers or works on, or the only one open. It stays there whatever the
    /// lead says about other asks. A status on the ask itself without a question
    /// settles it. A question no ask fits stays with the lead.
    func noteLeadDecision(_ status: AgentDeclaredStatus, askId: UUID?, for lead: AgentID) {
        guard isAskLead(lead) else { return }
        let named = askId ?? currentLeadAsk(lead)
        let works = leadWorksOn[lead] ?? []
        updateLeadAsks(lead) { f in
            let open = f.asks.filter { $0.closed == nil }.map(\.id)
            let target = named ?? (works.count == 1 ? works.first : nil) ?? (open.count == 1 ? open[0] : nil)
            if let question = status.needsYou {
                f.filedQuestion = nil
                guard let i = f.asks.firstIndex(where: { $0.id == target && $0.closed == nil }) else { return }
                f.asks[i].decision = LeadAskDecision(question: question, options: status.options ?? [], at: status.declaredAt)
                f.filedQuestion = question
            } else if let i = f.asks.firstIndex(where: { $0.id == named }) {
                f.asks[i].decision = nil
                f.asks[i].followUp?.decision = nil
            }
        }
    }

    /// A question the lead asked about no ask in particular.
    func leadLevelQuestion(_ lead: AgentRecord) -> String? {
        lead.declaredStatus?.needsYou.flatMap { $0 == leadAskFile(for: lead.id).filedQuestion ? nil : $0 }
    }

    /// An answer chip on an ask: the next message, if it is that answer (with
    /// or without more after it), answers that ask instead of opening one.
    func armLeadAskAnswer(_ ask: UUID, answer: String, for lead: AgentID) {
        guard isAskLead(lead) else { return }
        leadAskAnswers[lead] = (ask, answer)
    }

    func leadAskAnswered(by intent: AgentComposerIntent, for lead: AgentID) -> UUID? {
        guard let (ask, answer) = leadAskAnswers[lead], let words = Self.askWords(of: intent) else { return nil }
        // "No, keep it" answers "No". "Now look at pan" does not, and any other
        // message means the chip's answer was not the one he sent.
        let after = words.dropFirst(answer.count).first
        guard words.hasPrefix(answer), after.map({ !$0.isLetter && !$0.isNumber }) ?? true else {
            leadAskAnswers[lead] = nil
            return nil
        }
        guard leadAskFile(for: lead).asks.contains(where: { $0.id == ask && $0.closed == nil && $0.decision != nil }),
              !queuedMessages(for: lead).contains(where: { $0.id == ask }) else { return nil }
        return ask
    }

    func recordLeadAskAnswer(_ ask: UUID, for lead: AgentID) {
        leadAskAnswers[lead] = nil
        updateLeadAsks(lead) { f in
            guard let i = f.asks.firstIndex(where: { $0.id == ask }) else { return }
            if isWaitingToStart(ask, for: lead) { f.asks[i].followUp = LeadAskFollowUp(f.asks[i]) }
            f.asks[i].decision = nil
            // The lead has not acted on the answer yet.
            f.asks[i].answeredAt = nil
        }
    }

    // MARK: Waits (S4)

    private func processWait(_ id: AgentID) -> String {
        let first = processTracker?.jobs(for: id).min { $0.startedAt < $1.startedAt }
        return "waiting on " + (first.map { Self.askExcerpt($0.label, limit: 24) } ?? "a background command")
    }

    private func usageWait(_ pause: AgentUsagePause, now: Date) -> String {
        let who = "\(pause.harness.rawValue) out of usage"
        guard pause.resumesAutomatically else { return who + ", waiting for you to resume it" }
        guard let at = pause.resetsAt, at > now else { return who }
        return who + " until " + Self.clockTime(at, now: now)
    }

    private static func clockTime(_ at: Date, now: Date) -> String {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate(Calendar.current.isDate(at, inSameDayAs: now) ? "jmm" : "MMMdjmm")
        return f.string(from: at)
    }

    // MARK: Deriving

    private func leadAskJob(_ a: LeadAssignment, lead: AgentRecord, newest: Date?, worked: Date?, now: Date) -> LeadAskLine.Job? {
        guard let helper = records[AgentID(rawValue: a.helperId)], a.superseded != true else { return nil }
        if let moved = Self.movedOnJob(a, helper: helper) { return moved }
        var job = leadAskJob(helper, title: a.title, since: a.startedAt, lead: lead, newest: newest, worked: worked, now: now)
        // In History, and still a click away from its ask.
        if helper.archivedAt != nil, job.phase != .working {
            let reported = jobReport(of: helper, since: a.startedAt) != nil
            job.now = reported ? nil : (job.phase == .ended ? job.now : nil) ?? "no report"
            job.phase = reported ? .done : .ended
        }
        return job
    }

    /// The report that finished a job. Work sent after it that failed, was stopped
    /// or was cut off is not what it reported.
    private func jobReport(of helper: AgentRecord, since: Date) -> Date? {
        unfinishedTurn(of: helper) == nil ? helper.lastReport.flatMap { $0.filedAt >= since ? $0.filedAt : nil } : nil
    }

    /// A job its helper left for other work: over, whatever the helper does now.
    private static func movedOnJob(_ a: LeadAssignment, helper: AgentRecord) -> LeadAskLine.Job? {
        guard let ended = a.endedAt else { return nil }
        let model = helper.harness.flatMap { AgentModelCatalog.shared.displayName(for: helper.model, harness: $0) } ?? helper.model
        return .init(helper: helper.id, title: a.title, model: model, phase: a.reportedAt == nil ? .ended : .done,
                     now: a.reportedAt == nil ? "moved to other work, no report" : nil, endedAt: a.reportedAt ?? ended, startedAt: a.startedAt)
    }

    /// `newest`: when the ask last got a job. A failure is the lead's to handle
    /// first. It is Dylan's once the lead has completed a turn and started
    /// nothing since, for a day.
    /// `worked`: when the lead last completed a turn about its ask.
    private func leadAskJob(_ helper: AgentRecord, title: String, since: Date, lead: AgentRecord, newest: Date?, worked: Date?, now: Date) -> LeadAskLine.Job {
        let state = liveLeadPlanState(of: helper)
        let reported = jobReport(of: helper, since: since)
        let phase: PlanGlance.Phase
        var why: String?, endedAt: Date?
        let turnFailed = [.failed, .runtimeError].contains(helper.latestTerminalEvent?.outcome)
        let usage = usagePauses[helper.id].map { usageWait($0, now: now) }
        switch state {
        case .needsYou: phase = .needsYou
        case .running:
            phase = .working
            // Array resumes it by itself, so it counts as working, as in the sidebar.
            why = usage
        case .waiting, .failed, .done:
            // A report ends the job. A later turn that completes without one (an
            // acknowledgement) does not reopen it; one that failed or was cut off does.
            if let reported { phase = .done; endedAt = reported }
            else if let ended = endedWithoutReport(helper, since: since, lead: lead, worked: worked, now: now) {
                let unhandled = turnFailed && now.timeIntervalSince(ended) < Self.leadAskRecentWindow && (newest ?? .distantFuture) <= ended
                phase = unhandled ? .failed : .ended; endedAt = ended
                why = switch helper.latestTerminalEvent?.outcome {
                case _ where unhandled: "failed, nothing replaced it"
                case .failed, .runtimeError: "failed, no report"
                case .interrupted, .cancelled: "stopped, no report"
                default: "no report"
                }
            } else {
                phase = .idle
                why = usage ?? (idleWaitingFact(for: helper.id, now: now) != nil ? processWait(helper.id)
                    : turnFailed ? "failed, with the lead" : "no report yet")
            }
        }
        let status = helper.declaredStatus.flatMap { $0.declaredAt >= since ? $0 : nil }
        let model = helper.harness.flatMap { AgentModelCatalog.shared.displayName(for: helper.model, harness: $0) } ?? helper.model
        let said = phase == .needsYou ? status?.needsYou : why ?? (phase == .working ? status?.now : nil)
        return .init(helper: helper.id, title: title, model: model, phase: phase, now: said, endedAt: endedAt, startedAt: since,
                     nowAt: said != nil && said == status.flatMap({ phase == .needsYou ? $0.needsYou : $0.now }) ? status?.declaredAt : nil,
                     report: reported == nil ? nil : helper.lastReport?.report.summary)
    }

    /// When a job with no report ended, once nothing will continue it and the
    /// lead has completed a turn since (its chance to retry), or a day has passed.
    /// For a turn that was cut off or stopped, only a turn about its ask counts.
    /// Nil while it is still open. The job is over, not done.
    private func endedWithoutReport(_ helper: AgentRecord, since: Date, lead: AgentRecord, worked: Date?, now: Date) -> Date? {
        // A turn cut off by a quit has a start and no end.
        let ended = [helper.runCompletedAt, helper.failedAt, helper.latestTurnAt].compactMap { $0 }.max().flatMap { $0 >= since ? $0 : nil }
        let failed = [.failed, .runtimeError].contains(helper.latestTerminalEvent?.outcome)
        let chance = !failed && unfinishedTurn(of: helper) != nil ? worked : leadCompletedAt(lead)
        let leadSince = helper.supersededBy != nil || ended.flatMap { e in chance.map { $0 > e } } ?? false
        guard leadSince || now.timeIntervalSince(ended ?? since) > Self.leadAskRecentWindow,
              !helperMayContinue(helper.id, now: now) else { return nil }
        return ended ?? since
    }

    private static func leadAskLine(id: String, title: String, jobs: [LeadAskLine.Job], leadLine: String?, unfiled: Bool = false) -> LeadAskLine {
        let ranked = PlanGlance.pressing(jobs, phase: \.phase)
        func line(_ phase: LeadAskLine.Phase, _ text: String?) -> LeadAskLine {
            .init(id: id, title: title, phase: phase, line: text, jobs: ranked, unfiled: unfiled)
        }
        if let j = ranked.first, PlanGlance.isAttention(j.phase) { return line(.needsYou, j.text) }
        if let j = jobs.last(where: { $0.phase == .working }) { return line(.working, j.text) }
        if let leadLine { return line(.working, leadLine) }
        if let j = jobs.last(where: { $0.phase == .idle }) { return line(.waiting, j.text) }
        return line(.quiet, nil)
    }

    /// This lead's asks, most pressing first, then newest. Never a count.
    func leadAskLines(for id: AgentID, now: Date = Date()) -> [LeadAskLine] {
        guard let lead = records[id], isAskLead(id) else { return [] }
        let file = leadAskFile(for: id)
        let current = isRunning(id) ? currentLeadAsk(id) : nil
        var lines = file.asks.reversed().compactMap { ask -> LeadAskLine? in
            // A closed ask leaves a day after its close (below), unless its work still runs.
            if ask.closed?.how == .merged { return nil }
            let newest = ask.assignments.map(\.startedAt).max()
            let jobs = ask.assignments.compactMap { leadAskJob($0, lead: lead, newest: newest, worked: ask.workedAt, now: now) }
            var line = Self.leadAskLine(id: ask.id.uuidString, title: Self.askExcerpt(ask.intent?.understood ?? ask.words, limit: 60),
                                        jobs: jobs, leadLine: leadLine(for: ask, lead: lead, current: current, now: now))
            line.intent = ask.intent
            line.correction = ask.correction?.words
            line.words = ask.words
            line.openedAt = ask.openedAt
            line.closedAt = ask.closed?.at
            if ask.closed == nil, let asked = ask.decision {
                line.decision = asked
                line.phase = .needsYou
                line.line = asked.question
            }
            if let closed = ask.closed {
                // Closed by the lead: it leaves the strip once none of its work
                // is running or waiting on Dylan. A close never hides either.
                if !jobs.contains(where: { $0.phase == .working || $0.phase == .needsYou }) {
                    line.phase = .quiet
                    line.line = nil
                }
                line.closedWord = switch closed.how {
                case .done: "Done"
                case .notMet: "Not met"
                case .dropped: "Dropped"
                case .ended: "Ended"
                case .merged: nil
                }
                line.closedReason = closed.reason
                line.freshlyClosed = leadAskFreshlyClosed(ask, lead: id, now: now)
            }
            let since = ask.closed?.at ?? jobs.compactMap(\.endedAt).max().map { max($0, ask.openedAt) } ?? ask.openedAt
            return line.phase == .quiet && now.timeIntervalSince(since) > Self.leadAskRecentWindow ? nil : line
        }
        // Live helpers on no ask: unfiled work, and helpers from before asks.
        // A helper whose current job is unfiled is loose, though it once worked on an ask.
        let filed = Set(file.asks.flatMap(\.assignments).filter { $0.endedAt == nil && $0.superseded != true }.map(\.helperId))
        let loose = records.values
            .filter { $0.parentAgentID == id && $0.archivedAt == nil && !filed.contains($0.id.rawValue) }
            .sorted { ($0.createdAt, $0.id.rawValue.uuidString) < ($1.createdAt, $1.id.rawValue.uuidString) }
            .map { helper -> LeadAskLine.Job in
                let a = file.unfiled.last { $0.helperId == helper.id.rawValue }
                let state = liveLeadPlanState(of: helper)
                // One from before asks has no job to date from: a report made
                // before a turn that was cut off is not that turn's.
                let cut = state == .needsYou ? nil : unfinishedTurn(of: helper)
                var job = leadAskJob(helper, title: a?.title ?? helper.humanDisplayName, since: a?.startedAt ?? cut ?? helper.createdAt, lead: lead,
                                     newest: a == nil ? nil : file.unfiled.map(\.startedAt).max(), worked: nil, now: now)
                // It also keeps the plan's rule for a failure, as the plan popover shows it.
                if a == nil, state == .failed, leadPlanBucket(of: helper, state: state, lead: lead, now: now) == .needsYou {
                    job.phase = .failed
                    job.now = nil
                }
                return job
            }
            // An idle helper is no status, unless its turn was cut off: that work waits to be continued.
            .filter { job in
                job.phase == .working || PlanGlance.isAttention(job.phase)
                    || (job.phase == .idle && records[job.helper].flatMap(unfinishedTurn) != nil)
            }
        if !loose.isEmpty { lines.append(Self.leadAskLine(id: "unfiled", title: "Unfiled", jobs: loose, leadLine: nil, unfiled: true)) }
        lines = lines.enumerated().sorted { ($0.element.phase.rawValue, $0.offset) < ($1.element.phase.rawValue, $1.offset) }.map(\.element)
        // Settled asks fill what room the open ones leave.
        let open = lines.filter { $0.phase != .quiet }
        return open + lines.filter { $0.phase == .quiet }.prefix(max(0, Self.leadAskPopoverLimit - open.count))
    }
}

// MARK: - Done and archive (S3)

extension AgentSupervisor {
    /// A closed ask stays on the strip this long, unless seen first.
    static let leadAskDoneShownFor: TimeInterval = 120
    /// A finished helper whose Done nobody saw leaves the sidebar after this.
    static let finishedHelperArchiveAfter: TimeInterval = 3600

    /// When Dylan last looked at this lead: its tile, or its asks.
    private func leadAsksSeenAt(_ lead: AgentID) -> Date? {
        [records[lead]?.lastVisitedAt, leadAskSeenAt[lead]].compactMap { $0 }.max()
    }

    /// The popover was opened: every line in it has been seen.
    func noteLeadAsksSeen(_ lead: AgentID, now: Date = Date()) {
        guard isAskLead(lead) else { return }
        leadAskSeenAt[lead] = now
        noteLeadPlanActivity(lead)
    }

    func leadAskFreshlyClosed(_ ask: LeadAsk, lead: AgentID, now: Date) -> Bool {
        guard let closed = ask.closed, closed.how != .merged, now.timeIntervalSince(closed.at) < Self.leadAskDoneShownFor else { return false }
        return leadAsksSeenAt(lead).map { $0 < closed.at } ?? true
    }

    /// Section 3's rule: every job is over, nothing of theirs or the lead's is
    /// alive, and the lead has since completed a turn without adding work or asking
    /// Dylan. With no jobs, the lead's turn on the ask itself must have ended;
    /// a message still queued has had none. Done only when every job reported:
    /// one that never did makes it Ended, which claims nothing.
    private func leadAskRuleClose(_ ask: LeadAsk, lead: AgentRecord, now: Date) -> LeadAskClose.How? {
        guard ask.closed == nil, !isRunning(lead.id), !leadHasOwnBackgroundWork(lead.id, now: now),
              ask.decision == nil, leadLevelQuestion(lead) == nil, !isQueueHydrating(lead.id),
              !queuedMessages(for: lead.id).contains(where: { $0.id == ask.id }),
              // A helper's result the lead has not read yet may say it failed.
              pendingWakeup(for: ask, lead: lead.id) == nil, !helperResultsWaiting(lead.id) else { return nil }
        let ended = leadCompletedAt(lead) ?? .distantPast
        let jobs = ask.assignments.filter { $0.superseded != true }
        if jobs.isEmpty {
            if ask.answeredAt != nil { return .done }
            // Its turn was stopped or failed, and Dylan moved on.
            let last = leadAskFile(for: lead.id).turnAsk == ask.id ? max(ask.openedAt, lead.latestTurnAt ?? .distantPast) : ask.openedAt
            return now.timeIntervalSince(last) > Self.leadAskRecentWindow && !helperMayContinue(lead.id, now: now) ? .ended : nil
        }
        var how = LeadAskClose.How.done
        let newest = ask.assignments.map(\.startedAt).max()
        for a in jobs {
            // A helper deleted since has nothing left to wait for, or to show.
            guard let helper = records[AgentID(rawValue: a.helperId)] else { how = .ended; continue }
            // Its helper moved on: what it does now is another job's.
            if let moved = Self.movedOnJob(a, helper: helper) {
                guard let over = moved.endedAt, ended > over else { return nil }
                if moved.phase == .ended { how = .ended }
                continue
            }
            let job = leadAskJob(helper, title: a.title, since: a.startedAt, lead: lead, newest: newest, worked: ask.workedAt, now: now)
            switch job.phase {
            case .done:
                guard let reported = job.endedAt, ended > reported, !helperMayContinue(helper.id, now: now) else { return nil }
            case .ended: how = .ended
            default: return nil
            }
        }
        return how
    }

    /// With the helper watchdog, and for one lead when its turn ends. Closes the
    /// asks the rule finishes, then puts finished helpers in History.
    func sweepLeadAsks(of only: AgentID? = nil, now: Date = Date()) {
        let swept = only.map { [records[$0]].compactMap { $0 } } ?? Array(records.values)
        for lead in swept where isAskLead(lead.id) && lead.archivedAt == nil {
            let over = leadAskFile(for: lead.id).asks.reduce(into: [UUID: LeadAskClose.How]()) { $0[$1.id] = leadAskRuleClose($1, lead: lead, now: now) }
            if !over.isEmpty {
                updateLeadAsks(lead.id) { f in
                    for i in f.asks.indices { if let how = over[f.asks[i].id] { f.asks[i].closed = LeadAskClose(how: how, at: now, by: "rule") } }
                }
            }
            let file = leadAskFile(for: lead.id)
            let shown = file.asks.compactMap { $0.closed?.at }.filter { now.timeIntervalSince($0) < Self.leadAskDoneShownFor + 60 }
            if let last = shown.max() {
                // He is looking at the tile that says Done, and has had time to read it.
                if now.timeIntervalSince(last) >= 10, activeViewFacts(for: lead.id).isActivelyViewed { leadAskSeenAt[lead.id] = now }
                noteLeadPlanActivity(lead.id)
            }
            archiveFinishedHelpers(of: lead, file: file, now: now)
        }
    }

    /// A helper leaves once every ask it worked on is closed and that Done was
    /// seen, or an hour on. While an ask is open its helpers stay: the lead may
    /// send work back to them. History keeps the transcript, session and
    /// checkout (`close`, never the destructive `archive`).
    private func archiveFinishedHelpers(of lead: AgentRecord, file: LeadAskFile, now: Date) {
        let leadCompleted = leadCompletedAt(lead) ?? .distantPast
        var endedAt: [UUID: Date] = [:]
        var open: Set<UUID> = []
        for ask in file.asks {
            for a in ask.assignments {
                if let closed = ask.closed { endedAt[a.helperId] = max(endedAt[a.helperId] ?? .distantPast, closed.at) }
                else { open.insert(a.helperId) }
            }
        }
        let newest = file.unfiled.map(\.startedAt).max()
        for a in file.unfiled {
            // No ask to close: the job is over, and the lead has ended a turn since.
            guard a.superseded != true, let helper = records[AgentID(rawValue: a.helperId)] else { continue }
            let job = Self.movedOnJob(a, helper: helper) ?? leadAskJob(helper, title: a.title, since: a.startedAt, lead: lead, newest: newest, worked: nil, now: now)
            if [.done, .ended].contains(job.phase), let over = job.endedAt, job.phase == .ended || leadCompleted > over {
                endedAt[a.helperId] = max(endedAt[a.helperId] ?? .distantPast, over, leadCompleted)
            } else { open.insert(a.helperId) }
        }
        let seen = leadAsksSeenAt(lead.id)
        var moved = false
        for (raw, ended) in endedAt where !open.contains(raw) {
            let id = AgentID(rawValue: raw)
            guard let helper = records[id], helper.archivedAt == nil else { continue }
            // Dylan brought it back from History: it stays until it gets a new job.
            if file.kept?.contains(raw) == true { continue }
            let since = max(ended, helper.latestTurnAt ?? .distantPast)
            let looked = [seen, helper.lastVisitedAt].compactMap { $0 }.max().map { $0 >= since } ?? false
            guard looked || now.timeIntervalSince(since) >= Self.finishedHelperArchiveAfter else { continue }
            if archiveLeadHelper(id, now: now) { moved = true }
        }
        if moved { noteLeadPlanActivity(lead.id); onLeadHelpersMoved?() }
    }

    /// Dylan reopened a helper from History.
    func keepLeadHelper(_ id: AgentID) {
        guard let lead = records[id]?.parentAgentID, isAskLead(lead) else { return }
        updateLeadAsks(lead) { f in if f.kept?.contains(id.rawValue) != true { f.kept = (f.kept ?? []) + [id.rawValue] } }
    }

    /// The one way a lead's helper goes to History without Dylan picking it:
    /// the sweep and the Archive button both come here.
    private func archiveLeadHelper(_ id: AgentID, now: Date) -> Bool {
        isSettledHelper(id, now: now) && close(agentID: id, now: now)
    }

    /// Nothing of it is alive, unfinished or waiting on Dylan: no turn, question,
    /// queued message, scheduled wakeup or process of its own (or of a subagent
    /// its CLI runs), and its last turn completed or reported. One with a tile on
    /// the canvas stays with it. A helper a retry replaced has no work left.
    private func isSettledHelper(_ id: AgentID, now: Date, nested: Set<AgentID>? = nil) -> Bool {
        guard let helper = records[id], helper.tileId == nil, ![.running, .needsYou].contains(liveLeadPlanState(of: helper)) else { return false }
        return (helper.supersededBy != nil || unfinishedTurn(of: helper) == nil)
            && !isQueueHydrating(id) && !helperMayContinue(id, now: now) && !blocksSettlement(id, now: now)
            && !(nested ?? helpersWithOpenNestedWork()).contains(id)
    }

    /// Helpers with a helper anywhere below them that needs Dylan or is
    /// unfinished. History would take that one's row along. One pass over the
    /// records, whatever the number of helpers asked about.
    private func helpersWithOpenNestedWork() -> Set<AgentID> {
        var found: Set<AgentID> = []
        for record in records.values {
            guard let parent = record.parentAgentID, records[parent]?.parentAgentID != nil, record.archivedAt == nil, record.supersededBy == nil,
                  liveLeadPlanState(of: record) == .needsYou || (record.capabilities.locallyManaged && unfinishedTurn(of: record) != nil) else { continue }
            var above: AgentID? = parent
            while let id = above, found.insert(id).inserted { above = records[id]?.parentAgentID }
        }
        return found
    }

    /// When a helper's latest turn or prompt began, if it never completed (a quit
    /// or a stop cut it off, or it failed) and no report came in since.
    private func unfinishedTurn(of helper: AgentRecord) -> Date? {
        guard !isRunning(helper.id), let began = [helper.latestTurnAt, helper.latestPromptAt].compactMap({ $0 }).max(),
              (helper.lastReport?.filedAt ?? .distantPast) < began else { return nil }
        if let end = helper.latestTerminalEvent, end.outcome == .succeeded, end.endedAt >= began { return nil }
        return began
    }

    /// Finished helpers from before asks: on no ask, and settled. They wait for
    /// Dylan's one click. A subagent the CLI runs is the CLI's, not these.
    func earlierWorkHelpers(of lead: AgentID, now: Date = Date()) -> [AgentID] {
        guard isAskLead(lead) else { return [] }
        let file = leadAskFile(for: lead)
        let filed = Set((file.asks.flatMap(\.assignments) + file.unfiled).map(\.helperId))
        let left = records.values.filter {
            $0.parentAgentID == lead && $0.archivedAt == nil && $0.capabilities.locallyManaged && !filed.contains($0.id.rawValue)
        }
        guard !left.isEmpty else { return [] }
        let nested = helpersWithOpenNestedWork()
        return left.map(\.id).filter { isSettledHelper($0, now: now, nested: nested) }
    }

    /// The click. Each is asked again here, whatever the list showed when drawn.
    func archiveEarlierWork(of lead: AgentID, now: Date = Date()) {
        for id in earlierWorkHelpers(of: lead, now: now) { _ = archiveLeadHelper(id, now: now) }
        noteLeadPlanActivity(lead)
        onLeadHelpersMoved?()
    }
}
