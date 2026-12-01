import Foundation

/// Main-thread time spent hydrating a zone, split by stage, for
/// `--zone-hydration-stall-check`. Off unless a check turns it on: production
/// pays one Bool read per bracket.
@MainActor
enum ZoneHydrationStageClock {
    static var isRecording = false
    /// Stage -> (total ms, longest single bracket ms, count).
    private(set) static var stages: [String: (total: Double, longest: Double, count: Int)] = [:]

    private static var intervals: [(stage: String, start: TimeInterval, end: TimeInterval)] = []

    static func reset() {
        stages = [:]
        intervals = []
    }

    static func stages(during interval: Range<TimeInterval>) -> [String] {
        intervals.filter { $0.start < interval.upperBound && $0.end > interval.lowerBound }
            .sorted { $0.start < $1.start }
            .map { String(format: "%@ %.1f ms", $0.stage, ($0.end - $0.start) * 1_000) }
    }

    @discardableResult
    static func measure<T>(_ name: @autoclosure () -> String, _ body: () throws -> T) rethrows -> T {
        guard isRecording else { return try body() }
        let stage = name()
        let start = ProcessInfo.processInfo.systemUptime
        defer {
            let end = ProcessInfo.processInfo.systemUptime
            let ms = (end - start) * 1_000
            intervals.append((stage, start, end))
            var entry = stages[stage] ?? (0, 0, 0)
            entry.total += ms
            entry.longest = max(entry.longest, ms)
            entry.count += 1
            stages[stage] = entry
        }
        return try body()
    }

    static func report() -> [String] {
        stages.sorted { $0.value.total > $1.value.total }.map { stage, value in
            String(format: "%@: %.1f ms total, %d call(s), longest %.1f ms", stage, value.total, value.count, value.longest)
        }
    }
}
