import ContinuumRevivedAgentContent
import ContinuumRevivedAgentUI
import Foundation

// Plan: .plans/03-transcript-rehydration.md (transcript rehydration on resume).
//
// When a managed-agent tile is restored across a relaunch the agent RECORD and
// the provider CONVERSATION both survive (continuity is derived from the agent
// id), but the desktop transcript is gone — it lived only in the view. This
// rehydrator reads the previous session's transcript from the provider's own
// session `.jsonl` and reconstructs the sequence of `AgentRuntimeEvent`s (plus
// the user's own prompts) that the tile's projection already knows how to
// render. No new content-rendering path: the same block renderers rebuild.
//
// DISPLAY-ONLY, NEVER RE-SYNC (I5). The provider translators
// (`PiEventTranslator`, `ClaudeEventTranslator`) DROP message bodies because
// their output crosses the companion sync boundary. Rehydration deliberately
// RESTORES bodies, so the reconstructed steps are for LOCAL display only: the
// supervisor seeds them into a display-history buffer the tile reads directly,
// never through `deliver`/`events(for:)`, so they are never re-published to the
// syncable activity timeline (`managedAgentActivityByAgent` /
// `ManagedAgentActivityBridge`). See `AgentSupervisor.seedRehydratedTranscript`.
//
// The pure parse (line-in → steps-out) is cross-platform and pinned in the
// matrix against fixtures captured live 2026-08-09. Only the file locate/read is
// macOS-gated: Core is shared with iOS, which has no filesystem-home APIs.

/// One reconstructed step of a prior conversation. A user prompt is not a
/// provider `AgentRuntimeEvent` (the projection routes prompts through
/// `appendUserPrompt`, and there is no user `ContentStreamKind`), so the two
/// cases are kept distinct and replayed through their matching projection seam.
public enum RehydratedTranscriptStep: Equatable, Sendable {
    case userPrompt(String)
    case event(AgentRuntimeEvent)
    /// TR-01 — the host-local side channel, replayed.
    ///
    /// A restored file change used to arrive as an `.itemStarted` and nothing
    /// else, so its card had no file list, no action and no counts, and printed
    /// "0 files · line counts unavailable" over an edit whose path was sitting
    /// in the session file being read. The observation is emitted immediately
    /// BEFORE the item it belongs to, exactly as claude's live translator does
    /// (the detail rides the same frame as the `tool_use` and the view parks it
    /// until the item starts).
    ///
    /// Replayed into the tile's detail store, never into the document: this is
    /// the same I5 boundary the live channel respects.
    case observation(AgentRuntimeObservation)
}

/// The reconstructed prior conversation, bounded and self-describing. `steps`
/// replay in order; `restoredMessageCount` counts the conversational messages
/// (user + assistant) actually kept; `omittedEarlier` is true when a cap or a
/// byte-truncated read dropped earlier history — surfaced in the boundary notice
/// so nothing is silently lost (AGENTS.md "no silent caps").
public struct RehydratedTranscript: Equatable, Sendable {
    public var steps: [RehydratedTranscriptStep]
    /// Source instants aligned with `steps`; nil means the log did not say.
    public var stepTimestamps: [Date?]
    public var restoredMessageCount: Int
    public var omittedEarlier: Bool

    public init(
        steps: [RehydratedTranscriptStep], restoredMessageCount: Int, omittedEarlier: Bool,
        stepTimestamps: [Date?] = []
    ) {
        self.steps = steps
        self.stepTimestamps = steps.indices.map { stepTimestamps.indices.contains($0) ? stepTimestamps[$0] : nil }
        self.restoredMessageCount = restoredMessageCount
        self.omittedEarlier = omittedEarlier
    }

    /// The boundary card that leads the rehydrated cards, so the restored
    /// history is legible and clearly separated from the live turns that append
    /// below it.
    public var boundaryNoticeText: String {
        let noun = restoredMessageCount == 1 ? "message" : "messages"
        let base = "Previous session — \(restoredMessageCount) \(noun) restored"
        return omittedEarlier ? base + " · earlier history not shown" : base
    }

    /// Convenience for tests: the events (dropping the user-prompt steps).
    public var events: [AgentRuntimeEvent] {
        steps.compactMap { if case let .event(event) = $0 { return event } else { return nil } }
    }
}

