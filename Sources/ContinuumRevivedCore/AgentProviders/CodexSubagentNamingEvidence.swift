import Foundation

/// Task evidence stays on the local naming channel. An observed record's ID is
/// derived from the parent's Array ID and the provider's exact spawn call ID.
public struct CodexSubagentNamingEvidence: Sendable {
    public let displayLabel: String?
    public let brief: String?
    public let childProviderThreadID: String

    #if os(macOS)
    public static func restore(
        in rollout: URL,
        parentAgentID: UUID,
        childAgentIDs: Set<UUID>,
        codexHomeURL: URL,
        childRolloutIndex: [String: URL]? = nil
    ) -> [UUID: Self] {
        let history = read(rollout, includeHead: true)
        let spawns = history.spawns.values.filter {
            childAgentIDs.contains(AgentRecord.observedChildID(
                parentAgentID: parentAgentID, toolUseID: $0.callID))
        }
        let unresolved = spawns.filter { history.briefs[$0.callID] == nil }
        let childRollouts = childRolloutIndex ?? namedRollouts(
            for: Set(unresolved.map(\.childThreadID)), codexHomeURL: codexHomeURL)
        return Dictionary(uniqueKeysWithValues: spawns.map { spawn in
            let id = AgentRecord.observedChildID(parentAgentID: parentAgentID, toolUseID: spawn.callID)
            let brief = history.briefs[spawn.callID]
                ?? childRollouts[spawn.childThreadID].flatMap { childBrief(in: $0, path: spawn.path) }
            return (id, Self(displayLabel: pathLabel(spawn.path), brief: brief,
                             childProviderThreadID: spawn.childThreadID))
        })
    }

    /// A completed Array MCP call carries both the supplied title/task and
    /// Array's operation receipt. The saved spawn handle and child UUID must
    /// both agree before a legacy record can use this evidence.
    public static func restoreDelegates(
        in rollout: URL, childSpawnHandles: [UUID: String]
    ) -> [UUID: (displayLabel: String?, brief: String)] {
        guard !childSpawnHandles.isEmpty else { return [:] }
        var titles: [UUID: (displayLabel: String?, brief: String)] = [:]
        for line in rolloutLines(in: rollout, byteLimit: 4 * 1_024 * 1_024, window: .headAndTail)
            where line.contains("\"array_delegate\"") {
            guard let row = ManagedTranscriptRehydrator.jsonObject(line),
                  row["type"] as? String == "event_msg",
                  let event = row["payload"] as? [String: Any],
                  let call = delegateCall(event),
                  call.invocation["server"] as? String == "array_workspace",
                  call.invocation["tool"] as? String == "array_delegate",
                  let arguments = call.invocation["arguments"] as? [String: Any],
                  let brief = boundedBrief(arguments["task"] as? String),
                  let envelope = delegateEnvelope(call.result),
                  envelope["schema"] as? String == "array.workspace.v1",
                  envelope["status"] as? String == "ok",
                  let receipt = envelope["result"] as? [String: Any],
                  let childID = (receipt["childAgentId"] as? String).flatMap(UUID.init(uuidString:)),
                  let operationID = receipt["operationId"] as? String,
                  childSpawnHandles[childID] == operationID else { continue }
            titles[childID] = (boundedBrief(arguments["title"] as? String), brief)
        }
        return titles
    }

    private static func delegateCall(
        _ event: [String: Any]
    ) -> (invocation: [String: Any], result: [String: Any])? {
        switch event["type"] as? String {
        case "item_completed":
            guard let item = event["item"] as? [String: Any],
                  let result = item["result"] as? [String: Any] else { return nil }
            return (item, result)
        case "mcp_tool_call_end":
            guard let invocation = event["invocation"] as? [String: Any],
                  let outcome = event["result"] as? [String: Any],
                  let result = outcome["Ok"] as? [String: Any] else { return nil }
            return (invocation, result)
        default:
            return nil
        }
    }

    private static func delegateEnvelope(_ result: [String: Any]) -> [String: Any]? {
        if let structured = (result["structuredContent"] ?? result["structured_content"]) as? [String: Any] {
            return structured
        }
        return (result["content"] as? [[String: Any]])?.lazy
            .compactMap { ($0["text"] as? String).flatMap(ManagedTranscriptRehydrator.jsonObject) }
            .first
    }
    #endif

    static func pathLabel(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        let leaf = URL(fileURLWithPath: path).lastPathComponent
        return leaf.isEmpty ? nil : leaf.replacingOccurrences(of: "_", with: " ")
    }

