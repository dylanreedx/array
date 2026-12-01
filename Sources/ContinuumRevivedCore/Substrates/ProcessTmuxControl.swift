import Foundation

#if os(macOS)

// Ticket: docs/38-tickets/12-injectable-substrates.md
//
// The real `TmuxControl` implementation, backed by an actual tmux subprocess via
// `Process`. Kept in its own file so `Foundation.Process` never appears on the
// public surface of `TmuxControl.swift` — every public member of this type still
// only speaks in the protocol's vocabulary (String/Bool/[TmuxSessionInfo]).
//
// `TmuxSession`/`TmuxLocator` (TmuxSession.swift) stay pure and tile-keyed
// (tileId -> session name, LaunchProfile in/out) — they are unchanged by this
// ticket (a hard "Done when" constraint: "TmuxSession.swift and TmuxLocator
// are unchanged"). `TmuxControl.newSession(name:cwd:innerCommand:)` takes a
// caller-supplied `String` session name and returns a captured pane id from a
// headless `-d` spawn — a different shape from `TmuxSession.wrap`, which is
// tile-keyed (`tileId: UUID` -> `LaunchProfile`) and builds an `-A`
// attach-or-create argv meant to be run interactively under a pty (the
// terminal tile's own live process), not captured headless via `Process`.
// Neither `TmuxSession.sessionName(tileId:)` nor `TmuxSession.wrap` can be
// called from here without either adding a `tileId` to this tile-agnostic
// protocol (breaking the protocol shape specified by this same ticket) or
// changing `TmuxSession.swift` (forbidden by the ticket). So
// `ProcessTmuxControl` builds its own argv directly, using the same tmux CLI
// conventions (`-s`/`-c`/`-t` flags) as `TmuxSession`, rather than routing
// through the tile-shaped helpers, whose signatures do not fit a
// tile-agnostic caller.
public struct TmuxProcessError: Error, Equatable {
    public let arguments: [String]
    public let exitCode: Int32
    public let stderr: String

    /// The exit code a command gets when tmux did not answer in time and was stopped.
    public static let timedOutExitCode: Int32 = -2
    /// A server was not started because its config cannot be read yet.
    public static let awaitingConfigExitCode: Int32 = -3
    public var awaitingConfig: Bool { exitCode == Self.awaitingConfigExitCode }
    /// No answer to be had from tmux for now, for either reason above.
    public var timedOut: Bool { exitCode == Self.timedOutExitCode || awaitingConfig }
}

/// A command's stdout and stderr, filled from two reader threads.
private final class DrainedOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var out = Data(), err = Data()
    func set(out data: Data) { lock.lock(); out = data; lock.unlock() }
    func set(err data: Data) { lock.lock(); err = data; lock.unlock() }
    var value: (Data, Data) { lock.lock(); defer { lock.unlock() }; return (out, err) }
}

/// tmux binaries that just left a command unanswered. A held server holds
/// every command, so for a short while the next ones fail at once instead of
/// each waiting out the deadline again.
private enum UnresponsiveTmux {
    static let lock = NSLock()
    nonisolated(unsafe) static var until: [String: Date] = [:]
    static let coolDown: TimeInterval = 30
    static func isHeld(_ path: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (until[path] ?? .distantPast) > Date()
    }
    static func mark(_ path: String) { lock.lock(); until[path] = Date().addingTimeInterval(coolDown); lock.unlock() }
    static func forget() { lock.lock(); until = [:]; lock.unlock() }
}

public final class ProcessTmuxControl: TmuxControl, @unchecked Sendable {
    private let tmuxPath: String
    private let reach: RemoteReach
    private let defaults: UserDefaults
    /// How long one tmux command may take before it is stopped. A tmux server
    /// starting under a fresh app identity can block on a macOS consent prompt
    /// (its config in ~/Documents, say) for as long as nobody answers; callers
    /// wait on this from the main thread, so the wait must end.
    private let timeout: TimeInterval
    public static let defaultTimeout: TimeInterval = 5

