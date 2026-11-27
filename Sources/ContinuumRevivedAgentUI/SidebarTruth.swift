import Foundation

public struct SidebarHumanAsk: Equatable, Sendable {
    public let leadID: UUID
    /// The request currently spoken for by the lead.
    public let sourceID: UUID
    public let text: String
    /// Other unresolved requests surface when the current one is answered.
    public let sourceIDs: [UUID]
}

/// The user-visible state of the sidebar. Rows keep their underlying facts
/// available to transcripts, hover, and recovery actions.
public struct SidebarTruth: Sendable {
    public let rows: [AgentInboxRow]
    public let workingFamilyIDs: Set<UUID>
    public let asksByLead: [UUID: SidebarHumanAsk]

    public init(rows: [AgentInboxRow]) {
        let visible = Self.replacingRetries(in: rows)
        self.rows = visible
        let byID = Dictionary(visible.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var working: Set<UUID> = []
        var requests: [UUID: [(source: UUID, text: String)]] = [:]
        for row in visible {
            let ownTurn = Self.isWorking(row)
            let question = Self.ownQuestion(row)
            guard ownTurn || question != nil else { continue }

            var lead = row
            var seen: Set<UUID> = [row.id]
            if ownTurn { working.insert(row.id) }
            while let parent = lead.parentId.flatMap({ byID[$0] }), seen.insert(parent.id).inserted {
                lead = parent
                if ownTurn { working.insert(parent.id) }
            }
            if let question { requests[lead.id, default: []].append((row.id, question)) }
        }
        workingFamilyIDs = working
        asksByLead = requests.reduce(into: [:]) { result, entry in
            let (leadID, candidates) = entry
            guard let first = candidates.first(where: { $0.source == leadID }) ?? candidates.first else { return }
            result[leadID] = SidebarHumanAsk(leadID: leadID, sourceID: first.source, text: first.text,
                                             sourceIDs: [first.source] + candidates.map { $0.source }.filter { $0 != first.source })
        }
    }

    public static func isWorking(_ row: AgentInboxRow) -> Bool {
        if row.state == .working, !row.isUnconfirmed { return true }
        if let resumes = row.usageWillResume { return resumes }
        return row.usageExhaustedNow && !row.usageWaitsForLead && SidebarRecovery.cause(for: row) == .usageLimit
    }

    /// Only a live provider request or a lead's own declaration reaches the
    /// person. A dispatched watchdog message is never an approval or input.
    public static func ownQuestion(_ row: AgentInboxRow) -> String? {
        guard row.lifecycle == .active, !row.isCleared, !row.isUnconfirmed else { return nil }
        let declaration = row.parentId == nil ? normalizedQuestion(row.selfReport?.needsYou) : nil
        switch row.state {
        case .approval:
            return normalizedQuestion(row.pendingHumanRequest) ?? declaration ?? "Approve a request."
        case .input:
            return normalizedQuestion(row.pendingHumanRequest) ?? declaration ?? "Answer a question."
        case .working, .ready, .failed:
            return declaration
        }
    }

    private static func normalizedQuestion(_ text: String?) -> String? {
        guard let line = text?.split(whereSeparator: \.isWhitespace).joined(separator: " "),
              !line.isEmpty else { return nil }
        return line
    }

    /// The settled turn's clock. Some old failed rows have activity but no
    /// terminal stamp. Drafts and agents waiting for an answer have no clock.
    public static func completionDate(_ row: AgentInboxRow) -> Date? {
        guard !isWorking(row), ownQuestion(row) == nil else { return nil }
        // A disconnected observation cannot confirm current activity, but a
        // terminal event durably records the end of a ready or failed turn.
        if row.isUnconfirmed {
            switch row.state {
            case .ready, .failed: return row.terminalEvent?.endedAt
            case .working, .approval, .input: return nil
            }
        }
        if let completion = row.terminalEvent?.endedAt {
            return completion
        }
        if row.state == .failed { return row.lastActiveAt ?? row.createdAt }
        return row.lastTurnAt.map { row.lastActiveAt ?? $0 }
    }

    public static func state(_ row: AgentInboxRow) -> SidebarTallyState? {
        if isWorking(row) { return .working }
        if ownQuestion(row) != nil { return .needsYou }
        return completionDate(row) == nil ? nil : .done
    }

    public static func summary(working: Int, done: Int) -> String {
        [working > 0 ? SidebarTallyState.working.phrase(working) : nil,
         done > 0 ? SidebarTallyState.done.phrase(done) : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// Leave superseded rows out before sorting, folding, and counting. Keep
    /// any descendants, placing them under the nearest surviving ancestor.
    public static func replacingRetries(in rows: [AgentInboxRow]) -> [AgentInboxRow] {
        guard rows.contains(where: { $0.retryOf != nil || $0.supersededBy != nil }) else { return rows }
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var hidden = Set(rows.compactMap { row in
            row.parentId != nil && row.supersededBy.map { $0 != row.id } == true ? row.id : nil
        })
        for row in rows {
            guard let original = row.retryOf.flatMap({ byID[$0] }), original.id != row.id,
                  original.parentId != nil, original.parentId == row.parentId,
                  !isWorking(original), ownQuestion(original) == nil else { continue }
            hidden.insert(original.id)
        }
        guard !hidden.isEmpty else { return rows }
        return rows.compactMap { row in
            guard !hidden.contains(row.id) else { return nil }
            var parent = row.parentId
            var seen: Set<UUID> = [row.id]
            var depth = row.depth
            while let id = parent, hidden.contains(id) {
                guard seen.insert(id).inserted else { parent = nil; break }
                parent = byID[id]?.parentId
                depth = max(0, depth - 1)
            }
            return parent != row.parentId ? row.reparented(parentId: parent, depth: depth) : row
        }
    }
}