/// Caps on how much prior history a rehydrate replays. Session files reach
/// hundreds of messages; a bounded read keeps the tile responsive and the
/// off-main read cheap.
public struct RehydrationLimits: Equatable, Sendable {
    /// Most recent normalized messages kept (user/assistant/toolResult).
    public var maxMessages: Int
    /// Tail bytes read from the session file. A larger file is truncated and
    /// the truncation is surfaced (`omittedEarlier`).
    public var maxBytes: Int

    public init(maxMessages: Int = 80, maxBytes: Int = 512 * 1024) {
        self.maxMessages = maxMessages
        self.maxBytes = maxBytes
    }
}

/// Provider-neutral intermediate the two readers normalize into, so the
/// turn-boundary/cap assembly has exactly one definition.
struct NormalizedTranscriptMessage: Equatable {
    enum Role: Equatable { case userPrompt, assistant, toolResult, compaction }
    struct ToolCall: Equatable {
        var id: String
        var name: String
        var detail: String? = nil
        /// TR-01 — the same host-local file facts the LIVE translator publishes
        /// for this tool call (action, and counts when the session file carried
        /// enough to measure them). Replayed as an observation, never as
        /// document content.
        var fileChanges: [AgentToolDetailObservation.FileChange] = []
        /// The unabbreviated target, for the detail store's affected-file list.
        /// `fileChanges` paths are basenames by the time they cross the privacy
        /// boundary, so the card would otherwise lose the directory it needs to
        /// tell two `index.ts` apart.
        var absolutePath: String? = nil
        /// Every changed file's unabbreviated location, when the call changed
        /// more than one (a codex patch, a shell's made files); the first is
        /// `absolutePath`'s job otherwise.
        var affectedPaths: [String] = []
        /// The item's kind when its name alone would bucket it wrongly: a
        /// shell's made files are a file change, not a second command.
        var kind: ItemKind? = nil
        /// `array_message_agent`'s text, the one argument its live row carries
        /// (`AgentToolDetailObservation.messageTextKey`), so a restored row says
        /// what was sent too.
        var messageText: String? = nil
        /// claude's own `description` summary of the call ("Create outputs
        /// folder"), the sentence a LIVE row is titled with. The restored
        /// title otherwise carries the command, whose paths the detail
        /// store reads as a path-bearing tool name and flattens to "Tool".
        var summaryText: String? = nil
        /// A shell call's command, as the live row carries it (redacted, and
        /// absent when "Show shell commands in transcripts" is off). With no
        /// `description` it is what the row is drawn from.
        var commandText: String? = nil
    }

    var role: Role
    /// User prompt text, or the assistant's visible text.
    var text: String = ""
    /// Assistant reasoning ("thinking").
    var reasoning: String = ""
    /// Assistant tool calls, in order.
    var toolCalls: [ToolCall] = []
    /// Whether this normalized row represents a conversational message for the
    /// restored-count notice. Codex reasoning/tool rows are separate rollout
    /// records belonging to the assistant message, so they set this false.
    var countsAsMessage: Bool = true
    /// toolResult: which tool call it completes, and whether it failed.
    var toolCallId: String = ""
    var toolFailed: Bool = false
    /// toolResult: the file facts this result settles (a `Write` whose result says
    /// the file was created), replayed as the live stream does.
    var createdFileChanges: [AgentToolDetailObservation.FileChange] = []
    /// A shell call's made files as their own file-change item and its result,
    /// right after the shell's own: the live stream's shape, replayed.
    static func madeFiles(
        shellItemID: String, toolName: String, made: [AgentShellMadeFiles.Made]
    ) -> [NormalizedTranscriptMessage] {
        guard !made.isEmpty else { return [] }
        let id = AgentShellMadeFiles.itemID(forShellItem: shellItemID)
        return [
            .init(role: .assistant, toolCalls: [.init(
                id: id, name: toolName, fileChanges: made.map(\.fileChange),
                affectedPaths: made.map(\.url.path), kind: .fileChange)], countsAsMessage: false),
            .init(role: .toolResult, toolCallId: id),
        ]
    }

