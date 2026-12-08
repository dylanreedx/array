import ContinuumRevivedAgentContent
import Foundation

// Plan: .plans/01-provider-cli-backends.md (claude CLI backend, first slice).
//
// The PURE half of the claude adapter. Translates Claude Code's headless
// stream-json output (`claude -p --output-format stream-json --verbose
// --include-partial-messages`, verified live against claude 2.1.226 on
// 2026-08-09) into the normalized `AgentRuntimeEvent` the managed-agent tile
// already consumes. No process management here (that is ClaudeAgentRunner,
// the impure half) — line-in → events-out, exhaustively pinned in the matrix
// against the captured schema.
//
// I5 by construction, same as PiEventTranslator: `AgentRuntimeEvent` has no
// field for a cwd, a tool argument, or a tool result body, so mapping into it
// *drops* claude's sensitive payloads (init.cwd, tool_use.input,
// tool_result.content, assistant text bodies — text reaches the tile only as
// the deltas the user is meant to see). Tool items carry only the tool NAME.
// Proven in `runClaudeAgentBackendChecks`.
//
// Claude gives no turn ids either, and unlike pi its thread id (our minted
// session UUID) is STABLE across processes — so synthesized turn ids are
// salted with a per-process `runToken`, or a second prompt's stream would
// collide with the first prompt's turn and merge transcript cards.
//
// Sub-agent frames (`parent_tool_use_id` != null) are skipped everywhere:
// the top-level Task tool item already represents them, and interleaving a
// sub-agent's text into the main stream would garble the transcript.
public struct ClaudeEventTranslator {
    private var threadId: String = "claude-unknown"
    private let runToken: String
    private var turnCounter: Int = 0
    private var currentTurnId: String
    /// tool_use id → kind, so the matching tool_result completes with the
    /// same kind the start event carried.
    private var itemKinds: [String: ItemKind] = [:]
    private var openMainToolCalls: Set<String> = []
    var hasOpenToolCalls: Bool { !openMainToolCalls.isEmpty }
    private var semanticSignalsByItemID: [String: Set<AgentSemanticSignalKind>] = [:]
    private var seenItemIds = Set<String>()
    /// Tool-use ids of SHELL calls, so their results are read for an exit code
    /// and outcome. `itemKinds` cannot say: every unknown tool is
    /// `.commandExecution` there.
    private var shellToolUseIDs = Set<String>()
    /// A main-conversation shell call's command, directory and start, until its
    /// result: the files it NAMES are checked then (`AgentShellMadeFiles`). Only
    /// the made files' locations leave, on the host-local channel.
    private var shellCalls: [String: (command: String, directory: URL?, startedAt: Date)] = [:]
    /// A claude `Write`'s file facts, by tool_use id, until its result says whether
    /// the file was created or overwritten (the call alone cannot know).
    private var writeFileChanges: [String: (fields: [(key: String, value: String)], changes: [AgentToolDetailObservation.FileChange])] = [:]
    private var browserToolUseIDs = Set<String>()
    /// Every Claude child this SESSION has opened and not yet closed. Owned by
    /// the runner, not by one turn: a background child outlives the result
    /// that launched it, and the runner builds a fresh translator on every
    /// `init`, so it hands this roster from one translator to the next.
    public var subagents = ClaudeSubagentRoster()
    /// B6.2 — a compaction boundary has no tool_use id of its own, so this
    /// mints a stable-enough one for the item's begin/finish pair.
    private var compactionCounter: Int = 0
    /// The prompt counters of the most recent MAIN-conversation assistant frame
    /// in this run — the occupancy reading, carried so the `result` event can
    /// close a turn with a real number instead of the run's summed one. A
    /// translator is built per run, so there is nothing to reset: an empty value
    /// means this run has produced no assistant response yet, and in that state
    /// the result publishes no occupancy at all.
    private var lastMainThreadPromptUsage: (input: Int?, cacheRead: Int?, cacheWrite: Int?)?
    /// The bare model id `system/init` reported — the key of this run's entry in
    /// `result.modelUsage`, where claude states the model's context window.
    private var model: String?
    /// This turn's usage stop, from the CLI's error-tagged assistant frame
    /// ("You've hit your 5-hour limit · resets 6:20pm (America/Toronto)") or
    /// a `rate_limit_event` whose status is `rejected`.
    private var pendingUsageLimitLine: String?
    private var sawRejectedRateLimit = false
    /// The last process-cumulative `modelUsage` a numbered result reported, so
    /// a later numbered result without `model_usage_since_last_result` still
    /// yields only its own share.
    private var lastCumulativeModelUsage: (input: Int, output: Int)?
    /// The same, by model and type, for telemetry's per-type share.
    private var lastCumulativeModels: [String: TokenUsageSnapshot.TypedCounts]?
    /// This run's MAIN-conversation prompt counters per message id. Claude
    /// re-sends one message's frame per content block with the same `usage`,
    /// so keying by id counts each request once; the result's own `usage`
    /// must equal the sum (`accountingReconciled`). Cleared by each result.
    private var mainMessageUsage: [String: (input: Int?, cacheRead: Int?, cacheWrite: Int?)] = [:]
    private var workingDirectory: URL?
    private let now: @Sendable () -> Date

    /// Same host-local side channel as PiEventTranslator's: an explicit
    /// runtime cwd and a whitelisted operation/path projection, never the raw
    /// args. Fires on the translator's owner queue before the matching
    /// normalized event is returned.
    public var onRuntimeObservation: (@Sendable (AgentRuntimeObservation) -> Void)?
    /// Where `TranscriptShellCommandConfig` is read, per command, so flipping
    /// the setting applies to the next command a running agent issues.
    public var settingsDefaults: UserDefaults = .standard

    /// C7 — an observed claude subagent, announced by an `Agent` (formerly
    /// `Task`) tool call. Exactly pi's `onSpawnRequest` seam and for exactly the
    /// same reason: **it never widens `AgentRuntimeEvent`** (I5), which is
    /// test-pinned, and `SpawnRequest` is deliberately non-Codable so a
    /// model-authored prompt cannot leave this host.
    ///
    /// The difference from pi is `observedOnly`: pi asks Array to START a child,
    /// while claude reports one it has ALREADY started inside itself. Array may
    /// watch that child; it must never claim to run it.
    public var onSpawnRequest: (@Sendable (SpawnRequest) -> Void)?

    /// C7 — one observed child's own events, keyed by the `tool_use` id of the
    /// `Agent` call that spawned it.
    ///
    /// A host-local side channel for the same reason `onSpawnRequest` is one: it
    /// routes events to a DIFFERENT agent than the one being run, which
    /// `AgentRuntimeEvent` has no way to express and must not learn — I5 is
    /// test-pinned. The events themselves are ordinary runtime events; only
    /// their destination is unusual.
    public var onSubagentEvent: (@Sendable (String, AgentRuntimeEvent) -> Void)?

    /// A child's `task_progress`: activity with no transcript content, keyed
    /// like `onSubagentEvent` by the announcing tool-use id.
    public var onSubagentProgress: (@Sendable (String) -> Void)?

    public init(
        workingDirectory: URL? = nil,
        runToken: String = UUID().uuidString.lowercased().prefix(8).description,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.workingDirectory = workingDirectory?.standardizedFileURL
        self.runToken = runToken
        self.now = now
        self.currentTurnId = "claude-unknown#\(runToken)-t0"
    }

