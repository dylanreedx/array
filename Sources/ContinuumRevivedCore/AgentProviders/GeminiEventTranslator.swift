import ContinuumRevivedAgentContent
import Foundation

/// Pure translator for Antigravity's ACP server (`agy acp`) JSON-RPC notification
/// and permission-request stream into Array's I5-pure `AgentRuntimeEvent`s and
/// host-local `AgentRuntimeObservation` side channel.
///
/// Cross-platform (no `Process` or AppKit dependency) so deterministic JSONL
/// fixtures replay offline in `ContinuumRevivedCoreChecks` and iOS builds stay whole.
public struct GeminiEventTranslator {
    public struct PermissionRequestContext: Equatable, Sendable {
        public let requestID: String
        public let toolCallID: String?
        /// The option agy offered for each answer, nil when it offered none:
        /// an id Array made up would be a guess at agy's vocabulary.
        public let allowOnceOptionID: String?
        public let allowAlwaysOptionID: String?
        public let cancelOptionID: String?
    }

    private var threadId: String = "gemini-unknown"
    private let runToken: String
    private var turnCounter: Int = 0
    private var currentTurnId: String
    private var sawSessionStart = false
    private var emittedThoughtInTurn = false
    private var workingDirectory: URL?
    private var activeModel: String?
    private let now: @Sendable () -> Date

    private var startedItems: [String: ItemKind] = [:]
    private var completedItems: Set<String> = []
    private var pendingPermissions: [String: PermissionRequestContext] = [:]

    /// Suppresses historical `session/update` replay during `session/load` so
    /// resuming an existing Array tile does not duplicate persisted turns.
    public var suppressHistoryReplay = false

    public var onRuntimeObservation: (@Sendable (AgentRuntimeObservation) -> Void)?
    public var settingsDefaults: UserDefaults = .standard

    public init(
        workingDirectory: URL? = nil,
        activeModel: String? = nil,
        runToken: String = UUID().uuidString.lowercased().prefix(8).description,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.workingDirectory = workingDirectory?.standardizedFileURL
        self.activeModel = activeModel
        self.runToken = runToken
        self.now = now
        self.currentTurnId = "gemini-unknown#\(runToken)-t0"
    }

    public mutating func setActiveModel(_ model: String?) {
        self.activeModel = model
    }

    /// Records the ACP `sessionId` returned by `session/new` or `session/load`.
    public mutating func noteSessionStarted(sessionId: String) -> [AgentRuntimeEvent] {
        guard !sessionId.isEmpty else { return [] }
        threadId = sessionId
        onRuntimeObservation?(.providerSessionId(sessionId))
        if let workingDirectory {
            onRuntimeObservation?(.workingDirectory(workingDirectory, observedAt: now()))
        }
        guard !sawSessionStart else { return [] }
        sawSessionStart = true
        return [.sessionStateChanged(.ready)]
    }

    /// Opens a new prompt turn before `session/prompt` streams updates.
    public mutating func beginTurn() -> [AgentRuntimeEvent] {
        turnCounter += 1
        currentTurnId = "\(threadId)#\(runToken)-t\(turnCounter)"
        emittedThoughtInTurn = false
        var events: [AgentRuntimeEvent] = []
        if !sawSessionStart {
            sawSessionStart = true
            events.append(.sessionStateChanged(.ready))
        }
        events.append(.turnStarted(threadId: threadId, turnId: currentTurnId))
        return events
    }

    public func permissionContext(for requestID: String) -> PermissionRequestContext? {
        pendingPermissions[requestID]
    }

    public mutating func markPermissionResolved(requestID: String, decision: ApprovalDecision) -> [AgentRuntimeEvent] {
        pendingPermissions.removeValue(forKey: requestID)
        return [.requestResolved(threadId: threadId, requestId: requestID, decision: decision.rawValue)]
    }

