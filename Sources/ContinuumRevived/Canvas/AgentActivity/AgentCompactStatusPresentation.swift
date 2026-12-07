import ContinuumRevivedAgentUI
import ContinuumRevivedCore
import Foundation

/// Pure, provider-neutral presentation for the compact bottom status row.
///
/// The model is deliberately non-Codable: it is a local UI projection that may
/// contain host-local tooltip text. Sync/storage payloads continue to carry only
/// their existing snapshots.
struct AgentCompactStatusPresentation: Equatable {
    private static let labelWhitespace = CharacterSet.whitespacesAndNewlines
    private static let labelControls = CharacterSet.controlCharacters

    struct Location: Equatable {
        let symbolName: String
        let text: String
        let accessibilityLabel: String
        let detailText: String
        let isExternal: Bool
    }

    struct Activity: Equatable {
        let phase: AgentCompactActivityPhase
        let symbolName: String
        let text: String
        let elapsedText: String?
        let accessibilityLabel: String
        let detailText: String
        let showsThinkingIndicator: Bool
        /// An idle or unknown agent says nothing at all: the row hides the whole
        /// activity group rather than asserting a phase. Silence is the honest
        /// rendering for "no live work" — a persistent "Ready"/"Unknown" chip
        /// reads as a claim and, once it stops updating, as a stale one.
        let isSilent: Bool

        init(
            phase: AgentCompactActivityPhase,
            symbolName: String,
            text: String,
            elapsedText: String?,
            accessibilityLabel: String,
            detailText: String,
            showsThinkingIndicator: Bool,
            isSilent: Bool = false
        ) {
            self.phase = phase
            self.symbolName = symbolName
            self.text = text
            self.elapsedText = elapsedText
            self.accessibilityLabel = accessibilityLabel
            self.detailText = detailText
            self.showsThinkingIndicator = showsThinkingIndicator
            self.isSilent = isSilent
        }

        /// The idle rendering: no icon, no label, no elapsed, no indicator.
        static func silent(detailText: String) -> Activity {
            Activity(
                phase: .ready,
                symbolName: "",
                text: "",
                elapsedText: nil,
                accessibilityLabel: "",
                detailText: detailText,
                showsThinkingIndicator: false,
                isSilent: true)
        }
    }

    let location: Location
    let activity: Activity
    let context: AgentRadialContextMeterPresentation
    /// ST-01 — the ACCOUNT-scoped elements, already filtered to the ones the
    /// user has enabled. Empty is the normal case for a provider that reports
    /// no quota (pi) or before the first reading arrives.
    let quotas: [AgentQuotaElementPresentation]
    /// ST-01 — cost, when enabled and reported. Always carries its basis.
    let cost: AgentCostElementPresentation?
    /// .plans/101 — which account this tile is spending, and the hover card
    /// for its limits. Nil for pi, which reports neither, and when every
    /// account element is turned off.
    let account: AgentAccountUsagePresentation?
    /// Which elements the user has turned on, in presentation order. The row
    /// needs this even for elements that produced no presentation, so an
    /// enabled-but-silent element is distinguishable from a disabled one.
    let enabledElements: [AgentStatusElement]

    /// NO DEFAULTS on `quotas`, `cost` and `enabledElements`, deliberately.
    ///
    /// They had defaults for one commit and it cost a whole build. Every
    /// production paint of the row goes through
    /// `ManagedAgentTileNSView.presentationWithoutThinkingIndicator`, which
    /// rebuilds this value to strip the thinking indicator — and with defaults
    /// available it compiled happily while dropping the account chips, the cost
    /// and the enabled set on every single repaint. The row rendered exactly
    /// what it had before the feature existed, and no check caught it because
    /// the witnesses called `row.apply` directly and never crossed the rebuild.
    ///
    /// Requiring every argument makes that omission a compile error. Any
    /// future field belongs here too, without a default, for the same reason.
    init(
        location: Location,
        activity: Activity,
        context: AgentRadialContextMeterPresentation,
        quotas: [AgentQuotaElementPresentation],
        cost: AgentCostElementPresentation?,
        account: AgentAccountUsagePresentation?,
        enabledElements: [AgentStatusElement]
    ) {
        self.location = location
        self.activity = activity
        self.context = context
        self.quotas = quotas
        self.cost = cost
        self.account = account
        self.enabledElements = enabledElements
    }