    /// B6.3 — compaction: pi's persisted `tokensBefore`, the one real field its
    /// session-file `compaction` entry carries (see `AgentCompactionPayload`'s
    /// doc comment for what it does not carry).
    var compactionTokensBefore: Int?
    var compactionTokensAfter: Int?
    var compactionAfterEstimated: Bool = false
    var compactionBoundaryID: String?
    var compactionTrigger: AgentCompactionTrigger = .unknown("")
    var compactionProvider: String?
    /// The source record instant, never the time the transcript was replayed.
    var timestamp: Date? = nil
}

public enum ManagedTranscriptRehydrator {
    /// The pi session id Array derives for an agent (mirrors
    /// `AgentSupervisor.sessionId(for:)`; the app-side witness cross-checks the
    /// two so they cannot drift). Pi names its session file `<ts>_<sessionId>.jsonl`.
    public static func piSessionId(forAgentUUID uuid: UUID) -> String {
        "array-agent-\(uuid.uuidString)"
    }

    /// The claude session id Array derives for an agent (mirrors
    /// `AgentSupervisor.claudeSessionId(for:)`). Claude names its session file
    /// `<sessionId>.jsonl` and validates UUID format, so the agent id itself IS
    /// the conversation id, lowercased.
    public static func claudeSessionId(forAgentUUID uuid: UUID) -> String {
        uuid.uuidString.lowercased()
    }

    /// Coarse tool → ItemKind buckets, matching `ClaudeEventTranslator`'s: the
    /// exact tool name rides `title`.
    static func itemKind(forTool tool: String) -> ItemKind {
        switch tool.lowercased() {
        // `apply_patch` is codex's file-change verb (and pi's alias for it).
        // Without it a RESTORED codex patch bucketed as a command and rendered
        // as a shell row rather than a change card.
        case "edit", "write", "multiedit", "notebookedit", "apply_patch", "applypatch":
            return .fileChange
        case "websearch", "webfetch":
            return .webSearch
        // Matching `ClaudeEventTranslator` means matching its `.subagent` case
        // too, or a REHYDRATED transcript buckets a delegation as a command
        // while the live one does not.
        case "agent", "task", "spawn_agent", "delegate_agent":
            return .subagent
        default:
            return .commandExecution
        }
    }

