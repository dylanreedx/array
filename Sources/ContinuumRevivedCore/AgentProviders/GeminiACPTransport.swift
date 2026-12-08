import Foundation
#if os(macOS)
import Darwin

/// Bidirectional NDJSON JSON-RPC 2.0 transport over stdio for `agy acp`.
///
/// Modeled after `CodexAppServerTransport` and `PiRpcTransport`, with first-class
/// support for holding server-initiated JSON-RPC requests (`session/request_permission`)
/// open until the user answers through `AgentRequestResponding` (or the session stops).
public final class GeminiACPTransport: @unchecked Sendable {
    public struct RPCError: Error, CustomStringConvertible, Sendable {
        public let method: String
        public let code: Int
        public let message: String
        public var description: String {
            "agy acp \(method) failed: \(SecretRedactor.redactLocalDiagnostics(message)) (code \(code))"
        }
        /// agy's signed-out answer to `session/new`: code -32000,
        /// "Authentication required" (measured on agy 1.5.26).
        public var isAuthenticationRequired: Bool {
            code == -32000 && message.localizedCaseInsensitiveContains("authentication required")
        }
        /// agy's answer to `session/load` for a session it does not have:
        /// -32002 "Session not found: <id>" (measured on agy 1.5.26).
        public var isSessionNotFound: Bool {
            code == -32002 && message.localizedCaseInsensitiveContains("session not found")
        }
        /// agy's answer to `session/resume` for a session it cannot read:
        /// -32603 "Failed to read session <id>; retry, or load it with
        /// session/load" (measured on agy 1.5.26).
        public var asksForLoad: Bool {
            code == -32603 && message.localizedCaseInsensitiveContains("load it with session/load")
        }
    }

    public struct TimeoutError: Error, CustomStringConvertible, Sendable {
        public let method: String
        public var description: String { "agy acp request timed out: \(method)" }
    }

    public struct TransportClosedError: Error, CustomStringConvertible, Sendable {
        public let detail: String?
        public init(detail: String? = nil) { self.detail = detail }
        public var description: String {
            if let detail, !detail.isEmpty {
                return "agy acp transport closed (\(SecretRedactor.redactLocalDiagnostics(detail)))"
            }
            return "agy acp transport closed"
        }
    }

    private let child: ProcessGroupChild
    private let onIncomingLine: @Sendable (String) -> Void
    private let onExit: @Sendable () -> Void
    private let queue = DispatchQueue(label: "continuum.gemini-acp-transport")
    private let writeLock = NSLock()

    private var nextRequestId = 1
    private var pendingSemaphores: [Int: DispatchSemaphore] = [:]
    private var pendingResults: [Int: (result: [String: Any]?, error: [String: Any]?)] = [:]
    /// Server-initiated JSON-RPC request ids (`session/request_permission`), keyed by
    /// the stringified `requestId` surfaced on `AgentRuntimeEvent.requestOpened`.
    private var pendingServerRequestIds: [String: Any] = [:]
    private var buffer = Data()
    private var closed = false

    public var isOpen: Bool {
        queue.sync { !closed }
    }

