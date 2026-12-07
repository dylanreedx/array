import ContinuumRevivedAgentUI
import Foundation

public struct AgentStatusEngine: Equatable, Sendable {
    public enum Signal: Equatable, Sendable {
        case explicit(AgentStatus)
        case terminalTitle(String)
        case outputActivity
        case promptObserved
    }

    public struct Configuration: Equatable, Sendable {
        public var workingHysteresis: TimeInterval
        public var staleTimeout: TimeInterval

        public init(workingHysteresis: TimeInterval = 5, staleTimeout: TimeInterval = 300) {
            self.workingHysteresis = workingHysteresis
            self.staleTimeout = staleTimeout
        }
    }

    public private(set) var status: AgentStatus
    public private(set) var statusUpdatedAt: Date
    private var explicitStatus: AgentStatus?
    private var explicitUpdatedAt: Date?
    private var inferredStatus: AgentStatus?
    private var inferredUpdatedAt: Date?
    private var lastSignalAt: Date
    private let configuration: Configuration

    public init(initialStatus: AgentStatus = .configuring, now: Date = Date(), configuration: Configuration = Configuration()) {
        self.status = initialStatus
        self.statusUpdatedAt = now
        self.lastSignalAt = now
        self.configuration = configuration
    }

    public mutating func ingest(_ signal: Signal, at now: Date = Date()) -> AgentStatus {
        switch signal {
        case .explicit(let explicit):
            lastSignalAt = now
            explicitStatus = explicit
            explicitUpdatedAt = now
        case .terminalTitle(let title):
            if let titleStatus = Self.statusInferred(fromTitle: title) {
                lastSignalAt = now
                inferredStatus = titleStatus
                inferredUpdatedAt = now
            }
        case .outputActivity:
            lastSignalAt = now
            if explicitStatus == nil {
                inferredStatus = .working
                inferredUpdatedAt = now
            }
        case .promptObserved:
            lastSignalAt = now
            if explicitStatus == nil {
                inferredStatus = .idle
                inferredUpdatedAt = now
            }
        }
        recompute(at: now)
        return status
    }

    public mutating func tick(at now: Date = Date()) -> AgentStatus {
        recompute(at: now)
        return status
    }

    /// Hook for a future `AgentMessageBus` subscriber to deliver an inbound
    /// message that updates status. The caller owns tile routing; this engine
    /// intentionally has no tile identity.
    public mutating func ingestBusMessage(_ message: AgentBusMessage, at now: Date = Date()) -> AgentStatus {
        switch message.payload {
        case .attentionChanged(_, let status):
            return ingest(.explicit(status), at: now)
        case .progressNote, .delegateTask:
            return self.status
        }
    }

    private mutating func recompute(at now: Date) {
        let next: AgentStatus
        if let explicitStatus {
            // Terminal/attention statuses are durable facts. Working is a
            // liveness claim and survives only while its explicit observer
            // evidence is fresh; unrelated inferred traffic cannot renew it.
            let explicitIsFresh = explicitUpdatedAt.map {
                now.timeIntervalSince($0) < configuration.staleTimeout
            } ?? false
            if explicitStatus == .working && !explicitIsFresh {
                next = .stale
            } else {
                next = explicitStatus
            }
        } else if now.timeIntervalSince(lastSignalAt) >= configuration.staleTimeout {
            next = .stale
        } else if let inferredStatus {
            if status == .working,
               inferredStatus == .idle,
               let inferredUpdatedAt,
               now.timeIntervalSince(inferredUpdatedAt) < configuration.workingHysteresis {
                next = .working
            } else {
                next = inferredStatus
            }
        } else {
            next = status
        }

        if next != status {
            status = next
            statusUpdatedAt = now
        }
    }

    public static func statusInferred(fromTitle title: String) -> AgentStatus? {
        let lowercased = title.lowercased()
        if lowercased.contains("needs attention") || lowercased.contains("waiting for input") || lowercased.contains("needs you") {
            return .needsAttention
        }
        if lowercased.contains("done") || lowercased.contains("complete") || lowercased.contains("completed") {
            return .done
        }
        if lowercased.contains("working") || lowercased.contains("running") || lowercased.contains("thinking") {
            return .working
        }
        if lowercased.contains("idle") || lowercased.contains("ready") {
            return .idle
        }
        return nil
    }
}

public struct StatusSignals: Equatable, Sendable {
    public var agentKind: AgentKind
    public var hasPendingApproval: Bool
    public var hasPendingUserInput: Bool
    public var hookBreadcrumbPresent: Bool
    public var hookBreadcrumbAge: TimeInterval?
    public var isError: Bool
    public var isStarting: Bool
    public var isRunning: Bool
    public var isCompleted: Bool
    public var engineStatus: AgentStatus

