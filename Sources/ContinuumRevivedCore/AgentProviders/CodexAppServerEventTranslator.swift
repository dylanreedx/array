import ContinuumRevivedAgentContent
import Foundation

// Ticket: codex app-server parity harness (.plans/46, "Codex — the decision,
// settled by measurement", 2026-08-24). De-risking step before any
// CodexAgentRunner rewrite: this is the PURE half of a prospective app-server
// transport, built to answer one question — does `codex app-server`'s
// JSON-RPC-over-stdio protocol carry a superset of the single-agent event
// shapes `codex exec --json` already gives `CodexEventTranslator`?
//
// It maps the app-server notification stream into the SAME `AgentRuntimeEvent`
// vocabulary the existing translator emits. `AgentRuntimeEvent` is test-pinned
// (I5) and this ticket does NOT widen it — every shape here lands on an
// existing case.
//
// SCOPE: the single-agent path only, matching `CodexEventTranslator`'s 9
// handled shapes. Multi-agent item kinds this translator can already SEE on
// the wire but does not map (`subAgentActivity`, `collabAgentToolCall`,
// `dynamicToolCall`, and others) are listed, with the measured shapes, in the
// parity report appended to `.plans/46-transcript-program-ledger.md`. Mapping
// those is the next ticket, not this one.
//
// Measured live against codex-cli 0.148.0 (ChatGPT auth, throwaway `/tmp`
// cwd, `scripts/codex-appserver-capture.py`) on 2026-08-24. Fixtures:
// `Fixtures/codex-appserver-single-agent.jsonl` (this translator's target) and
// `Fixtures/codex-appserver-delegating-turn.jsonl` (the ordering-hazard
// witness only — this translator does not attempt to map its subagent items).
//
// Three restructures from `codex exec --json`, all measured rather than
// inferred:
//   1. `agent_message`/`reasoning` STREAM real token deltas
//      (`item/agentMessage/delta`) before the item arrives whole on
//      `item/completed` — exec's "the whole reply arrives at once" comment is
//      architecturally false here. This translator emits one `contentDelta`
//      per streamed delta and does NOT re-emit the item's full text on
//      `item/completed` (that would double the text the transcript renders).
//   2. Token usage arrives as a SEPARATE `thread/tokenUsage/updated`
//      notification correlated by `threadId`/`turnId`, not inline on
//      `turn.completed`.
//   3. There is no standalone `turn.failed` frame. A failed turn folds into
//      `turn/completed` with `turn.status == "failed"` and `turn.error`
//      inline — see `translateTurnCompleted`.
//
// THE ORDERING HAZARD (measured, not hypothetical): a delegating session's
// child thread can post its `item/completed` and its own `turn/completed`
// AFTER the parent thread's `turn/completed` — 12-16s later in the captured
// fixture. This translator has NO "the run is over" flag keyed off any single
// thread's turn/completed: every method is switched on independently, keyed by
// the `threadId` the frame itself carries, so a late child frame arriving
// after the parent's terminal event translates exactly as it would if it had
// arrived first. `runCodexAppServerOrderingHazardChecks` pins this by replaying
// the delegating fixture and asserting the child's post-parent-completion
// frames still produce events (see that check's file for the naive version
// that failed RED first).
public struct CodexAppServerEventTranslator {
    private let compactionOperationID: UUID?
    private let compactionTrigger: AgentCompactionTrigger
    /// The FIRST thread this translator observes via `thread/started` — codex
    /// app-server does not deliver its own `thread/started` for a spawned
    /// child in the captured fixtures, so "first" and "primary" coincide in
    /// every observed session.
    public private(set) var providerThreadId: String?

    /// codex app-server mints real turn ids on `turn/start`'s response and
    /// `turn/started`'s notification — unlike `codex exec --json`, nothing
    /// here needs synthesizing or salting. Kept per-thread so a child thread's
    /// turn id is never confused with the parent's.
    private var sawSessionStart = false
    /// Retries codex announced since the current turn started.
    private var retryAttempts = 0
    /// Item ids that have actually streamed at least one `item/agentMessage/delta`.
    ///
    /// TR-07 — `item/completed` used to drop every `agentMessage`'s whole text
    /// unconditionally, on the belief that "the text already crossed as streamed
    /// deltas". That is a property of the CAPTURE it was written from, not of the
    /// protocol: in the 0.148.0 delegating fixture the parent streams 12 deltas
    /// and the child streams NONE, so a child's only copy of its answer was the
    /// one this translator threw away. (On 0.153.4 children do stream — measured
    /// — which is exactly why this is tracked per item rather than assumed either
    /// way. Whichever a given codex build does, the text crosses exactly once.)
    private var streamedItemIDs: Set<String> = []
    /// The legacy `thread/compacted` notification can accompany the newer
    /// `contextCompaction` item lifecycle. Reuse the item's id and suppress a
    /// second terminal boundary when both protocol shapes describe one compact.
    private var activeCompactionBoundaryByThread: [String: String] = [:]
    private var completedCompactionBoundaryIDs: Set<String> = []
    private var legacyCompactionSequenceByThread: [String: Int] = [:]
    /// Codex states its post-compaction size INSIDE the compaction turn: the
    /// `thread/tokenUsage/updated` between the `contextCompaction` item's start
    /// and completion carries a recounted `last` (input/output 0, `totalTokens`
    /// = its estimate of the compacted history — measured on 0.159.3). Held
    /// here so the boundary carries it as an estimated after-count; without it
    /// the boundary blanked the meter to "unknown" until the next turn.
    private var openCompactionItemByThread: [String: String] = [:]
    /// `thread.forkedFromId` per thread, so its cumulative totals say what
    /// they inherited (collaboration accounting).
    private var forkedFromByThread: [String: String] = [:]
    /// Threads this process saw start, so their first cumulative total counts
    /// from zero; a resumed thread's first total carries its history.
    private var startedThreads = Set<String>()
    /// The model id `thread/started` named per thread, when it did.
    private var modelByThread: [String: String] = [:]
    /// Set by `CodexAgentRunner` on the `thread/started` it synthesizes after a
    /// `thread/resume`: that thread did not start here, and its first total
    /// carries history this process never watched.
    public static let resumedMarker = "arrayResumed"
    private var recountedCompactionTokensByThread: [String: Int] = [:]
    private var workingDirectory: URL?
    /// A running command's text, directory and start, until it completes: the
    /// files it NAMES are checked then (`AgentShellMadeFiles`).
    private var shellCalls: [String: (command: String, directory: URL?, startedAt: Date)] = [:]
    private let now: @Sendable () -> Date
    private struct SpawnKey: Hashable {
        let parentThreadID: String
        let callID: String
    }
    private var childrenBySpawn: [SpawnKey: String] = [:]
    private var pendingBriefsBySpawn: [SpawnKey: String] = [:]
    private var childrenAwaitingBrief: Set<String> = []

