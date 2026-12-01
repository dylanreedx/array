import Foundation

/// A live turn whose process is alive and has written nothing for its stall
/// window. A label, never a limit: nothing is stopped, refused or restarted
/// because of it. The person is offered Stop and Retry, and it clears as soon
/// as output resumes.
public struct AgentTurnStall: Equatable, Sendable {
    /// The last output the host saw from this turn.
    public var quietSince: Date
    /// Whole minutes of silence, so a surface redraws once a minute.
    public var minutes: Int
    /// A tool call or a process the turn started has not returned.
    public var openWork: Bool
    /// Whether Retry can interrupt this turn (a shared agent's cannot).
    public var canRetry: Bool

    public init(quietSince: Date, minutes: Int, openWork: Bool, canRetry: Bool) {
        self.quietSince = quietSince
        self.minutes = minutes
        self.openWork = openWork
        self.canRetry = canRetry
    }

    public var message: String { "No output for \(minutes) min" }
}

/// How long a silent turn may be before it reads as stalled.
///
/// - `streaming` (2 min): Claude with partial messages writes frames while it
///   thinks, writes and builds a tool call's arguments; the recorded fixtures
///   show gaps of under 2 s between them. Also a turn that never started.
/// - `silentModel` (10 min): Codex and Pi write nothing the host can read while
///   the model reasons (`HelperLiveness.reasoningStreams(for:)`). The figure is
///   a choice, not a measurement.
/// - `openWork` (30 min): while a tool call is open neither CLI has to write
///   anything. In the Claude fixtures the gap equals the tool's whole duration,
///   so silence says nothing about health until it is far past a long build.
public struct AgentStallWindows: Equatable, Sendable {
    public var streaming: TimeInterval
    public var silentModel: TimeInterval
    public var openWork: TimeInterval

    public init(streaming: TimeInterval = HelperLiveness.defaultQuietAfter,
                silentModel: TimeInterval = 10 * 60, openWork: TimeInterval = 30 * 60) {
        self.streaming = streaming
        self.silentModel = silentModel
        self.openWork = openWork
    }

    public func window(harness: AgentHarness, starting: Bool, openWork hasOpenWork: Bool) -> TimeInterval {
        if hasOpenWork { return openWork }
        return starting || HelperLiveness.reasoningStreams(for: harness) ? streaming : silentModel
    }
}
