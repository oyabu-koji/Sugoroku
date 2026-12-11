// Adapted from OldMaid's PeerLink and NearbyRoom. The coordinator owns one value per connection.
import Foundation

public struct PeerHealth {
    public static let interval: Duration = .seconds(1)
    public enum Status { case responsive, delayed, expired }
    private var lastPong: ContinuousClock.Instant
    private var nextPing: ContinuousClock.Instant
    private var outstanding: (id: UInt64, sent: ContinuousClock.Instant)?
    private var sequence: UInt64 = 0

    public init(connectedAt now: ContinuousClock.Instant = .now) {
        lastPong = now
        nextPing = now + Self.interval
    }

    public func status(at now: ContinuousClock.Instant = .now) -> Status {
        let age = lastPong.duration(to: now)
        if age > .seconds(12) { return .expired }
        return age > .seconds(3) ? .delayed : .responsive
    }

    public mutating func ping(at now: ContinuousClock.Instant = .now) -> UInt64? {
        guard now >= nextPing, outstanding == nil, status(at: now) != .expired else { return nil }
        sequence += 1
        outstanding = (sequence, now)
        nextPing = now + Self.interval
        return sequence
    }

    public mutating func receivePong(_ id: UInt64, at now: ContinuousClock.Instant = .now) -> Duration? {
        guard status(at: now) != .expired, let pending = outstanding, pending.id == id,
              now >= pending.sent else { return nil }
        outstanding = nil
        lastPong = now
        return pending.sent.duration(to: now)
    }
}
