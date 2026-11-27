import ContinuumRevivedCore
import Foundation

/// Machine title provenance that older child records did not keep. It is only
/// evidence for a rename when the saved title still matches the original input.
struct HelperLegacyNamingEvidence: Equatable, Sendable {
    let displayLabel: String?
    let brief: String?

    static func restoreClaude(
        parent: AgentRecord, children: [AgentRecord], homeURL: URL, configDirectory: String? = nil
    ) -> [AgentID: Self] {
        let location = AgentSupervisor.claudeSessionLocation(for: parent)
        guard UUID(uuidString: location.sessionId) != nil else { return [:] }
        let url: URL
        if let configDirectory {
            url = URL(fileURLWithPath: configDirectory, isDirectory: true)
                .appendingPathComponent("projects", isDirectory: true)
                .appendingPathComponent(ClaudeAgentStateReader.encodeCwd(location.cwd), isDirectory: true)
                .appendingPathComponent("\(location.sessionId).jsonl")
        } else {
            url = ClaudeSessionTranscriptReader.sessionFileURL(
                homeURL: homeURL, cwd: location.cwd, sessionId: location.sessionId)
        }
        return restoreClaude(in: url, parentID: parent.id, children: children)
    }

    /// Scan one bounded window at each end of the parent transcript. A missing
    /// or rotated file, or an older call outside that window, leaves no evidence.
    static func restoreClaude(in url: URL, parentID: AgentID, children: [AgentRecord]) -> [AgentID: Self] {
        var observed: Set<AgentID> = []
        var managed: [AgentID: String] = [:]
        for child in children where child.parentAgentID == parentID {
            if child.capabilities == .observedReadOnly {
                observed.insert(child.id)
            } else if let handle = child.spawnResultHandle {
                managed[child.id] = handle
            }
        }
        guard !observed.isEmpty || !managed.isEmpty else { return [:] }

        let claudeTools = SpawnRequest.claudeToolNames.map { Data("\"\($0)\"".utf8) }
        let delegateTool = Data(ArrayWorkspaceTool.delegate.rawValue.utf8)
        let toolUse = Data("\"tool_use\"".utf8)
        let toolResult = Data("\"tool_result\"".utf8)
        let workspaceResult = Data(WorkspaceAPISchema.v1.utf8)
        var calls: [String: Self] = [:]
        var results: [String: AgentID] = [:]
        var evidence: [AgentID: Self] = [:]
        for line in transcriptWindows(in: url).lazy.flatMap({ $0.split(separator: 0x0A) }) {
            let hasToolUse = line.range(of: toolUse) != nil
                && ((!observed.isEmpty && claudeTools.contains(where: { line.range(of: $0) != nil }))
                    || (!managed.isEmpty && line.range(of: delegateTool) != nil))
            let hasDelegateResult = !managed.isEmpty && line.range(of: toolResult) != nil
                && line.range(of: workspaceResult) != nil
            guard hasToolUse || hasDelegateResult,
                  let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  object["isSidechain"] as? Bool != true,
                  let message = object["message"] as? [String: Any],
                  let blocks = message["content"] as? [[String: Any]] else { continue }
            switch object["type"] as? String {
            case "assistant":
                for block in blocks where block["type"] as? String == "tool_use" {
                    guard let id = block["id"] as? String, let name = block["name"] as? String,
                          let input = block["input"] as? [String: Any] else { continue }
                    if SpawnRequest.claudeToolNames.contains(name), !observed.isEmpty {
                        let childID = AgentID(rawValue: AgentRecord.observedChildID(
                            parentAgentID: parentID.rawValue, toolUseID: id))
                        guard observed.contains(childID),
                              let request = SpawnRequest.parseClaudeAgentTool(
                                toolName: name, args: input, toolUseID: id) else { continue }
                        evidence[childID] = Self(displayLabel: request.displayLabel ?? request.role,
                                                 brief: bounded(request.prompt))
                    } else if !managed.isEmpty, ArrayWorkspaceTool(toolName: name) == .delegate {
                        calls[id] = Self(displayLabel: bounded(input["title"] as? String),
                                         brief: bounded(input["task"] as? String))
                    }
                }
            case "user" where hasDelegateResult:
                for block in blocks where block["type"] as? String == "tool_result" {
                    guard block["is_error"] as? Bool != true,
                          let id = block["tool_use_id"] as? String,
                          let reply = arrayReply(block["content"]),
                          reply["schema"] as? String == WorkspaceAPISchema.v1,
                          reply["status"] as? String == "ok",
                          let result = reply["result"] as? [String: Any],
                          let handle = result["operationId"] as? String,
                          let childID = (result["childAgentId"] as? String).flatMap(UUID.init(uuidString:)),
                          managed[AgentID(rawValue: childID)] == handle else { continue }
                    results[id] = AgentID(rawValue: childID)
                }
            default:
                continue
            }
        }
        for (toolUseID, childID) in results {
            if let call = calls[toolUseID] { evidence[childID] = call }
        }
        return evidence
    }

    private static func bounded(_ text: String?) -> String? {
        text.map { String($0.prefix(AgentNameOneShot.maximumPromptLength)) }
    }

    /// The HTTP host exposes the Array reply as tool-result text. Claude has
    /// logged it both as a string and as text content blocks.
    private static func arrayReply(_ content: Any?) -> [String: Any]? {
        let text = content as? String ?? (content as? [[String: Any]])?
            .compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            .joined(separator: "\n")
        guard let text else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }

    private static func transcriptWindows(in url: URL) -> [Data] {
        let window = 8 * 1024 * 1024
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              let reader = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? reader.close() }
        do {
            let size = try reader.seekToEnd()
            try reader.seek(toOffset: 0)
            if size <= UInt64(window * 2) {
                return [try reader.read(upToCount: Int(size)) ?? Data()]
            }
            let head = try reader.read(upToCount: window) ?? Data()
            try reader.seek(toOffset: size - UInt64(window))
            let tail = try reader.read(upToCount: window) ?? Data()
            // Discard the partial line at each window edge before parsing.
            return [head.lastIndex(of: 0x0A).map { head.prefix(upTo: $0) } ?? Data(),
                    tail.firstIndex(of: 0x0A).map { tail.suffix(from: $0) } ?? Data()]
        } catch {
            return []
        }
    }
}