    public init(
        agentKind: AgentKind,
        hasPendingApproval: Bool = false,
        hasPendingUserInput: Bool = false,
        hookBreadcrumbPresent: Bool = false,
        hookBreadcrumbAge: TimeInterval? = nil,
        isError: Bool = false,
        isStarting: Bool = false,
        isRunning: Bool = false,
        isCompleted: Bool = false,
        engineStatus: AgentStatus = .idle
    ) {
        self.agentKind = agentKind
        self.hasPendingApproval = hasPendingApproval
        self.hasPendingUserInput = hasPendingUserInput
        self.hookBreadcrumbPresent = hookBreadcrumbPresent
        self.hookBreadcrumbAge = hookBreadcrumbAge
        self.isError = isError
        self.isStarting = isStarting
        self.isRunning = isRunning
        self.isCompleted = isCompleted
        self.engineStatus = engineStatus
    }
}

extension StatusSignals {
    public static let hookFreshnessWindow: TimeInterval = AgentStatusEngine.Configuration().staleTimeout
}

public func deriveAgentStatus(signals: StatusSignals) -> AgentStatus {
    if signals.hasPendingApproval {
        return .needsAttention
    }

    if signals.hasPendingUserInput {
        return .needsAttention
    }

    if signals.agentKind == .claude,
       signals.hookBreadcrumbPresent,
       let age = signals.hookBreadcrumbAge,
       age < StatusSignals.hookFreshnessWindow {
        return .needsAttention
    }

    if signals.isError {
        return .idle
    }

    if signals.isStarting {
        return .configuring
    }

    if signals.isRunning {
        return .working
    }

    if signals.isCompleted {
        return .done
    }

    if signals.engineStatus == .stale {
        return .stale
    }

    return .idle
}

public enum AgentSessionState: String, Codable, Equatable, Sendable {
    case starting
    case ready
    case running
    case waiting
    case stopped
    case error
}

public enum TurnOutcome: String, Codable, Equatable, Sendable {
    case completed
    case failed
    case interrupted
    case cancelled
}

/// What one timeline item IS.
///
/// **Decoding must never throw**, which is why this is hand-written rather than
/// a synthesized `String`-raw enum. These values are persisted in activity events
/// and cross to the companion, so a build that meets a kind a newer build wrote
/// used to fail the whole decode and lose the event — a data-loss bug wearing a
/// one-line diff. `AgentContextWindowFreshness` in this same file already solved
/// it this way; adding a case to the old shape would have reopened it.
public enum ItemKind: RawRepresentable, Codable, Equatable, Hashable, Sendable {
    case commandExecution
    case fileChange
    case mcpToolCall
    case webSearch
    case assistantMessage
    case reasoning
    case plan
    case error
    /// A child agent this item delegated to. claude spawns one through the
    /// `Agent` tool (formerly `Task`); pi and codex through `spawn_agent`. It is
    /// not a command execution, which is where `default:` used to send it.
    case subagent
    /// A context-compaction boundary: the point where the provider dropped
    /// earlier turns. It is a real kind, not a tool, and B6.2 shipped it as
    /// `.unknown("compaction")` only because an exhaustive switch sat behind a
    /// file that ticket could not edit — which is the opposite of why this enum
    /// was made lenient.
    case compaction
    /// A kind some other build knows and this one does not. Preserved verbatim
    /// so a round trip through an older build does not silently rewrite it.
    case unknown(String)

    public var rawValue: String {
        switch self {
        case .commandExecution: return "commandExecution"
        case .fileChange: return "fileChange"
        case .mcpToolCall: return "mcpToolCall"
        case .webSearch: return "webSearch"
        case .assistantMessage: return "assistantMessage"
        case .reasoning: return "reasoning"
        case .plan: return "plan"
        case .error: return "error"
        case .subagent: return "subagent"
        case .compaction: return "compaction"
        case let .unknown(raw): return raw
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "commandExecution": self = .commandExecution
        case "fileChange": self = .fileChange
        case "mcpToolCall": self = .mcpToolCall
        case "webSearch": self = .webSearch
        case "assistantMessage": self = .assistantMessage
        case "reasoning": self = .reasoning
        case "plan": self = .plan
        case "error": self = .error
        case "subagent": self = .subagent
        case "compaction": self = .compaction
        default: self = .unknown(rawValue)
        }
    }

    public init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum ItemStatus: String, Codable, Equatable, Sendable {
    case inProgress
    case completed
    case failed
    case declined
}

public enum ApprovalKind: String, Codable, Equatable, Sendable {
    case commandExecutionApproval
    case applyPatchApproval
    case toolUserInput
}

public enum ApprovalDecision: String, Codable, Equatable, Sendable {
    case accept
    case acceptForSession
    case decline
    case cancel
}

public enum ContentStreamKind: String, Codable, Equatable, Sendable {
    case assistant
    case reasoning
    case commandOutput
}

public struct UserInputQuestion: Codable, Equatable, Sendable {
    public var key: String
    public var prompt: String

    public init(key: String, prompt: String) {
        self.key = key
        self.prompt = prompt
    }
}

public struct TokenUsageSnapshot: Codable, Equatable, Sendable {
    public var inputTokens: Int
    public var outputTokens: Int
    public var totalCostUsd: Double?
    /// Optional stable accounting identity for per-message reporters (Pi).
    /// Context occupancy and cumulative session reporters do not require it.
    public var accountingObservationID: String?
    public var accountingInputTokens: Int?
    public var observedAt: Date?
    /// Claude's subagent-inclusive output for one result; `outputTokens` stays
    /// the main conversation's figure the meter has always shown.
    public var accountingOutputTokens: Int?
    /// The provider session a cumulative reporter's session was forked from
    /// (codex `forkedFromId`). Its total already contains the parent's.
    public var accountingForkedFrom: String?