    /// Translates one NDJSON JSON-RPC frame from `agy acp` stdout.
    public mutating func translate(line: String) -> [AgentRuntimeEvent] {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let method = object["method"] as? String,
              let params = object["params"] as? [String: Any]
        else {
            return []
        }

        if let sessionId = params["sessionId"] as? String, !sessionId.isEmpty, threadId == "gemini-unknown" {
            threadId = sessionId
            onRuntimeObservation?(.providerSessionId(sessionId))
        }

        switch method {
        case "session/update":
            guard let update = params["update"] as? [String: Any],
                  let kind = update["sessionUpdate"] as? String else { return [] }
            if suppressHistoryReplay, kind != "available_commands_update", kind != "session_info_update" {
                return []
            }
            return translateSessionUpdate(kind: kind, update: update)

        case "session/request_permission":
            guard !suppressHistoryReplay, let rawId = object["id"], !(rawId is NSNull) else { return [] }
            return translatePermissionRequest(rawId: rawId, params: params)

        default:
            return []
        }
    }

    /// Closes the current turn from `session/prompt`'s JSON-RPC result object.
    public mutating func completeTurn(promptResponse: [String: Any]) -> [AgentRuntimeEvent] {
        var events: [AgentRuntimeEvent] = []

        // Cumulative turn token accounting (never context occupancy).
        if let usage = promptResponse["usage"] as? [String: Any] {
            let input = Self.intValue(usage["inputTokens"]) ?? 0
            let output = Self.intValue(usage["outputTokens"]) ?? 0
            let cachedRead = Self.intValue(usage["cachedReadTokens"])
            let cachedWrite = Self.intValue(usage["cachedWriteTokens"])
            if input > 0 || output > 0 {
                var snapshot = TokenUsageSnapshot(inputTokens: input, outputTokens: output, totalCostUsd: nil)
                if cachedRead != nil || cachedWrite != nil {
                    let uncached = max(0, input - (cachedRead ?? 0) - (cachedWrite ?? 0))
                    snapshot.typedCounts = TokenUsageSnapshot.TypedCounts(
                        uncachedInput: uncached,
                        cacheRead: cachedRead,
                        cacheWrite: cachedWrite,
                        output: output)
                }
                events.append(.tokenUsageUpdated(
                    threadId: threadId,
                    snapshot: snapshot
                ))
            }
        }

        let stopReason = (promptResponse["stopReason"] as? String) ?? "end_turn"
        // `max_tokens` is the response's output cap, not a full context. Claude
        // and Codex end an output-capped turn as completed, so this does too,
        // and never offers context-full recovery. Not measured from agy.
        // Claude and Codex show a refusal as a failed turn with its reason. ACP's
        // `refusal` carries no text, so the reason is Array's. Not measured from agy.
        let outcome: TurnOutcome
        switch stopReason {
        case "cancelled": outcome = .interrupted
        case "refusal": outcome = .failed
        default: outcome = .completed
        }

        events.append(.turnCompleted(
            threadId: threadId,
            turnId: currentTurnId,
            outcome: outcome,
            errorMessage: outcome == .failed ? "Gemini declined to answer this request." : nil
        ))
        return events
    }

    /// agy no longer had the stored session, so this turn runs in a fresh one.
    /// The same row Pi's discarded conversation shows.
    public func lostSessionNotice(newSessionId: String) -> [AgentRuntimeEvent] {
        let itemId = "gemini-session-replaced:\(newSessionId)"
        return [
            .itemStarted(
                threadId: threadId, itemId: itemId, kind: .error,
                title: "Antigravity no longer has this conversation, so Gemini started a fresh one. It doesn't remember earlier messages."),
            .itemCompleted(threadId: threadId, itemId: itemId, kind: .error, status: .failed),
        ]
    }

    // MARK: - Private Update Handlers

