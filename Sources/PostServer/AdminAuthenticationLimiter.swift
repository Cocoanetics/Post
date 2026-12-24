import Foundation

/// Counts failed admin key attempts per client address (#82). After `maxFailures` of them
/// within `window`, the address is refused for `lockout`, a valid key included, so nobody
/// can keep guessing from it. A successful attempt clears the address's count.
struct AdminAuthenticationLimiter: Sendable {
    var maxFailures = 5
    var window: TimeInterval = 5 * 60
    var lockout: TimeInterval = 15 * 60
    /// Bounds what a flood of addresses can take; the longest quiet ones go first.
    var capacity = 1024

    private struct Entry: Sendable {
        var failures: [Date] = []
        var lockedUntil: Date?
        var lastSeen: Date
    }

    private var entries: [String: Entry] = [:]

    /// When `address` may try again, if it is locked out at `now`.
    func lockedUntil(_ address: String, now: Date) -> Date? {
        guard let until = entries[address]?.lockedUntil, until > now else {
            return nil
        }
        return until
    }

    /// Records a failed attempt from `address`. Returns when it may try again if this
    /// attempt locked it out.
    @discardableResult
    mutating func recordFailure(_ address: String, now: Date) -> Date? {
        prune(now: now)
        var entry = entries[address] ?? Entry(lastSeen: now)
        entry.failures = entry.failures.filter { now.timeIntervalSince($0) < window } + [now]
        entry.lastSeen = now
        if entry.failures.count >= maxFailures {
            entry.lockedUntil = now.addingTimeInterval(lockout)
            entry.failures = []
        }
        entries[address] = entry
        evictOverCapacity()
        return entry.lockedUntil
    }

    /// Clears the count of `address` after an attempt with a valid key.
    mutating func recordSuccess(_ address: String) {
        entries[address] = nil
    }

    /// Drops the addresses that are neither locked out nor have a failure in the window.
    private mutating func prune(now: Date) {
        entries = entries.filter { _, entry in
            if let until = entry.lockedUntil, until > now {
                return true
            }
            return entry.failures.contains { now.timeIntervalSince($0) < window }
        }
    }

    private mutating func evictOverCapacity() {
        guard entries.count > capacity else {
            return
        }
        let stalest = entries.sorted { $0.value.lastSeen < $1.value.lastSeen }.prefix(entries.count - capacity)
        for (address, _) in stalest {
            entries[address] = nil
        }
    }
}
