import Foundation

/// When a provider process last wrote to stdout. Many frames become no runtime
/// event (tool arguments streaming, protocol notices), and a process writing
/// them is not hung. Locked on its own so a reader never waits on the runner.
public final class AgentOutputClock: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Date?

    public init() {}
    public func mark() { lock.withLock { last = Date() } }
    public var lastOutputAt: Date? { lock.withLock { last } }

    private var waitingOnChildren = false
    /// The turn is over and the process is still held for sub-agent threads.
    public var awaitsChildThreads: Bool {
        get { lock.withLock { waitingOnChildren } }
        set { lock.withLock { waitingOnChildren = newValue } }
    }
}
