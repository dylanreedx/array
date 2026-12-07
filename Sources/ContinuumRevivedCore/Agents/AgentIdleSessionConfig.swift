import Foundation

/// How long a managed agent's CLI session stays alive after its turn ends.
///
/// When it runs out, Array stops the idle CLI to free its memory (about 200 MB
/// per Claude session); the next message resumes the same conversation. A
/// session with background work (a shell job, a child, a schedule) is kept.
public enum AgentIdleSessionConfig {
    public static let minutesKey = "agents.idleSessionMinutes"
    public static let defaultMinutes: Double = 10
    public static let supportedRange: ClosedRange<Double> = 1...120

    /// A stored choice overrides the automatic timeout. An unset or invalid
    /// value keeps the provider's default behavior.
    public static func explicitTimeout(defaults: UserDefaults = .standard) -> TimeInterval? {
        let seconds = defaults.double(forKey: minutesKey) * 60
        return seconds > 0 && seconds.isFinite ? seconds : nil
    }

    public static func timeout(defaults: UserDefaults = .standard) -> TimeInterval {
        explicitTimeout(defaults: defaults) ?? defaultMinutes * 60
    }
}