    /// Adapter seam for the current coarse facts. New provider/runtime wiring
    /// should construct `AgentCompactActivityInput` directly; this adapter only
    /// preserves today's `AgentStatus` + optional location evidence without
    /// pretending `AgentLocationSnapshot.what` is the full lifecycle truth.
    static func present(
        location snapshot: AgentLocationSnapshot,
        projectName: String? = nil,
        status: AgentStatus,
        startedAt: Date?,
        now: Date,
        contextWindow: AgentContextWindowSnapshot?,
        contextPolicy: AgentRadialContextMeterPolicy = .productionDefault,
        accountQuota: AgentAccountQuotaSnapshot? = nil,
        accountIdentity: AgentAccountIdentity? = nil,
        enabledElements: [AgentStatusElement] = AgentStatusElementConfig.visibleElements()
    ) -> AgentCompactStatusPresentation {
        present(
            location: snapshot,
            projectName: projectName,
            activity: activityInput(status: status, location: snapshot, phaseStartedAt: startedAt),
            now: now,
            contextWindow: contextWindow,
            contextPolicy: contextPolicy,
            accountQuota: accountQuota,
            accountIdentity: accountIdentity,
            enabledElements: enabledElements)
    }

    static func present(
        location snapshot: AgentLocationSnapshot,
        projectName: String? = nil,
        activity: AgentCompactActivityInput,
        locationDetail: AgentLocationStatusPresentation? = nil,
        now: Date,
        contextWindow: AgentContextWindowSnapshot?,
        contextPolicy: AgentRadialContextMeterPolicy = .productionDefault,
        accountQuota: AgentAccountQuotaSnapshot? = nil,
        accountIdentity: AgentAccountIdentity? = nil,
        enabledElements: [AgentStatusElement] = AgentStatusElementConfig.visibleElements()
    ) -> AgentCompactStatusPresentation {
        let locationDetail = locationDetail ?? AgentLocationStatusPresenter.present(snapshot, projectName: projectName)
        let quotas = enabledElements
            .filter(\.isAccountScoped)
            .compactMap { AgentAccountQuotaPresenter.present(accountQuota, element: $0, now: now) }
        let cost = enabledElements.contains(.cost)
            ? AgentAccountQuotaPresenter.presentCost(contextWindow)
            : nil
        return AgentCompactStatusPresentation(
            location: presentLocation(snapshot, detail: locationDetail, projectName: projectName),
            activity: presentActivity(activity, now: now),
            context: AgentRadialContextMeterPresenter.present(contextWindow, policy: contextPolicy),
            quotas: quotas,
            cost: cost,
            account: presentAccount(identity: accountIdentity, quota: accountQuota, now: now, enabledElements: enabledElements),
            enabledElements: enabledElements)
    }

    /// The account card rides with the account elements: turning off
    /// every 5h/7d/cap element turns the account off too, rather than adding
    /// a toggle of its own.
    static func presentAccount(
        identity: AgentAccountIdentity?,
        quota: AgentAccountQuotaSnapshot?,
        now: Date,
        enabledElements: [AgentStatusElement]
    ) -> AgentAccountUsagePresentation? {
        guard enabledElements.contains(where: \.isAccountScoped) else { return nil }
        return AgentAccountQuotaPresenter.presentAccount(identity: identity, quota: quota, now: now)
    }

