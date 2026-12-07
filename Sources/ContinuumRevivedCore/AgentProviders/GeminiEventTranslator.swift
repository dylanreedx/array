import ContinuumRevivedAgentContent
import Foundation

/// Pure translator for Gemini CLI's ACP (`gemini --acp`) JSON-RPC notification
/// and permission-request stream into Array's I5-pure `AgentRuntimeEvent`s and
/// host-local `AgentRuntimeObservation` side channel.
///
/// Cross-platform (no `Process` or AppKit dependency) so deterministic JSONL
/// fixtures replay offline in `ContinuumRevivedCoreChecks` and iOS builds stay whole.
public struct GeminiEventTranslator {
    public struct PermissionRequestContext: Equatable, Sendable {
        public let requestID: String
        public let toolCallID: String?
        public let allowOnceOptionID: String
        public let allowAlwaysOptionID: String
        public let cancelOptionID: String
    }

    private var threadId: String = "gemini-unknown"
    private let runToken: String
    private var turnCounter: Int = 0
    private var currentTurnId: String
    private var sawSessionStart = false
    private var emittedThoughtInTurn = false
    private var activeRetry = false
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
        if activeRetry {
            activeRetry = false
            onRuntimeObservation?(.providerRetry(nil))
        }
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

    /// Translates one NDJSON JSON-RPC frame from `gemini --acp` stdout.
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
            if suppressHistoryReplay, kind != "available_commands_update" {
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
        if activeRetry {
            activeRetry = false
            onRuntimeObservation?(.providerRetry(nil))
        }

        var events: [AgentRuntimeEvent] = []

        // Extract the concrete model behind `auto` when Gemini reports per-model usage.
        if let meta = promptResponse["_meta"] as? [String: Any],
           let quota = meta["quota"] as? [String: Any],
           let modelUsage = quota["model_usage"] as? [[String: Any]],
           let lastModel = modelUsage.last?["model"] as? String,
           !lastModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let qualified = lastModel.contains("/") ? lastModel : "google/\(lastModel)"
            activeModel = qualified
            onRuntimeObservation?(.resolvedModel(qualified))
        }

        // Cumulative turn token accounting (never context occupancy).
        if let usage = promptResponse["usage"] as? [String: Any] {
            let input = Self.intValue(usage["inputTokens"]) ?? 0
            let output = Self.intValue(usage["outputTokens"]) ?? 0
            if input > 0 || output > 0 {
                events.append(.tokenUsageUpdated(
                    threadId: threadId,
                    snapshot: TokenUsageSnapshot(inputTokens: input, outputTokens: output, totalCostUsd: nil)
                ))
            }
        }

        let stopReason = (promptResponse["stopReason"] as? String) ?? "end_turn"
        let outcome: TurnOutcome
        var errorMessage: String?
        switch stopReason {
        case "cancelled":
            outcome = .interrupted
        case "max_tokens":
            outcome = .failed
            errorMessage = AgentContextFullRecovery.canonicalErrorMessage
        default:
            outcome = .completed
        }

