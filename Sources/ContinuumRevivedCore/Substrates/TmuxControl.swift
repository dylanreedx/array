import Foundation

// Ticket: docs/38-tickets/12-injectable-substrates.md
//
// The central seam: the operations the rest of the system needs tmux to perform,
// not the argv strings themselves. `TmuxSession` (TmuxSession.swift) stays a pure
// argv constructor; implementors of this protocol use it to build argv and then
// run it (via `Process` for the real implementation, in memory for the fake).
public protocol TmuxControl: Sendable {
    // Spawn operations — return the captured pane id on success.
    func newSession(name: String, cwd: String, innerCommand: [String]?) async throws -> String  // returns %pane_id
    func newWindow(inSession: String, cwd: String, innerCommand: [String]?) async throws -> String  // returns %pane_id

    // Teardown
    func killWindow(target: String) async throws        // target = %pane_id
    func killSession(name: String) async throws
    func detachSession(name: String) async throws

    // Query
    func sessionExists(name: String) async throws -> Bool
    func isAlive(paneTarget: String) async throws -> Bool
    func paneCurrentPath(paneTarget: String) async throws -> String
    func paneCurrentCommand(paneTarget: String) async throws -> String
    func listSessions() async throws -> [TmuxSessionInfo]
}

public struct TmuxSessionInfo: Equatable, Sendable {
    public let name: String
    public let windowCount: Int
    public let paneTargets: [String]

    public init(name: String, windowCount: Int, paneTargets: [String]) {
        self.name = name
        self.windowCount = windowCount
        self.paneTargets = paneTargets
    }
}

/// Errors the in-memory fake raises for operations that have no sensible
/// in-memory analogue (e.g. creating a window in a session that was never
/// created). Kept distinct from `TmuxProcessError` (the real implementation's
/// error type) since the two model different failure shapes.
public enum InMemoryTmuxControlError: Error, Equatable {
    case sessionNotFound(String)
    case paneNotFound(String)
    case forcedFailure(String)
}

public enum TmuxControlError: Error, Equatable {
    case paneNotFound(target: String)
}