    /// Reconstructs a bounded, replayable transcript from normalized messages.
    /// One turn spans from an assistant reply up to the next user prompt, so the
    /// tool lifecycle stays inside its turn exactly as the live flow produces it.
    /// `now` is injectable because the replayed observations carry an observed
    /// instant, and a witness that compares whole step lists must be able to
    /// produce the same list twice.
    static func assemble(
        _ messages: [NormalizedTranscriptMessage],
        threadId: String,
        truncated: Bool,
        limits: RehydrationLimits,
        now: () -> Date = Date.init
    ) -> RehydratedTranscript {
        var kept = messages
        var omitted = truncated
        if kept.count > limits.maxMessages {
            kept = Array(kept.suffix(limits.maxMessages))
            omitted = true
        }

        var steps: [RehydratedTranscriptStep] = []
        var stepTimestamps: [Date?] = []
        var currentTimestamp: Date?
        var lastTurnTimestamp: Date?
        func append(_ step: RehydratedTranscriptStep) {
            steps.append(step)
            stepTimestamps.append(currentTimestamp)
        }
        var turnCounter = 0
        var openTurnId: String?
        var itemKinds: [String: ItemKind] = [:]
        var itemNames: [String: String] = [:]
        var messageCount = 0
        var compactionCounter = 0

        func closeTurn() {
            guard let turnId = openTurnId else { return }
            let nextTimestamp = currentTimestamp
            currentTimestamp = lastTurnTimestamp
            defer { currentTimestamp = nextTimestamp }
            append(.event(.turnCompleted(
                threadId: threadId, turnId: turnId, outcome: .completed, errorMessage: nil)))
            openTurnId = nil
        }
        func ensureTurn() -> String {
            if let turnId = openTurnId { return turnId }
            turnCounter += 1
            let turnId = "rehydrated-t\(turnCounter)"
            // This boundary is synthesized from an answer/tool record, not an
            // observed request start. A retained prompt already owns its clock;
            // if a cap dropped it, the original start must remain unknown.
            let recordTimestamp = currentTimestamp
            currentTimestamp = nil
            append(.event(.turnStarted(threadId: threadId, turnId: turnId)))
            currentTimestamp = recordTimestamp
            openTurnId = turnId
            return turnId
        }

        for message in kept {
            currentTimestamp = message.timestamp
            switch message.role {
            case .userPrompt:
                closeTurn()
                append(.userPrompt(message.text))
                if message.countsAsMessage { messageCount += 1 }
            case .assistant:
                lastTurnTimestamp = message.timestamp
                let turnId = ensureTurn()
                if !message.reasoning.isEmpty {
                    append(.event(.contentDelta(
                        threadId: threadId, turnId: turnId, streamKind: .reasoning, delta: message.reasoning)))
                }
                if !message.text.isEmpty {
                    append(.event(.contentDelta(
                        threadId: threadId, turnId: turnId, streamKind: .assistant, delta: message.text)))
                }
                for call in message.toolCalls {
                    let kind = call.kind ?? itemKind(forTool: call.name)
                    itemKinds[call.id] = kind
                    itemNames[call.id] = call.name
                    // Surface the command in the title so a rehydrated card reads
                    // "Bash · ls && cat …" instead of an opaque, contextless
                    // "Bash". Display-only (rehydration never re-syncs); the live
                    // translator keeps name-only for the I5 sync boundary.
                    //
                    // TR-01 — a FILE CHANGE is the exception: its path now rides
                    // the observations below and renders as the card's file row,
                    // so repeating it in the title printed the same absolute path
                    // twice on one card (and put it in the document, which the
                    // live path is careful never to do).
                    let title = (kind == .fileChange && !call.fileChanges.isEmpty) || call.summaryText != nil || call.commandText != nil
                        ? call.name
                        : (call.detail.map { "\(call.name) · \($0)" } ?? call.name)
                    // Before the item, mirroring the live claude frame order.
                    // Gated on `fileChanges`: this observation says "editing",
                    // so it may only describe a call that really changed a file.
                    // A restored Read carries `file_path` too and must not claim
                    // to have edited it.
                    if !call.fileChanges.isEmpty,
                       let path = call.absolutePath, (path as NSString).isAbsolutePath {
                        append(.observation(.toolActivity(
                            itemId: call.id,
                            activity: AgentObservedActivity(
                                operation: .editing,
                                targetPath: URL(fileURLWithPath: path).standardizedFileURL,
                                startedAt: now(),
                                updatedAt: now(),
                                evidenceSource: .toolEvent))))
                    }
                    if !call.fileChanges.isEmpty {
                        append(.observation(.toolDetail(
                            itemId: call.id,
                            detail: AgentToolDetailObservation(
                                phase: .started,
                                toolName: call.name,
                                fileChanges: call.fileChanges,
                                affectedFiles: call.affectedPaths
                                    .filter { ($0 as NSString).isAbsolutePath }
                                    .map { URL(fileURLWithPath: $0).standardizedFileURL },
                                observedAt: now()))))
                    }
                    // One observation, as the live frame sends it: a second
                    // started detail for the same item replaces the first's fields.
                    var detailFields: [(key: String, value: String)] = []
                    if let summary = call.summaryText { detailFields.append((key: "description", value: summary)) }
                    if let command = call.commandText {
                        detailFields.append((key: AgentToolDetailObservation.shellCommandKey, value: command))
                    }
                    if !detailFields.isEmpty {
                        append(.observation(.toolDetail(
                            itemId: call.id,
                            detail: AgentToolDetailObservation(
                                phase: .started,
                                toolName: call.name,
                                fields: detailFields,
                                observedAt: now()))))
                    }
                    if let messageText = call.messageText {
                        append(.observation(.toolDetail(
                            itemId: call.id,
                            detail: AgentToolDetailObservation(
                                phase: .started,
                                toolName: call.name,
                                fields: [(key: AgentToolDetailObservation.messageTextKey, value: messageText)],
                                observedAt: now()))))
                    }
                    append(.event(.itemStarted(
                        threadId: threadId, itemId: call.id, kind: kind, title: title)))
                }
                if message.countsAsMessage { messageCount += 1 }
            case .toolResult:
                lastTurnTimestamp = message.timestamp
                _ = ensureTurn()
                let kind = itemKinds[message.toolCallId] ?? .commandExecution
                if !message.createdFileChanges.isEmpty {
                    append(.observation(.toolDetail(
                        itemId: message.toolCallId,
                        detail: AgentToolDetailObservation(
                            phase: .started,
                            toolName: itemNames[message.toolCallId] ?? "Write",
                            fileChanges: message.createdFileChanges,
                            observedAt: now()))))
                }
                append(.event(.itemCompleted(
                    threadId: threadId,
                    itemId: message.toolCallId,
                    kind: kind,
                    status: message.toolFailed ? .failed : .completed)))
            case .compaction:
                // B6.3 — mirrors B6.2's claude compaction item exactly (same
                // ItemKind, same decodable title), so the same projection
                // logic renders it collapsed and attributed to the harness.
                // Not wrapped in a turn: like claude's compact_boundary, this
                // is a system-level boundary, not part of a turn's own work.
                compactionCounter += 1
                let itemID = message.compactionBoundaryID ?? "rehydrated-compaction-\(compactionCounter)"
                append(.event(.compactionChanged(
                    threadId: threadId,
                    event: AgentCompactionLifecycleEvent(
                        boundaryID: itemID,
                        phase: .succeeded,
                        trigger: message.compactionTrigger,
                        beforeTokens: message.compactionTokensBefore.map {
                            AgentCompactionTokenReading($0, precision: .exact)
                        },
                        afterTokens: message.compactionTokensAfter.map {
                            AgentCompactionTokenReading(
                                $0, precision: message.compactionAfterEstimated ? .estimated : .exact)
                        },
                        provider: message.compactionProvider ?? "provider"
                    ))))
                // The same title fields the live translators send, so a
                // restored boundary reads exactly as the live one did — "manual"
                // only when the log recorded the trigger, never guessed.
                let automatic: Bool? = {
                    switch message.compactionTrigger {
                    case .manual: return false
                    case .threshold, .overflowRecovery, .providerAutomatic: return true
                    case .unknown: return nil
                    }
                }()
                let title = AgentCompactionPayload.encodeTitle(
                    preTokens: message.compactionTokensBefore,
                    postTokens: message.compactionTokensAfter,
                    automaticCompaction: automatic,
                    provider: message.compactionProvider,
                    boundaryID: itemID,
                    trigger: {
                        if case .unknown = message.compactionTrigger { return nil }
                        return message.compactionTrigger.providerValue
                    }(),
                    postTokensEstimated: message.compactionTokensAfter == nil
                        ? nil : (message.compactionAfterEstimated ? true : nil))
                let compactionKind = ItemKind.compaction
                append(.event(.itemStarted(
                    threadId: threadId, itemId: itemID, kind: compactionKind, title: title)))
                append(.event(.itemCompleted(
                    threadId: threadId, itemId: itemID, kind: compactionKind, status: .completed)))
            }
        }
        closeTurn()

        return RehydratedTranscript(
            steps: steps, restoredMessageCount: messageCount, omittedEarlier: omitted,
            stepTimestamps: stepTimestamps)
    }

