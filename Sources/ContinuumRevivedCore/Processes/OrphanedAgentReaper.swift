#if os(macOS)
import Darwin
import Foundation

/// Which install started a process. Written into every managed agent's
/// environment next to the managed-agent marker, so a later launch can tell its
/// own leftovers from another install's. A path and a bundle id, not a credential.
public enum AgentInstallIdentity {
    public static let environmentKey = "ARRAY_INSTALL"

    /// The bundle id and the app-support directory this process runs on: the same
    /// pair that separates prod from dev and one test root from another.
    public static var current: String {
        let directory = WorkspaceProfileStore.defaultApplicationSupportDirectory().standardizedFileURL.path
        return "\(Bundle.main.bundleIdentifier ?? "bare")|\(directory)"
    }
}

/// The agent CLI processes this install launched, one small file per pid in its
/// app-support directory. Written as each runner starts its CLI, so it survives
/// an unclean exit. Descendants are never listed: they are the user's work.
public enum AgentLaunchLedger {
    public struct Entry: Codable, Equatable, Sendable {
        public var pid: Int32
        /// With the pid, names one process: a reused pid starts later.
        public var startedAt: Double
        /// The path Array launched.
        public var executable: String
        /// For `/usr/bin/env <name>`, the name.
        public var command: String?
    }

    public static var directory: URL {
        WorkspaceProfileStore.defaultApplicationSupportDirectory().appendingPathComponent("launched-agents", isDirectory: true)
    }

    public static func record(pid: Int32, executable: String, arguments: [String], directory: URL = AgentLaunchLedger.directory) {
        guard let info = processInfo(pid) else { return }
        let entry = Entry(pid: pid, startedAt: info.startedAt, executable: executable,
                          command: executable.hasSuffix("/env") ? arguments.first : nil)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(entry) else { return }
        try? data.write(to: directory.appendingPathComponent("\(pid).json"), options: .atomic)
    }

    static func entries(in directory: URL) -> [(file: URL, entry: Entry?)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.map { file in
            (file, (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Entry.self, from: $0) })
        }
    }

    static func processInfo(_ pid: Int32) -> (parentPid: Int32, startedAt: Double)? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_status != UInt32(SZOMB) else { return nil }
        return (Int32(info.pbi_ppid), Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
    }
}

/// Managed agent CLIs a previous run of THIS install left behind.
///
/// An unclean exit (a crash, `kill -9`) takes the app down but not its children:
/// each CLI leads its own process group and is adopted by launchd. A relaunch
/// then resumes the same session ids, so without this two processes ran one
/// session. A process is reaped only if all of these hold: a runner of this
/// install recorded it, it is still that process running that executable, it
/// carries the managed-agent marker and this install's tag, and its parent is 1.
/// Only that pid is signalled. Its descendants inherit the marker and tag (an
/// agent's dev server, a tmux server it started) and are never touched.
public enum OrphanedAgentReaper {
    /// Whether the running process is the executable the entry says was launched.
    /// A script's process is its interpreter, with the script among the arguments.
    private static func runs(_ entry: AgentLaunchLedger.Entry, path: String, arguments: [String]) -> Bool {
        func resolved(_ value: String) -> String { URL(fileURLWithPath: value).resolvingSymlinksInPath().path }
        if let command = entry.command {
            return ([path] + arguments).contains { ($0 as NSString).lastPathComponent == command }
        }
        let launched = resolved(entry.executable)
        return ([path] + arguments).contains { $0.hasPrefix("/") && resolved($0) == launched }
    }

    /// Stops them: SIGTERM, then SIGKILL for whatever is still alive after
    /// `grace`. Returns the pids it signalled.
    @discardableResult
    public static func reap(
        install: String = AgentInstallIdentity.current,
        hostPid: Int32 = getpid(),
        ledger: URL = AgentLaunchLedger.directory,
        grace: TimeInterval = 1.0
    ) -> [Int32] {
        let legacy = ProcessInfo.processInfo.environment["CONTINUUM_LEGACY_ORPHAN_REAP"]
        // CONTINUUM_LEGACY_ORPHAN_REAP: RED arms of the witness. "1" reaps nothing;
        // "tagged" is the rule that also killed the agents' own descendants.
        if legacy == "1" { return [] }
        if legacy == "tagged" { return reapEveryTaggedOrphan(install: install, hostPid: hostPid) }
        var victims: [AgentLaunchLedger.Entry] = []
        for (file, entry) in AgentLaunchLedger.entries(in: ledger) {
            guard let entry, let info = AgentLaunchLedger.processInfo(entry.pid), info.startedAt == entry.startedAt else {
                // Gone (or the pid now names something else).
                try? FileManager.default.removeItem(at: file)
                continue
            }
            // A live parent means a running app still owns it.
            guard info.parentPid == 1, entry.pid != hostPid,
                  let process = ProcessTableReader.argumentsAndOwner(entry.pid),
                  process.hosted, process.installTag == install,
                  runs(entry, path: process.path, arguments: process.arguments) else { continue }
            victims.append(entry)
            try? FileManager.default.removeItem(at: file)
        }
        guard !victims.isEmpty else { return [] }
        func alive(_ victim: AgentLaunchLedger.Entry) -> Bool {
            AgentLaunchLedger.processInfo(victim.pid)?.startedAt == victim.startedAt
        }
        for victim in victims { kill(victim.pid, SIGTERM) }
        let deadline = Date().addingTimeInterval(grace)
        while Date() < deadline, victims.contains(where: alive) { Thread.sleep(forTimeInterval: 0.05) }
        for victim in victims where alive(victim) { kill(victim.pid, SIGKILL) }
        return victims.map(\.pid)
    }

    private static func reapEveryTaggedOrphan(install: String, hostPid: Int32) -> [Int32] {
        let victims = ProcessTableReader().sample().filter {
            $0.hosted && $0.installTag == install && $0.pid != hostPid && $0.parentPid == 1
        }
        for victim in victims { kill(victim.pid, SIGKILL) }
        return victims.map(\.pid)
    }
}
#endif
