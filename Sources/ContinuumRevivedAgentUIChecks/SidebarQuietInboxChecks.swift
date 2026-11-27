import ContinuumRevivedAgentUI
import Foundation

// The Quiet Inbox reports unresolved requests through the lead that owns them.
func runSidebarQuietInboxChecks() {
    typealias F = SidebarLedgerFixture

    func lines(_ rows: [AgentInboxRow]) -> [SidebarIncident] {
        SidebarQuietInbox.needsYou(SidebarIncidents.build(rows: InboxSort.sortForInbox(rows: rows)))
    }

    // Operational holds and failed turns produce no human requests.
    let release = F.releaseFamily
    let recovery = SidebarIncidents.recovery(rows: release)
    expect(recovery.contains(where: \.isBlocking)
           && SidebarQuietInbox.needsYou(recovery).isEmpty && lines(release).isEmpty,
           "usage holds, a setup failure and interrupted helpers produce no Needs-you lines")

    // The lead's request wins over its descendants' requests. The family
    // contributes exactly one line regardless of nesting or which rows fold.
    let question = "Should we ship the release candidate?"
    let lead = AgentInboxRow(
        id: F.id(400), title: "Assess app progress", state: .working, createdAt: F.now,
        selfReport: InboxSelfReport(needsYou: question))
    let nestedLead = F.row(401, "Prepare release artifacts", parent: 400, state: .approval)
    var helper = F.row(402, "Confirm notarization", parent: 401, state: .input)
    helper.pendingHumanRequest = "Which notarization profile should we use?"
    let staleReport = AgentInboxRow(
        id: F.id(403), title: "Check release notes", state: .ready, createdAt: F.now,
        parentId: F.id(400),
        selfReport: InboxSelfReport(needsYou: "Watchdog: quiet for 60 minutes", checksFailed: 2, reportedFailure: true))
    let family = [lead, nestedLead, helper, staleReport]
    let familyLines = lines(release + family)
    expect(familyLines.count == 1 && familyLines.first?.familyIDs == [lead.id]
           && familyLines.first?.title == lead.displayTitle && familyLines.first?.detail == question,
           "one lead owns the family incident and its actual question: \(familyLines)")
    expect(familyLines.first?.isBlocking == true && familyLines.first?.ownerIDs == [lead.id]
           && Set(familyLines.first?.agentIDs ?? []) == [lead.id, nestedLead.id, helper.id],
           "a genuine human request blocks through its lead while retaining its actual participants")

    // With the lead's own request answered, the pending descendant still
    // reaches the person through that same lead. A different lead's pending
    // request gets its own line, independent of the first family's failures.
    let idleLead = F.row(400, lead.title)
    let idleNestedLead = F.row(401, nestedLead.title, parent: 400)
    let otherLead = F.row(500, "Confirm review scope", state: .approval)
    let two = lines(release + [idleLead, idleNestedLead, helper, staleReport, otherLead])
    let routed = two.first { $0.familyIDs == [idleLead.id] }
    expect(two.count == 2 && Set(two.flatMap(\.familyIDs)) == [idleLead.id, otherLead.id]
           && routed?.title == idleLead.displayTitle && routed?.detail == helper.pendingHumanRequest
           && routed?.agentIDs == [helper.id] && routed?.ownerIDs == [idleLead.id],
           "two leads own the two active requests, including the routed helper request: \(two)")

    let answered = [
        idleLead,
        F.row(401, nestedLead.title, parent: 400, outcome: .succeeded),
        F.row(402, helper.title, parent: 401, outcome: .succeeded),
        staleReport,
    ]
    expect(lines(release + answered).isEmpty, "answered requests clear the box even when helper evidence remains")

    // A failed lead and a failed helper retain their recovery cause while the
    // summary counts finished descendants as done.
    let failures = InboxSort.sortForInbox(rows: [
        F.row(600, "Polish sidebar card hover", outcome: .failed, detail: "Tests failed: 3 of 40"),
        F.row(601, "Review the hover tests", parent: 600, outcome: .failed, detail: "Build failed"),
        F.row(602, "Confirm row spacing", parent: 600, outcome: .succeeded),
    ])
    let tally = SidebarLeadTally.tally(leadId: F.id(600), rows: failures, shownIDs: [])
    expect(lines(failures).isEmpty && tally.countLine == "2 done" && tally.count(.needsYou) == 0,
           "finished failures stay out of the human-request count: \(tally.countLine)")
    expect(SidebarIncidents.recovery(rows: failures).first?.agentIDs.count == 2,
           "the operational recovery still identifies both failed turns")

    let disconnected = [
        idleLead,
        F.row(701, "Review release notes", parent: 400, outcome: .succeeded).withUnconfirmed(),
        F.row(702, "Check the appcast", parent: 400, state: .failed, outcome: .failed).withUnconfirmed(),
        F.row(703, "Draft the release post", parent: 400, state: .working, outcome: .succeeded).withUnconfirmed(),
        F.row(704, "Confirm rollout date", parent: 400, state: .input, outcome: .succeeded).withUnconfirmed(),
    ]
    let disconnectedTruth = SidebarTruth(rows: disconnected)
    let disconnectedTally = SidebarLeadTally.tally(leadId: idleLead.id, rows: disconnected, shownIDs: [])
    expect(disconnectedTally.memberIDs == [F.id(701), F.id(702)]
           && disconnectedTally.countLine == "2 done"
           && disconnectedTruth.workingFamilyIDs.isEmpty && disconnectedTruth.asksByLead.isEmpty,
           "disconnected rows retain durable completions without claiming cached activity or an open question")

    print("Sidebar quiet inbox passed: asks belong to their lead and disappear when answered. Operational holds and failed turns add no human-request lines.")
}