    static func boundedBrief(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = String(text.prefix(8_000)).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func textBrief(_ blocks: Any?) -> String? {
        guard let blocks = blocks as? [[String: Any]] else { return nil }
        return boundedBrief(blocks.lazy
            .filter { ($0["type"] as? String) == "text" || ($0["type"] as? String) == "input_text" }
            .compactMap { ($0["text"] as? String).map { String($0.prefix(8_000)) } }
            .prefix(8).joined(separator: "\n"))
    }

    struct Spawn {
        let callID: String
        let childThreadID: String
        let path: String?

        init?(item: [String: Any]) {
            guard item["kind"] as? String == "started",
                  let callID = (item["id"] ?? item["event_id"]) as? String, !callID.isEmpty,
                  let childThreadID = (item["agentThreadId"] ?? item["agent_thread_id"]) as? String,
                  !childThreadID.isEmpty else { return nil }
            self.callID = callID
            self.childThreadID = childThreadID
            self.path = (item["agentPath"] ?? item["agent_path"]) as? String
        }
    }

    static func rawSpawnBrief(_ item: [String: Any]) -> (callID: String, brief: String)? {
        guard item["type"] as? String == "function_call",
              item["name"] as? String == "spawn_agent",
              let callID = item["call_id"] as? String, !callID.isEmpty,
              (item["encrypted_function_args"] as? [String])?.isEmpty != false,
              let raw = item["arguments"] as? String, raw.utf8.count <= 256 * 1024,
              let args = ManagedTranscriptRehydrator.jsonObject(raw) else { return nil }
        let message = args["message"] ?? args["prompt"]
        let brief = plainMessage(message) ?? textBrief(args["items"])
        return brief.map { (callID, $0) }
    }

    private static func plainMessage(_ value: Any?) -> String? {
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            // Opaque payloads have no grounded subject. An explicit plaintext
            // message wrapper is the only JSON shape we take for naming.
            if trimmed.hasPrefix("{"), let object = ManagedTranscriptRehydrator.jsonObject(trimmed) {
                return plaintextCommunication(object)
            }
            guard trimmed.count <= 120 || trimmed.contains(where: \.isWhitespace) else { return nil }
            return boundedBrief(trimmed)
        }
        guard let object = value as? [String: Any] else { return nil }
        return plaintextCommunication(object)
    }

    private static func plaintextCommunication(_ message: [String: Any]) -> String? {
        guard (message["encrypted_content"] ?? message["encryptedContent"]) as? String == nil
        else { return nil }
        return boundedBrief((message["content"] ?? message["text"]) as? String)
    }

    #if os(macOS)
    struct Pending: Sendable {
        let parentThreadID: String
        let childThreadID: String
        let callID: String
        let path: String?
    }

    static func liveBriefs(_ pending: [Pending], codexHomeURL: URL) -> [String: String] {
        let threadIDs = Set(pending.flatMap { [$0.parentThreadID, $0.childThreadID] })
        let rollouts = namedRollouts(for: threadIDs, codexHomeURL: codexHomeURL)
        var briefs: [String: String] = [:]
        for (parentID, children) in Dictionary(grouping: pending, by: \.parentThreadID) {
            guard let rollout = rollouts[parentID] else { continue }
            let history = read(rollout, includeHead: false)
            for child in children {
                briefs[child.childThreadID] = history.briefs[child.callID]
            }
        }

        for child in pending where briefs[child.childThreadID] == nil {
            if let rollout = rollouts[child.childThreadID] {
                briefs[child.childThreadID] = childBrief(in: rollout, path: child.path)
            }
        }
        return briefs
    }

    private static func namedRollouts(for threadIDs: Set<String>, codexHomeURL: URL) -> [String: URL] {
        let index = CodexRolloutTelemetry.RestoreIndex(threadIds: threadIDs, codexHome: codexHomeURL)
        return Dictionary(uniqueKeysWithValues: threadIDs.compactMap { id in
            index.rolloutURL(threadId: id).map { (id, $0) }
        })
    }

    private static func read(
        _ rollout: URL, includeHead: Bool
    ) -> (spawns: [String: Spawn], briefs: [String: String]) {
        // New spawns are at the tail. On restore, the head also covers older
        // calls in sessions that kept working after the child finished.
        let lines = rolloutLines(in: rollout, byteLimit: 4 * 1_024 * 1_024,
                                 window: includeHead ? .headAndTail : .tail)
        var spawns: [String: Spawn] = [:]
        var briefs: [String: String] = [:]
        for line in lines {
            guard line.contains("\"spawn_agent\"") || line.contains("sub_agent_activity")
                || line.contains("SubAgentActivity") || line.contains("subAgentActivity"),
                  let row = ManagedTranscriptRehydrator.jsonObject(line),
                  let payload = row["payload"] as? [String: Any] else { continue }
            switch row["type"] as? String {
            case "response_item":
                if let call = rawSpawnBrief(payload) { briefs[call.callID] = call.brief }
            case "event_msg":
                let item = (payload["item"] as? [String: Any]) ?? payload
                if let type = item["type"] as? String,
                   ["sub_agent_activity", "SubAgentActivity", "subAgentActivity"].contains(type),
                   let spawn = Spawn(item: item) {
                    spawns[spawn.callID] = spawn
                }
            default: break
            }
        }
        return (spawns, briefs)
    }