    public var onRuntimeObservation: (@Sendable (AgentRuntimeObservation) -> Void)?
    /// Where `TranscriptShellCommandConfig` is read, per command, so flipping
    /// the setting applies to the next command a running agent issues.
    public var settingsDefaults: UserDefaults = .standard
    /// Structured provider-owned child identity. Kept out of
    /// `AgentRuntimeEvent` so provider thread ids remain a local routing detail.
    public var onSubagentAnnouncement: (@Sendable (
        _ parentThreadID: String,
        _ childThreadID: String,
        _ sourceItemID: String,
        _ displayLabel: String?
    ) -> Void)?

    /// The first unambiguous brief for a known child. The routing id may arrive
    /// on a different frame from the task and neither becomes timeline data.
    public var onSubagentTask: (@Sendable (_ childThreadID: String, _ brief: String) -> Void)?
    var onSubagentRolloutLookup: (@Sendable (String, String, String, String?) -> Void)?

    public init(
        workingDirectory: URL? = nil,
        compactionOperationID: UUID? = nil,
        compactionTrigger: AgentCompactionTrigger = .providerAutomatic,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.workingDirectory = workingDirectory?.standardizedFileURL
        self.compactionOperationID = compactionOperationID
        self.compactionTrigger = compactionTrigger
        self.now = now
    }

    /// Translate one JSON-RPC frame the harness/runner received on
    /// `app-server`'s stdout. Only server-originated NOTIFICATIONS carry
    /// translator-relevant content; request/response frames (the `id`-bearing
    /// replies to `thread/start`, `turn/start`, `thread/read`) are inert here
    /// — the harness reads the thread id it needs directly off the
    /// `thread/start` response, same as it reads it off `thread/started`.
    /// Unrecognised or malformed lines return [] — same drop-the-unknown
    /// discipline as `CodexEventTranslator`.
    public mutating func translate(line: String) -> [AgentRuntimeEvent] {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = object["method"] as? String,
              let params = object["params"] as? [String: Any]
        else {
            return []
        }

        // A request FROM codex (it carries an id). `CodexAppServerTransport`
        // answers every one with a decline; this records that it happened, so
        // a computer-use prompt Array refused is a visible row, not a silent
        // failure (`.plans/80-browser-computer-use`, §9).
        if let requestId = object["id"], !(requestId is NSNull) {
            return translateDeclinedServerRequest(method: method, requestId: "\(requestId)", params: params)
        }

        switch method {
        case "thread/started":
            return translateThreadStarted(params)
        case "thread/compacted":
            return translateThreadCompacted(params)
        case "turn/started":
            retryAttempts = 0
            return translateTurnStarted(params)
        // S3: a stream error codex is retrying ("Reconnecting... 2/5") is the
        // turn's status, not silence. A final one (willRetry false) is followed
        // by the failed turn/completed that carries it.
        case "error":
            guard (params["willRetry"] as? Bool) == true else { return [] }
            retryAttempts += 1
            let message = ((params["error"] as? [String: Any])?["message"] as? String) ?? ""
            var attempt = retryAttempts
            var maximum: Int?
            if let match = message.range(of: #"(\d+)\s*/\s*(\d+)"#, options: .regularExpression) {
                let parts = message[match].split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count == 2, let a = Int(parts[0]), let m = Int(parts[1]) { attempt = a; maximum = m }
            }
            onRuntimeObservation?(.providerRetry(AgentTurnPresence.Retry(
                attempt: attempt, maxAttempts: maximum, delay: nil, observedAt: now())))
            return []
        case "item/started":
            return translateItemStarted(params)
        case "item/agentMessage/delta":
            return translateAgentMessageDelta(params)
        case "rawResponseItem/completed":
            if let threadID = params["threadId"] as? String,
               let item = params["item"] as? [String: Any],
               let task = CodexSubagentNamingEvidence.rawSpawnBrief(item) {
                observeSpawnBrief(task.brief, parentThreadID: threadID, callID: task.callID)
            }
            return []
        case "item/completed":
            return translateItemCompleted(params)
        case "thread/tokenUsage/updated":
            return translateTokenUsage(params, emittedAtMs: object["emittedAtMs"])
        case "turn/completed":
            return translateTurnCompleted(params)
        // ST-01 — ACCOUNT quota. Not a timeline item: it leaves on the
        // host-local observation channel and produces no `AgentRuntimeEvent`,
        // because the allowance belongs to the codex login rather than to this
        // thread. This is the live production path — app-server is the default
        // transport (`CodexCLIBackend.transportOverride()`), so this frame
        // arrives on every turn and used to fall through `default:`.
        case "account/rateLimits/updated":
            if let limits = params["rateLimits"] as? [String: Any],
               let snapshot = AgentAccountQuota.codexSnapshot(
                    rateLimits: limits, observedAt: now()) {
                onRuntimeObservation?(.accountQuota(snapshot))
            }
            return []
        default:
            // thread/status/changed, mcpServer/startupStatus/updated,
            // turn/diff/updated, remoteControl/status/changed, and any method a
            // newer app-server adds. None of these are part of the normalized
            // timeline.
            return []
        }
    }