    static func activityInput(
        status: AgentStatus,
        location snapshot: AgentLocationSnapshot,
        phaseStartedAt: Date?
    ) -> AgentCompactActivityInput {
        switch status {
        case .configuring:
            return AgentCompactActivityInput(phase: .starting, phaseStartedAt: phaseStartedAt)
        case .working:
            if let observed = snapshot.what {
                return AgentCompactActivityInput(
                    phase: AgentCompactActivityPhase(operation: observed.operation) ?? .thinking,
                    phaseStartedAt: observed.startedAt,
                    safeToolLabel: safeToolLabel(for: observed))
            }
            return AgentCompactActivityInput(
                phase: .thinking,
                phaseStartedAt: phaseStartedAt,
                evidenceNote: "Coarse working status; no current provider-neutral activity fact.")
        case .needsAttention:
            return AgentCompactActivityInput(phase: .waiting, phaseStartedAt: phaseStartedAt)
        case .idle, .done:
            return AgentCompactActivityInput(phase: .ready, phaseStartedAt: nil)
        case .stale:
            return AgentCompactActivityInput(
                phase: .ready,
                phaseStartedAt: nil,
                evidenceNote: "Coarse stale status; latest phase is not authoritative.")
        }
    }

    private static func presentLocation(
        _ snapshot: AgentLocationSnapshot,
        detail: AgentLocationStatusPresentation,
        projectName: String?
    ) -> Location {
        let homeName = boundedSingleLine(
            projectName,
            fallback: snapshot.home.projectRoot?.lastPathComponent ?? snapshot.home.checkoutRoot.lastPathComponent,
            maximumLength: 80)
        let rawText: String
        switch snapshot.workingLocation.relationToHome {
        case .root:
            rawText = homeName
        case .inside:
            rawText = snapshot.workingLocation.relativePath ?? snapshot.workingLocation.directory.lastPathComponent
        case .outside:
            rawText = snapshot.workingLocation.directory.lastPathComponent.isEmpty
                ? snapshot.workingLocation.directory.path
                : snapshot.workingLocation.directory.lastPathComponent
        }
        let text = boundedSingleLine(rawText, fallback: homeName, maximumLength: 180)
        let relation: String
        let symbolName: String
        switch snapshot.workingLocation.relationToHome {
        case .root:
            relation = "project root"
            symbolName = "house"
        case .inside:
            relation = "inside Home"
            symbolName = "folder"
        case .outside:
            relation = "outside Home"
            symbolName = "arrow.up.forward.square"
        }
        return Location(
            symbolName: symbolName,
            text: text,
            accessibilityLabel: "Home and Where: \(text), \(relation).",
            detailText: detail.detailText,
            isExternal: snapshot.workingLocation.relationToHome == .outside)
    }

    static func presentActivity(
        _ input: AgentCompactActivityInput,
        now: Date
    ) -> Activity {
        let phase = input.phase
        // Idle is silence, not a "Ready" chip. Everything below describes live
        // work; there is nothing live to describe.
        if phase == .ready {
            var details = ["Activity phase: idle."]
            if let evidenceNote = input.evidenceNote, !evidenceNote.isEmpty {
                details.append("Evidence note: \(evidenceNote)")
            }
            return .silent(detailText: details.joined(separator: "\n"))
        }
        let label = input.visibleLabel
        let elapsedSeconds = input.phaseStartedAt.map { max(0, now.timeIntervalSince($0)) }
        let elapsed = phase.displaysElapsed ? elapsedSeconds.map(AgentElapsedFormatter.elapsedLabel) : nil
        let elapsedPhrase = elapsedSeconds.map { ", phase elapsed \(Int($0.rounded(.down))) seconds" } ?? ""
        var details = ["Activity phase: \(phase.spokenLabel)\(elapsedPhrase)."]
        if let safeToolLabel = input.safeToolLabel, !safeToolLabel.isEmpty {
            details.append("Safe tool label: \(safeToolLabel)")
        }
        if let evidenceNote = input.evidenceNote, !evidenceNote.isEmpty {
            details.append("Evidence note: \(evidenceNote)")
        }
        return Activity(
            phase: phase,
            symbolName: phase.symbolName,
            text: label,
            elapsedText: elapsed,
            accessibilityLabel: "Activity: \(phase.spokenLabel)\(elapsedPhrase).",
            detailText: details.joined(separator: "\n"),
            showsThinkingIndicator: phase.animatesThinkingIndicator)
    }