    public init(
        child: ProcessGroupChild,
        onIncomingLine: @escaping @Sendable (String) -> Void,
        onExit: @escaping @Sendable () -> Void = {}
    ) {
        self.child = child
        self.onIncomingLine = onIncomingLine
        self.onExit = onExit

        if let stdin = child.standardInput {
            _ = fcntl(stdin.fileDescriptor, F_SETNOSIGPIPE, 1)
        }

        child.standardOutput.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                self?.handleEOF()
                return
            }
            self?.consume(chunk)
        }
    }

    private func consume(_ chunk: Data) {
        queue.sync {
            guard !closed else { return }
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let lineData = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                handleLine(lineData)
            }
        }
    }

    private func handleEOF() {
        let shouldNotify: Bool = queue.sync {
            guard !closed else { return false }
            if !buffer.isEmpty {
                let tail = buffer
                buffer.removeAll()
                handleLine(tail)
            }
            closed = true
            pendingServerRequestIds.removeAll()
            for (id, semaphore) in pendingSemaphores {
                if pendingResults[id] == nil {
                    pendingResults[id] = (nil, ["code": -32099, "message": "ACP stdout closed"])
                }
                semaphore.signal()
            }
            return true
        }
        if shouldNotify {
            onExit()
        }
    }

    /// Queue-confined frame router.
    private func handleLine(_ lineData: Data) {
        guard var line = String(data: lineData, encoding: .utf8) else { return }
        if line.hasSuffix("\r") { line.removeLast() }
        guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        if let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] {
            // 1. Correlated response to a client->agent request.
            if object["method"] == nil,
               let id = Self.intID(object["id"]),
               object["result"] != nil || object["error"] != nil {
                pendingResults[id] = (object["result"] as? [String: Any], object["error"] as? [String: Any])
                pendingSemaphores[id]?.signal()
                return
            }

            // 2. Agent->client request (has both `id` and `method`).
            if let method = object["method"] as? String,
               let rawId = object["id"], !(rawId is NSNull) {
                if method == "session/request_permission" {
                    let key = Self.stringKey(for: rawId)
                    pendingServerRequestIds[key] = rawId
                    onIncomingLine(line)
                    return
                }
                // Any other agent->client RPC (e.g. unadvertised fs/terminal calls)
                // gets an immediate -32601 so the agent never hangs waiting.
                try? writeLine([
                    "jsonrpc": "2.0",
                    "id": rawId,
                    "error": ["code": -32601, "message": "Array does not support \(method)"]
                ])
                return
            }
        }

        // 3. Notification (`session/update`, etc.).
        onIncomingLine(line)
    }

    @discardableResult
    public func sendRequest(
        method: String,
        params: [String: Any],
        timeout: TimeInterval,
        onSent: () -> Void = {}
    ) throws -> [String: Any] {
        let (id, semaphore): (Int, DispatchSemaphore) = try queue.sync {
            guard !closed else { throw TransportClosedError() }
            let value = nextRequestId
            nextRequestId += 1
            let sem = DispatchSemaphore(value: 0)
            pendingSemaphores[value] = sem
            return (value, sem)
        }

        do {
            try writeLine(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        } catch {
            queue.sync {
                pendingSemaphores[id] = nil
                pendingResults[id] = nil
            }
            throw error
        }
        onSent()

        guard semaphore.wait(timeout: .now() + timeout) == .success else {
            queue.sync {
                pendingSemaphores[id] = nil
                pendingResults[id] = nil
            }
            throw TimeoutError(method: method)
        }

        let outcome = queue.sync { () -> (result: [String: Any]?, error: [String: Any]?)? in
            defer {
                pendingResults[id] = nil
                pendingSemaphores[id] = nil
            }
            return pendingResults[id]
        }

        if let error = outcome?.error {
            let code = (error["code"] as? Int) ?? -1
            let message = (error["message"] as? String) ?? "unknown ACP error"
            if code == -32099 {
                throw TransportClosedError(detail: message)
            }
            throw RPCError(method: method, code: code, message: message)
        }
        return outcome?.result ?? [:]
    }

    public func sendNotification(method: String, params: [String: Any]) throws {
        let isClosed = queue.sync { closed }
        guard !isClosed else { throw TransportClosedError() }
        try writeLine(["jsonrpc": "2.0", "method": method, "params": params])
    }

    /// Writes the notification only if `stillWanted` holds once no other frame
    /// can be written ahead of it. Returns whether it was written.
    public func sendNotification(method: String, params: [String: Any], if stillWanted: () -> Bool) throws -> Bool {
        let isClosed = queue.sync { closed }
        guard !isClosed else { throw TransportClosedError() }
        return try writeLine(["jsonrpc": "2.0", "method": method, "params": params], if: stillWanted)
    }

    /// Answer a pending `session/request_permission` request. Safe to call from
    /// any thread/queue (never blocks `queue` while writing to stdin).
    public func respondToServerRequest(requestID: String, result: [String: Any]) throws {
        let rawId: Any = try queue.sync {
            guard !closed else { throw TransportClosedError() }
            guard let id = pendingServerRequestIds.removeValue(forKey: requestID) else {
                throw RPCError(method: "session/request_permission", code: -32602, message: "Request \(requestID) is no longer pending")
            }
            return id
        }
        try writeLine(["jsonrpc": "2.0", "id": rawId, "result": result])
    }

    public func hasPendingServerRequests() -> Bool {
        queue.sync { !closed && !pendingServerRequestIds.isEmpty }
    }

    public func shutdown() {
        child.standardOutput.readabilityHandler = nil
        queue.sync {
            closed = true
            pendingServerRequestIds.removeAll()
            for (id, semaphore) in pendingSemaphores {
                if pendingResults[id] == nil {
                    pendingResults[id] = (nil, ["code": -32099, "message": "ACP transport shut down"])
                }
                semaphore.signal()
            }
        }
        writeLock.lock()
        try? child.standardInput?.close()
        writeLock.unlock()
    }

    private func writeLine(_ payload: [String: Any]) throws {
        _ = try writeLine(payload, if: { true })
    }

    @discardableResult
    private func writeLine(_ payload: [String: Any], if stillWanted: () -> Bool) throws -> Bool {
        guard let stdin = child.standardInput else { throw TransportClosedError() }
        var data = try JSONSerialization.data(withJSONObject: payload)
        data.append(0x0A)
        writeLock.lock()
        defer { writeLock.unlock() }
        guard stillWanted() else { return false }
        do {
            try stdin.write(contentsOf: data)
        } catch {
            throw TransportClosedError(detail: error.localizedDescription)
        }
        return true
    }

    static func intID(_ raw: Any?) -> Int? {
        if let int = raw as? Int { return int }
        if let number = raw as? NSNumber { return number.intValue }
        if let string = raw as? String { return Int(string) }
        return nil
    }

    static func stringKey(for raw: Any) -> String {
        if let string = raw as? String { return string }
        if let int = raw as? Int { return String(int) }
        if let number = raw as? NSNumber { return number.stringValue }
        return "\(raw)"
    }
}
#endif