    /// Counters by type, for local token telemetry (`.plans/116` part 14). A nil
    /// field is a type the provider did not report: unknown, never zero.
    /// `uncachedInput + cacheRead + cacheWrite` is the whole prompt.
    public struct TypedCounts: Codable, Equatable, Sendable {
        public var uncachedInput: Int?
        public var cacheRead: Int?
        public var cacheWrite: Int?
        public var output: Int?
        public init(uncachedInput: Int?, cacheRead: Int?, cacheWrite: Int?, output: Int?) {
            self.uncachedInput = uncachedInput; self.cacheRead = cacheRead
            self.cacheWrite = cacheWrite; self.output = output
        }
    }
    /// Same scope as the accounting figures above: Claude's result share
    /// (subagents included), or Codex's cumulative total for `accountingSession`.
    public var typedCounts: TypedCounts?
    /// Claude only: `typedCounts` split by the exact model id `modelUsage` names.
    public var typedCountsByModel: [String: TypedCounts]?
    /// Codex only: the provider thread whose cumulative total this is, and
    /// whether this process saw that thread start (its baseline is zero).
    public var accountingSession: String?
    public var accountingSessionStarted: Bool?
    /// Claude only: the run's per-message usage, de-duplicated by message id,
    /// equals the result's own `usage`. False means they disagree.
    public var accountingReconciled: Bool?
    /// The provider turn this usage belongs to (Claude's turn id, Codex's
    /// `turnId`), so a report that arrives after its turn ended is never
    /// charged to another turn.
    public var accountingTurn: String?
    /// Codex only: the model id the CLI named for this thread, when it did.
    public var accountingModel: String?
    /// A marker, not a report: this turn's usage is known to be partial, and
    /// why (`trailingFramesCut`: Codex frames after the turn were still unread
    /// when the runner's drain bound ended). Carries no counters.
    public var accountingIncomplete: String?

    public init(inputTokens: Int, outputTokens: Int, totalCostUsd: Double?, accountingObservationID: String? = nil,
                accountingInputTokens: Int? = nil, observedAt: Date? = nil, accountingOutputTokens: Int? = nil,
                accountingForkedFrom: String? = nil) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.totalCostUsd = totalCostUsd
        self.accountingObservationID = accountingObservationID
        self.accountingInputTokens = accountingInputTokens
        self.observedAt = observedAt
        self.accountingOutputTokens = accountingOutputTokens
        self.accountingForkedFrom = accountingForkedFrom
    }
}

public enum AgentContextWindowTelemetrySource: Equatable, Sendable, Codable {
    case piMessageUsage
    /// The `usage` block of a claude stream-json `result` event.
    ///
    /// COST ACCOUNTING ONLY, never occupancy. It sums every API request the run
    /// made — one agentic turn issues one request per tool round trip, and each
    /// re-reads the whole conversation from cache, so the summed cache counters
    /// are a multiple of what was ever in the model's context at once. Measured
    /// on the committed subagent capture: 51,671 summed against a real last-request
    /// prompt of 26,081, which is how the ring reached 348%.
    case claudeResultUsage
    /// The `usage` on a claude stream-json `assistant` frame from the MAIN
    /// conversation: one API response, so `input_tokens` + the two cache counters
    /// are exactly the prompt that request carried — the occupancy reading. A
    /// subagent's frame is a different conversation with its own context and is
    /// never this.
    case claudeAssistantUsage
    /// The `usage` block of a codex `turn.completed` event (per-turn aggregate;
    /// `input_tokens` is already the total, cache counters are a subset — not
    /// authoritative occupancy).
    case codexTurnUsage
    /// Codex's per-request usage: the rollout log's `event_msg/token_count`
    /// (`last_token_usage`, `model_context_window`) or app-server's
    /// `thread/tokenUsage/updated` (`last`, `modelContextWindow`) — the same
    /// `TokenUsageInfo` on two transports. The most recent model request and
    /// that request's provider-reported limit.
    case codexRolloutTokenCount
    case providerSessionStats
    /// claude's `system/compact_boundary` frame. `compact_metadata.post_tokens`
    /// is the conversation's size AFTER compaction — occupancy stated directly by
    /// the harness, not a per-turn aggregate to be summed. Without it the ring
    /// keeps showing the PRE-compaction percentage for the whole following
    /// interval: a number that is confidently wrong.
    case claudeCompactBoundary
    /// Gemini CLI ACP `usage_update`: per-request occupancy (`used`) and
    /// provider-stated `tokenLimit` (`size`).
    case geminiUsageUpdate
    case unknown(String)

    public var isAuthoritativeForContextOccupancy: Bool {
        switch self {
        case .providerSessionStats, .codexRolloutTokenCount, .claudeCompactBoundary, .geminiUsageUpdate:
            return true
        case .piMessageUsage, .claudeResultUsage, .claudeAssistantUsage, .codexTurnUsage, .unknown:
            return false
        }
    }