    private static func safeToolLabel(for observed: AgentObservedActivity) -> String? {
        guard let targetPath = observed.targetPath else { return nil }
        return boundedSingleLine(targetPath.lastPathComponent, fallback: nil, maximumLength: 48)
    }

    private static func boundedSingleLine(
        _ candidate: String?,
        fallback: String?,
        maximumLength: Int
    ) -> String {
        let source = candidate?.trimmingCharacters(in: labelWhitespace)
        let fallbackSource = fallback?.trimmingCharacters(in: labelWhitespace)
        let chosen = source?.isEmpty == false ? source! : (fallbackSource?.isEmpty == false ? fallbackSource! : "—")
        let controls = labelControls
        let flattened = chosen.unicodeScalars.map { scalar -> Character in
            controls.contains(scalar) ? " " : Character(String(scalar))
        }
        let normalized = String(flattened).split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard normalized.count > maximumLength else { return normalized }
        return String(normalized.prefix(max(0, maximumLength - 1))) + "…"
    }
}

struct AgentCompactActivityInput: Equatable {
    private static let toolLabelCharacters = CharacterSet.alphanumerics.union(
        CharacterSet(charactersIn: " ._+-@#"))

    let phase: AgentCompactActivityPhase
    let phaseStartedAt: Date?
    let safeToolLabel: String?
    let evidenceNote: String?

    init(
        phase: AgentCompactActivityPhase,
        phaseStartedAt: Date?,
        safeToolLabel: String? = nil,
        evidenceNote: String? = nil
    ) {
        self.phase = phase
        self.phaseStartedAt = phaseStartedAt
        self.safeToolLabel = Self.sanitizedToolLabel(safeToolLabel)
        self.evidenceNote = evidenceNote
    }

    var visibleLabel: String {
        guard let safeToolLabel, !safeToolLabel.isEmpty else { return phase.visibleLabel }
        switch phase {
        case .reading: return "Reading \(safeToolLabel)"
        case .searching: return "Searching \(safeToolLabel)"
        case .editing: return "Editing \(safeToolLabel)"
        case .running: return "Running \(safeToolLabel)"
        default: return phase.visibleLabel
        }
    }

    private static func sanitizedToolLabel(_ candidate: String?) -> String? {
        guard let candidate else { return nil }
        let allowed = toolLabelCharacters
        let scalars = candidate.unicodeScalars.map { scalar -> Character in
            if allowed.contains(scalar) {
                return Character(String(scalar))
            }
            return " "
        }
        let normalized = String(scalars).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !normalized.isEmpty else { return nil }
        return normalized.count <= 48 ? normalized : String(normalized.prefix(47)) + "…"
    }
}

enum AgentCompactActivityPhase: String, Equatable, CaseIterable {
    case starting
    case thinking
    case responding
    case reading
    case searching
    case editing
    case running
    case waiting
    case ready
    case failed
    case interrupted

    init?(operation: AgentObservedActivity.Operation) {
        switch operation {
        case .reading, .inspecting: self = .reading
        case .editing: self = .editing
        case .running: self = .running
        case .searching: self = .searching
        case .thinking: self = .thinking
        case .waiting: self = .waiting
        case .completed: self = .ready
        case .interrupted: self = .interrupted
        case .failed: self = .failed
        case .messaging: self = .responding
        }
    }

    var visibleLabel: String {
        switch self {
        case .starting: return "Starting"
        case .thinking: return "Thinking"
        case .responding: return "Responding"
        case .reading: return "Reading"
        case .searching: return "Searching"
        case .editing: return "Editing"
        case .running: return "Running"
        case .waiting: return "Waiting"
        case .ready: return "Ready"
        case .failed: return "Failed"
        case .interrupted: return "Interrupted"
        }
    }

    var spokenLabel: String { visibleLabel.lowercased() }

    var symbolName: String {
        switch self {
        case .starting: return "play.circle"
        case .thinking: return "ellipsis.bubble"
        case .responding: return "text.bubble"
        case .reading: return "doc.text"
        case .searching: return "magnifyingglass"
        case .editing: return "pencil"
        case .running: return "terminal"
        case .waiting: return "hourglass"
        case .ready: return "checkmark.circle"
        case .failed: return "xmark.octagon"
        case .interrupted: return "pause.circle"
        }
    }

