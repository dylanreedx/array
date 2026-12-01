import Foundation

/// Integers read from CLI streams and session files. Nothing real is larger than
/// `limit`, and adding a few values that are would overflow and trap.
public enum UntrustedNumber {
    static let limit = 1 << 48

    /// Whole seconds in a time span, for text like "3m ago". A span between two
    /// dates read from disk or a peer can be NaN or astronomically large, and
    /// `Int(_: Double)` traps on both; this saturates instead.
    public static func wholeSeconds(_ interval: TimeInterval) -> Int {
        guard interval.isFinite else { return 0 }
        return Int(min(max(interval, -Double(limit)), Double(limit)))
    }

    static func int(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, number.doubleValue.isFinite,
              abs(number.doubleValue) <= Double(limit) else { return nil }
        return number.intValue
    }
}

/// A path read from an agent, a session file or a repository.
enum UntrustedPath {
    /// File URL initialisers trap on some text starting `http:` or `https:`.
    /// `./` keeps such text an ordinary relative path.
    static func text(_ path: String) -> String {
        let head = path.prefix(6).lowercased()
        return head.hasPrefix("http:") || head.hasPrefix("https:") ? "./" + path : path
    }
}