    private var encodedValue: String {
        switch self {
        case .piMessageUsage: return "piMessageUsage"
        case .claudeResultUsage: return "claudeResultUsage"
        case .claudeAssistantUsage: return "claudeAssistantUsage"
        case .codexTurnUsage: return "codexTurnUsage"
        case .codexRolloutTokenCount: return "codexRolloutTokenCount"
        case .providerSessionStats: return "providerSessionStats"
        case .claudeCompactBoundary: return "claudeCompactBoundary"
        case .geminiUsageUpdate: return "geminiUsageUpdate"
        case .unknown(let raw): return raw
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "piMessageUsage": self = .piMessageUsage
        case "claudeResultUsage": self = .claudeResultUsage
        case "claudeAssistantUsage": self = .claudeAssistantUsage
        case "codexTurnUsage": self = .codexTurnUsage
        case "codexRolloutTokenCount": self = .codexRolloutTokenCount
        case "providerSessionStats": self = .providerSessionStats
        case "claudeCompactBoundary": self = .claudeCompactBoundary
        case "geminiUsageUpdate": self = .geminiUsageUpdate
        default: self = .unknown(raw)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(encodedValue)
    }
}

public enum AgentContextWindowFreshness: Equatable, Sendable, Codable {
    case live
    case stale
    case unknown(String)

    private var encodedValue: String {
        switch self {
        case .live: return "live"
        case .stale: return "stale"
        case .unknown(let raw): return raw
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "live": self = .live
        case "stale": self = .stale
        default: self = .unknown(raw)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(encodedValue)
    }
}

public enum AgentCompactionPhase: String, Codable, Equatable, Sendable {
    case requested
    case running
    case succeeded
    case failed
    case cancelled
    case indeterminate
}

public enum AgentCompactionTrigger: Codable, Equatable, Sendable {
    case manual
    case threshold
    case overflowRecovery
    case providerAutomatic
    case unknown(String)

    public init(providerValue: String?) {
        guard let raw = providerValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            self = .unknown("")
            return
        }
        switch raw.lowercased() {
        case "manual": self = .manual
        case "threshold", "auto", "automatic": self = .threshold
        case "overflow", "overflowrecovery", "overflow_recovery", "overflow-recovery": self = .overflowRecovery
        case "providerautomatic", "provider_automatic", "provider-automatic": self = .providerAutomatic
        default: self = .unknown(raw)
        }
    }

    public init(from decoder: Decoder) throws {
        self.init(providerValue: try decoder.singleValueContainer().decode(String.self))
    }

    public var providerValue: String {
        switch self {
        case .manual: "manual"
        case .threshold: "threshold"
        case .overflowRecovery: "overflowRecovery"
        case .providerAutomatic: "providerAutomatic"
        case .unknown(let raw): raw
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(providerValue)
    }
}

public enum AgentCompactionTokenPrecision: String, Codable, Equatable, Sendable {
    case exact
    case estimated
}

public struct AgentCompactionTokenReading: Codable, Equatable, Sendable {
    public var value: Int
    public var precision: AgentCompactionTokenPrecision

    public init(_ value: Int, precision: AgentCompactionTokenPrecision) {
        self.value = value
        self.precision = precision
    }
}

public struct AgentAutomaticCompactionPolicy: Codable, Equatable, Sendable {
    public var enabled: Bool?
    public var thresholdTokens: Int?
    public var thresholdScope: String?

    public init(enabled: Bool? = nil, thresholdTokens: Int? = nil, thresholdScope: String? = nil) {
        self.enabled = enabled
        self.thresholdTokens = thresholdTokens
        self.thresholdScope = thresholdScope
    }
}

public struct AgentCompactionLifecycleEvent: Codable, Equatable, Sendable {
    public var operationID: UUID?
    public var boundaryID: String?
    public var phase: AgentCompactionPhase
    public var trigger: AgentCompactionTrigger
    public var beforeTokens: AgentCompactionTokenReading?
    public var afterTokens: AgentCompactionTokenReading?
    public var provider: String
    public var errorMessage: String?
    public var willRetryInterruptedTurn: Bool?
    public var observedAt: Date

    public init(
        operationID: UUID? = nil,
        boundaryID: String? = nil,
        phase: AgentCompactionPhase,
        trigger: AgentCompactionTrigger,
        beforeTokens: AgentCompactionTokenReading? = nil,
        afterTokens: AgentCompactionTokenReading? = nil,
        provider: String,
        errorMessage: String? = nil,
        willRetryInterruptedTurn: Bool? = nil,
        observedAt: Date = Date()
    ) {
        self.operationID = operationID
        self.boundaryID = boundaryID
        self.phase = phase
        self.trigger = trigger
        self.beforeTokens = beforeTokens
        self.afterTokens = afterTokens
        self.provider = provider
        self.errorMessage = errorMessage
        self.willRetryInterruptedTurn = willRetryInterruptedTurn
        self.observedAt = observedAt
    }
}

public struct AgentCompactionRequest: Equatable, Sendable {
    public var operationID: UUID
    public var focus: String?

