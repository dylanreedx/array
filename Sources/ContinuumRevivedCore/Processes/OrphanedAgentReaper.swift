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

/// Managed agent CLIs a previous run of THIS install left behind.
///
/// An unclean exit (a crash, `kill -9`) takes the app down but not its children:
/// each CLI leads its own process group and is adopted by launchd. A relaunch
/// then resumes the same session ids, so without this two processes ran one
/// session. A process is reaped only if all of these hold: it carries the
/// managed-agent marker, it carries this install's tag, and the tagged chain it
/// belongs to ends at parent 1. Anything else is left alone: another install's
/// processes, a marker-less process, and a live agent whose parent is an app.
public enum OrphanedAgentReaper {
    public static func orphans(in samples: [ProcessSample], install: String, hostPid: Int32) -> [ProcessSample] {
        let tagged = samples.filter { $0.hosted && $0.installTag == install && $0.pid != hostPid }
        let byPid = Dictionary(tagged.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        return tagged.filter { sample in
            var top = sample
            var hops = 0
            while let parent = byPid[top.parentPid], hops < 64 { top = parent; hops += 1 }
            return top.parentPid == 1
        }
    }

    /// Stops them: SIGTERM to each one's process group (or itself when it leads
    /// none), then SIGKILL for whatever is still alive after `grace`. Returns the
    /// pids it signalled.
    @discardableResult
    public static func reap(
        install: String = AgentInstallIdentity.current,
        hostPid: Int32 = getpid(),
        reader: ProcessTableReader = ProcessTableReader(),
        grace: TimeInterval = 1.0
    ) -> [Int32] {
        // CONTINUUM_LEGACY_ORPHAN_REAP=1: the old behaviour, for the witness's RED arm.
        if ProcessInfo.processInfo.environment["CONTINUUM_LEGACY_ORPHAN_REAP"] == "1" { return [] }
        let victims = orphans(in: reader.sample(), install: install, hostPid: hostPid)
        guard !victims.isEmpty else { return [] }
        func signal(_ number: Int32) {
            for victim in victims {
                if getpgid(victim.pid) == victim.pid { killpg(victim.pid, number) }
                else { kill(victim.pid, number) }
            }
        }
        signal(SIGTERM)
        let deadline = Date().addingTimeInterval(grace)
        while Date() < deadline, victims.contains(where: { kill($0.pid, 0) == 0 }) {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if victims.contains(where: { kill($0.pid, 0) == 0 }) { signal(SIGKILL) }
        return victims.map(\.pid)
    }
}
#endif