    public mutating func translate(stream lines: [String]) -> [AgentRuntimeEvent] {
        lines.flatMap { translate(line: $0) }
    }

    // MARK: - session / turn lifecycle

    private mutating func translateThreadStarted(_ params: [String: Any]) -> [AgentRuntimeEvent] {
        guard let thread = params["thread"] as? [String: Any],
              let id = thread["id"] as? String, !id.isEmpty
        else { return [] }
        if let parent = thread["forkedFromId"] as? String, !parent.isEmpty, parent != id { forkedFromByThread[id] = parent }
        if (params[Self.resumedMarker] as? Bool) != true { startedThreads.insert(id) }
        if let model = thread["model"] as? String, !model.trimmingCharacters(in: .whitespaces).isEmpty { modelByThread[id] = model }
        // Fire session-ready/running once, on the first thread/started this
        // translator ever sees (the primary thread). A measured caveat: no
        // captured session ever delivered a SECOND thread/started for a child,
        // so there is nothing to guard against yet — recorded here rather than
        // guessed at.
        guard !sawSessionStart else { return [] }
        sawSessionStart = true
        providerThreadId = id
        onRuntimeObservation?(.threadId(id))
        return [.sessionStateChanged(.ready), .sessionStateChanged(.running)]
    }

    private func translateTurnStarted(_ params: [String: Any]) -> [AgentRuntimeEvent] {
        guard let threadId = params["threadId"] as? String,
              let turn = params["turn"] as? [String: Any],
              let turnId = turn["id"] as? String
        else { return [] }
        return [.turnStarted(threadId: threadId, turnId: turnId)]
    }

    // MARK: - items