    public init(operationID: UUID = UUID(), focus: String? = nil) {
        self.operationID = operationID
        self.focus = focus
    }
}

public struct AgentCompactionJournal: Codable, Equatable, Sendable {
    public var operationID: UUID
    public var boundaryID: String?
    public var phase: AgentCompactionPhase
    public var startedAt: Date
    public var errorMessage: String?

    public init(
        operationID: UUID,
        boundaryID: String? = nil,
        phase: AgentCompactionPhase,
        startedAt: Date,
        errorMessage: String? = nil
    ) {
        self.operationID = operationID
        self.boundaryID = boundaryID
        self.phase = phase
        self.startedAt = startedAt
        self.errorMessage = errorMessage
    }
}

public struct AgentCompactionCapabilities: Equatable, Sendable {
    public var supportsManual: Bool
    public var supportsFocus: Bool
    public var unavailableReason: String?
    public var automaticPolicy: AgentAutomaticCompactionPolicy?

    public init(
        supportsManual: Bool,
        supportsFocus: Bool = false,
        unavailableReason: String? = nil,
        automaticPolicy: AgentAutomaticCompactionPolicy? = nil
    ) {
        self.supportsManual = supportsManual
        self.supportsFocus = supportsFocus
        self.unavailableReason = unavailableReason
        self.automaticPolicy = automaticPolicy
    }
}

public struct AgentContextWindowSnapshot: Codable, Equatable, Sendable {
    public var usedTokens: Int?
    public var maxTokens: Int?
    public var windowResolutionSource: AgentContextWindowResolutionSource?
    public var contextModel: String?
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var cacheReadTokens: Int?
    public var cacheWriteTokens: Int?
    public var totalProcessedTokens: Int?
    public var totalCostUsd: Double?
    /// What `totalCostUsd` is: a metered charge or a list-price estimate.
    /// Optional because a snapshot carrying no cost carries no basis either.
    public var costBasis: AgentCostBasis?
    public var automaticCompaction: Bool?
    public var contextEpoch: UInt64?
    public var automaticCompactionPolicy: AgentAutomaticCompactionPolicy?
    /// `usedTokens` is the provider's ESTIMATE (pi's `estimatedTokensAfter`),
    /// not a count; the meter marks it "≈". Nil means a measured count.
    public var usedTokensEstimated: Bool?
    /// A compaction is running: `usedTokens` is the last reading from BEFORE it,
    /// kept on screen dimmed until the boundary replaces it. Never persisted.
    public var compacting: Bool?
    public var observedAt: Date
    public var source: AgentContextWindowTelemetrySource
    public var freshness: AgentContextWindowFreshness

    public init(
        usedTokens: Int? = nil,
        maxTokens: Int? = nil,
        windowResolutionSource: AgentContextWindowResolutionSource? = nil,
        contextModel: String? = nil,
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        cacheReadTokens: Int? = nil,
        cacheWriteTokens: Int? = nil,
        totalProcessedTokens: Int? = nil,
        totalCostUsd: Double? = nil,
        costBasis: AgentCostBasis? = nil,
        automaticCompaction: Bool? = nil,
        contextEpoch: UInt64? = nil,
        automaticCompactionPolicy: AgentAutomaticCompactionPolicy? = nil,
        usedTokensEstimated: Bool? = nil,
        compacting: Bool? = nil,
        observedAt: Date,
        source: AgentContextWindowTelemetrySource,
        freshness: AgentContextWindowFreshness
    ) {
        self.usedTokens = usedTokens
        self.maxTokens = maxTokens
        self.windowResolutionSource = windowResolutionSource
        self.contextModel = contextModel
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.totalProcessedTokens = totalProcessedTokens
        self.totalCostUsd = totalCostUsd
        self.costBasis = costBasis
        self.automaticCompaction = automaticCompaction
        self.contextEpoch = contextEpoch
        self.automaticCompactionPolicy = automaticCompactionPolicy
        self.usedTokensEstimated = usedTokensEstimated
        self.compacting = compacting
        self.observedAt = observedAt
        self.source = source
        self.freshness = freshness
    }

    public var occupancyFraction: Double? {
        guard source.isAuthoritativeForContextOccupancy,
              let usedTokens,
              let maxTokens,
              usedTokens >= 0,
              maxTokens > 0
        else { return nil }
        return Double(usedTokens) / Double(maxTokens)
    }

    public var occupancyPercentage: Double? {
        occupancyFraction.map { $0 * 100 }
    }
}

public struct AgentSession: Codable, Equatable, Sendable {
    public var threadId: String
    public var providerSessionId: String?

    public init(threadId: String, providerSessionId: String?) {
        self.threadId = threadId
        self.providerSessionId = providerSessionId
    }
}

public struct AgentSessionStartInput: Codable, Equatable, Sendable {
    public var cwd: String
    public var systemPrompt: String?
    public var env: [String: String]
    public var resumeThreadId: String?

    public init(cwd: String, systemPrompt: String? = nil, env: [String: String] = [:], resumeThreadId: String? = nil) {
        self.cwd = cwd
        self.systemPrompt = systemPrompt
        self.env = env
        self.resumeThreadId = resumeThreadId
    }
}

public struct AgentSendTurnInput: Equatable, Sendable {
    public var threadId: String
    public var prompt: AgentPrompt

