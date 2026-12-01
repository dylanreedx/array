import Foundation

#if os(macOS)

/// Whether this app may read the user's tmux config yet, asked before a command
/// that can start a tmux server.
///
/// A new server reads the config before it answers anyone. When that file links
/// into a folder macOS protects (~/Documents, say) and the app has no decision
/// yet, macOS holds the server's `open()` until someone answers the prompt, so
/// the server sits there and every tmux command queues behind it. Opening the
/// same file here asks the same question on a thread nothing waits on, and no
/// server is started until the answer is in. A refusal counts as an answer:
/// tmux then fails the open at once and starts without the file.
enum TmuxConfigAccess {
    /// How long a command waits for the open. A readable or refused file answers
    /// in microseconds; only an unanswered prompt takes longer.
    static let grace: TimeInterval = 1

    private static let lock = NSLock()
    nonisolated(unsafe) private static var pending: [String: DispatchGroup] = [:]

    /// The user config files tmux reads; the system ones are not protected.
    static func userConfigPaths() -> [String] {
        func variable(_ name: String) -> String? {
            getenv(name).map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        let home = variable("HOME") ?? NSHomeDirectory()
        var paths = ["\(home)/.tmux.conf", "\(home)/.config/tmux/tmux.conf"]
        if let xdg = variable("XDG_CONFIG_HOME") { paths.append("\(xdg)/tmux/tmux.conf") }
        return paths
    }

    /// The first config file still waiting to be opened, or nil.
    static func blockedPath() -> String? {
        if getenv("CONTINUUM_LEGACY_TMUX_CONFIG_GATE") != nil { return nil }
        let deadline = DispatchTime.now() + grace
        return userConfigPaths().first { probe($0).wait(timeout: deadline) != .success }
    }

    /// One open per file at a time: a held one is shared, not repeated.
    private static func probe(_ path: String) -> DispatchGroup {
        lock.lock(); defer { lock.unlock() }
        if let waiting = pending[path] { return waiting }
        let group = DispatchGroup()
        group.enter()
        pending[path] = group
        Thread.detachNewThread {
            let descriptor = open(path, O_RDONLY)
            if descriptor >= 0 { close(descriptor) }
            lock.lock(); pending[path] = nil; lock.unlock()
            group.leave()
        }
        return group
    }
}

#endif