    private enum RolloutWindow { case head, tail, headAndTail }

    private static func rolloutLines(in rollout: URL, byteLimit: Int, window: RolloutWindow) -> [String] {
        guard (try? rollout.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              let handle = try? FileHandle(forReadingFrom: rollout) else { return [] }
        defer { try? handle.close() }

        func read(from offset: UInt64, count: Int, endsAtEOF: Bool) throws -> [String] {
            try handle.seek(toOffset: offset)
            let data = try handle.read(upToCount: count) ?? Data()
            var lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
            // Trim partial lines before decoding so a split UTF-8 character
            // cannot discard the rest of the window.
            if offset > 0 && !lines.isEmpty { lines.removeFirst() }
            if !endsAtEOF && !lines.isEmpty { lines.removeLast() }
            return lines.map { String(decoding: $0, as: UTF8.self) }
        }

        do {
            let size = try handle.seekToEnd()
            let cap = UInt64(byteLimit)
            switch window {
            case .head:
                return try read(from: 0, count: byteLimit, endsAtEOF: size <= cap)
            case .tail:
                return try read(from: size > cap ? size - cap : 0, count: byteLimit, endsAtEOF: true)
            case .headAndTail:
                if size <= cap * 2 {
                    return try read(from: 0, count: Int(size), endsAtEOF: true)
                }
                let head = try read(from: 0, count: byteLimit, endsAtEOF: false)
                return try head + read(from: size - cap, count: byteLimit, endsAtEOF: true)
            }
        } catch {
            return []
        }
    }

    private static func childBrief(in rollout: URL, path: String?) -> String? {
        guard let path, let separator = path.lastIndex(of: "/"), separator != path.startIndex
        else { return nil }
        let parentPath = String(path[..<separator])
        // A child cloned from parent history can contain its parent's initial
        // user messages. Require the first actual delivery to this child from
        // its caller, and ignore encrypted envelopes.
        for line in rolloutLines(in: rollout, byteLimit: 512 * 1_024, window: .head)
            where line.contains("inter_agent_communication") {
            guard let row = ManagedTranscriptRehydrator.jsonObject(line),
                  row["type"] as? String == "inter_agent_communication",
                  let message = row["payload"] as? [String: Any],
                  message["author"] as? String == parentPath,
                  message["recipient"] as? String == path,
                  message["trigger_turn"] as? Bool == true else { continue }
            return plaintextCommunication(message)
        }
        return nil
    }
    #endif
}

#if os(macOS)
/// Batch rollout reads off the app-server queue. Most siblings arrive together,
/// and a brief can be flushed to disk just after the spawn event reaches Array.
final class CodexSubagentTaskLookup: @unchecked Sendable {
    private let codexHomeURL: URL
    private let receive: @Sendable (String, String) -> Void
    private let worker = DispatchQueue(label: "continuum.codex-subagent-naming", qos: .utility)
    private var pending: [CodexSubagentNamingEvidence.Pending] = []
    private let lock = NSLock()
    private var delivered: Set<String> = []

    init(codexHomeURL: URL, receive: @escaping @Sendable (String, String) -> Void) {
        self.codexHomeURL = codexHomeURL
        self.receive = receive
    }

    func deliver(_ brief: String, to child: String) {
        guard lock.withLock({ delivered.insert(child).inserted }) else { return }
        receive(child, brief)
    }

    func enqueue(_ spawn: CodexSubagentNamingEvidence.Pending) {
        worker.async {
            self.pending.append(spawn)
            guard self.pending.count == 1 else { return }
            self.worker.asyncAfter(deadline: .now() + .milliseconds(250)) {
                let batch = self.pending
                self.pending.removeAll(keepingCapacity: true)
                self.resolve(batch, retry: true)
            }
        }
    }

    private func resolve(_ spawns: [CodexSubagentNamingEvidence.Pending], retry: Bool) {
        let remaining = lock.withLock { spawns.filter { !delivered.contains($0.childThreadID) } }
        guard !remaining.isEmpty else { return }
        for (child, brief) in CodexSubagentNamingEvidence.liveBriefs(remaining, codexHomeURL: codexHomeURL) {
            deliver(brief, to: child)
        }
        if retry {
            worker.asyncAfter(deadline: .now() + .seconds(1)) {
                self.resolve(remaining, retry: false)
            }
        }
    }
}
#endif