    private mutating func translateSessionUpdate(kind: String, update: [String: Any]) -> [AgentRuntimeEvent] {
        switch kind {
        case "agent_message_chunk":
            guard let text = Self.contentText(from: update["content"]), !text.isEmpty else { return [] }
            return [.contentDelta(threadId: threadId, turnId: currentTurnId, streamKind: .assistant, delta: text)]

        case "agent_thought_chunk":
            guard let text = Self.contentText(from: update["content"]), !text.isEmpty else { return [] }
            let prefix = emittedThoughtInTurn ? "\n\n" : ""
            emittedThoughtInTurn = true
            return [.contentDelta(threadId: threadId, turnId: currentTurnId, streamKind: .reasoning, delta: prefix + text)]

        case "tool_call":
            return translateToolCall(update: update, isUpdateFrame: false)

        case "tool_call_update":
            return translateToolCall(update: update, isUpdateFrame: true)

        case "session_info_update":
            if let title = (update["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                onRuntimeObservation?(.providerTitle(title))
            }
            return []

        case "available_commands_update":
            guard let list = update["availableCommands"] as? [[String: Any]] else { return [] }
            let names = list.compactMap { ($0["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !names.isEmpty {
                onRuntimeObservation?(.advertisedCommands(names))
            }
            return []

        case "usage_update":
            guard let used = Self.intValue(update["used"]), used >= 0 else { return [] }
            let size = Self.intValue(update["size"])
            let window = (size ?? 0) > 0 ? size : nil
            let snapshot = AgentContextWindowSnapshot(
                usedTokens: used,
                maxTokens: window,
                contextModel: activeModel,
                observedAt: now(),
                source: .geminiUsageUpdate,
                freshness: .live
            )
            return [.contextWindowUpdated(threadId: threadId, snapshot: snapshot)]

        default:
            return []
        }
    }

    private mutating func translateToolCall(update: [String: Any], isUpdateFrame: Bool) -> [AgentRuntimeEvent] {
        guard let itemId = (update["toolCallId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !itemId.isEmpty else { return [] }

        let acpKind = (update["kind"] as? String)?.lowercased() ?? "other"
        let rawTitle = (update["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let statusRaw = (update["status"] as? String)?.lowercased() ?? (isUpdateFrame ? "completed" : "in_progress")
        let locations = update["locations"] as? [[String: Any]] ?? []
        let contentItems = update["content"] as? [[String: Any]] ?? []

        let classification = Self.classifyTool(
            acpKind: acpKind,
            update: update,
            contentItems: contentItems,
            existingKind: startedItems[itemId]
        )
        let itemKind = classification.itemKind
        let safeTitle = classification.safeTitle
        let instant = now()

        let extracted = Self.extractToolDetails(
            acpKind: acpKind,
            classification: classification,
            rawTitle: rawTitle,
            locations: locations,
            contentItems: contentItems,
            workingDirectory: workingDirectory,
            defaults: settingsDefaults
        )

        var events: [AgentRuntimeEvent] = []

        if startedItems[itemId] == nil {
            startedItems[itemId] = itemKind
            if let activityOp = classification.activityOperation {
                onRuntimeObservation?(.toolActivity(
                    itemId: itemId,
                    activity: AgentObservedActivity(
                        operation: activityOp,
                        targetPath: extracted.primaryLocationURL,
                        startedAt: instant,
                        updatedAt: instant,
                        evidenceSource: .toolEvent
                    )
                ))
            }
            onRuntimeObservation?(.toolDetail(
                itemId: itemId,
                detail: AgentToolDetailObservation(
                    phase: .started,
                    toolName: safeTitle,
                    fields: extracted.fields,
                    fileChanges: extracted.fileChanges,
                    observedAt: instant
                )
            ))
            events.append(.itemStarted(threadId: threadId, itemId: itemId, kind: itemKind, title: safeTitle))
        }

        let isTerminal = statusRaw == "completed" || statusRaw == "failed" || statusRaw == "cancelled"
        if isTerminal, !completedItems.contains(itemId) {
            completedItems.insert(itemId)
            onRuntimeObservation?(.toolDetail(
                itemId: itemId,
                detail: AgentToolDetailObservation(
                    phase: .ended,
                    toolName: safeTitle,
                    fields: extracted.fields,
                    outputPreview: extracted.outputPreview,
                    fileChanges: extracted.fileChanges,
                    observedAt: instant
                )
            ))
            let itemStatus: ItemStatus = statusRaw == "completed" ? .completed : .failed
            events.append(.itemCompleted(threadId: threadId, itemId: itemId, kind: itemKind, status: itemStatus))
        }

        return events
    }

    private mutating func translatePermissionRequest(rawId: Any, params: [String: Any]) -> [AgentRuntimeEvent] {
        let requestID: String
        if let s = rawId as? String { requestID = s }
        else if let i = rawId as? Int { requestID = String(i) }
        else if let n = rawId as? NSNumber { requestID = n.stringValue }
        else { requestID = "\(rawId)" }

        let toolCall = params["toolCall"] as? [String: Any]
        let toolCallID = toolCall?["toolCallId"] as? String
        let acpKind = (toolCall?["kind"] as? String)?.lowercased() ?? "other"

        let options = params["options"] as? [[String: Any]] ?? []
        // Chosen by ACP option kind. agy 1.5.26 offers only `allow`
        // (allow_once) and `deny` (reject_once), so "always" falls back to once.
        func option(_ kinds: [String]) -> String? {
            for kind in kinds {
                if let id = options.first(where: { ($0["kind"] as? String) == kind })?["optionId"] as? String { return id }
            }
            return nil
        }
        let allowOnce = option(["allow_once"])
        let allowAlways = option(["allow_always"]) ?? allowOnce
        let cancel = option(["reject_once", "reject_always"])

        pendingPermissions[requestID] = PermissionRequestContext(
            requestID: requestID,
            toolCallID: toolCallID,
            allowOnceOptionID: allowOnce,
            allowAlwaysOptionID: allowAlways,
            cancelOptionID: cancel
        )

        let approvalKind: ApprovalKind
        switch acpKind {
        case "edit", "delete", "move":
            approvalKind = .applyPatchApproval
        case "execute":
            approvalKind = .commandExecutionApproval
        default:
            approvalKind = .toolUserInput
        }

        return [.requestOpened(threadId: threadId, requestId: requestID, kind: approvalKind)]
    }

    // MARK: - Pure Classification & Sanitization Helpers

    private struct ToolClassification {
        let itemKind: ItemKind
        /// Strict I5-safe tool identifier (never contains raw paths, args, or commands).
        let safeTitle: String
        let mcpServerName: String?
        let activityOperation: AgentObservedActivity.Operation?
    }

    private struct ExtractedToolDetails {
        let fields: [(key: String, value: String)]
        let fileChanges: [AgentToolDetailObservation.FileChange]
        let outputPreview: String?
        let primaryLocationURL: URL?
    }

    /// agy runs every MCP tool through its own `call_mcp_tool`, naming the
    /// server and tool in `rawInput` (measured on agy 1.5.26:
    /// `{"ServerName":"array_workspace","ToolName":"…","Arguments":{…}}`).
    static func mcpTool(in update: [String: Any]) -> (toolName: String, serverName: String)? {
        let input = (update["rawInput"] as? [String: Any]) ?? (update["args"] as? [String: Any])
        guard let input,
              let tool = (input["ToolName"] as? String)?.trimmingCharacters(in: .whitespaces),
              let server = (input["ServerName"] as? String)?.trimmingCharacters(in: .whitespaces),
              !tool.isEmpty, !server.isEmpty, !tool.contains("/"), !tool.contains(" ") else { return nil }
        return (toolName: tool, serverName: server)
    }

    private static func classifyTool(
        acpKind: String,
        update: [String: Any],
        contentItems: [[String: Any]],
        existingKind: ItemKind?
    ) -> ToolClassification {
        let hasDiff = contentItems.contains { ($0["type"] as? String) == "diff" }

        if let mcp = mcpTool(in: update) {
            let op: AgentObservedActivity.Operation?
            if let arrayTool = ArrayWorkspaceTool(toolName: mcp.toolName) {
                switch arrayTool.kind {
                case .read: op = .reading
                case .edit: op = .editing
                case .search: op = .searching
                default: op = .inspecting
                }
            } else {
                op = .running
            }
            return ToolClassification(
                itemKind: existingKind ?? .mcpToolCall,
                safeTitle: mcp.toolName,
                mcpServerName: mcp.serverName,
                activityOperation: op
            )
        }

        if hasDiff || acpKind == "edit" || acpKind == "delete" || acpKind == "move" {
            let safeName = acpKind == "delete" ? "delete_file" : acpKind == "move" ? "move_file" : "edit_file"
            return ToolClassification(
                itemKind: existingKind ?? .fileChange,
                safeTitle: safeName,
                mcpServerName: nil,
                activityOperation: .editing
            )
        }

        switch acpKind {
        case "read":
            return ToolClassification(
                itemKind: existingKind ?? .commandExecution,
                safeTitle: "read_file",
                mcpServerName: nil,
                activityOperation: .reading
            )
        case "search":
            return ToolClassification(
                itemKind: existingKind ?? .commandExecution,
                safeTitle: "search",
                mcpServerName: nil,
                activityOperation: .searching
            )
        case "fetch":
            return ToolClassification(
                itemKind: existingKind ?? .webSearch,
                safeTitle: "web_fetch",
                mcpServerName: nil,
                activityOperation: .searching
            )
        case "execute":
            return ToolClassification(
                itemKind: existingKind ?? .commandExecution,
                safeTitle: "run_shell_command",
                mcpServerName: nil,
                activityOperation: .running
            )
        case "think":
            return ToolClassification(
                itemKind: existingKind ?? .commandExecution,
                safeTitle: "think",
                mcpServerName: nil,
                activityOperation: .thinking
            )
        case "switch_mode":
            return ToolClassification(
                itemKind: existingKind ?? .plan,
                safeTitle: "plan",
                mcpServerName: nil,
                activityOperation: .thinking
            )
        default:
            return ToolClassification(
                itemKind: existingKind ?? .commandExecution,
                safeTitle: "tool",
                mcpServerName: nil,
                activityOperation: .running
            )
        }
    }

    private static func extractToolDetails(
        acpKind: String,
        classification: ToolClassification,
        rawTitle: String?,
        locations: [[String: Any]],
        contentItems: [[String: Any]],
        workingDirectory: URL?,
        defaults: UserDefaults
    ) -> ExtractedToolDetails {
        var fields: [(key: String, value: String)] = []
        var fileChanges: [AgentToolDetailObservation.FileChange] = []
        var textBlocks: [String] = []
        var primaryURL: URL?

        if let server = classification.mcpServerName {
            fields.append((key: "server", value: server))
        }

        for loc in locations {
            guard let rawPath = (loc["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawPath.isEmpty else { continue }
            let resolvedURL: URL
            if (rawPath as NSString).isAbsolutePath {
                resolvedURL = URL(fileURLWithPath: rawPath).standardizedFileURL
            } else if let workingDirectory {
                resolvedURL = workingDirectory.appendingPathComponent(rawPath).standardizedFileURL
            } else {
                resolvedURL = URL(fileURLWithPath: rawPath)
            }
            if primaryURL == nil { primaryURL = resolvedURL }

            let displayPath = relativeDisplayPath(rawPath: rawPath, resolvedURL: resolvedURL, workingDirectory: workingDirectory)
            if fields.count < AgentToolDetailObservation.maxFields,
               !fields.contains(where: { $0.key == "path" && $0.value == displayPath }) {
                fields.append((key: "path", value: displayPath))
            }
        }

        for item in contentItems {
            let itemType = (item["type"] as? String) ?? ""
            if itemType == "diff", let rawPath = item["path"] as? String, !rawPath.isEmpty {
                let resolvedURL: URL
                if (rawPath as NSString).isAbsolutePath {
                    resolvedURL = URL(fileURLWithPath: rawPath).standardizedFileURL
                } else if let workingDirectory {
                    resolvedURL = workingDirectory.appendingPathComponent(rawPath).standardizedFileURL
                } else {
                    resolvedURL = URL(fileURLWithPath: rawPath)
                }
                if primaryURL == nil { primaryURL = resolvedURL }

                let displayPath = relativeDisplayPath(rawPath: rawPath, resolvedURL: resolvedURL, workingDirectory: workingDirectory)
                let oldText = item["oldText"] as? String
                let newText = (item["newText"] as? String) ?? ""
                let metaKind = ((item["_meta"] as? [String: Any])?["kind"] as? String)?.lowercased()

                let action: AgentToolDetailObservation.FileAction
                let counts: (added: UInt?, removed: UInt?)
                if metaKind == "add" || (oldText == nil && !newText.isEmpty) {
                    action = .add
                    counts = (AgentFileChangeCounting.lineCount(newText), 0)
                } else if metaKind == "delete" || (oldText != nil && newText.isEmpty && acpKind == "delete") {
                    action = .delete
                    counts = (0, oldText.map(AgentFileChangeCounting.lineCount))
                } else if let oldText {
                    action = .edit
                    if let measured = AgentFileChangeCounting.replacementCounts(old: oldText, new: newText) {
                        counts = (measured.added, measured.removed)
                    } else {
                        counts = (nil, nil)
                    }
                } else {
                    action = .write
                    counts = (AgentFileChangeCounting.lineCount(newText), nil)
                }

                let preview = makeSimpleUnifiedPreview(path: displayPath, oldText: oldText, newText: newText)
                fileChanges.append(AgentToolDetailObservation.FileChange(
                    action: action,
                    path: displayPath,
                    diffPreview: preview,
                    addedLines: counts.added,
                    removedLines: counts.removed
                ))
            } else if itemType == "content", let text = contentText(from: item["content"]), !text.isEmpty {
                textBlocks.append(SecretRedactor.redact(text))
            }
        }

        // Fallback fileChange entry if ACP reported `kind: edit/delete/move` via `locations` without a `diff` block.
        if classification.itemKind == .fileChange, fileChanges.isEmpty, let firstPath = fields.first(where: { $0.key == "path" })?.value {
            let action: AgentToolDetailObservation.FileAction = acpKind == "delete" ? .delete : .edit
            fileChanges.append(AgentToolDetailObservation.FileChange(action: action, path: firstPath))
        }

        if acpKind == "execute", classification.mcpServerName == nil,
           let cmdField = AgentShellObservation.commandField(rawTitle, defaults: defaults) {
            fields.insert(cmdField, at: 0)
        }

        let joinedOutput = textBlocks.isEmpty ? nil : textBlocks.joined(separator: "\n")
        return ExtractedToolDetails(
            fields: fields,
            fileChanges: fileChanges,
            outputPreview: joinedOutput,
            primaryLocationURL: primaryURL
        )
    }

    private static func relativeDisplayPath(rawPath: String, resolvedURL: URL, workingDirectory: URL?) -> String {
        if let workingDirectory {
            let rootPath = workingDirectory.standardizedFileURL.path
            let targetPath = resolvedURL.standardizedFileURL.path
            if targetPath.hasPrefix(rootPath + "/") {
                return String(targetPath.dropFirst(rootPath.count + 1))
            }
        }
        return AgentToolDetailDisplaySanitizer.path(rawPath) ?? resolvedURL.lastPathComponent
    }

    private static func makeSimpleUnifiedPreview(path: String, oldText: String?, newText: String) -> String? {
        let oldLines = (oldText ?? "").split(separator: "\n", omittingEmptySubsequences: false)
        let newLines = newText.split(separator: "\n", omittingEmptySubsequences: false)
        guard oldLines.count + newLines.count <= 80 else { return nil }
        var out: [String] = ["--- a/\(path)", "+++ b/\(path)", "@@ -1,\(oldLines.count) +1,\(newLines.count) @@"]
        if let oldText, !oldText.isEmpty {
            for line in oldLines { out.append("-\(line)") }
        }
        if !newText.isEmpty {
            for line in newLines { out.append("+\(line)") }
        }
        return out.joined(separator: "\n")
    }

    private static func contentText(from raw: Any?) -> String? {
        guard let dict = raw as? [String: Any] else { return raw as? String }
        if (dict["type"] as? String) == "text", let text = dict["text"] as? String {
            return text
        }
        return dict["text"] as? String
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let int = raw as? Int { return int }
        if let number = raw as? NSNumber { return number.intValue }
        if let double = raw as? Double, double.isFinite { return Int(double) }
        return nil
    }

}