    var animatesThinkingIndicator: Bool {
        switch self {
        case .starting, .thinking, .responding, .reading, .searching, .editing, .running:
            return true
        case .waiting, .ready, .failed, .interrupted:
            return false
        }
    }

    var displaysElapsed: Bool {
        switch self {
        case .ready:
            return false
        case .starting, .thinking, .responding, .reading, .searching, .editing, .running, .waiting, .failed, .interrupted:
            return true
        }
    }
}

enum AgentRadialContextMeterState: String, Equatable, CaseIterable {
    case known
    case warning
    case critical
    case unknown
    case stale
    /// The agent has sent no request yet and no window is known for its model:
    /// a solid empty track with no reading beside it. Neither a "?" (nothing is
    /// in doubt) nor a "0" (no count was measured).
    case empty
}

struct AgentRadialContextMeterPolicy: Equatable {
    let warningThreshold: Double?
    let criticalThreshold: Double?

    /// The shipped policy. Approved by Dylan on 2026-09-02, after a meter
    /// reading **348%** rendered as a calm green full ring with no marker: the
    /// number was wrong (claude's `result.usage` is the run's sum — see
    /// `AgentContextOccupancy`), and the ring had no way to say so because both
    /// thresholds were nil and every reading resolved to `.known`.
    ///
    /// 75% / 90% are the numbers the geometry probe has always driven the
    /// warning and critical branches with, so the states, markers and colours
    /// below them are already witnessed at exactly these values. 75% also sits
    /// under the point where claude's own auto-compaction starts looming, which
    /// makes the amber a warning you can still act on rather than a narration of
    /// something already happening.
    static let productionDefault = AgentRadialContextMeterPolicy(
        warningThreshold: 0.75, criticalThreshold: 0.90)

    static func thresholds(warning: Double, critical: Double) -> AgentRadialContextMeterPolicy {
        AgentRadialContextMeterPolicy(warningThreshold: warning, criticalThreshold: critical)
    }
}

struct AgentRadialContextMeterPresentation: Equatable {
    let state: AgentRadialContextMeterState
    /// Authoritative raw fraction when valid. It may exceed 1.0; drawing clamps
    /// the arc only, while labels/tooltips preserve the raw used/max arithmetic.
    let fraction: Double?
    let label: String
    let accessibilityLabel: String
    let detailText: String
    let warningMarker: String?
    let providerThresholdFraction: Double?

    init(
        state: AgentRadialContextMeterState,
        fraction: Double?,
        label: String,
        accessibilityLabel: String,
        detailText: String,
        warningMarker: String?,
        providerThresholdFraction: Double? = nil
    ) {
        self.state = state
        self.fraction = fraction
        self.label = label
        self.accessibilityLabel = accessibilityLabel
        self.detailText = detailText
        self.warningMarker = warningMarker
        self.providerThresholdFraction = providerThresholdFraction
    }
}

enum AgentRadialContextMeterPresenter {
    // Every streaming status refresh can read the same observed timestamp.
    nonisolated(unsafe) private static let observedAtFormatter = ISO8601DateFormatter()