    /// The commands that start a server when none is running.
    private static let serverStartingCommands: Set<String> = ["new-session", "start-server", "attach-session"]

    /// The user asked to try again: ask tmux now rather than failing fast.
    public static func forgetUnansweredCommands() { UnresponsiveTmux.forget() }

    public init(
        tmuxPath: String,
        reach: RemoteReach = .localhost,
        defaults: UserDefaults = .standard,
        timeout: TimeInterval = ProcessTmuxControl.defaultTimeout
    ) {
        self.timeout = timeout
        self.tmuxPath = tmuxPath
        self.reach = reach
        self.defaults = defaults
    }

    public func newSession(name: String, cwd: String, innerCommand: [String]?) async throws -> String {
        var arguments = ["new-session", "-d", "-P", "-F", "#{pane_id}", "-s", name, "-c", cwd]
        if let innerCommand, !innerCommand.isEmpty {
            arguments.append(contentsOf: innerCommand)
        }
        let result = try runProcess(arguments)
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func newWindow(inSession: String, cwd: String, innerCommand: [String]?) async throws -> String {
        let arguments = TmuxSession.newWindowArguments(projectSessionName: inSession, cwd: cwd, innerCommand: innerCommand)
        let result = try runProcess(arguments)
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func killWindow(target: String) async throws {
        _ = try runProcess(["kill-window", "-t", target])
    }

    public func killSession(name: String) async throws {
        _ = try runProcess(["kill-session", "-t", name])
    }

    public func detachSession(name: String) async throws {
        // Best-effort: a session spawned headless (as this ticket's real-path
        // check does) has no attached client, so tmux's "no client attached"
        // failure here is expected, not an error — swallow it rather than
        // surface a false failure for the common no-op case.
        _ = try? run(["detach-client", "-s", name])
    }

    public func sessionExists(name: String) async throws -> Bool {
        runIgnoringFailure(["has-session", "-t", name]).exitCode == 0
    }

    public func isAlive(paneTarget: String) async throws -> Bool {
        // `display-message -t <pane_id>` is unreliable for this: with no client
        // attached (the common headless case), tmux can exit 0 with empty
        // output for a target that no longer exists rather than failing. List
        // every live pane instead and check for an exact match.
        let result = runIgnoringFailure(["list-panes", "-a", "-F", "#{pane_id}"])
        guard result.exitCode == 0 else { return false }  // no server running
        let livePaneIds = result.stdout.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        return livePaneIds.contains(paneTarget)
    }

    public func paneCurrentPath(paneTarget: String) async throws -> String {
        // Same unreliable-target problem as `isAlive`: `display-message -t
        // <pane_id>` can silently ignore an invalid/stale `-t` when no client
        // is attached. List every pane's id + cwd instead and match exactly.
        let result = try runProcess(["list-panes", "-a", "-F", "#{pane_id}\t#{pane_current_path}"])
        for line in result.stdout.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.first.map(String.init) == paneTarget, parts.count == 2 {
                return String(parts[1])
            }
        }
        throw TmuxProcessError(arguments: ["paneCurrentPath", paneTarget], exitCode: -1, stderr: "pane not found: \(paneTarget)")
    }

    public func paneCurrentCommand(paneTarget: String) async throws -> String {
        guard try await isAlive(paneTarget: paneTarget) else {
            throw TmuxControlError.paneNotFound(target: paneTarget)
        }
        let result = try runProcess(["display-message", "-p", "-t", paneTarget, "#{pane_current_command}"])
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func listSessions() async throws -> [TmuxSessionInfo] {
        let sessionsResult = runIgnoringFailure(["list-sessions", "-F", "#{session_name}"])
        guard sessionsResult.exitCode == 0 else { return [] }  // no server running
        let names = sessionsResult.stdout
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
        return names.map { name in
            // Panes and windows are not the same thing in tmux — a single
            // window can be split into multiple panes. `windowCount` must
            // reflect actual windows (list-windows), not pane count, or a
            // split window inflates the advertised topology.
            let windowsResult = runIgnoringFailure(["list-windows", "-t", name, "-F", "#{window_id}"])
            let windowCount = windowsResult.exitCode == 0
                ? windowsResult.stdout.split(separator: "\n", omittingEmptySubsequences: true).count
                : 0
            let panesResult = runIgnoringFailure(["list-panes", "-s", "-t", name, "-F", "#{pane_id}"])
            let panes = panesResult.exitCode == 0
                ? panesResult.stdout.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
                : []
            return TmuxSessionInfo(name: name, windowCount: windowCount, paneTargets: panes)
        }
    }

    public func run(_ arguments: [String]) throws -> String {
        QAMainThreadIO.noteTmuxRun()
        return try runProcess(arguments).stdout
    }

    public func resolvedInvocation(arguments: [String]) throws -> TmuxSession.Invocation {
        try TmuxSession.invocation(
            tmuxPath: tmuxPath,
            arguments: arguments,
            reach: reach,
            defaults: defaults,
            mode: .control
        )
    }

    // MARK: - Process plumbing (not part of the public surface)

    private struct RunResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private func runProcess(_ arguments: [String]) throws -> RunResult {
        let result = runIgnoringFailure(arguments)
        guard result.exitCode == 0 else {
            throw TmuxProcessError(arguments: arguments, exitCode: result.exitCode, stderr: result.stderr)
        }
        return result
    }

    private func runIgnoringFailure(_ arguments: [String]) -> RunResult {
        let invocation: TmuxSession.Invocation
        do {
            invocation = try resolvedInvocation(arguments: arguments)
        } catch {
            return RunResult(exitCode: -1, stdout: "", stderr: String(describing: error))
        }
        if reach == .localhost, let verb = arguments.first, Self.serverStartingCommands.contains(verb),
           let path = TmuxConfigAccess.blockedPath() {
            return RunResult(exitCode: TmuxProcessError.awaitingConfigExitCode, stdout: "",
                             stderr: "macOS has not let Array read \(path) yet; no tmux server was started")
        }
        if UnresponsiveTmux.isHeld(invocation.command) {
            return RunResult(exitCode: TmuxProcessError.timedOutExitCode, stdout: "",
                             stderr: "tmux left a command unanswered moments ago; not waiting on it again yet")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: invocation.command)
        process.arguments = invocation.arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            return RunResult(exitCode: -1, stdout: "", stderr: "\(error)")
        }
        // Drained while it runs: a reply larger than a pipe's buffer would
        // otherwise leave tmux blocked writing and this side waiting for exit.
        let drained = DispatchGroup()
        let output = DrainedOutput()
        DispatchQueue.global(qos: .userInitiated).async(group: drained) { output.set(out: outPipe.fileHandleForReading.readDataToEndOfFile()) }
        DispatchQueue.global(qos: .userInitiated).async(group: drained) { output.set(err: errPipe.fileHandleForReading.readDataToEndOfFile()) }
        guard exited.wait(timeout: .now() + timeout) == .success else {
            // Stop the client. A server it started keeps waiting on whatever
            // held it; nothing here waits for that.
            process.terminate()
            UnresponsiveTmux.mark(invocation.command)
            if exited.wait(timeout: .now() + 1) != .success { kill(process.processIdentifier, SIGKILL) }
            _ = drained.wait(timeout: .now() + 1)
            return RunResult(exitCode: TmuxProcessError.timedOutExitCode, stdout: "",
                             stderr: "tmux did not answer within \(Int(timeout)) s and was stopped")
        }
        _ = drained.wait(timeout: .now() + 2)
        let (outData, errData) = output.value
        return RunResult(
            exitCode: process.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? ""
        )
    }
}

#endif