        events.append(.turnCompleted(
            threadId: threadId,
            turnId: currentTurnId,
            outcome: outcome,
            errorMessage: errorMessage
        ))
        return events
    }

    // MARK: - Private Update Handlers

    private mutating func translateSessionUpdate(kind: String, update: [String: Any]) -> [AgentRuntimeEvent] {
        switch kind {
        case "agent_message_chunk":
            guard let text = Self.contentText(from: update["content"]), !text.isEmpty else { return [] }
            if text.hasPrefix("[MODE_UPDATE] ") {
                return []
            }
            if activeRetry {
                activeRetry = false
                onRuntimeObservation?(.providerRetry(nil))
            }
            return [.contentDelta(threadId: threadId, turnId: currentTurnId, streamKind: .assistant, delta: text)]

        case "agent_thought_chunk":
            guard let text = Self.contentText(from: update["content"]), !text.isEmpty else { return [] }
            let meta = update["_meta"] as? [String: Any]
            if (meta?["retry"] as? Bool) == true || text.hasPrefix("[Retry ") {
                let retry = Self.parseRetry(from: text, observedAt: now())
                activeRetry = true
                onRuntimeObservation?(.providerRetry(retry))
                return []
            }
            let prefix = emittedThoughtInTurn ? "\n\n" : ""
            emittedThoughtInTurn = true
            return [.contentDelta(threadId: threadId, turnId: currentTurnId, streamKind: .reasoning, delta: prefix + text)]

        case "tool_call":
            return translateToolCall(update: update, isUpdateFrame: false)

        case "tool_call_update":
            return translateToolCall(update: update, isUpdateFrame: true)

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
            rawTitle: rawTitle,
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
        var allowOnce = "proceed_once"
        var allowAlways = "proceed_always"
        var cancel = "cancel"
        for option in options {
            guard let optionId = option["optionId"] as? String else { continue }
            let kind = (option["kind"] as? String) ?? ""
            if kind == "allow_once" || optionId == "proceed_once" {
                allowOnce = optionId
            } else if kind == "allow_always" || optionId == "proceed_always" || optionId == "proceed_always_tool" || optionId == "proceed_always_server" {
                if allowAlways == "proceed_always" { allowAlways = optionId }
            } else if kind.hasPrefix("reject") || optionId == "cancel" {
                cancel = optionId
            }
        }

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

    /// `DiscoveredMCPTool` formats `displayName` as `"<toolName> (<serverName> MCP Server)"`.
    static func parseMCPDisplayTitle(_ title: String?) -> (toolName: String, serverName: String)? {
        guard let title, title.hasSuffix(" MCP Server)"),
              let openParen = title.range(of: " (", options: .backwards) else { return nil }
        let toolPart = String(title[..<openParen.lowerBound]).trimmingCharacters(in: .whitespaces)
        let suffixStart = openParen.upperBound
        let suffixEnd = title.index(title.endIndex, offsetBy: -" MCP Server)".count)
        guard suffixStart < suffixEnd else { return nil }
        let serverPart = String(title[suffixStart..<suffixEnd]).trimmingCharacters(in: .whitespaces)
        guard !toolPart.isEmpty, !serverPart.isEmpty,
              !toolPart.contains("/"), !toolPart.contains(" ") else { return nil }
        return (toolName: toolPart, serverName: serverPart)
    }

    private static func classifyTool(
        acpKind: String,
        rawTitle: String?,
        contentItems: [[String: Any]],
        existingKind: ItemKind?
    ) -> ToolClassification {
        let hasDiff = contentItems.contains { ($0["type"] as? String) == "diff" }

        if let mcp = parseMCPDisplayTitle(rawTitle) {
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

        if acpKind == "execute", let cmdField = AgentShellObservation.commandField(rawTitle, defaults: defaults) {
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

    private static func parseRetry(from text: String, observedAt: Date) -> AgentTurnPresence.Retry {
        // Matches: `[Retry 2/5] ... Retrying in 4s...`
        var attempt = 1
        var maxAttempts: Int?
        var delay: TimeInterval?
        if let bracketEnd = text.firstIndex(of: "]"), text.hasPrefix("[Retry ") {
            let counts = text[text.index(text.startIndex, offsetBy: 7)..<bracketEnd]
            let parts = counts.split(separator: "/")
            if let first = parts.first, let a = Int(first) { attempt = max(1, a) }
            if parts.count >= 2, let m = Int(parts[1]) { maxAttempts = m }
        }
        if let range = text.range(of: #"Retrying in (\d+)s"#, options: .regularExpression) {
            let digits = text[range].filter(\.isNumber)
            if let seconds = Double(digits) { delay = seconds }
        }
        return AgentTurnPresence.Retry(attempt: attempt, maxAttempts: maxAttempts, delay: delay, observedAt: observedAt)
    }
}