    static func present(
        _ snapshot: AgentContextWindowSnapshot?,
        policy: AgentRadialContextMeterPolicy = .productionDefault
    ) -> AgentRadialContextMeterPresentation {
        guard let snapshot else {
            return unknownPresentation(reason: "No context-window telemetry has been observed.")
        }

        let freshness = freshnessLabel(snapshot.freshness)
        let source = sourceLabel(snapshot.source)
        // Even an empty request needs a known window to claim a percentage.
        // An unresolved model keeps its dashed unknown ring and prompt count.
        let arithmetic = occupancyArithmetic(snapshot)
        // An agent that has sent nothing yet. With a known window that is an
        // honest 0% (the arithmetic below); without one it is the EMPTY ring —
        // not a "?" (nothing is in doubt) and not a "0" (nothing was measured).
        let isFreshSession = snapshot.source == AgentContextMeter.freshSessionSource
            && (snapshot.usedTokens ?? 0) == 0
        // RAW, NOT CAPPED — a deliberate contract (`--ui-geometry-check`:
        // "over-capacity label lost raw arithmetic"). A reading above 100% is
        // how a wrong denominator becomes visible: the 237% that codex's
        // cumulative session total produced was spotted on sight and fixed at
        // the source in `AgentContextOccupancy`. Capping it here would have hidden
        // the defect instead, and would also lie about a context that genuinely
        // overflows before the provider compacts it.
        let rawPercent = arithmetic.map { Int(($0.fraction * 100).rounded()) }
        let renderFraction = arithmetic?.fraction
        // No window for this model: occupancy % is unknowable, but the prompt
        // the last request carried IS known. Show that count ("21.9k") rather
        // than a bare "unknown" — and never a processed or summed figure.
        let countLabel = arithmetic == nil ? promptTokenLabel(snapshot) : nil
        // A provider's estimate (pi's `estimatedTokensAfter`) reads as one.
        let approx = snapshot.usedTokensEstimated == true ? "≈" : ""
        let state: AgentRadialContextMeterState
        let marker: String?
        if snapshot.compacting == true {
            // The last reading stays on screen, dimmed, while the provider
            // compacts; the boundary replaces it.
            state = .stale
            marker = nil
        } else if case .stale = snapshot.freshness {
            state = .stale
            marker = "⏱"
        } else if isFreshSession, arithmetic == nil {
            state = .empty
            marker = nil
        } else if let fraction = arithmetic?.fraction {
            if let critical = policy.validCriticalThreshold, fraction >= critical {
                state = .critical
                marker = "!"
            } else if let warning = policy.validWarningThreshold, fraction >= warning {
                state = .warning
                marker = "⚠︎"
            } else {
                state = .known
                marker = nil
            }
        } else if countLabel != nil {
            // A real measurement (token count), just not an occupancy fraction.
            state = .unknown
            marker = nil
        } else {
            state = .unknown
            marker = nil
        }

        let visualLabel: String
        // A restored reading shows its NUMBER, not the word "stale". Staleness is
        // a qualifier on a real measurement, so it belongs in the tooltip and the
        // meter's subdued state — leading the row with it made a perfectly good
        // last-known value read as a failure.
        if let countLabel, arithmetic == nil {
            visualLabel = approx + countLabel
        } else {
            switch (state, rawPercent) {
            case (.empty, _):
                visualLabel = ""
            case (.unknown, _):
                visualLabel = "unknown"
            case (.stale, let value?):
                visualLabel = "\(approx)\(value)%"
            case (.stale, nil):
                visualLabel = "unknown"
            case (.warning, let value?):
                visualLabel = "⚠︎ \(approx)\(value)%"
            case (.critical, let value?):
                visualLabel = "! \(approx)\(value)%"
            case (_, let value?):
                visualLabel = "\(approx)\(value)%"
            case (_, nil):
                visualLabel = "unknown"
            }
        }

        return AgentRadialContextMeterPresentation(
            state: state,
            fraction: renderFraction,
            label: visualLabel,
            accessibilityLabel: accessibilityLabel(state: state, percent: rawPercent, freshness: freshness),
            detailText: (isFreshSession ? "No requests yet\n" : "")
                + detailText(snapshot, source: source, freshness: freshness, arithmetic: arithmetic, policy: policy),
            warningMarker: marker,
            providerThresholdFraction: {
                guard let threshold = snapshot.automaticCompactionPolicy?.thresholdTokens,
                      let max = snapshot.maxTokens, max > 0 else { return nil }
                return Double(threshold) / Double(max)
            }())
    }

    private static func unknownPresentation(reason: String) -> AgentRadialContextMeterPresentation {
        AgentRadialContextMeterPresentation(
            state: .unknown,
            fraction: nil,
            label: "unknown",
            accessibilityLabel: "Context window usage unknown.",
            detailText: "Authoritative context: unknown\nFreshness: unknown\n\(reason)",
            warningMarker: nil)
    }