    /// Text-only compatibility for the existing adapter contract.
    public var text: String {
        get { prompt.text }
        set { prompt.text = newValue }
    }

    public init(threadId: String, prompt: AgentPrompt) {
        self.threadId = threadId
        self.prompt = prompt
    }

    public init(threadId: String, text: String) {
        self.init(threadId: threadId, prompt: AgentPrompt(text))
    }
}

public struct AgentTurnStartResult: Codable, Equatable, Sendable {
    public var turnId: String

    public init(turnId: String) {
        self.turnId = turnId
    }
}

public struct UserInputAnswers: Codable, Equatable, Sendable {
    public var answers: [String: String]

    public init(answers: [String: String]) {
        self.answers = answers
    }
}

public enum AgentRuntimeEvent: Codable, Equatable, Sendable {
    case sessionStateChanged(AgentSessionState)
    case turnStarted(threadId: String, turnId: String)
    case turnCompleted(threadId: String, turnId: String, outcome: TurnOutcome, errorMessage: String?) // [BODY]
    case itemStarted(threadId: String, itemId: String, kind: ItemKind, title: String?) // [BODY]
    case itemCompleted(threadId: String, itemId: String, kind: ItemKind, status: ItemStatus)
    case contentDelta(threadId: String, turnId: String, streamKind: ContentStreamKind, delta: String) // [BODY]
    case requestOpened(threadId: String, requestId: String, kind: ApprovalKind)
    case requestResolved(threadId: String, requestId: String, decision: String)
    case userInputRequested(threadId: String, requestId: String, questions: [UserInputQuestion])
    case userInputResolved(threadId: String, requestId: String)
    case semanticSignal(threadId: String, itemId: String, kind: AgentSemanticSignalKind)
    case tokenUsageUpdated(threadId: String, snapshot: TokenUsageSnapshot)
    case contextWindowUpdated(threadId: String, snapshot: AgentContextWindowSnapshot)
    case compactionChanged(threadId: String, event: AgentCompactionLifecycleEvent)
    /// Safe semantic identity for a child created by a local or provider spawn.
    /// Prompt/tool arguments are deliberately absent.
    case childAgentSpawned(threadId: String, childAgentID: UUID, parentAgentID: UUID, displayName: String, sourceItemID: String?, provider: String, spawnedAt: Date)
    case runtimeError(threadId: String?, message: String) // [BODY]

    private enum CodingKeys: String, CodingKey {
        case type
        case state
        case threadId
        case turnId
        case outcome
        case errorMessage
        case itemId
        case kind
        case title
        case status
        case streamKind
        case delta
        case requestId
        case decision
        case questions
        case semanticKind
        case snapshot
        case compactionEvent
        case message
        case childAgentID
        case parentAgentID
        case displayName
        case sourceItemID
        case provider
        case spawnedAt
    }