/// In-memory fake for `TmuxControl`. No subprocess is spawned; every call is
/// recorded in `log` and resolved against `sessions`/`livePanes` synchronously.
///
/// Fidelity invariant (the make-or-break risk called out by the ticket): a pane
/// id that was alive and is then killed must NOT be removed from `livePanes` —
/// it flips to `isAlive: false` so "never seen this target" and "this target
/// was alive and is now dead" stay distinguishable. Mirroring real tmux, killing
/// a session's last window destroys the session entry itself.
public final class InMemoryTmuxControl: TmuxControl, @unchecked Sendable {
    // Every mutation runs under one recursive lock: the fake is driven from
    // several tasks at once (a supervisor and a check's own probe), and an
    // unguarded Array.append crashed the host.
    private let lock = NSRecursiveLock()
    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }
    private var _livePanes: [String: PaneStub] = [:]
    private var _sessions: [String: [String]] = [:]
    private var _killSessionFailures: Set<String> = []
    private var _log: [TmuxCall] = []
    public var livePanes: [String: PaneStub] {      // %pane_id -> stub
        get { locked { _livePanes } } set { locked { _livePanes = newValue } }
    }
    public var sessions: [String: [String]] {        // session name -> [%pane_id]
        get { locked { _sessions } } set { locked { _sessions = newValue } }
    }
    public var killSessionFailures: Set<String> {
        get { locked { _killSessionFailures } } set { locked { _killSessionFailures = newValue } }
    }
    public var log: [TmuxCall] { locked { _log } }

    public enum TmuxCall: Equatable {
        case newSession(name: String, cwd: String)
        case newWindow(session: String, cwd: String)
        case killWindow(target: String)
        case killSession(name: String)
        case detachSession(name: String)
        case sessionExists(name: String)
        case isAlive(target: String)
        case paneCurrentPath(target: String)
        case paneCurrentCommand(target: String)
        case listSessions
    }

    public struct PaneStub: Equatable, Sendable {
        public var cwd: String
        public var currentCommand: String
        public var isAlive: Bool

        public init(cwd: String, currentCommand: String, isAlive: Bool) {
            self.cwd = cwd
            self.currentCommand = currentCommand
            self.isAlive = isAlive
        }
    }

    private var nextPaneIndex = 1
    private func nextPaneId() -> String {
        let id = "%\(nextPaneIndex)"
        nextPaneIndex += 1
        return id
    }

    public init() {}

    public func newSession(name: String, cwd: String, innerCommand: [String]?) async throws -> String {
        try locked {
            _log.append(.newSession(name: name, cwd: cwd))
            let paneId = nextPaneId()
            _sessions[name] = [paneId]
            _livePanes[paneId] = PaneStub(cwd: cwd, currentCommand: innerCommand?.first ?? "zsh", isAlive: true)
            return paneId
        }
    }

    public func newWindow(inSession: String, cwd: String, innerCommand: [String]?) async throws -> String {
        try locked {
            _log.append(.newWindow(session: inSession, cwd: cwd))
            guard _sessions[inSession] != nil else {
                throw InMemoryTmuxControlError.sessionNotFound(inSession)
            }
            let paneId = nextPaneId()
            _sessions[inSession, default: []].append(paneId)
            _livePanes[paneId] = PaneStub(cwd: cwd, currentCommand: innerCommand?.first ?? "zsh", isAlive: true)
            return paneId
        }
    }

    public func killWindow(target: String) async throws {
        try locked {
            _log.append(.killWindow(target: target))
            guard var stub = _livePanes[target] else { return }
            stub.isAlive = false
            _livePanes[target] = stub
            for (name, panes) in _sessions {
                guard panes.contains(target) else { continue }
                let remaining = panes.filter { $0 != target }
                if remaining.isEmpty {
                    // Real tmux destroys a session when its last window is killed.
                    _sessions.removeValue(forKey: name)
                } else {
                    _sessions[name] = remaining
                }
                break
            }
        }
    }

    public func killSession(name: String) async throws {
        try locked {
            _log.append(.killSession(name: name))
            if _killSessionFailures.contains(name) {
                throw InMemoryTmuxControlError.forcedFailure(name)
            }
            guard let panes = _sessions.removeValue(forKey: name) else { return }
            for paneId in panes {
                guard var stub = _livePanes[paneId] else { continue }
                stub.isAlive = false
                _livePanes[paneId] = stub
            }
        }
    }

    public func detachSession(name: String) async throws {
        try locked {
            _log.append(.detachSession(name: name))
        }
    }

    public func sessionExists(name: String) async throws -> Bool {
        try locked {
            _log.append(.sessionExists(name: name))
            return _sessions[name] != nil
        }
    }

    public func isAlive(paneTarget: String) async throws -> Bool {
        try locked {
            _log.append(.isAlive(target: paneTarget))
            return _livePanes[paneTarget]?.isAlive ?? false
        }
    }

    public func paneCurrentPath(paneTarget: String) async throws -> String {
        try locked {
            _log.append(.paneCurrentPath(target: paneTarget))
            guard let stub = _livePanes[paneTarget] else {
                throw InMemoryTmuxControlError.paneNotFound(paneTarget)
            }
            return stub.cwd
        }
    }

    public func paneCurrentCommand(paneTarget: String) async throws -> String {
        try locked {
            _log.append(.paneCurrentCommand(target: paneTarget))
            guard let stub = _livePanes[paneTarget], stub.isAlive else {
                throw TmuxControlError.paneNotFound(target: paneTarget)
            }
            return stub.currentCommand
        }
    }

    public func listSessions() async throws -> [TmuxSessionInfo] {
        try locked {
            _log.append(.listSessions)
            return _sessions.map { name, panes in
                TmuxSessionInfo(name: name, windowCount: panes.count, paneTargets: panes)
            }
        }
    }
}
