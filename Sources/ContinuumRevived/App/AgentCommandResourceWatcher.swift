import Foundation
import Darwin
import CoreServices
import ContinuumRevivedCore

/// One shared subscription per resource directory, across all agents. FSEvents
/// covers descendants (including in-place edits) without opening every file.
@MainActor
final class AgentCommandResourceWatcher {
    static var enabledInChecks = false
    private struct Subscription {
        let checkout: URL
        let harness: AgentHarness
        let directories: Set<String>
    }
    private final class CallbackOwner {
        weak var watcher: AgentCommandResourceWatcher?
        init(_ watcher: AgentCommandResourceWatcher) { self.watcher = watcher }
    }
    private var subscriptions: [AgentID: Subscription] = [:]
    private var stream: FSEventStreamRef?
    private var resumeAfter = FSEventsGetCurrentEventId()
    private(set) var streamStartCount = 0
    var directoryCount: Int { watchedDirectories.count }
    private var watchedDirectories = Set<String>()
    private var directoryIdentities: [String: UInt64] = [:]
    private var pending = Set<AgentID>()
    private var delivery: DispatchWorkItem?
    private let onChange: (AgentID) -> Void

    init(onChange: @escaping (AgentID) -> Void) { self.onChange = onChange }
    deinit {
        MainActor.assumeIsolated {
            delivery?.cancel()
            stopStream()
        }
    }

    func observe(agent: AgentID, checkout: URL, harness: AgentHarness) {
        guard Self.enabledInChecks || !CommandLine.arguments.contains(where: { $0.hasSuffix("-check") }) else { return }
        if let old = subscriptions[agent], old.checkout == checkout, old.harness == harness { return }
        let context = AgentCompletionContext(agentID: agent, backend: harness,
            checkoutRoot: checkout, arrayProjectRoot: checkout, trustState: .trusted)
        let directories = Set(AgentCommandResourceDiscovery.resourceRoots(context: context)
            .filter { $0.harness == nil || $0.harness == harness }
            .map { Self.physicalPath($0.url) })
        subscriptions[agent] = Subscription(checkout: checkout, harness: harness, directories: directories)
        rebuildStreamIfNeeded()
    }

    /// Foundation normalizes away /private and leaves absent paths unresolved.
    /// Use realpath on the existing prefix, then append the missing suffix, so
    /// /tmp and /var events continue matching after the directory is created.
    private static func physicalPath(_ url: URL) -> String {
        var prefix = url.standardizedFileURL
        var suffix: [String] = []
        while !FileManager.default.fileExists(atPath: prefix.path) {
            let parent = prefix.deletingLastPathComponent()
            guard parent != prefix else { break }
            suffix.append(prefix.lastPathComponent)
            prefix = parent
        }
        guard let buffer = realpath(prefix.path, nil) else { return url.standardizedFileURL.path }
        defer { free(buffer) }
        let physical = URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
        return suffix.reversed().reduce(physical) {
            $0.appendingPathComponent($1, isDirectory: true)
        }.path
    }

    func remove(agent: AgentID) {
        subscriptions[agent] = nil
        pending.remove(agent)
        rebuildStreamIfNeeded()
    }

    private func rebuildStreamIfNeeded() {
        // FSEvents filters recursively at these exact paths, including roots
        // that do not exist yet. Never subscribe to a broad home/project parent.
        let directories = Set(subscriptions.values.flatMap { $0.directories })
        let identities = Dictionary(uniqueKeysWithValues: directories.map { path in
            (path, ((try? FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber]) as? NSNumber)?.uint64Value ?? 0)
        })
        guard directories != watchedDirectories || identities != directoryIdentities else { return }
        stopStream()
        watchedDirectories = directories
        directoryIdentities = identities
        guard !directories.isEmpty else { return }
        // The stream retains a weak holder, so a queued delivery remains safe
        // after teardown without a stream -> watcher ownership cycle.
        let owner = CallbackOwner(self)
        var context = FSEventStreamContext(version: 0,
            info: Unmanaged.passUnretained(owner).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<CallbackOwner>.fromOpaque(info).retain()
                return info
            }, release: { info in
                guard let info else { return }
                Unmanaged<CallbackOwner>.fromOpaque(info).release()
            }, copyDescription: nil)
        guard let created = FSEventStreamCreate(nil, { _, info, count, paths, _, _ in
            guard let info else { return }
            let values = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
            MainActor.assumeIsolated {
                Unmanaged<CallbackOwner>.fromOpaque(info).takeUnretainedValue().watcher?.received(Array(values.prefix(count)))
            }
        }, &context, directories.sorted() as CFArray,
            resumeAfter, 0.1,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot)) else { return }
        FSEventStreamSetDispatchQueue(created, .main)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created); FSEventStreamRelease(created); return
        }
        stream = created
        streamStartCount += 1
    }

    private func received(_ paths: [String]) {
        for (id, subscription) in subscriptions {
            if paths.contains(where: { event in
                subscription.directories.contains { directory in
                    event == directory || event.hasPrefix(directory + "/") || directory.hasPrefix(event + "/")
                }
            }) { pending.insert(id) }
        }
        guard !pending.isEmpty, delivery == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.delivery = nil
            let changed = self.pending
            self.pending.removeAll()
            // A stream started at a missing root reports its creation, but must
            // be rebound to that new inode to receive in-place file edits.
            // Rebind only when a resource root was created/replaced/deleted.
            self.rebuildStreamIfNeeded()
            changed.forEach(self.onChange)
        }
        delivery = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func stopStream() {
        if let stream {
            let latest = FSEventStreamGetLatestEventId(stream)
            if latest > 0 { resumeAfter = latest }
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }
}