    // MARK: - JSON helper (cross-platform)

    /// Provider session envelopes use ISO 8601; Pi also retains epoch
    /// milliseconds on its message. Malformed/missing values stay unknown.
    static func timestamp(_ value: Any?) -> Date? {
        if let number = value as? NSNumber {
            let milliseconds = number.doubleValue
            return milliseconds.isFinite ? Date(timeIntervalSince1970: milliseconds / 1_000) : nil
        }
        guard let text = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    static func jsonObject(_ line: String) -> [String: Any]? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

#if os(macOS)

extension ManagedTranscriptRehydrator {
    /// Everything a rehydrate needs, resolved on the main thread by the
    /// supervisor and then read off it. Value types so it can cross to a
    /// background task.
    public struct Inputs: Sendable, Equatable {
        public var agentUUID: UUID
        public var cwd: String
        public var model: String
        public var harness: AgentHarness?
        public var claudeCLIAvailable: Bool
        public var homeURL: URL
        public var codexThreadId: String?
        public var codexHomeURL: URL
        public var limits: RehydrationLimits
        /// The claude session the agent adopted (`AgentRecord.providerSessionId`):
        /// a session moved in from another app, a fork, a `/clear`. nil reads
        /// the id Array derives from the agent.
        public var claudeSessionId: String?
        /// The helper results this agent received with files, placed back into
        /// the turns they landed in (`AgentHelperFiles.inject`).
        public var helperDeliveries: [AgentHelperFiles.Delivery]

        public init(
            agentUUID: UUID,
            cwd: String,
            model: String,
            harness: AgentHarness? = nil,
            claudeCLIAvailable: Bool,
            homeURL: URL,
            codexThreadId: String? = nil,
            codexHomeURL: URL? = nil,
            limits: RehydrationLimits = RehydrationLimits(),
            claudeSessionId: String? = nil,
            helperDeliveries: [AgentHelperFiles.Delivery] = []
        ) {
            self.agentUUID = agentUUID
            self.cwd = cwd
            self.model = model
            self.harness = harness
            self.claudeCLIAvailable = claudeCLIAvailable
            self.homeURL = homeURL
            self.codexThreadId = codexThreadId
            self.codexHomeURL = codexHomeURL
                ?? homeURL.appendingPathComponent(".codex", isDirectory: true)
            self.limits = limits
            self.claudeSessionId = claudeSessionId
            self.helperDeliveries = helperDeliveries
        }
    }

    /// Reads the previous session's transcript. Claude and Pi use Array-derived
    /// identities; Codex is accepted only when its session_meta exactly matches
    /// the persisted `codexThreadId`. The runner's preferred route wins when its
    /// proven file exists, preventing an older provider file from hiding the
    /// current conversation.
    ///
    /// Call OFF the main thread: session files run to hundreds of messages.
    public static func rehydrate(_ inputs: Inputs) -> RehydratedTranscript? {
        readTranscript(inputs).map { AgentHelperFiles.inject($0, deliveries: inputs.helperDeliveries) }
    }

    private static func readTranscript(_ inputs: Inputs) -> RehydratedTranscript? {
        let threadId = "rehydrated-\(inputs.agentUUID.uuidString)"
        let claudeURL = ClaudeSessionTranscriptReader.sessionFileURL(
            homeURL: inputs.homeURL,
            cwd: inputs.cwd,
            sessionId: inputs.claudeSessionId ?? claudeSessionId(forAgentUUID: inputs.agentUUID))
        let piURL = PiSessionTranscriptReader.locateSessionFile(
            homeURL: inputs.homeURL,
            cwd: inputs.cwd,
            sessionId: piSessionId(forAgentUUID: inputs.agentUUID))
        let codexURL = inputs.codexThreadId.flatMap {
            CodexSessionTranscriptReader.locateRollout(
                codexHomeURL: inputs.codexHomeURL, threadId: $0)
        }

        guard let harness = inputs.harness else { return nil }

        switch harness {
        case .claudeCode:
            return ClaudeSessionTranscriptReader.read(
                sessionFileURL: claudeURL, threadId: threadId, limits: inputs.limits)
        case .codex:
            guard let codexURL, let codexThreadId = inputs.codexThreadId else { return nil }
            return CodexSessionTranscriptReader.read(
                sessionFileURL: codexURL, threadId: codexThreadId, limits: inputs.limits)
        case .gemini:
            return nil
        case .pi:
            guard let piURL else { return nil }
            return PiSessionTranscriptReader.read(
                sessionFileURL: piURL, threadId: threadId, limits: inputs.limits)
        }
    }

    static func fileExists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    /// Reads the tail of a `.jsonl` file bounded to `maxBytes`, returning the
    /// lines and whether the file was larger than the window (a truncated read
    /// drops the first, partial line). Mirrors `ClaudeAgentStateReader`'s tail
    /// strategy.
    static func readTailLines(at url: URL, maxBytes: Int) -> (lines: [String], truncated: Bool) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return ([], false) }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let cap = UInt64(max(0, maxBytes))
        let truncated = size > cap
        let start = truncated ? size - cap : 0
        do {
            try handle.seek(toOffset: start)
            let data = try handle.readToEnd() ?? Data()
            guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return ([], truncated) }
            var lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            // A truncated read almost certainly cut the first line mid-way.
            if truncated, !text.hasPrefix("\n"), !lines.isEmpty {
                lines.removeFirst()
            }
            return (lines, truncated)
        } catch {
            return ([], truncated)
        }
    }
}

#endif  // os(macOS)
