import ContinuumRevivedCore
import Foundation
import ObjectiveC

/// `--timestamp-formatter-reuse-check`: the two per-event paths that stamp a time
/// (the context meter's detail text, an atomic save's backup name) reuse their
/// ISO 8601 formatter. Counts real `NSISO8601DateFormatter` initialisations.
///
/// RED when either path builds a formatter per call.
@MainActor
enum TimestampFormatterReuseChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }

    nonisolated(unsafe) private static var builds = 0

    static func run() throws {
        try countFormatterBuilds()
        let observed = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshot = AgentContextWindowSnapshot(
            usedTokens: 12_000, maxTokens: 200_000, observedAt: observed,
            source: .claudeResultUsage, freshness: .live)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("formatter-reuse-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = AtomicWriter(backupsDirectory: directory.appendingPathComponent("backups"))
        let target = directory.appendingPathComponent("record.json")

        let before = builds
        let probe = ISO8601DateFormatter()
        guard builds == before + 1 else { throw Failure(description: "the formatter counter saw nothing") }
        let expected = "Observed: \(probe.string(from: observed))"
        // One call each first, so a shared formatter may be created.
        _ = AgentRadialContextMeterPresenter.present(snapshot)
        try writer.write(0, to: target)
        try writer.write(1, to: target)

        let start = builds
        for _ in 0..<100 {
            let detail = AgentRadialContextMeterPresenter.present(snapshot).detailText
            guard detail.contains(expected) else {
                throw Failure(description: "meter detail lost its observed time: \(detail)")
            }
        }
        let meterBuilds = builds - start
        for value in 0..<20 { try writer.write(value, to: target) }
        let saveBuilds = builds - start - meterBuilds
        print("formatter builds: \(meterBuilds) over 100 meter refreshes, \(saveBuilds) over 20 saves")
        guard meterBuilds == 0, saveBuilds == 0 else {
            throw Failure(description: "a per-event path builds an ISO8601DateFormatter per call")
        }
        let backups = try FileManager.default.contentsOfDirectory(
            atPath: directory.appendingPathComponent("backups").path)
        guard !backups.isEmpty, backups.allSatisfy({ writer.validBackupGeneration(named: $0, for: target) != nil }) else {
            throw Failure(description: "backup names no longer parse: \(backups)")
        }
    }

    private static func countFormatterBuilds() throws {
        let selector = NSSelectorFromString("init")
        guard let method = class_getInstanceMethod(ISO8601DateFormatter.self, selector) else {
            throw Failure(description: "no initialiser to count")
        }
        typealias Initialiser = @convention(c) (UnsafeRawPointer, Selector) -> UnsafeRawPointer?
        let original = unsafeBitCast(method_getImplementation(method), to: Initialiser.self)
        let counting: @convention(block) (UnsafeRawPointer) -> UnsafeRawPointer? = { object in
            builds += 1
            return original(object, selector)
        }
        class_replaceMethod(ISO8601DateFormatter.self, selector,
                            imp_implementationWithBlock(counting), method_getTypeEncoding(method))
    }
}