    /// One finished row per declined request: started and completed together,
    /// status `.declined`. The title is the request's own wording when it has
    /// some (an elicitation's `message`, e.g. "Allow ChatGPT to use Finder?").
    private mutating func translateDeclinedServerRequest(
        method: String,
        requestId: String,
        params: [String: Any]
    ) -> [AgentRuntimeEvent] {
        guard let threadId = params["threadId"] as? String, !threadId.isEmpty else { return [] }
        let itemId = "array-declined-request-\(requestId)"
        let message = (params["message"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let asked = message.isEmpty ? method : String(message.prefix(160))
        let title = "Declined: \(asked)"
        if let onRuntimeObservation {
            var fields: [(key: String, value: String)] = []
            if let server = params["serverName"] as? String, !server.isEmpty {
                fields.append((key: "server", value: server))
            }
            fields.append((key: "reason", value: "Array answers no provider permission requests"))
            onRuntimeObservation(.toolDetail(itemId: itemId, detail: AgentToolDetailObservation(
                phase: .started,
                toolName: title,
                fields: fields,
                observedAt: now()
            )))
        }
        return [
            .itemStarted(threadId: threadId, itemId: itemId, kind: .mcpToolCall, title: title),
            .itemCompleted(threadId: threadId, itemId: itemId, kind: .mcpToolCall, status: .declined),
        ]
    }

    private mutating func translateItemStarted(_ params: [String: Any]) -> [AgentRuntimeEvent] {
        guard let threadId = params["threadId"] as? String,
              let item = params["item"] as? [String: Any],
              let itemId = item["id"] as? String,
              let itemType = item["type"] as? String
        else { return [] }

        switch itemType {
        case "contextCompaction":
            activeCompactionBoundaryByThread[threadId] = itemId
            openCompactionItemByThread[threadId] = itemId
            recountedCompactionTokensByThread[threadId] = nil
            return [.compactionChanged(threadId: threadId, event: AgentCompactionLifecycleEvent(
                operationID: compactionOperationID,
                boundaryID: itemId,
                phase: .running,
                trigger: compactionTrigger,
                provider: "codex",
                observedAt: now()
            ))]
        case "subAgentActivity":
            guard let spawn = CodexSubagentNamingEvidence.Spawn(item: item) else { return [] }
            let key = SpawnKey(parentThreadID: threadId, callID: spawn.callID)
            guard childrenBySpawn[key] == nil else { return [] }
            childrenBySpawn[key] = spawn.childThreadID
            startedThreads.insert(spawn.childThreadID)
            childrenAwaitingBrief.insert(spawn.childThreadID)
            let label = CodexSubagentNamingEvidence.pathLabel(spawn.path) ?? item["agentNickname"] as? String
            onSubagentAnnouncement?(threadId, spawn.childThreadID, spawn.callID, label)
            if let brief = pendingBriefsBySpawn.removeValue(forKey: key) {
                deliverSubagentTask(brief, to: spawn.childThreadID)
            } else {
                onSubagentRolloutLookup?(threadId, spawn.childThreadID, spawn.callID, spawn.path)
            }
            return []

        case "userMessage", "collabAgentToolCall":
            observeSubagentTaskItem(item, type: itemType, threadID: threadId, itemID: itemId)
            return []

        case "webSearch":
            // TR-07 — `webSearch` was unmapped, so a codex agent that searched
            // the web drew NO row at all: the parent's searches AND every
            // search a subagent ran were invisible. Measured on 0.153.4, a
            // delegating turn spent 30s in which the child's only activity was
            // two `webSearch` items — which is exactly the window Dylan opened
            // the child tile in and found it blank.
            //
            // The query is EMPTY on `item/started` (it arrives on
            // `item/completed`), so this opens the row and the completion below
            // supplies the text. Two actions exist on the wire, and they are
            // different work: `search` runs a query, `openPage` fetches a URL.
            // Naming them apart is what lets `AgentToolKind` give one a
            // magnifying glass and the other a globe.
            if let onRuntimeObservation {
                onRuntimeObservation(.toolDetail(itemId: itemId, detail: AgentToolDetailObservation(
                    phase: .started, toolName: Self.webSearchToolName(item), observedAt: now())))
            }
            return [.itemStarted(
                threadId: threadId, itemId: itemId,
                kind: .webSearch, title: Self.webSearchToolName(item))]

        case "commandExecution":
            // Same I5 posture as exec: the EVENT's title is the generic literal
            // "Shell", never the command. The command (unwrapped) and, when it
            // is not the agent's home, the cwd ride the host-local side channel
            // only (launch polish, item J).
            if let command = Self.rawCommand(item["command"]) {
                shellCalls[itemId] = (command, Self.commandDirectory(item["cwd"]) ?? workingDirectory, now())
            }
            if let onRuntimeObservation {
                var fields: [(key: String, value: String)] = []
                if let command = AgentShellObservation.commandField(item["command"], defaults: settingsDefaults) {
                    fields.append(command)
                }
                if let cwd = AgentShellObservation.cwdField(
                    item["cwd"] as? String, home: workingDirectory, defaults: settingsDefaults) {
                    fields.append(cwd)
                }
                onRuntimeObservation(.toolDetail(itemId: itemId, detail: AgentToolDetailObservation(
                    phase: .started, toolName: "Shell", fields: fields, observedAt: now())))
            }
            return [.itemStarted(threadId: threadId, itemId: itemId, kind: .commandExecution, title: "Shell")]

        case "fileChange":
            // `changes[].path` / `.diff` are the SAME field shape as exec's
            // `file_change` (a rename of the outer type only, camelCase vs
            // snake_case). Path projects out of band only.
            if let onRuntimeObservation,
               let path = firstChangePath(item),
               let target = Self.resolvedTarget(path, workingDirectory: workingDirectory) {
                onRuntimeObservation(.toolActivity(
                    itemId: itemId,
                    activity: AgentObservedActivity(
                        operation: .editing,
                        targetPath: target,
                        startedAt: now(),
                        updatedAt: now(),
                        evidenceSource: .toolEvent,
                        otherTargets: otherChangePaths(item).compactMap {
                            Self.resolvedTarget($0, workingDirectory: workingDirectory)
                        })))
            }
            if let onRuntimeObservation {
                onRuntimeObservation(.toolDetail(itemId: itemId, detail: AgentToolDetailObservation(
                    phase: .started,
                    toolName: "Edit",
                    fields: changeBasenames(item).map { (key: "file", value: $0) },
                    fileChanges: fileDetails(item),
                    affectedFiles: ([firstChangePath(item)].compactMap { $0 } + otherChangePaths(item)).compactMap {
                        Self.resolvedTarget($0, workingDirectory: workingDirectory)
                    },
                    observedAt: now()
                )))
            }
            return [.itemStarted(threadId: threadId, itemId: itemId, kind: .fileChange, title: "Edit")]

        case "mcpToolCall":
            // T4b (0.7.26) — previously swallowed, so every MCP call drew no row:
            // Array's own `array_workspace` tools included, which left a codex
            // delegation's chip nothing to fold into and a refused delegate
            // silent. exec's `mcp_tool_call` mapping: tool and server are
            // identifiers, the arguments stay opaque. The item id is the call id
            // codex hands the server as `_meta.callId` (measured on 0.159.3), and
            // `array-workspace-mcp` makes it the request id a delegate's chip
            // carries — which is what supersedes this row.
            let title = (item["tool"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "MCP tool"
            if let onRuntimeObservation {
                let server = (item["server"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                var fields = server.map { [(key: "server", value: $0)] } ?? []
                // Array's own agent message is the one exception to opaque
                // arguments: its text is what the row is about.
                if server == "array_workspace",
                   let message = AgentToolDetailObservation.messageTextField(
                       toolName: title, arguments: item["arguments"] as? [String: Any] ?? [:]) {
                    fields.append(message)
                }
                onRuntimeObservation(.toolDetail(itemId: itemId, detail: AgentToolDetailObservation(
                    phase: .started,
                    toolName: title,
                    fields: fields,
                    observedAt: now()
                )))
            }
            return [.itemStarted(threadId: threadId, itemId: itemId, kind: .mcpToolCall, title: title)]

        default:
            // agentMessage/reasoning content arrives via delta + item.completed.
            // Other items outside the normalized timeline are also inert.
            return []
        }
    }

    private mutating func observeSubagentTaskItem(
        _ item: [String: Any], type: String, threadID: String, itemID: String
    ) {
        if type == "userMessage", childrenAwaitingBrief.contains(threadID),
           let brief = CodexSubagentNamingEvidence.textBrief(item["content"]) {
            deliverSubagentTask(brief, to: threadID)
        } else if type == "collabAgentToolCall",
                  item["tool"] as? String == "spawnAgent",
                  item["senderThreadId"] as? String == threadID,
                  let brief = CodexSubagentNamingEvidence.boundedBrief(item["prompt"] as? String) {
            observeSpawnBrief(brief, parentThreadID: threadID, callID: itemID)
        }
    }

    private mutating func observeSpawnBrief(_ brief: String, parentThreadID: String, callID: String) {
        let key = SpawnKey(parentThreadID: parentThreadID, callID: callID)
        if let childThreadID = childrenBySpawn[key] {
            deliverSubagentTask(brief, to: childThreadID)
        } else if pendingBriefsBySpawn.count < 128 {
            pendingBriefsBySpawn[key] = brief
        }
    }

    private mutating func deliverSubagentTask(_ brief: String, to childThreadID: String) {
        guard childrenAwaitingBrief.remove(childThreadID) != nil else { return }
        onSubagentTask?(childThreadID, brief)
    }

    /// exec's whole-message `contentDelta` becomes many small deltas here —
    /// this IS the restructure, not a bug. `streamKind` follows the item's own
    /// type field on the delta frame's sibling `item/started`... but
    /// app-server's delta notification carries no item TYPE, only itemId, so
    /// this translator assumes `.assistant` for every delta observed in the
    /// single-agent fixture (reasoning never streamed a delta live — see the
    /// header note). A future ticket mapping reasoning deltas needs to track
    /// itemId -> item type from `item/started` to disambiguate.
    private mutating func translateAgentMessageDelta(_ params: [String: Any]) -> [AgentRuntimeEvent] {
        guard let threadId = params["threadId"] as? String,
              let turnId = params["turnId"] as? String,
              let delta = params["delta"] as? String, !delta.isEmpty
        else { return [] }
        // Recorded BEFORE the guard on emptiness would matter: an item that
        // streamed anything at all has told its story, and `item/completed`
        // must not repeat it.
        if let itemId = params["itemId"] as? String { streamedItemIDs.insert(itemId) }
        return [.contentDelta(threadId: threadId, turnId: turnId, streamKind: .assistant, delta: delta)]
    }

    private mutating func translateItemCompleted(_ params: [String: Any]) -> [AgentRuntimeEvent] {
        guard let threadId = params["threadId"] as? String,
              let item = params["item"] as? [String: Any],
              let itemId = item["id"] as? String,
              let itemType = item["type"] as? String
        else { return [] }

        switch itemType {
        case "contextCompaction":
            activeCompactionBoundaryByThread[threadId] = itemId
            let recounted = openCompactionItemByThread[threadId] == itemId
                ? recountedCompactionTokensByThread[threadId] : nil
            openCompactionItemByThread[threadId] = nil
            recountedCompactionTokensByThread[threadId] = nil
            guard completedCompactionBoundaryIDs.insert(Self.compactionBoundaryKey(
                threadId: threadId, boundaryID: itemId)).inserted else { return [] }
            return [
                .compactionChanged(threadId: threadId, event: AgentCompactionLifecycleEvent(
                    operationID: compactionOperationID,
                    boundaryID: itemId,
                    phase: .succeeded,
                    trigger: compactionTrigger,
                    afterTokens: recounted.map { AgentCompactionTokenReading($0, precision: .estimated) },
                    provider: "codex",
                    observedAt: now()
                )),
                .itemStarted(threadId: threadId, itemId: itemId, kind: .compaction, title: AgentCompactionPayload.encodeTitle(
                    preTokens: nil,
                    // The same in-compaction recount the lifecycle carries, so
                    // the row can read "→ ≈6.1k"; never a number codex did not say.
                    postTokens: recounted,
                    automaticCompaction: compactionTrigger == .manual ? false : nil,
                    provider: "codex",
                    boundaryID: itemId,
                    trigger: compactionTrigger.providerValue,
                    postTokensEstimated: recounted == nil ? nil : true
                )),
                .itemCompleted(threadId: threadId, itemId: itemId, kind: .compaction, status: .completed),
            ]
        case "userMessage", "collabAgentToolCall":
            observeSubagentTaskItem(item, type: itemType, threadID: threadId, itemID: itemId)
            return []

        case "agentMessage":
            // Emit the whole text ONLY if this item never streamed. A streaming
            // item has already delivered every character (restructure #1) and
            // re-emitting would double it; a NON-streaming one — a subagent on
            // codex-cli 0.148.0, and whatever else a future build decides not to
            // stream — has delivered nothing, and dropping it is what left a
            // child tile blank while its parent reported the child's findings.
            guard !streamedItemIDs.contains(itemId),
                  let text = item["text"] as? String, !text.isEmpty,
                  let turnId = params["turnId"] as? String
            else { return [] }
            return [.contentDelta(
                threadId: threadId, turnId: turnId, streamKind: .assistant, delta: text
            )]

        case "webSearch":
            // `results[]` is fetched PAGE CONTENT — snippets, titles, domains.
            // It never crosses: the whitelist here is the same one claude's and
            // pi's searches publish, the query or the URL and nothing else.
            if let onRuntimeObservation {
                let action = item["action"] as? [String: Any]
                let isOpenPage = (action?["type"] as? String) == "openPage"
                let value = isOpenPage
                    ? (action?["url"] as? String) ?? (item["query"] as? String)
                    : (action?["query"] as? String) ?? (item["query"] as? String)
                let field = value
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .flatMap { $0.isEmpty ? nil : $0 }
                    .map { [(key: isOpenPage ? "url" : "query", value: $0)] } ?? []
                onRuntimeObservation(.toolDetail(itemId: itemId, detail: AgentToolDetailObservation(
                    phase: .started,
                    toolName: Self.webSearchToolName(item),
                    fields: field,
                    observedAt: now())))
                onRuntimeObservation(.toolDetail(itemId: itemId, detail: AgentToolDetailObservation(
                    phase: .ended, observedAt: now())))
            }
            return [.itemCompleted(
                threadId: threadId, itemId: itemId, kind: .webSearch, status: .completed)]

        case "commandExecution":
            let exitCode = Self.intValue(item["exitCode"])
            if let onRuntimeObservation {
                let output = (item["aggregatedOutput"] as? String)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .flatMap { $0.isEmpty ? nil : $0 }
                // codex measures the command itself (`durationMs`). The gap
                // between our two observation instants cannot stand in for it:
                // a quick command's started and completed frames arrive in the
                // same millisecond, which read "0.0s" whatever it took.
                let reported = (item["durationMs"] as? NSNumber).map { $0.doubleValue / 1000 }
                onRuntimeObservation(.toolDetail(itemId: itemId, detail: AgentToolDetailObservation(
                    phase: .ended,
                    outputPreview: output,
                    exitCode: exitCode,
                    reportedDuration: reported,
                    observedAt: now())))
            }
            var events: [AgentRuntimeEvent] = [.itemCompleted(
                threadId: threadId,
                itemId: itemId,
                kind: .commandExecution,
                status: exitCode == 0 ? .completed : .failed)]
            if let call = shellCalls.removeValue(forKey: itemId) {
                let made = AgentShellMadeFiles.detect(
                    command: call.command, workingDirectory: call.directory,
                    startedAt: call.startedAt, endedAt: now())
                if !made.isEmpty {
                    // Its own file-change item, right after the command's row:
                    // the turn's Changes card folds it in like a patch.
                    let madeID = AgentShellMadeFiles.itemID(forShellItem: itemId)
                    onRuntimeObservation?(.toolDetail(itemId: madeID, detail: AgentToolDetailObservation(
                        phase: .started, toolName: "Shell",
                        fileChanges: made.map(\.fileChange), affectedFiles: made.map(\.url), observedAt: now())))
                    events += [
                        .itemStarted(threadId: threadId, itemId: madeID, kind: .fileChange, title: "Shell"),
                        .itemCompleted(threadId: threadId, itemId: madeID, kind: .fileChange, status: .completed),
                    ]
                }
            }
            return events

        case "fileChange":
            let ok = (item["status"] as? String) == "completed"
            if let onRuntimeObservation {
                onRuntimeObservation(.toolDetail(itemId: itemId, detail: AgentToolDetailObservation(
                    phase: .ended, observedAt: now())))
            }
            return [.itemCompleted(
                threadId: threadId,
                itemId: itemId,
                kind: .fileChange,
                status: ok ? .completed : .failed)]

        case "mcpToolCall":
            // A refusal arrives as `status: failed` with an `isError` result, or
            // with `error` when codex itself declined the call; either text is
            // the row's error, never dropped.
            if let onRuntimeObservation {
                onRuntimeObservation(.toolDetail(itemId: itemId, detail: AgentToolDetailObservation(
                    phase: .ended,
                    outputPreview: Self.mcpOutputPreview(item),
                    observedAt: now())))
            }
            return [.itemCompleted(
                threadId: threadId,
                itemId: itemId,
                kind: .mcpToolCall,
                status: (item["status"] as? String) == "failed" ? .failed : .completed)]

        default:
            return []
        }
    }

    /// Older app-server versions report a completed compact as a thread-level
    /// notification. Newer versions use the `contextCompaction` item lifecycle;
    /// when both are present they describe the same boundary and must be applied
    /// once. Summary/message fields are deliberately ignored because they may
    /// contain the full private compacted prompt.
    private mutating func translateThreadCompacted(_ params: [String: Any]) -> [AgentRuntimeEvent] {
        guard let threadId = params["threadId"] as? String, !threadId.isEmpty else { return [] }
        let explicitBoundaryID = (params["boundaryId"] as? String)
            ?? (params["boundaryID"] as? String)
            ?? (params["compactionId"] as? String)
        let boundaryID: String
        if let explicitBoundaryID, !explicitBoundaryID.isEmpty {
            boundaryID = explicitBoundaryID
        } else if let active = activeCompactionBoundaryByThread[threadId] {
            boundaryID = active
        } else {
            // Legacy-only protocol. Prefer the provider turn or event timestamp
            // when supplied so later compactions in one thread remain distinct.
            let identity = (params["turnId"] as? String)
                ?? (params["emittedAtMs"] as? NSNumber)?.stringValue
            if let identity, !identity.isEmpty {
                boundaryID = "codex-thread:\(threadId):\(identity)"
            } else {
                let sequence = (legacyCompactionSequenceByThread[threadId] ?? 0) + 1
                legacyCompactionSequenceByThread[threadId] = sequence
                boundaryID = "codex-thread:\(threadId):\(sequence)"
            }
        }
        guard completedCompactionBoundaryIDs.insert(Self.compactionBoundaryKey(
            threadId: threadId, boundaryID: boundaryID)).inserted else { return [] }
        return compactionBoundaryEvents(threadId: threadId, boundaryID: boundaryID)
    }

    private func compactionBoundaryEvents(threadId: String, boundaryID: String) -> [AgentRuntimeEvent] {
        [
            .compactionChanged(threadId: threadId, event: AgentCompactionLifecycleEvent(
                operationID: compactionOperationID,
                boundaryID: boundaryID,
                phase: .succeeded,
                trigger: compactionTrigger,
                provider: "codex",
                observedAt: now()
            )),
            .itemStarted(threadId: threadId, itemId: boundaryID, kind: .compaction, title: AgentCompactionPayload.encodeTitle(
                preTokens: nil,
                postTokens: nil,
                automaticCompaction: compactionTrigger == .manual ? false : nil,
                provider: "codex",
                boundaryID: boundaryID,
                trigger: compactionTrigger.providerValue
            )),
            .itemCompleted(threadId: threadId, itemId: boundaryID, kind: .compaction, status: .completed),
        ]
    }

    private static func compactionBoundaryKey(threadId: String, boundaryID: String) -> String {
        "\(threadId.utf8.count):\(threadId)\(boundaryID)"
    }

    /// `error.message`, else the result's joined text blocks.
    private static func mcpOutputPreview(_ item: [String: Any]) -> String? {
        let error = (item["error"] as? [String: Any])?["message"] as? String
        let text = error ?? ((item["result"] as? [String: Any])?["content"] as? [[String: Any]])?
            .compactMap { ($0["type"] as? String) == "text" ? $0["text"] as? String : nil }
            .joined(separator: "\n")
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    // MARK: - token usage

    /// A SEPARATE notification (restructure #2), correlated by
    /// `threadId`/`turnId` rather than riding `turn.completed`. `total` is the
    /// cumulative-for-session figure — the same accounting semantics
    /// `CodexEventTranslator` reads off exec's `turn.completed.usage`, so this
    /// maps to the identical `TokenUsageSnapshot`.
    ///
    /// `last` is this REQUEST's own tokens and `modelContextWindow` its limit —
    /// the occupancy reading, live and mid-turn (T1). `last.totalTokens` is
    /// what codex's own context indicator and the rollout path
    /// (`CodexRolloutTelemetry`) read; `total` is cumulative and never reaches
    /// the ring.
    /// `emittedAtMs` is codex's own send time on the frame. It orders cumulative
    /// totals for collaboration accounting, so a replayed older total is
    /// recognisably late rather than a counter reset.
    private mutating func translateTokenUsage(_ params: [String: Any], emittedAtMs: Any? = nil) -> [AgentRuntimeEvent] {
        guard let threadId = params["threadId"] as? String,
              let usage = params["tokenUsage"] as? [String: Any]
        else { return [] }
        var events: [AgentRuntimeEvent] = []
        if let total = usage["total"] as? [String: Any] {
            let input = Self.intValue(total["inputTokens"])
            let output = Self.intValue(total["outputTokens"])
            if (input ?? 0) + (output ?? 0) > 0 {
                var snapshot = TokenUsageSnapshot(inputTokens: input ?? 0, outputTokens: output ?? 0, totalCostUsd: nil,
                    observedAt: (emittedAtMs as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) },
                    accountingForkedFrom: forkedFromByThread[threadId])
                // `cachedInputTokens` is a subset of `inputTokens`. Every capture
                // reports `cacheWriteInputTokens` as 0 while its cached reads
                // grow, so it is not a measurement: unknown.
                let cached = Self.intValue(total["cachedInputTokens"])
                snapshot.typedCounts = .init(
                    uncachedInput: input.flatMap { input in cached.flatMap { input >= $0 ? input - $0 : nil } },
                    cacheRead: cached, cacheWrite: nil, output: output)
                snapshot.accountingSession = threadId
                snapshot.accountingSessionStarted = startedThreads.contains(threadId)
                snapshot.accountingTurn = (params["turnId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                snapshot.accountingModel = modelByThread[threadId]
                events.append(.tokenUsageUpdated(threadId: threadId, snapshot: snapshot))
            }
        }
        if let last = usage["last"] as? [String: Any],
           let used = Self.intValue(last["totalTokens"]), used > 0 {
            if openCompactionItemByThread[threadId] != nil {
                recountedCompactionTokensByThread[threadId] = used
            }
            events.append(.contextWindowUpdated(threadId: threadId, snapshot: AgentContextWindowSnapshot(
                usedTokens: used,
                maxTokens: Self.intValue(usage["modelContextWindow"]).flatMap { $0 > 0 ? $0 : nil },
                inputTokens: Self.intValue(last["inputTokens"]),
                outputTokens: Self.intValue(last["outputTokens"]),
                cacheReadTokens: Self.intValue(last["cachedInputTokens"]),
                cacheWriteTokens: Self.intValue(last["cacheWriteInputTokens"]),
                observedAt: now(),
                source: .codexRolloutTokenCount,
                freshness: .live)))
        }
        return events
    }

    // MARK: - turn completion

    /// No standalone `turn.failed` frame exists on app-server (restructure
    /// #3): a failed turn folds into `turn/completed` with `turn.status ==
    /// "failed"` and `turn.error` populated inline. Mirrors exec's I5 posture
    /// — `errorMessage` is a short code only, never the error body (which can
    /// quote tool output or model text).
    private func translateTurnCompleted(_ params: [String: Any]) -> [AgentRuntimeEvent] {
        guard let threadId = params["threadId"] as? String,
              let turn = params["turn"] as? [String: Any],
              let turnId = turn["id"] as? String
        else { return [] }
        let failed = (turn["status"] as? String) == "failed"
        var code: String?
        if failed, let error = turn["error"] as? [String: Any] {
            let message = error["message"] as? String
            // A bare code, or an object keyed by the code (`{"usageLimitExceeded": …}`).
            let codexErrorInfo = error["codexErrorInfo"] as? String
                ?? (error["codexErrorInfo"] as? [String: Any]).flatMap { $0.count == 1 ? $0.keys.first : nil }
            let errorCode = error["code"] as? String
            let errorType = error["type"] as? String
            let contextFull = AgentContextFullRecovery.isContextFull(
                provider: "codex",
                candidates: [codexErrorInfo, errorCode, errorType, message])
            if contextFull {
                code = AgentContextFullRecovery.canonicalErrorMessage
            }
            // The API's own account/transport failure in its own words
            // ("unexpected status 401 Unauthorized"); otherwise the short code.
            if !contextFull {
                code = AgentFailureText.providerMessage(message)
                    ?? errorCode ?? errorType ?? codexErrorInfo
                // `usage_limit_exceeded` is the structured usage stop. Keep
                // Codex's own sentence when it has one; else the code, which
                // `AgentUsageLimitStop` reads as a stop.
                if let info = codexErrorInfo, AgentUsageLimitStop.classify(errorMessage: info, now: Date()) != nil,
                   AgentUsageLimitStop.classify(errorMessage: code, now: Date()) == nil {
                    code = info
                }
            }
        }
        // T5 — `turn/interrupt` ends the turn `interrupted`; reporting that as
        // completed drained the queue into a turn the user had just stopped.
        let interrupted = (turn["status"] as? String) == "interrupted"
        return [
            .turnCompleted(
                threadId: threadId, turnId: turnId,
                outcome: failed ? .failed : (interrupted ? .interrupted : .completed),
                errorMessage: code),
            .sessionStateChanged(.ready),
        ]
    }

    // MARK: - helpers

    private func firstChangePath(_ item: [String: Any]) -> String? {
        guard let changes = item["changes"] as? [[String: Any]] else { return nil }
        return changes.lazy.compactMap { $0["path"] as? String }.first
    }

    private func otherChangePaths(_ item: [String: Any]) -> [String] {
        guard let changes = item["changes"] as? [[String: Any]] else { return [] }
        return Array(changes.compactMap { $0["path"] as? String }.dropFirst())
    }

    private func changeBasenames(_ item: [String: Any]) -> [String] {
        guard let changes = item["changes"] as? [[String: Any]] else { return [] }
        return changes.compactMap { change in
            guard let path = change["path"] as? String,
                  !path.isEmpty,
                  !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            else { return nil }
            return URL(fileURLWithPath: path).lastPathComponent
        }
    }

    private func fileDetails(_ item: [String: Any]) -> [AgentToolDetailObservation.FileChange] {
        CodexFileChangeReader.fileDetails(item)
    }

    /// A `webSearch` item's two actions are different work and read as
    /// different rows. The names are chosen so `AgentToolKind` classifies them
    /// without a second table: "Web search" tokenizes to .search (magnifying
    /// glass, "Searched for ..."), "Fetch page" to .fetch (globe, "Fetched ...").
    private static func webSearchToolName(_ item: [String: Any]) -> String {
        let action = item["action"] as? [String: Any]
        return (action?["type"] as? String) == "openPage" ? "Fetch page" : "Web search"
    }

    private static let maximumObservedPathBytes = 4_096

    /// A command as codex ran it: the script of a `[shell, -lc, script]` argv,
    /// or the string itself.
    static func rawCommand(_ value: Any?) -> String? {
        if let text = value as? String { return text.isEmpty ? nil : text }
        if let argv = value as? [String], let last = argv.last, !last.isEmpty { return last }
        return nil
    }

    /// A command's directory: a path, or the `file://` URL a rollout records.
    static func commandDirectory(_ value: Any?) -> URL? {
        guard let raw = value as? String, !raw.isEmpty else { return nil }
        if let url = URL(string: raw), url.isFileURL { return url.standardizedFileURL }
        return (raw as NSString).isAbsolutePath ? URL(fileURLWithPath: raw).standardizedFileURL : nil
    }

    static func resolvedTarget(_ raw: String, workingDirectory: URL?) -> URL? {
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

    private static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let value as Int:
            return value
        case let value as NSNumber:
            return value.intValue
        case let value as Double where value.isFinite:
            return Int(value)
        default:
            return nil
        }
    }
}
