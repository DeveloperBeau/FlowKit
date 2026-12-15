/// Buffering preset for `channelFlow` and `callbackFlow`.
public enum ChannelCapacity: Sendable, Equatable {
    /// No buffer: each `send(_:)` suspends until the collector takes the value.
    case rendezvous

    /// Holds up to `capacity` unconsumed values, applying `onBufferOverflow` when full.
    /// Values of zero or less behave as ``rendezvous``.
    case buffered(Int)

    /// Holds only the newest value, evicting any unconsumed older value.
    case conflated

    /// Buffers values without a bound, never suspending the producer.
    case unlimited
}