    /// Translate one line of claude stream-json output into zero or more
    /// normalized events. Unrecognised lines (thinking_tokens estimates,
    /// stream markers) return []. `rate_limit_event` also returns [], but is
    /// no longer discarded: it publishes an account quota reading on the
    /// host-local observation channel first.
    public mutating func translate(line: String) -> [AgentRuntimeEvent] {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String
        else {
            return []
        }

        switch type {
        case "system":
            let subtype = object["subtype"] as? String
            // A new run: a stop from a run that never reached its result must
            // not name this one.
            if subtype == "init" { pendingUsageLimitLine = nil; sawRejectedRateLimit = false }
            if subtype == "compact_boundary" {
                return translateCompactBoundary(object)
            }
            if subtype == "status", (object["status"] as? String) == "compacting" {
                return [.compactionChanged(threadId: threadId, event: AgentCompactionLifecycleEvent(
                    phase: .running,
                    trigger: .providerAutomatic,
                    provider: "claude",
                    observedAt: now()
                ))]
            }
            if subtype == "api_retry" {
                // S3: a request claude is retrying is the turn's status, not
                // silence ("Retrying (2/10) in 3s").
                let attempt = Self.intValue(object["attempt"]) ?? 1
                let maximum = Self.intValue(object["max_retries"]) ?? Self.intValue(object["maxRetries"])
                let delayMs = Self.doubleValue(object["retry_delay_ms"]) ?? Self.doubleValue(object["retryDelayMs"])
                onRuntimeObservation?(.providerRetry(AgentTurnPresence.Retry(
                    attempt: attempt, maxAttempts: maximum,
                    delay: delayMs.map { $0 / 1000 }, observedAt: now())))
                return []
            }
            if let subtype, subtype.hasPrefix("task_") || subtype == "background_tasks_changed" {
                translateTaskFrame(subtype, object)
                return []
            }
            guard subtype == "init" else { return [] }
            if let id = object["session_id"] as? String {
                threadId = id
                // B7.1 — claude's own reported session id, over the host-local
                // side channel (same shape as codex's `.threadId`, distinct
                // case: see `AgentRuntimeObservation.providerSessionId`). The
                // supervisor rebinds every event's threadId to the agent's own
                // derived id before delivery, so this is the only way the
                // value captured here survives to be adopted — it matters once
                // `--fork-session` (B7.2) mints an id Array could not predict.
                onRuntimeObservation?(.providerSessionId(id))
            }
            // The model the user picked is not necessarily what ran, and an alias
            // (`anthropic/opus`, which the catalogue no longer offers) is not a key in the
            // context-window catalogue; the id claude reports here is. Without
            // it there is no denominator and the ring stays empty.
            if let model = (object["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !model.isEmpty {
                self.model = model
                // Qualified HERE, where the provider is known, so the consumer
                // does a plain catalogue lookup and holds no provider knowledge.
                // claude reports a bare id (`claude-opus-5`); the catalogue is
                // keyed `provider/id`. Guarded so an already-qualified id — if
                // claude ever reports one — is not double-prefixed.
                onRuntimeObservation?(.resolvedModel(
                    model.contains("/") ? model : "anthropic/\(model)"))
            }
            if let cwd = object["cwd"] as? String,
               let directory = Self.absoluteDirectory(cwd) {
                workingDirectory = directory
                onRuntimeObservation?(.workingDirectory(directory, observedAt: now()))
            }
            // TR-04 — the command list claude itself publishes here. Parsed and
            // then DROPPED before this: `AgentSessionCommandCapabilities`
            // documented `advertisedNames` as coming from `slash_commands` on
            // `system/init`, the classifier had a branch that refuses anything
            // outside it, and nothing in the app had ever read the key — so the
            // list was permanently nil and the branch permanently unreachable.
            //
            // Entries arrive bare (`"compact"`) and sometimes plugin-scoped
            // (`"some-plugin:review"`); normalization to the descriptor's own
            // form is `AgentCommandExecutionPlanner.bareName`'s job, not this
            // translator's. Empty is reported as empty, which is a real answer
            // ("this session has no commands"), distinct from never having asked.
            if let advertised = object["slash_commands"] as? [Any] {
                let names = advertised.compactMap { $0 as? String }
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                onRuntimeObservation?(.advertisedCommands(names))
            }
            // One `claude -p` process is exactly one turn, so init is claude's
            // session + agent_start + turn_start rolled into one line.
            turnCounter += 1
            currentTurnId = "\(threadId)#\(runToken)-t\(turnCounter)"
            return [
                .sessionStateChanged(.ready),
                .sessionStateChanged(.running),
                .turnStarted(threadId: threadId, turnId: currentTurnId),
            ]

        // C7: a subagent's frames used to be DISCARDED here, all three of them.
        // They are the child's actual work, and they are the only thing that can
        // ever fill a child's transcript — so instead of dropping them they are
        // translated and handed out on the child channel, keyed by the tool_use
        // id every one of them carries. The parent's own timeline is unchanged:
        // it keeps its one chip and stays an index, never a mirror.
        case "stream_event":
            if let parentToolUseID = Self.subagentParentToolUseID(object) {
                routeSubagentEvents(translateStreamEvent(object, isSubagent: true), for: parentToolUseID)
                return []
            }
            return translateStreamEvent(object)

        case "assistant":
            if let parentToolUseID = Self.subagentParentToolUseID(object) {
                routeSubagentEvents(
                    translateAssistantMessage(object, isSubagent: true), for: parentToolUseID)
                return []
            }
            return translateAssistantMessage(object)

        case "user":
            if let parentToolUseID = Self.subagentParentToolUseID(object) {
                routeSubagentEvents(
                    translateUserMessage(object, isSubagent: true), for: parentToolUseID)
                return []
            }
            return translateUserMessage(object)

        case "result":
            return translateResult(object)

        // ST-01 — ACCOUNT quota, not a timeline item and not this thread's
        // state. It leaves on the host-local observation side channel and
        // contributes no `AgentRuntimeEvent`: the supervisor files it by
        // harness, because every claude agent on this login shares one
        // allowance. Emitting nothing here is deliberate, not an oversight.
        case "rate_limit_event":
            if let info = object["rate_limit_info"] as? [String: Any],
               (info["status"] as? String) == "rejected" {
                sawRejectedRateLimit = true
            }
            if let info = object["rate_limit_info"] as? [String: Any],
               let snapshot = AgentAccountQuota.claudeSnapshot(
                    rateLimitInfo: info, observedAt: now()) {
                onRuntimeObservation?(.accountQuota(snapshot))
            }
            return []

        default:
            // thinking_tokens estimates, tool progress telemetry, etc. —
            // nothing the normalized timeline needs.
            return []
        }
    }

    /// Convenience: translate a whole stream (e.g. a captured fixture).
    public mutating func translate(stream lines: [String]) -> [AgentRuntimeEvent] {
        lines.flatMap { translate(line: $0) }
    }

    /// The id of the `Agent` call that spawned this frame's author, or nil for
    /// the main conversation. Anthropic's headless documentation states the
    /// contract: subagent messages carry the spawning tool call's id here, and
    /// the main conversation carries null.
    private static func subagentParentToolUseID(_ object: [String: Any]) -> String? {
        guard let parent = object["parent_tool_use_id"], !(parent is NSNull),
              let id = parent as? String, !id.isEmpty else { return nil }
        return id
    }

    /// Hands a child's translated events out on the child channel.
    ///
    /// The `threadId` on each event is the PARENT's, because that is the only
    /// thread this translator knows. The supervisor restamps every event to the
    /// receiving agent before delivery, so the child's own id is applied where
    /// the child is actually known — here we only have to say WHOSE work it is.
    private func emitSubagentEvents(_ events: [AgentRuntimeEvent], for parentToolUseID: String) {
        guard let onSubagentEvent, !events.isEmpty else { return }
        for event in events { onSubagentEvent(parentToolUseID, event) }
    }

    /// Route immediately once the Agent/Task announcement has opened the child
    /// turn; otherwise retain the provider's early frame. The announcement
    /// drains this buffer immediately after its one synthetic start.
    private mutating func routeSubagentEvents(
        _ events: [AgentRuntimeEvent], for parentToolUseID: String
    ) {
        guard !events.isEmpty,
              !subagents.closedToolUseIDs.contains(parentToolUseID) else { return }
        guard subagents.openTurnIDs[parentToolUseID] != nil else {
            subagents.pendingEvents[parentToolUseID, default: []].append(contentsOf: events)
            return
        }
        emitSubagentEvents(events, for: parentToolUseID)
    }

    // MARK: - stream_event (partial-message deltas)

    private mutating func translateStreamEvent(
        _ object: [String: Any], isSubagent: Bool = false
    ) -> [AgentRuntimeEvent] {
        // OCCUPANCY, at the moment a request is SENT. `message_start` carries the
        // request's full usage — input plus both cache counters, its whole
        // prompt — before a single token streams back, so the ring moves when
        // the model is asked, not once the frame completes. Same arithmetic and
        // same subagent rule as the assistant frame below.
        if !isSubagent,
           let event = object["event"] as? [String: Any],
           (event["type"] as? String) == "message_start",
           let message = event["message"] as? [String: Any],
           let usage = message["usage"] as? [String: Any],
           let snapshot = mainThreadPromptSnapshot(usage) {
            return [.contextWindowUpdated(threadId: threadId, snapshot: snapshot)]
        }
        guard let event = object["event"] as? [String: Any],
              (event["type"] as? String) == "content_block_delta",
              let delta = event["delta"] as? [String: Any],
              let deltaType = delta["type"] as? String
        else { return [] }
        switch deltaType {
        case "text_delta":
            guard let text = delta["text"] as? String, !text.isEmpty else { return [] }
            return [.contentDelta(threadId: threadId, turnId: currentTurnId, streamKind: .assistant, delta: text)]
        case "thinking_delta":
            guard let text = delta["thinking"] as? String, !text.isEmpty else { return [] }
            return [.contentDelta(threadId: threadId, turnId: currentTurnId, streamKind: .reasoning, delta: text)]
        default:
            // input_json_delta streams tool ARGUMENTS — I5-sensitive, and the
            // complete assistant message carries the tool_use anyway.
            return []
        }
    }

    // MARK: - assistant messages (tool starts)

    /// `isSubagent` suppresses the host-local tool-detail side channel, and only
    /// that. `AgentToolDetailStore` is scoped to the agent being RUN, so a
    /// child's tool details would otherwise be filed under its parent — the
    /// parent's rows would grow queries and paths belonging to work it did not
    /// do. The child's own timeline still carries every item; what it does not
    /// get yet is the expanded detail pane, which needs a store scoped to the
    /// child and is deliberately left for its own ticket.
    private mutating func translateAssistantMessage(
        _ object: [String: Any], isSubagent: Bool = false
    ) -> [AgentRuntimeEvent] {
        guard let message = object["message"] as? [String: Any],
              let content = message["content"] as? [[String: Any]]
        else { return [] }
        // The CLI's own usage stop arrives as a synthetic assistant message
        // tagged `error: "rate_limit"` whose only text is "You've hit your
        // 5-hour limit · resets …". Keep that line for this run's `is_error`
        // result, whose own body may be empty.
        if !isSubagent, object["error"] as? String == "rate_limit" {
            let line = (content.first(where: { $0["type"] as? String == "text" })?["text"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            pendingUsageLimitLine = line.flatMap { AgentUsageLimitStop.isClaudeLimitText($0) ? $0 : nil }
                ?? pendingUsageLimitLine ?? AgentUsageLimitStop.claudeStructuredLine
        }
        var events: [AgentRuntimeEvent] = []
        // OCCUPANCY. One assistant frame is one API response, so its `usage`
        // describes exactly one request: `input_tokens` plus the two cache
        // counters IS the prompt that request carried, which is what the model
        // held in context at that moment. `result.usage` cannot answer this —
        // it sums every request of the run — and summing it is what put 348% on
        // the ring.
        //
        // The `!isSubagent` guard is NOT what keeps a child's context off the
        // parent's meter — the routing above already does that, by handing every
        // subagent event to the child channel and returning nothing to the
        // parent. What it decides is whether a CHILD gets an occupancy reading of
        // its own, and it must not: an adopted child is `observedReadOnly` with
        // no model settings of its own, so there is no window to divide by and
        // the ring would show a bare token count where the parent shows a
        // percentage. A witness that asserts this through the parent's event list
        // is vacuous — it has to read the child channel (`onSubagentEvent`).
        if !isSubagent, let usage = message["usage"] as? [String: Any],
           let snapshot = mainThreadPromptSnapshot(usage) {
            events.append(.contextWindowUpdated(threadId: threadId, snapshot: snapshot))
        }
        if !isSubagent, let id = message["id"] as? String, let usage = message["usage"] as? [String: Any] {
            mainMessageUsage[id] = (Self.intValue(usage["input_tokens"]), Self.intValue(usage["cache_read_input_tokens"]),
                                    Self.intValue(usage["cache_creation_input_tokens"]))
        }
        for block in content {
            guard (block["type"] as? String) == "tool_use",
                  let id = block["id"] as? String,
                  let name = block["name"] as? String,
                  seenItemIds.insert(id).inserted
            else { continue }
            if !isSubagent { openMainToolCalls.insert(id) }
            // The whitelisted projection goes out of band; the event below
            // carries the tool NAME only, never `input` (I5).
            if let onRuntimeObservation, !isSubagent,
               let input = block["input"] as? [String: Any],
               let activity = Self.toolActivity(
                   toolName: name,
                   input: input,
                   workingDirectory: workingDirectory,
                   at: now()) {
                onRuntimeObservation(.toolActivity(itemId: id, activity: activity))
            }
            // `.plans/45` S2 — the detail supply behind the tool rows. Same
            // side channel, one level richer: whitelisted argument FIELDS
            // (query/url/pattern/basename/description, and a SHELL's command),
            // bound at construction and store-sanitized on top.
            if !isSubagent, AgentShellObservation.isShellTool(name) {
                shellToolUseIDs.insert(id)
                if let command = (block["input"] as? [String: Any])?["command"] as? String {
                    shellCalls[id] = (command, workingDirectory, now())
                }
            }
            if !isSubagent, name.lowercased() == "write" {
                let input = block["input"] as? [String: Any] ?? [:]
                writeFileChanges[id] = (
                    Self.toolDetailFields(toolName: name, input: input, settingsDefaults: settingsDefaults),
                    Self.fileDetails(toolName: name, input: input))
            }
            if !isSubagent, ArrayWorkspaceTool(toolName: name)?.isBrowser == true { browserToolUseIDs.insert(id) }
            if let onRuntimeObservation, !isSubagent {
                onRuntimeObservation(.toolDetail(itemId: id, detail: AgentToolDetailObservation(
                    phase: .started,
                    toolName: name,
                    fields: Self.toolDetailFields(
                        toolName: name, input: block["input"] as? [String: Any] ?? [:],
                        settingsDefaults: settingsDefaults),
                    fileChanges: Self.fileDetails(toolName: name, input: block["input"] as? [String: Any] ?? [:]),
                    parentItemID: object["parent_tool_use_id"] as? String,
                    observedAt: now()
                )))
            }
            // The tool call IS the announcement. `id` is what every one of that
            // child's frames carries in `parent_tool_use_id`, so it is the only
            // stable way to tie the child's work back to the call that made it.
            if let request = SpawnRequest.parseClaudeAgentTool(
                toolName: name,
                args: block["input"] as? [String: Any] ?? [:],
                toolUseID: id
            ) {
                onSpawnRequest?(request)
                if subagents.openTurnIDs[id] == nil,
                   !subagents.closedToolUseIDs.contains(id) {
                    let turnID = subagentTurnID(for: id)
                    subagents.openTurnIDs[id] = turnID
                    emitSubagentEvents([.turnStarted(
                        threadId: threadId,
                        turnId: turnID
                    )], for: id)
                    let pending = subagents.pendingEvents.removeValue(forKey: id) ?? []
                    emitSubagentEvents(pending, for: id)
                }
            }
            let kind = Self.itemKind(forTool: name)
            itemKinds[id] = kind
            if ["bash", "shell", "run", "exec"].contains(name.lowercased()),
               let input = block["input"] as? [String: Any],
               let command = input["command"] as? String {
                let signals = AgentGitOperationClassifier.operations(in: command)
                if !signals.isEmpty { semanticSignalsByItemID[id] = signals }
            }
            events.append(.itemStarted(threadId: threadId, itemId: id, kind: kind, title: name))
        }
        // Assistant TEXT blocks are deliberately not emitted for the MAIN
        // conversation: the same prose already streamed as text_delta events, and
        // emitting both would duplicate every reply in the transcript.
        //
        // A SUBAGENT gets no partial-message stream at all — verified against the
        // committed capture, where the child's four frames are whole `user` and
        // `assistant` messages and not one `stream_event`. So for a child these
        // blocks are the only place its answer exists, and dropping them is what
        // left every child tile empty while its parent sat at "Working".
        if isSubagent {
            for block in content where (block["type"] as? String) == "text" {
                guard let text = block["text"] as? String, !text.isEmpty else { continue }
                events.append(.contentDelta(
                    threadId: threadId, turnId: currentTurnId,
                    streamKind: .assistant, delta: text))
            }
        }
        return events
    }

    // MARK: - user messages (tool results)

    private mutating func translateUserMessage(
        _ object: [String: Any], isSubagent: Bool = false
    ) -> [AgentRuntimeEvent] {
        guard let message = object["message"] as? [String: Any],
              let content = message["content"] as? [[String: Any]]
        else { return [] }
        var events: [AgentRuntimeEvent] = []
        // `tool_use_result` describes the frame's one result; with several it
        // cannot be attributed, so it is read only when there is exactly one.
        let resultCount = content.filter { ($0["type"] as? String) == "tool_result" }.count
        let toolUseResult = resultCount == 1 ? object["tool_use_result"] : nil
        for block in content {
            guard (block["type"] as? String) == "tool_result",
                  let toolUseId = block["tool_use_id"] as? String
            else { continue }
            if !isSubagent { openMainToolCalls.remove(toolUseId) }
            let isError = (block["is_error"] as? Bool) ?? false
            let browserResult = browserToolUseIDs.remove(toolUseId) != nil
            // A `Write` whose result says "File created successfully" made a NEW
            // file; the call itself never says so. Same extractor as the restore.
            let write = writeFileChanges.removeValue(forKey: toolUseId)
            let created = Self.createdFileChanges(write?.changes ?? [], resultContent: block["content"])
            if let onRuntimeObservation, !isSubagent, !created.isEmpty {
                // The call's own fields ride along so this start restates, never
                // blanks, what the first one said.
                onRuntimeObservation(.toolDetail(itemId: toolUseId, detail: AgentToolDetailObservation(
                    phase: .started, toolName: "Write", fields: write?.fields ?? [],
                    fileChanges: created, observedAt: now())))
            }
            // `.plans/45` S2 — a bounded output preview for the expanded pane.
            // Emitted BEFORE `.itemCompleted` (observation delivery is FIFO),
            // so the host can fold it into the one recordEnd it issues there.
            if let onRuntimeObservation, !isSubagent {
                let preview = browserResult ? nil : Self.toolResultPreview(block["content"])
                // A shell's exit code is the result's "Exit code N" first
                // line; the row badges it, so the output keeps the rest.
                let shell = shellToolUseIDs.remove(toolUseId) != nil
                    ? AgentShellObservation.claudeResult(content: preview, isError: isError, toolUseResult: toolUseResult)
                    : AgentShellObservation.ShellResult(output: preview)
                onRuntimeObservation(.toolDetail(itemId: toolUseId, detail: AgentToolDetailObservation(
                    phase: .ended,
                    outputPreview: shell.output,
                    exitCode: shell.exitCode,
                    shellOutcome: shell.outcome,
                    observedAt: now()
                )))
            }
            let kind = itemKinds.removeValue(forKey: toolUseId) ?? .commandExecution
            events.append(.itemCompleted(
                threadId: threadId,
                itemId: toolUseId,
                kind: kind,
                status: isError ? .failed : .completed
            ))
            // A background Agent call answers at once with an acknowledgement
            // ("Async agent launched"), not with the child's result. Closing on
            // it marked every background child done the moment it started; its
            // own `task_notification` closes it instead.
            if !isSubagent, subagents.openTurnIDs[toolUseId] != nil,
               let ack = toolUseResult as? [String: Any],
               (ack["status"] as? String) == "async_launched" || (ack["isAsync"] as? Bool) == true {
                if let taskID = ack["agentId"] as? String { subagents.toolUseIDsByTaskID[taskID] = toolUseId }
            } else if !isSubagent,
               let turnID = subagents.openTurnIDs.removeValue(forKey: toolUseId) {
                subagents.closedToolUseIDs.insert(toolUseId)
                subagents.pendingEvents.removeValue(forKey: toolUseId)
                emitSubagentEvents([.turnCompleted(
                    threadId: threadId,
                    turnId: turnID,
                    outcome: isError ? .failed : .completed,
                    errorMessage: nil
                )], for: toolUseId)
            }
            if !isSubagent, let call = shellCalls.removeValue(forKey: toolUseId) {
                events += madeFileEvents(
                    shellItemID: toolUseId, toolName: "Bash",
                    made: AgentShellMadeFiles.detect(
                        command: call.command, workingDirectory: call.directory,
                        startedAt: call.startedAt, endedAt: now()))
            }
            let semantics = semanticSignalsByItemID.removeValue(forKey: toolUseId) ?? []
            if !isError {
                events += semantics.sorted { $0.rawValue < $1.rawValue }.map {
                    .semanticSignal(threadId: threadId, itemId: toolUseId, kind: $0)
                }
            }
        }
        return events
    }

    /// Claude's own task lifecycle, keyed by `task_id`. Only the `Agent`
    /// tasks this roster opened are acted on; a shell job is a task too, and it
    /// never opens, holds or closes a child.
    private mutating func translateTaskFrame(_ subtype: String, _ object: [String: Any]) {
        let taskID = object["task_id"] as? String
        if let taskID, let toolUseID = object["tool_use_id"] as? String,
           subagents.openTurnIDs[toolUseID] != nil {
            subagents.toolUseIDsByTaskID[taskID] = toolUseID
        }
        switch subtype {
        case "task_progress":
            guard let taskID, let toolUseID = subagents.toolUseIDsByTaskID[taskID],
                  subagents.openTurnIDs[toolUseID] != nil else { return }
            onSubagentProgress?(toolUseID)
        case "task_notification":
            guard let taskID, let toolUseID = subagents.toolUseIDsByTaskID[taskID] else { return }
            let outcome: TurnOutcome
            switch (object["status"] as? String)?.lowercased() {
            case "failed", "error": outcome = .failed
            case "stopped", "killed", "cancelled", "interrupted": outcome = .interrupted
            default: outcome = .completed
            }
            closeSubagent(toolUseID, outcome: outcome)
        case "background_tasks_changed":
            // The roster is claude's statement of what is still running. It can
            // arrive before or after a task's notification: the notification
            // closes the child with its real outcome; the roster only says the
            // task no longer holds the session open.
            let live = Set(((object["tasks"] as? [[String: Any]]) ?? []).compactMap { $0["task_id"] as? String })
            subagents.leftRosterTaskIDs = Set(subagents.toolUseIDsByTaskID.keys).subtracting(live)
        default:
            break
        }
    }

    private mutating func closeSubagent(_ toolUseID: String, outcome: TurnOutcome) {
        guard let turnID = subagents.openTurnIDs.removeValue(forKey: toolUseID) else { return }
        subagents.closedToolUseIDs.insert(toolUseID)
        subagents.pendingEvents.removeValue(forKey: toolUseID)
        emitSubagentEvents([.turnCompleted(
            threadId: threadId, turnId: turnID, outcome: outcome, errorMessage: nil
        )], for: toolUseID)
    }

    private func subagentTurnID(for toolUseID: String) -> String {
        "\(currentTurnId)#subagent-\(toolUseID)"
    }

    // MARK: - system/compact_boundary (context reset)

    /// A compaction just rewrote this session's history: the LLM's context
    /// dropped from `pre_tokens` to `post_tokens`. Without this, the ring kept
    /// showing the pre-compaction percentage for the whole following interval
    /// — a confidently wrong number — because the guard above discarded every
    /// non-init system frame. Captured live (claude 2.1.241, `/compact` on a
    /// resumed session): `compact_metadata.trigger`/`pre_tokens`/`post_tokens`
    /// are real fields; `messages_summarized`, speculated from binary strings,
    /// did not appear and is not read.
    //
    // No `maxTokens` here: this frame states the new token count, not the
    // model's window size, so the ring's denominator is left to whatever the
    // next authoritative reading provides — never fabricated from this event.
    private mutating func translateCompactBoundary(_ object: [String: Any]) -> [AgentRuntimeEvent] {
        guard let metadata = object["compact_metadata"] as? [String: Any],
              let postTokens = Self.intValue(metadata["post_tokens"])
        else { return [] }
        let trigger = metadata["trigger"] as? String
        let preTokens = Self.intValue(metadata["pre_tokens"])
        let lifecycleTrigger = AgentCompactionTrigger(providerValue: trigger)
        let automatic: Bool? = {
            switch lifecycleTrigger {
            case .manual: return false
            case .threshold, .overflowRecovery, .providerAutomatic: return true
            case .unknown: return nil
            }
        }()
        // B6.2 — the compaction block kind. `itemStarted`/`itemCompleted` fire
        // back-to-back because the boundary is already resolved by the time
        // claude reports it; there is no in-progress interval to show.
        compactionCounter += 1
        let itemID = (object["uuid"] as? String) ?? "compaction#\(runToken)-\(compactionCounter)"
        let title = AgentCompactionPayload.encodeTitle(
            preTokens: preTokens,
            postTokens: postTokens,
            automaticCompaction: automatic,
            provider: "claude",
            boundaryID: itemID,
            trigger: trigger)
        return [
            .compactionChanged(threadId: threadId, event: AgentCompactionLifecycleEvent(
                boundaryID: itemID,
                phase: .succeeded,
                trigger: lifecycleTrigger,
                beforeTokens: preTokens.map { AgentCompactionTokenReading($0, precision: .exact) },
                afterTokens: AgentCompactionTokenReading(postTokens, precision: .exact),
                provider: "claude",
                observedAt: now()
            )),
            .itemStarted(threadId: threadId, itemId: itemID, kind: ItemKind.compaction, title: title),
            .itemCompleted(threadId: threadId, itemId: itemID, kind: ItemKind.compaction, status: .completed),
            .contextWindowUpdated(threadId: threadId, snapshot: AgentContextWindowSnapshot(
                usedTokens: postTokens,
                maxTokens: nil,
                automaticCompaction: automatic,
                observedAt: now(),
                source: .claudeCompactBoundary,
                freshness: .live
            )),
        ]
    }

    /// One main-conversation request's prompt, from its `usage` block, recorded
    /// so the `result` can close the turn on it. Nil for an all-zero block.
    private mutating func mainThreadPromptSnapshot(_ usage: [String: Any]) -> AgentContextWindowSnapshot? {
        let input = Self.intValue(usage["input_tokens"])
        let cacheRead = Self.intValue(usage["cache_read_input_tokens"])
        let cacheWrite = Self.intValue(usage["cache_creation_input_tokens"])
        guard (input ?? 0) + (cacheRead ?? 0) + (cacheWrite ?? 0) > 0 else { return nil }
        lastMainThreadPromptUsage = (input, cacheRead, cacheWrite)
        return AgentContextWindowSnapshot(
            inputTokens: input,
            outputTokens: Self.intValue(usage["output_tokens"]),
            cacheReadTokens: cacheRead,
            cacheWriteTokens: cacheWrite,
            observedAt: now(),
            source: .claudeAssistantUsage,
            freshness: .live)
    }

    // MARK: - result (usage + turn completion)

    private mutating func translateResult(_ object: [String: Any]) -> [AgentRuntimeEvent] {
        // A result with no init before it is a run that never started — the
        // shape `--resume` emits for an unknown session. The runner reports
        // that from exit+stderr (and retries as `--session-id`); emitting a
        // completion for a turn that never began would paint a spurious
        // failed turn during the retry.
        guard turnCounter > 0 else { return [] }
        defer { mainMessageUsage.removeAll() }
        var events: [AgentRuntimeEvent] = []
        let isError = (object["is_error"] as? Bool) ?? false
        let totalCost = Self.doubleValue(object["total_cost_usd"])

        if let usage = object["usage"] as? [String: Any] {
            let input = Self.intValue(usage["input_tokens"])
            let output = Self.intValue(usage["output_tokens"])
            let cacheRead = Self.intValue(usage["cache_read_input_tokens"])
            let cacheWrite = Self.intValue(usage["cache_creation_input_tokens"])
            // Claude reports the cached context separately from the tiny
            // uncached remainder; the summed figure is what "input" means
            // everywhere else in the app (pi reports it pre-summed).
            let summedInput = (input ?? 0) + (cacheRead ?? 0) + (cacheWrite ?? 0)
            let total = summedInput + (output ?? 0)
            // A failed-before-start result carries an all-zero usage block;
            // publishing it would clobber real telemetry with zeros.
            if total > 0 {
                let accounting = resultAccounting(object)
                var snapshot = TokenUsageSnapshot(
                    inputTokens: summedInput,
                    outputTokens: output ?? 0,
                    totalCostUsd: totalCost,
                    accountingObservationID: accounting?.id,
                    accountingInputTokens: accounting?.input,
                    accountingOutputTokens: accounting?.output)
                // Without `modelUsage` the result's own counters are the run's,
                // under the model `system/init` named.
                let byModel = accounting?.models ?? model.map { [$0: TokenUsageSnapshot.TypedCounts(
                    uncachedInput: input, cacheRead: cacheRead, cacheWrite: cacheWrite, output: output)] }
                snapshot.typedCountsByModel = byModel
                snapshot.accountingTurn = currentTurnId
                snapshot.typedCounts = byModel.flatMap { Self.typedSum(Array($0.values)) }
                if !mainMessageUsage.isEmpty {
                    let sum = mainMessageUsage.values.reduce((0, 0, 0)) { ($0.0 + ($1.input ?? 0), $0.1 + ($1.cacheRead ?? 0), $0.2 + ($1.cacheWrite ?? 0)) }
                    snapshot.accountingReconciled = sum == (input ?? 0, cacheRead ?? 0, cacheWrite ?? 0)
                }
                events.append(.tokenUsageUpdated(threadId: threadId, snapshot: snapshot))
                // The result's own counters are the run's SUM — cost accounting,
                // and the trap this whole path fell into. Publish them as the
                // cost/processed figures they are, and carry the occupancy over
                // from the last per-request assistant frame so closing a turn
                // does not blank the ring. When no assistant frame reported
                // usage in this run there is nothing to carry: emit no
                // occupancy rather than the summed number.
                //
                // The WINDOW is claude's own statement:
                // `modelUsage[<init model>].contextWindow` (1,000,000 for
                // `claude-opus-5-5` on 2.1.291, a model pi's models-store does not
                // list). Read for this run's model only — `modelUsage` can carry
                // other models a run touched.
                let window = model
                    .flatMap { (object["modelUsage"] as? [String: Any])?[$0] as? [String: Any] }
                    .flatMap { Self.intValue($0["contextWindow"]) }
                    .flatMap { $0 > 0 ? $0 : nil }
                if let prompt = lastMainThreadPromptUsage {
                    events.append(.contextWindowUpdated(threadId: threadId, snapshot: AgentContextWindowSnapshot(
                        usedTokens: nil,
                        maxTokens: window,
                        inputTokens: prompt.input,
                        outputTokens: output,
                        cacheReadTokens: prompt.cacheRead,
                        cacheWriteTokens: prompt.cacheWrite,
                        totalProcessedTokens: total,
                        totalCostUsd: totalCost,
                        // claude's `total_cost_usd` is a client-side list-price
                        // estimate, not a bill — and under the subscription
                        // login Array requires, nothing is billed per token.
                        costBasis: totalCost == nil ? nil : .listPriceEstimate,
                        automaticCompaction: nil,
                        observedAt: now(),
                        source: .claudeAssistantUsage,
                        freshness: .live
                    )))
                }
            }
        }

        // errorMessage is the SUBTYPE ("error_max_turns") unless the result
        // body is the API's own account/transport failure ("API Error: 401
        // …", "Please run /login"): a body that could quote tool output never
        // crosses (I5, `AgentFailureText.providerMessage`). A persistent
        // process reports an expired login exactly here — as an `is_error`
        // result whose subtype is "success", which used to render as the word
        // "success" in a red row.
        let subtype = object["subtype"] as? String
        var errorMessage: String?
        if isError {
            let result = object["result"] as? String
            if AgentContextFullRecovery.isContextFull(
                provider: "claude",
                candidates: [subtype, result]) {
                errorMessage = AgentContextFullRecovery.canonicalErrorMessage
            } else if let line = AgentUsageLimitStop.isClaudeLimitText(result)
                        ? result?.trimmingCharacters(in: .whitespacesAndNewlines)
                        : (pendingUsageLimitLine ?? (sawRejectedRateLimit ? AgentUsageLimitStop.claudeStructuredLine : nil)) {
                // The account ran out. The CLI's own line, whole, so the
                // supervisor can pause the agent on usage instead of failing it.
                errorMessage = line
            } else {
                errorMessage = AgentFailureText.providerMessage(result)
                    ?? (subtype == "success" || subtype == nil
                        ? "Claude Code reported an error without details." : subtype)
            }
        }
        pendingUsageLimitLine = nil
        sawRejectedRateLimit = false
        events.append(.turnCompleted(
            threadId: threadId,
            turnId: currentTurnId,
            outcome: isError ? .failed : .completed,
            errorMessage: errorMessage
        ))
        events.append(.sessionStateChanged(.ready))
        return events
    }

    // MARK: - host-local tool observation

    /// Claude tool names/arg keys, same whitelist philosophy as pi's: preserve
    /// only an operation and an optional filesystem scope; commands, queries,
    /// prompts, and bodies stay opaque.
    private static func toolActivity(
        toolName: String,
        input: [String: Any],
        workingDirectory: URL?,
        at observedAt: Date
    ) -> AgentObservedActivity? {
        let operation: AgentObservedActivity.Operation
        let pathKeys: [String]
        switch toolName.lowercased() {
        case "read":
            operation = .reading
            pathKeys = ["file_path", "path"]
        case "edit", "write", "multiedit", "notebookedit":
            operation = .editing
            pathKeys = ["file_path", "notebook_path", "path"]
        case "bash":
            // Never retain or parse input.command.
            operation = .running
            pathKeys = []
        case "grep", "glob", "websearch", "webfetch":
            operation = .searching
            pathKeys = ["path"]
        default:
            operation = .inspecting
            pathKeys = []
        }
        let target = pathKeys.lazy.compactMap { input[$0] as? String }.first
            .flatMap { resolvedTarget($0, workingDirectory: workingDirectory) }
        return AgentObservedActivity(
            operation: operation,
            targetPath: target,
            startedAt: observedAt,
            updatedAt: observedAt,
            evidenceSource: .toolEvent)
    }

    /// `.plans/45` S2 — the argument whitelist for `.toolDetail`, per tool per
    /// key. The rule: preserve what a human would say the tool is DOING (the
    /// query, the URL, the pattern, the file's basename, claude's own
    /// `description` summary) and nothing it is doing it WITH. `Bash.command`
    /// never crosses — `description` is the sanctioned summary; full paths
    /// stay on the activity channel, only the basename rides here.
    private static func toolDetailFields(
        toolName: String,
        input: [String: Any],
        settingsDefaults: UserDefaults
    ) -> [(key: String, value: String)] {
        // Browser arguments may contain credentials, page data or secret URLs.
        // The transcript needs only the fixed action sentence.
        if ArrayWorkspaceTool(toolName: toolName)?.isBrowser == true { return [] }
        func string(_ key: String) -> String? {
            guard let value = input[key] as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            else { return nil }
            return trimmed
        }
        // KEY-driven for the same reason pi's is: a tool name this switch has
        // never heard of still deserves its query shown, and the privacy rule
        // is about which KEYS may cross — never a prompt, and `command` only
        // for a shell tool (below).
        var fields: [(key: String, value: String)] = []
        // `q`/`search`, `jql`/`cql` and an issue key are what an MCP server's
        // search or lookup is FOR — the line under its row.
        if let query = string("query") ?? string("q") ?? string("search") { fields.append((key: "query", value: query)) }
        if let jql = string("jql") { fields.append((key: "jql", value: jql)) }
        if let cql = string("cql") { fields.append((key: "cql", value: cql)) }
        if let issue = string("issueKey") ?? string("issueIdOrKey") { fields.append((key: "issueKey", value: issue)) }
        if let pattern = string("pattern") { fields.append((key: "pattern", value: pattern)) }
        if let url = string("url") { fields.append((key: "url", value: url)) }
        // Array's own board change: the op and the card title name the change on
        // the row; the card BODY never crosses.
        if ArrayWorkspaceTool(toolName: toolName) == .boardApply {
            if let op = string("op"), BoardApplyRequest.Op(rawValue: op) != nil { fields.append((key: "op", value: op)) }
            if let title = string("title") { fields.append((key: "title", value: title)) }
        }
        // Array's own agent message: its text is what the row is about.
        if let message = AgentToolDetailObservation.messageTextField(toolName: toolName, arguments: input) {
            fields.append(message)
        }
        // `relativePath`: Array's own `array_open_document` (CX-01) — the
        // basename only, like every other path key.
        if let path = string("file_path") ?? string("notebook_path") ?? string("path") ?? string("relativePath") {
            fields.append((key: "file", value: (path as NSString).lastPathComponent))
        }
        if let description = string("description") {
            fields.append((key: "description", value: description))
        }
        // Launch polish, item J — a SHELL's command, host-local only. It is
        // the one body that crosses, because it is what the row is about.
        if AgentShellObservation.isShellTool(toolName),
           let command = AgentShellObservation.commandField(input["command"], defaults: settingsDefaults) {
            fields.append(command)
        }
        // A ROLE ID, and role ids are publishable — `RoleRegistry` reads them out
        // of project files and the inbox already shows them. `prompt` on the same
        // tool stays out: it is a model-authored command body, and bodies never
        // cross this boundary.
        if let subagentType = string("subagent_type") {
            fields.append((key: "subagent_type", value: subagentType))
        }
        return fields
    }

    /// Internal, not private: `ClaudeSessionTranscriptReader` describes a
    /// RESTORED tool call with the very same extractor the live stream uses, so
    /// a rehydrated card and a live card cannot disagree about one operation.
    static func fileDetails(toolName: String, input: [String: Any]) -> [AgentToolDetailObservation.FileChange] {
        guard let path = (input["file_path"] as? String) ?? (input["path"] as? String) else { return [] }
        let name = toolName.lowercased()
        let action: AgentToolDetailObservation.FileAction
        if name == "write" { action = .write }
        else if name.contains("edit") || name.contains("patch") { action = .edit }
        else { return [] }
        let counts = editCounts(toolName: name, input: input)
        return [.init(action: action, path: path,
                      addedLines: counts.added, removedLines: counts.removed)]
    }

    /// TR-01 — claude is the one provider that hands over enough to MEASURE a
    /// file change: `Edit` carries the exact old and new text, `Write` carries
    /// what it wrote. Those strings are I5-sensitive and stay here; only the
    /// two integers leave, on the same host-local channel the path already
    /// rides. (`AgentDiffSource` draws this line explicitly: counts are safe
    /// where paths and bodies are not.)
    ///
    /// Unknown is a real answer. `replace_all` edits every occurrence and the
    /// stream never says how many there were, so multiplying one hunk by an
    /// unknown factor would be a guess; a notebook edit's cell text is not file
    /// lines; and a `Write` cannot know what it replaced without reading the
    /// file it overwrote, which this translator must never do.
    private static func editCounts(
        toolName: String, input: [String: Any]
    ) -> (added: UInt?, removed: UInt?) {
        func text(_ key: String) -> String? { input[key] as? String }
        switch toolName {
        case "edit":
            guard input["replace_all"] as? Bool != true,
                  let old = text("old_string"), let new = text("new_string"),
                  let counts = AgentFileChangeCounting.replacementCounts(old: old, new: new)
            else { return (nil, nil) }
            return (counts.added, counts.removed)
        case "multiedit":
            guard let edits = input["edits"] as? [[String: Any]], !edits.isEmpty else { return (nil, nil) }
            var added: UInt = 0
            var removed: UInt = 0
            for edit in edits {
                guard edit["replace_all"] as? Bool != true,
                      let old = edit["old_string"] as? String,
                      let new = edit["new_string"] as? String,
                      let counts = AgentFileChangeCounting.replacementCounts(old: old, new: new)
                else { return (nil, nil) }
                added += counts.added
                removed += counts.removed
            }
            return (added, removed)
        case "write":
            guard let content = text("content") else { return (nil, nil) }
            return (AgentFileChangeCounting.lineCount(content), nil)
        default:
            return (nil, nil)
        }
    }

    /// The files a shell call made, as their own file-change item right after the
    /// shell's row: the turn's Changes card folds it in like a `Write`.
    private func madeFileEvents(
        shellItemID: String, toolName: String, made: [AgentShellMadeFiles.Made]
    ) -> [AgentRuntimeEvent] {
        guard !made.isEmpty else { return [] }
        let itemID = AgentShellMadeFiles.itemID(forShellItem: shellItemID)
        onRuntimeObservation?(.toolDetail(itemId: itemID, detail: AgentToolDetailObservation(
            phase: .started, toolName: toolName,
            fileChanges: made.map(\.fileChange), affectedFiles: made.map(\.url), observedAt: now())))
        return [
            .itemStarted(threadId: threadId, itemId: itemID, kind: .fileChange, title: toolName),
            .itemCompleted(threadId: threadId, itemId: itemID, kind: .fileChange, status: .completed),
        ]
    }

    /// Internal: `ClaudeSessionTranscriptReader` calls it on the restore, so a
    /// created file reads the same live and restored.
    ///
    /// claude's `Write` answers "File created successfully at: …" for a NEW file
    /// and "The file … has been updated …" for an overwrite. Only the first is a
    /// creation, so only it turns the `.write` facts into `.add`; an overwrite
    /// keeps `.write`, whose removed count is unknown.
    static func createdFileChanges(
        _ writes: [AgentToolDetailObservation.FileChange], resultContent: Any?
    ) -> [AgentToolDetailObservation.FileChange] {
        guard !writes.isEmpty,
              let text = toolResultPreview(resultContent),
              text.lowercased().hasPrefix("file created successfully")
        else { return [] }
        return writes.filter { $0.action == .write }.map {
            .init(action: .add, path: $0.path, addedLines: $0.addedLines, removedLines: $0.removedLines)
        }
    }

    /// A bounded plain-text preview of a `tool_result`'s content: the string
    /// form, or the joined text blocks. Anything else stays opaque.
    static func toolResultPreview(_ content: Any?) -> String? {
        let text: String
        if let string = content as? String {
            text = string
        } else if let blocks = content as? [[String: Any]] {
            let parts = blocks.compactMap { block -> String? in
                guard (block["type"] as? String) == "text" else { return nil }
                return block["text"] as? String
            }
            guard !parts.isEmpty else { return nil }
            text = parts.joined(separator: "\n")
        } else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static let maximumObservedPathBytes = 4_096

    private static func absoluteDirectory(_ raw: String) -> URL? {
        guard isSafePathText(raw) else { return nil }
        let expanded = (raw as NSString).expandingTildeInPath
        guard (expanded as NSString).isAbsolutePath else { return nil }
        return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
    }

    private static func resolvedTarget(_ raw: String, workingDirectory: URL?) -> URL? {
        guard isSafePathText(raw) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        if (expanded as NSString).isAbsolutePath {
            return URL(fileURLWithPath: expanded).standardizedFileURL
        }
        guard let workingDirectory else { return nil }
        return workingDirectory.appendingPathComponent(expanded).standardizedFileURL
    }

    private static func isSafePathText(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.utf8.count <= maximumObservedPathBytes else { return false }
        return !raw.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    /// Collaboration accounting for one result (COL-17), keyed by the result's
    /// own `uuid` so a re-reported result counts once. `usage` is the MAIN
    /// conversation only: on claude-subagent-turn it is 4 + 9,586 + 42,081,
    /// while the subagent's requests appear only in `modelUsage`, claude's
    /// inclusive per-model account (the figure `total_cost_usd` sums). A CLI
    /// that numbers its results (`result_index`) reports `modelUsage`
    /// cumulatively for the process and this result's share as
    /// `model_usage_since_last_result` (claude-background-result-turn). The
    /// ephemeral cache-creation splits are subsets and are never added.
    private mutating func resultAccounting(_ object: [String: Any])
        -> (id: String, input: Int, output: Int, models: [String: TokenUsageSnapshot.TypedCounts])? {
        func sum(_ raw: Any?) -> (input: Int, output: Int)? {
            guard let models = raw as? [String: Any], !models.isEmpty else { return nil }
            var input = 0, output = 0
            for case let usage as [String: Any] in models.values {
                for key in ["inputTokens", "cacheReadInputTokens", "cacheCreationInputTokens"] {
                    let value = Self.intValue(usage[key]) ?? 0
                    guard value >= 0 else { return nil }
                    input += value
                }
                let value = Self.intValue(usage["outputTokens"]) ?? 0
                guard value >= 0 else { return nil }
                output += value
            }
            return (input, output)
        }
        /// The same block by model and type; a key it lacks is unknown.
        func typed(_ raw: Any?) -> [String: TokenUsageSnapshot.TypedCounts]? {
            guard let models = raw as? [String: Any], !models.isEmpty else { return nil }
            var out: [String: TokenUsageSnapshot.TypedCounts] = [:]
            for (model, value) in models {
                guard let usage = value as? [String: Any] else { continue }
                func count(_ key: String) -> Int? { Self.intValue(usage[key]).flatMap { $0 >= 0 ? $0 : nil } }
                out[model] = .init(uncachedInput: count("inputTokens"), cacheRead: count("cacheReadInputTokens"),
                                   cacheWrite: count("cacheCreationInputTokens"), output: count("outputTokens"))
            }
            return out
        }
        let index = Self.intValue(object["result_index"])
        let cumulative = sum(object["modelUsage"])
        let cumulativeModels = typed(object["modelUsage"])
        let previous = lastCumulativeModelUsage, previousModels = lastCumulativeModels
        if index != nil, let cumulative { lastCumulativeModelUsage = cumulative; lastCumulativeModels = cumulativeModels }
        guard let uuid = object["uuid"] as? String, !uuid.isEmpty else { return nil }
        let id = "claude-result|" + ((object["session_id"] as? String) ?? "") + "|" + uuid
        if let share = sum(object["model_usage_since_last_result"]) {
            return (id, share.input, share.output, typed(object["model_usage_since_last_result"]) ?? [:])
        }
        guard let cumulative, let cumulativeModels else { return nil }
        switch index {
        case nil, 0?: return (id, cumulative.input, cumulative.output, cumulativeModels)
        default:
            guard let previous, let previousModels, cumulative.input >= previous.input, cumulative.output >= previous.output else { return nil }
            // Each model's own share; a type that went down is unknown, not negative.
            func minus(_ a: Int?, _ b: Int?) -> Int? { guard let a, let b, a >= b else { return nil }; return a - b }
            let models = cumulativeModels.reduce(into: [String: TokenUsageSnapshot.TypedCounts]()) { out, entry in
                let before = previousModels[entry.key] ?? .init(uncachedInput: 0, cacheRead: 0, cacheWrite: 0, output: 0)
                let share = TokenUsageSnapshot.TypedCounts(
                    uncachedInput: minus(entry.value.uncachedInput, before.uncachedInput),
                    cacheRead: minus(entry.value.cacheRead, before.cacheRead),
                    cacheWrite: minus(entry.value.cacheWrite, before.cacheWrite),
                    output: minus(entry.value.output, before.output))
                if share != .init(uncachedInput: 0, cacheRead: 0, cacheWrite: 0, output: 0) { out[entry.key] = share }
            }
            return (id, cumulative.input - previous.input, cumulative.output - previous.output, models)
        }
    }

    /// Per-type sum; a type any part lacks is unknown in the whole.
    static func typedSum(_ parts: [TokenUsageSnapshot.TypedCounts]) -> TokenUsageSnapshot.TypedCounts? {
        guard !parts.isEmpty else { return nil }
        func add(_ key: KeyPath<TokenUsageSnapshot.TypedCounts, Int?>) -> Int? {
            parts.reduce(Optional(0)) { total, part in total.flatMap { a in part[keyPath: key].map { a + $0 } } }
        }
        return .init(uncachedInput: add(\.uncachedInput), cacheRead: add(\.cacheRead), cacheWrite: add(\.cacheWrite), output: add(\.output))
    }

    private static func intValue(_ value: Any?) -> Int? { UntrustedNumber.int(value) }

    private static func doubleValue(_ value: Any?) -> Double? {
        switch value {
        case let value as Double where value.isFinite:
            return value
        case let value as Int:
            return Double(value)
        case let value as NSNumber:
            return value.doubleValue.isFinite ? value.doubleValue : nil
        default:
            return nil
        }
    }

    // MARK: - tool → ItemKind

    /// Same coarse buckets as pi's mapping: the exact tool name rides `title`.
    static func itemKind(forTool tool: String) -> ItemKind {
        switch tool.lowercased() {
        case "edit", "write", "multiedit", "notebookedit":
            return .fileChange
        case "websearch", "webfetch":
            return .webSearch
        case "agent", "task":
            // Fell to `.commandExecution` through `default:`. Delegating to a
            // child is not running a command, and the row that says so is the
            // parent's index into work that happened somewhere else.
            return .subagent
        default:
            return .commandExecution
        }
    }
}

/// The Claude children one session has open, carried by the runner across the
/// per-turn translators. A child is keyed by the tool-use id of the `Agent` call
/// that announced it; claude's own task frames name it by `task_id`.
public struct ClaudeSubagentRoster: Sendable {
    /// Open children, keyed by announcing tool-use id → their mirrored turn id.
    var openTurnIDs: [String: String] = [:]
    /// Child frames that arrived before their announcement.
    var pendingEvents: [String: [AgentRuntimeEvent]] = [:]
    /// Children already closed; a late frame cannot reopen one.
    var closedToolUseIDs = Set<String>()
    var toolUseIDsByTaskID: [String: String] = [:]
    /// Tasks claude's latest `background_tasks_changed` no longer lists.
    var leftRosterTaskIDs = Set<String>()

    public init() {}

    /// Children whose end has not been reported. Claude can drop a task from
    /// its roster before its `task_notification`, so ending the session (or
    /// settling its children) on `hasRunningChildren` cuts that result off.
    /// Whatever ends a session or a child on its own asks this.
    public var hasOpenChildren: Bool { !openTurnIDs.isEmpty }

    /// Children still open that claude has not said have stopped running; a
    /// shell job is never one.
    public var hasRunningChildren: Bool {
        let gone = Set(leftRosterTaskIDs.compactMap { toolUseIDsByTaskID[$0] })
        return openTurnIDs.keys.contains { !gone.contains($0) }
    }
}
