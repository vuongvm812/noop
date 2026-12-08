import Foundation

/// What the iOS write-back has already put into Apple Health, so a pass rewrites only what changed.
/// HealthKit-free for the same reason as `HealthWriteback`: the decision is covered by `swift test`.
///
/// An entry is a fingerprint of everything one item writes, keyed by the item's identity. It is recorded only
/// after that item's old samples were deleted and its new ones saved; anything that failed has no entry, or an
/// empty one while its old samples may remain, and is tried again. Removing a NOOP sample in the Health app is not noticed until the item itself changes or the
/// ledger is cleared (a new permission request clears it).
public struct HealthWritebackLedger: Equatable, Sendable {

    public struct Item: Equatable, Sendable {
        public let key: String
        /// Every value the item writes, in any stable rendering.
        public let content: String
        public init(key: String, content: String) {
            self.key = key
            self.content = content
        }
    }

    /// Item key to content fingerprint. This is what is persisted.
    public private(set) var entries: [String: String]

    public init(entries: [String: String] = [:]) { self.entries = entries }

    /// FNV-1a over UTF-16 code units: stable across launches, which `hashValue` is not.
    public static func fingerprint(_ content: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for unit in content.utf16 {
            hash ^= UInt64(unit)
            hash &*= 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    /// One reconciliation of `items`, the complete set this pass would write.
    ///
    /// `delete` receives the keys whose old samples must go (every changed item, and with `removesGone` every
    /// recorded key `items` no longer holds) and answers whether the delete succeeded. `save` receives the
    /// changed items and returns the keys among them that must be tried again. Entries for keys outside
    /// `items` are dropped, except a gone key whose delete has not succeeded. Returns the number of items rewritten.
    @discardableResult
    public mutating func reconcile(
        _ items: [Item], removesGone: Bool = false,
        delete: (Set<String>) async -> Bool,
        save: ([Item]) async throws -> Set<String>
    ) async throws -> Int {
        let current = Set(items.map(\.key))
        let changed = items.filter { entries[$0.key] != Self.fingerprint($0.content) }
        let gone = removesGone ? Set(entries.keys).subtracting(current) : []
        let stale = gone.union(changed.map(\.key))
        // Emptied, not dropped, until the delete succeeds: a failure leaves them due and still known.
        entries = entries.filter { current.contains($0.key) }
        for key in stale { entries[key] = "" }
        guard !stale.isEmpty else { return 0 }
        let deleted = await delete(stale)
        if deleted {
            for key in stale { entries[key] = nil }
        }
        let retry = changed.isEmpty ? [] : try await save(changed)
        if deleted {
            for item in changed where !retry.contains(item.key) {
                entries[item.key] = Self.fingerprint(item.content)
            }
        }
        return changed.count
    }

    // MARK: - Heart rate

    /// One minute of heart rate as the write-back saves it.
    public struct HeartRateSample: Equatable, Sendable {
        public let start: Int
        public let end: Int
        public let bpm: Double
        public init(start: Int, end: Int, bpm: Double) {
            self.start = start
            self.end = end
            self.bpm = bpm
        }
    }

    /// Heart rate is reconciled a clock hour at a time: fine enough that a pass rewrites little, coarse enough
    /// that the ledger stays small.
    public static let heartRateHourSeconds = 3_600

    /// `buckets` grouped into clock hours, with each sample's end clamped so none ends in the future.
    public static func heartRateHours(buckets: [(ts: Int, bpm: Double)], bucketSeconds: Int,
                                      now: Int) -> [(item: Item, hour: Int, samples: [HeartRateSample])] {
        var byHour: [Int: [HeartRateSample]] = [:]
        for b in buckets {
            let hour = b.ts - ((b.ts % heartRateHourSeconds) + heartRateHourSeconds) % heartRateHourSeconds
            byHour[hour, default: []].append(HeartRateSample(
                start: b.ts, end: max(b.ts, min(b.ts + bucketSeconds, now)), bpm: b.bpm))
        }
        return byHour.keys.sorted().map { hour in
            let samples = byHour[hour]!
            let content = samples.map { "\($0.start):\($0.end):\($0.bpm)" }.joined(separator: ",")
            return (Item(key: String(hour), content: content), hour, samples)
        }
    }

    /// Drops the heart-rate hours that ended before `windowStart`: they are outside what this pass reads, so
    /// their absence from it says nothing and their samples stay in Health.
    public mutating func forgetHeartRateHours(before windowStart: Int) {
        entries = entries.filter { (Int($0.key) ?? 0) + Self.heartRateHourSeconds > windowStart }
    }
}