    private enum Discriminator: String, Codable {
        case sessionStateChanged
        case turnStarted
        case turnCompleted
        case itemStarted
        case itemCompleted
        case contentDelta
        case requestOpened
        case requestResolved
        case userInputRequested
        case userInputResolved
        case semanticSignal
        case tokenUsageUpdated
        case contextWindowUpdated
        case compactionChanged
        case childAgentSpawned
        case runtimeError
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Discriminator.self, forKey: .type) {
        case .sessionStateChanged:
            self = .sessionStateChanged(try container.decode(AgentSessionState.self, forKey: .state))
        case .turnStarted:
            self = .turnStarted(
                threadId: try container.decode(String.self, forKey: .threadId),
                turnId: try container.decode(String.self, forKey: .turnId)
            )
        case .turnCompleted:
            self = .turnCompleted(
                threadId: try container.decode(String.self, forKey: .threadId),
                turnId: try container.decode(String.self, forKey: .turnId),
                outcome: try container.decode(TurnOutcome.self, forKey: .outcome),
                errorMessage: try container.decodeIfPresent(String.self, forKey: .errorMessage)
            )
        case .itemStarted:
            self = .itemStarted(
                threadId: try container.decode(String.self, forKey: .threadId),
                itemId: try container.decode(String.self, forKey: .itemId),
                kind: try container.decode(ItemKind.self, forKey: .kind),
                title: try container.decodeIfPresent(String.self, forKey: .title)
            )
        case .itemCompleted:
            self = .itemCompleted(
                threadId: try container.decode(String.self, forKey: .threadId),
                itemId: try container.decode(String.self, forKey: .itemId),
                kind: try container.decode(ItemKind.self, forKey: .kind),
                status: try container.decode(ItemStatus.self, forKey: .status)
            )
        case .contentDelta:
            self = .contentDelta(
                threadId: try container.decode(String.self, forKey: .threadId),
                turnId: try container.decode(String.self, forKey: .turnId),
                streamKind: try container.decode(ContentStreamKind.self, forKey: .streamKind),
                delta: try container.decode(String.self, forKey: .delta)
            )
        case .requestOpened:
            self = .requestOpened(
                threadId: try container.decode(String.self, forKey: .threadId),
                requestId: try container.decode(String.self, forKey: .requestId),
                kind: try container.decode(ApprovalKind.self, forKey: .kind)
            )
        case .requestResolved:
            self = .requestResolved(
                threadId: try container.decode(String.self, forKey: .threadId),
                requestId: try container.decode(String.self, forKey: .requestId),
                decision: try container.decode(String.self, forKey: .decision)
            )
        case .userInputRequested:
            self = .userInputRequested(
                threadId: try container.decode(String.self, forKey: .threadId),
                requestId: try container.decode(String.self, forKey: .requestId),
                questions: try container.decode([UserInputQuestion].self, forKey: .questions)
            )
        case .userInputResolved:
            self = .userInputResolved(
                threadId: try container.decode(String.self, forKey: .threadId),
                requestId: try container.decode(String.self, forKey: .requestId)
            )
        case .semanticSignal:
            self = .semanticSignal(
                threadId: try container.decode(String.self, forKey: .threadId),
                itemId: try container.decode(String.self, forKey: .itemId),
                kind: try container.decode(AgentSemanticSignalKind.self, forKey: .semanticKind)
            )
        case .tokenUsageUpdated:
            self = .tokenUsageUpdated(
                threadId: try container.decode(String.self, forKey: .threadId),
                snapshot: try container.decode(TokenUsageSnapshot.self, forKey: .snapshot)
            )
        case .contextWindowUpdated:
            self = .contextWindowUpdated(
                threadId: try container.decode(String.self, forKey: .threadId),
                snapshot: try container.decode(AgentContextWindowSnapshot.self, forKey: .snapshot)
            )
        case .compactionChanged:
            self = .compactionChanged(
                threadId: try container.decode(String.self, forKey: .threadId),
                event: try container.decode(AgentCompactionLifecycleEvent.self, forKey: .compactionEvent)
            )
        case .childAgentSpawned:
            self = .childAgentSpawned(
                threadId: try container.decode(String.self, forKey: .threadId),
                childAgentID: try container.decode(UUID.self, forKey: .childAgentID),
                parentAgentID: try container.decode(UUID.self, forKey: .parentAgentID),
                displayName: try container.decode(String.self, forKey: .displayName),
                sourceItemID: try container.decodeIfPresent(String.self, forKey: .sourceItemID),
                provider: try container.decode(String.self, forKey: .provider),
                spawnedAt: try container.decode(Date.self, forKey: .spawnedAt)
            )
        case .runtimeError:
            self = .runtimeError(
                threadId: try container.decodeIfPresent(String.self, forKey: .threadId),
                message: try container.decode(String.self, forKey: .message)
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .sessionStateChanged(let state):
            try container.encode(Discriminator.sessionStateChanged, forKey: .type)
            try container.encode(state, forKey: .state)
        case .turnStarted(let threadId, let turnId):
            try container.encode(Discriminator.turnStarted, forKey: .type)
            try container.encode(threadId, forKey: .threadId)
            try container.encode(turnId, forKey: .turnId)
        case .turnCompleted(let threadId, let turnId, let outcome, let errorMessage):
            try container.encode(Discriminator.turnCompleted, forKey: .type)
            try container.encode(threadId, forKey: .threadId)
            try container.encode(turnId, forKey: .turnId)
            try container.encode(outcome, forKey: .outcome)
            try container.encodeIfPresent(errorMessage, forKey: .errorMessage)
        case .itemStarted(let threadId, let itemId, let kind, let title):
            try container.encode(Discriminator.itemStarted, forKey: .type)
            try container.encode(threadId, forKey: .threadId)
            try container.encode(itemId, forKey: .itemId)
            try container.encode(kind, forKey: .kind)
            try container.encodeIfPresent(title, forKey: .title)
        case .itemCompleted(let threadId, let itemId, let kind, let status):
            try container.encode(Discriminator.itemCompleted, forKey: .type)
            try container.encode(threadId, forKey: .threadId)
            try container.encode(itemId, forKey: .itemId)
            try container.encode(kind, forKey: .kind)
            try container.encode(status, forKey: .status)
        case .contentDelta(let threadId, let turnId, let streamKind, let delta):
            try container.encode(Discriminator.contentDelta, forKey: .type)
            try container.encode(threadId, forKey: .threadId)
            try container.encode(turnId, forKey: .turnId)
            try container.encode(streamKind, forKey: .streamKind)
            try container.encode(delta, forKey: .delta)
        case .requestOpened(let threadId, let requestId, let kind):
            try container.encode(Discriminator.requestOpened, forKey: .type)
            try container.encode(threadId, forKey: .threadId)
            try container.encode(requestId, forKey: .requestId)
            try container.encode(kind, forKey: .kind)
        case .requestResolved(let threadId, let requestId, let decision):
            try container.encode(Discriminator.requestResolved, forKey: .type)
            try container.encode(threadId, forKey: .threadId)
            try container.encode(requestId, forKey: .requestId)
            try container.encode(decision, forKey: .decision)
        case .userInputRequested(let threadId, let requestId, let questions):
            try container.encode(Discriminator.userInputRequested, forKey: .type)
            try container.encode(threadId, forKey: .threadId)
            try container.encode(requestId, forKey: .requestId)
            try container.encode(questions, forKey: .questions)
        case .userInputResolved(let threadId, let requestId):
            try container.encode(Discriminator.userInputResolved, forKey: .type)
            try container.encode(threadId, forKey: .threadId)
            try container.encode(requestId, forKey: .requestId)
        case .semanticSignal(let threadId, let itemId, let kind):
            try container.encode(Discriminator.semanticSignal, forKey: .type)
            try container.encode(threadId, forKey: .threadId)
            try container.encode(itemId, forKey: .itemId)
            try container.encode(kind, forKey: .semanticKind)
        case .tokenUsageUpdated(let threadId, let snapshot):
            try container.encode(Discriminator.tokenUsageUpdated, forKey: .type)
            try container.encode(threadId, forKey: .threadId)
            try container.encode(snapshot, forKey: .snapshot)
        case .contextWindowUpdated(let threadId, let snapshot):
            try container.encode(Discriminator.contextWindowUpdated, forKey: .type)
            try container.encode(threadId, forKey: .threadId)
            try container.encode(snapshot, forKey: .snapshot)
        case .compactionChanged(let threadId, let event):
            try container.encode(Discriminator.compactionChanged, forKey: .type)
            try container.encode(threadId, forKey: .threadId)
            try container.encode(event, forKey: .compactionEvent)
        case let .childAgentSpawned(threadId, childAgentID, parentAgentID, displayName, sourceItemID, provider, spawnedAt):
            try container.encode(Discriminator.childAgentSpawned, forKey: .type)
            try container.encode(threadId, forKey: .threadId)
            try container.encode(childAgentID, forKey: .childAgentID)
            try container.encode(parentAgentID, forKey: .parentAgentID)
            try container.encode(displayName, forKey: .displayName)
            try container.encodeIfPresent(sourceItemID, forKey: .sourceItemID)
            try container.encode(provider, forKey: .provider)
            try container.encode(spawnedAt, forKey: .spawnedAt)
        case .runtimeError(let threadId, let message):
            try container.encode(Discriminator.runtimeError, forKey: .type)
            try container.encodeIfPresent(threadId, forKey: .threadId)
            try container.encode(message, forKey: .message)
        }
    }
}

public protocol AgentAdapter: Sendable {
    var providerKind: AgentKind { get }
    func startSession(_ input: AgentSessionStartInput) async throws -> AgentSession
    /// Sends a new user turn or steers an already-running turn, depending on adapter state.
    func sendTurn(_ input: AgentSendTurnInput) async throws -> AgentTurnStartResult
    func interruptTurn(threadId: String, turnId: String?) async throws
    func stopSession(threadId: String) async throws
    func respondToRequest(threadId: String, requestId: String, decision: ApprovalDecision) async throws
    func respondToUserInput(threadId: String, requestId: String, answers: UserInputAnswers) async throws
    func hasSession(threadId: String) async -> Bool
    var events: AsyncStream<AgentRuntimeEvent> { get }
}

public func deriveStatusSignals(
    from events: [AgentRuntimeEvent],
    threadId: String,
    engineStatus: AgentStatus
) -> StatusSignals {
    var sessionState: AgentSessionState = .ready
    var latestTurnOutcome: TurnOutcome?
    var pendingApprovalIds = Set<String>()
    var pendingUserInputIds = Set<String>()

    for event in events {
        switch event {
        case .sessionStateChanged(let state):
            sessionState = state
            if state == .stopped || state == .error {
                pendingApprovalIds.removeAll()
                pendingUserInputIds.removeAll()
            }
        case .turnStarted(let tid, _) where tid == threadId:
            latestTurnOutcome = nil
            // A persistent session reports `running` once, so a follow-up turn
            // arrives while the last state is still the previous turn's `ready`.
            sessionState = .running
        case .turnCompleted(let tid, _, let outcome, _) where tid == threadId:
            latestTurnOutcome = outcome
            // A request still open in replay died with its turn; the live request
            // table is cleared the same way on terminal delivery.
            pendingApprovalIds.removeAll()
            pendingUserInputIds.removeAll()
        case .requestOpened(let tid, let requestId, _) where tid == threadId:
            pendingApprovalIds.insert(requestId)
        case .requestResolved(let tid, let requestId, _) where tid == threadId:
            pendingApprovalIds.remove(requestId)
        case .userInputRequested(let tid, let requestId, _) where tid == threadId:
            pendingUserInputIds.insert(requestId)
        case .userInputResolved(let tid, let requestId) where tid == threadId:
            pendingUserInputIds.remove(requestId)
        default:
            break
        }
    }

    let latestTurnIsTerminal = latestTurnOutcome != nil

    return StatusSignals(
        agentKind: .managed,
        hasPendingApproval: !pendingApprovalIds.isEmpty,
        hasPendingUserInput: !pendingUserInputIds.isEmpty,
        hookBreadcrumbPresent: false,
        hookBreadcrumbAge: nil,
        isError: sessionState == .error || latestTurnOutcome == .failed,
        isStarting: sessionState == .starting,
        isRunning: !latestTurnIsTerminal
            && (sessionState == .running || sessionState == .waiting),
        isCompleted: latestTurnOutcome == .completed,
        engineStatus: engineStatus
    )
}