    private static func accessibilityLabel(
        state: AgentRadialContextMeterState,
        percent: Int?,
        freshness: String
    ) -> String {
        switch (state, percent) {
        case (.empty, _): return "Context window: no requests yet."
        case (.unknown, _): return "Context window usage unknown. Freshness: \(freshness)."
        case (.stale, let value?): return "Context window usage stale, \(value) percent."
        case (.stale, nil): return "Context window usage stale and unknown."
        case (.warning, let value?): return "Context window warning, \(value) percent used."
        case (.critical, let value?): return "Context window critical, \(value) percent used."
        case (_, let value?): return "Context window \(value) percent used. Freshness: \(freshness)."
        case (_, nil): return "Context window usage unknown. Freshness: \(freshness)."
        }
    }

    private static func detailText(
        _ snapshot: AgentContextWindowSnapshot,
        source: String,
        freshness: String,
        arithmetic: (used: Int, max: Int, fraction: Double)?,
        policy: AgentRadialContextMeterPolicy
    ) -> String {
        var lines: [String] = []
        if let arithmetic {
            let percent = Int((arithmetic.fraction * 100).rounded())
            lines.append("Authoritative context: \(arithmetic.used) / \(arithmetic.max) tokens (\(percent)%)")
            if !snapshot.source.isAuthoritativeForContextOccupancy {
                lines.append("Occupancy note: prompt tokens of the latest model request, over the model's context window. It moves with each request.")
            }
        } else {
            lines.append("Authoritative context: unknown")
            if let max = snapshot.maxTokens, max > 0 {
                lines.append("Context usage unknown for \(snapshot.contextModel ?? "this model"); window \(max) tokens")
            } else {
                lines.append("Context window unknown for \(snapshot.contextModel ?? "this model")")
            }
            if let count = promptTokenLabel(snapshot) {
                lines.append("Occupancy note: the latest request carried \(count) prompt tokens; no context-window size is known for this model, so no percentage is shown.")
            } else if !snapshot.source.isAuthoritativeForContextOccupancy {
                lines.append("Occupancy note: no published context-window size for this model, so no percentage is shown.")
            } else if let used = snapshot.usedTokens, used < 0 {
                lines.append("Occupancy note: invalid negative used token count was rejected.")
            } else if let max = snapshot.maxTokens, max <= 0 {
                lines.append("Occupancy note: invalid max token count was rejected.")
            } else {
                lines.append("Occupancy note: authoritative source did not provide valid used/max context window.")
            }
        }
        if snapshot.usedTokensEstimated == true {
            lines.append("Estimate: the provider estimated this size after compacting; the next request reports the exact count.")
        }
        if snapshot.compacting == true {
            lines.append("Compacting: this reading is from before the compaction now running.")
        }
        lines.append("Threshold policy: \(policy.detailLabel)")
        if let resolution = snapshot.windowResolutionSource {
            lines.append("Window source: \(resolution.rawValue)")
        }
        lines.append("Source: \(source)")
        lines.append("Freshness: \(freshness)")
        lines.append("Observed: \(observedAtFormatter.string(from: snapshot.observedAt))")

        let usageFields = [
            snapshot.inputTokens.map { "input \($0)" },
            snapshot.outputTokens.map { "output \($0)" },
            snapshot.cacheReadTokens.map { "cache read \($0)" },
            snapshot.cacheWriteTokens.map { "cache write \($0)" },
            snapshot.totalCostUsd.map { String(format: "cost $%.4f", $0) },
        ].compactMap { $0 }
        if usageFields.isEmpty {
            lines.append("Per-message/cache/cost fields: unavailable")
        } else {
            lines.append("Per-message/cache/cost fields: " + usageFields.joined(separator: ", "))
        }
        if let automaticCompaction = snapshot.automaticCompaction {
            lines.append("Automatic compaction: \(automaticCompaction ? "enabled" : "disabled")")
        }
        if let providerPolicy = snapshot.automaticCompactionPolicy {
            let state = providerPolicy.enabled.map { $0 ? "enabled" : "disabled" } ?? "provider-managed"
            if let threshold = providerPolicy.thresholdTokens {
                let scope = providerPolicy.thresholdScope.map { " (\($0))" } ?? ""
                lines.append("Provider auto-compaction: \(state), threshold \(threshold) tokens\(scope)")
            } else {
                lines.append("Provider auto-compaction: \(state); threshold unknown")
            }
        } else {
            lines.append("Provider auto-compaction: provider-managed; threshold unknown")
        }
        return lines.joined(separator: "\n")
    }

    /// A compact count of the latest request's PROMPT tokens, for a model with
    /// no known window. Never the processed total or input+output: those were
    /// the "8" mid-turn and the run's sum at turn end. Nil for cumulative
    /// accounting, which states no prompt at all.
    private static func promptTokenLabel(_ snapshot: AgentContextWindowSnapshot) -> String? {
        // Never a zero: "0" beside a ring reads as a measurement of nothing.
        guard let total = AgentContextMeter.promptTokens(of: snapshot), total > 0 else { return nil }
        if total >= 1_000_000 {
            return String(format: "%.1fM", Double(total) / 1_000_000)
        } else if total >= 1_000 {
            return String(format: "%.1fk", Double(total) / 1_000)
        }
        return "\(total)"
    }

    /// A real occupancy reading: both numbers present and sane. The source is no
    /// longer gated here. It used to be, and since NO provider we drive reports
    /// `.providerSessionStats`, the gate meant the ring could never fill at all.
    /// A snapshot only carries used/max once `AgentContextOccupancy` has filled
    /// them from the provider's own per-turn prompt tokens and the model's
    /// published window, so reaching this point already means the numbers are
    /// measured rather than assumed; `detailText` states which kind they are.
    private static func occupancyArithmetic(_ snapshot: AgentContextWindowSnapshot) -> (used: Int, max: Int, fraction: Double)? {
        guard let used = snapshot.usedTokens,
              let max = snapshot.maxTokens,
              used >= 0,
              max > 0
        else { return nil }
        return (used, max, Double(used) / Double(max))
    }

    private static func sourceLabel(_ source: AgentContextWindowTelemetrySource) -> String {
        switch source {
        case .providerSessionStats: return "provider session stats"
        case .piMessageUsage: return "per-message usage"
        case .claudeAssistantUsage: return "last request usage"
        case .claudeResultUsage: return "per-turn usage"
        case .codexTurnUsage: return "per-turn usage"
        case .codexRolloutTokenCount: return "Codex last request usage"
        case .claudeCompactBoundary: return "after compaction"
        case .geminiUsageUpdate: return "Gemini request usage"
        case .unknown("compaction"): return "after compaction"
        case .unknown("fresh-session"): return "no requests yet"
        case .unknown(let raw): return "unknown (\(raw))"
        }
    }

    private static func freshnessLabel(_ freshness: AgentContextWindowFreshness) -> String {
        switch freshness {
        case .live: return "live"
        case .stale: return "stale"
        case .unknown(let raw): return "unknown (\(raw))"
        }
    }
}

private extension AgentRadialContextMeterPolicy {
    var validWarningThreshold: Double? {
        guard let warningThreshold, warningThreshold >= 0 else { return nil }
        if let criticalThreshold, criticalThreshold >= 0, warningThreshold > criticalThreshold { return nil }
        return warningThreshold
    }

    var validCriticalThreshold: Double? {
        guard let criticalThreshold, criticalThreshold >= 0 else { return nil }
        return criticalThreshold
    }

    var detailLabel: String {
        switch (validWarningThreshold, validCriticalThreshold) {
        case (nil, nil): return "warning/critical disabled"
        case (let warning?, let critical?): return "warning \(Int((warning * 100).rounded()))%, critical \(Int((critical * 100).rounded()))%"
        case (let warning?, nil): return "warning \(Int((warning * 100).rounded()))%, critical disabled"
        case (nil, let critical?): return "warning disabled, critical \(Int((critical * 100).rounded()))%"
        }
    }
}
