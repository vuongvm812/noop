import Foundation
import GRDB

/// Remembers the per-window stream fingerprints (`hrFingerprint`, `dayStreamFingerprint`) until a row lands
/// in the window they describe. Counting a 54-hour window walks hundreds of thousands of index entries, and
/// a scoring pass asks for 21 of them twice, nearly always for nights that have not moved.
///
/// Shared by every `WhoopStore` on one file, because the BLE collector writes through its own pool. Commits
/// made by another process are not seen; nothing outside the app writes these tables.
///
/// In-memory and performance-only: a fingerprint is the same string whether or not it came from here.
final class StreamFingerprintMemo: @unchecked Sendable {

    enum Kind: Hashable { case heartRate, dayStreams }

    struct Key: Hashable {
        let kind: Kind
        let deviceId: String
        let from: Int
        let to: Int
    }

    /// A miss carries the epoch its answer has to be stored under, or nil when it must not be stored.
    enum Lookup {
        case hit(String)
        case miss(epoch: Int?)
    }

    static let heartRateTable = "hrSample"
    static let dayStreamTables: Set<String> = [
        "ppgHrSample", "rrInterval", "respSample", "spo2Sample", "gravitySample", "stepSample",
        "skinTempSample", "sleepStateSample", "event",
    ]
    static let tables = dayStreamTables.union([heartRateTable])

    /// Registry columns no fingerprint reads. Any other registry change drops everything.
    private static let ignoredRegistryColumns: Set<String> = [
        "lastSeenAt", "nickname", "peripheralId", "capabilities",
    ]
    private static let maxEntries = 512
    /// Beyond this many rowids it is cheaper to forget everything than to locate the rows: locating sorts
    /// them, and a range spanning a day of beats takes longer to sort than a window takes to count.
    private static let maxLocatedRows: Int64 = 20_000

    private struct Pending {
        var everything = false
        var rows: [String: ClosedRange<Int64>] = [:]
        var isEmpty: Bool { !everything && rows.isEmpty }
    }

    /// Guards `pending` alone and is never held across a database call: the observers take it while they
    /// hold the writer.
    private let pendingLock = NSLock()
    private var pending = Pending()
    /// Commits under way that touch these tables. SQLite shows a commit to other connections before it
    /// reports it finished (a WAL checkpoint can sit in between), so nothing is answered from memory then.
    private var committing = 0

    /// Guards the rest, and is held while pending rows are located, so no lookup can overtake them.
    private let memoLock = NSLock()
    private var entries: [Key: String] = [:]
    private var epoch = 0
    /// Devices known to hold WHOOP 5 tagged beats: a device-wide fact inside `dayStreamFingerprint`, which
    /// a row outside the window can turn on.
    private var taggedDevices: Set<String> = []

    // MARK: - One memo per file

    private final class WeakMemo {
        weak var memo: StreamFingerprintMemo?
        init(_ memo: StreamFingerprintMemo) { self.memo = memo }
    }
    private static let registryLock = NSLock()
    private static var byPath: [String: WeakMemo] = [:]

    /// The memo for the file `writer` has open, now also watching `writer`. A database that is not a pool is
    /// in memory and shares with nobody.
    static func watching(_ writer: any DatabaseWriter) -> StreamFingerprintMemo {
        let memo: StreamFingerprintMemo
        if writer is DatabasePool {
            registryLock.lock()
            byPath = byPath.filter { $0.value.memo != nil }
            memo = byPath[writer.path]?.memo ?? StreamFingerprintMemo()
            byPath[writer.path] = WeakMemo(memo)
            registryLock.unlock()
            // The file may have been replaced since it was last opened.
            memo.note { $0.everything = true }
        } else {
            memo = StreamFingerprintMemo()
        }
        for table in tables {
            writer.add(transactionObserver: RowObserver(table: table, memo: memo), extent: .databaseLifetime)
        }
        writer.add(transactionObserver: ResetObserver(memo: memo), extent: .databaseLifetime)
        return memo
    }

    // MARK: - Lookups

    /// To be asked before the read that answers a miss begins: a snapshot opened earlier could lack the very
    /// rows whose arrival is being applied here.
    func lookup(_ key: Key, in reader: any DatabaseReader) throws -> Lookup {
        memoLock.lock()
        defer { memoLock.unlock() }
        guard try applyPending(reader) else { return .miss(epoch: nil) }
        if let value = entries[key] { return .hit(value) }
        return .miss(epoch: epoch)
    }

    /// Kept only when nothing was invalidated since the lookup; otherwise the answer may predate a change
    /// that has already been applied.
    func store(_ value: String, for key: Key, epoch computedAt: Int?) {
        memoLock.lock()
        defer { memoLock.unlock() }
        guard computedAt == epoch else { return }
        // Today's window ends at the current second, so its keys never repeat.
        if entries.count >= Self.maxEntries { entries.removeAll() }
        entries[key] = value
    }

    /// False while a commit is under way, whose rows cannot be located yet.
    private func applyPending(_ reader: any DatabaseReader) throws -> Bool {
        pendingLock.lock()
        let changes = pending
        pending = Pending()
        let settled = committing == 0
        pendingLock.unlock()
        guard !changes.isEmpty else { return settled }
        epoch += 1
        guard !changes.everything,
              changes.rows.values.allSatisfy({ $0.upperBound - $0.lowerBound < Self.maxLocatedRows })
        else {
            forgetEverything()
            return settled
        }
        do {
            try reader.read { db in
                for (table, rowids) in changes.rows { try evict(table: table, rowids: rowids, db) }
            }
        } catch {
            forgetEverything()
            throw error
        }
        return settled
    }

    /// A delete can take a device's last tagged beat, so what is known of tags goes too.
    private func forgetEverything() {
        entries.removeAll()
        taggedDevices.removeAll()
    }

    private func evict(table: String, rowids: ClosedRange<Int64>, _ db: Database) throws {
        let isRR = table == "rrInterval"
        let tagged = isRR ? "MAX(COALESCE(srcChannel IN (5, 6, 7), 0))" : "0"
        // `+deviceId` keeps the rowid range as the access path.
        let touched = try Row.fetchAll(db, sql: """
            SELECT deviceId AS d, MIN(ts) AS lo, MAX(ts) AS hi, \(tagged) AS tagged
            FROM \(table) WHERE rowid BETWEEN ? AND ? GROUP BY +deviceId
            """, arguments: [rowids.lowerBound, rowids.upperBound])
        let kind: Kind = table == Self.heartRateTable ? .heartRate : .dayStreams
        for row in touched {
            let device: String = row["d"], lo: Int = row["lo"], hi: Int = row["hi"], isTagged: Bool = row["tagged"]
            if isTagged, taggedDevices.insert(device).inserted { return entries.removeAll() }
            for key in entries.keys
            where key.kind == kind && key.deviceId == device && key.from <= hi && lo <= key.to {
                entries[key] = nil
            }
        }
    }

    private func note(_ change: (inout Pending) -> Void) {
        pendingLock.lock()
        change(&pending)
        pendingLock.unlock()
    }

    private func commitBegan() {
        pendingLock.lock()
        committing += 1
        pendingLock.unlock()
    }

    /// The other half of `commitBegan`; `change` is nil when the commit failed.
    private func commitEnded(_ change: ((inout Pending) -> Void)?) {
        pendingLock.lock()
        change?(&pending)
        committing -= 1
        pendingLock.unlock()
    }

    // MARK: - Observers

    /// Collects the rowids inserted into, or updated in, one table. One per table, so the per-row callback
    /// has no name to compare.
    private final class RowObserver: TransactionObserver {
        private let table: String
        private let memo: StreamFingerprintMemo
        private var lo = Int64.max, hi = Int64.min
        private var announced = false

        init(table: String, memo: StreamFingerprintMemo) {
            self.table = table
            self.memo = memo
        }

        func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
            switch eventKind {
            case .insert(let name), .update(let name, _): return name == table
            case .delete: return false
            }
        }

        func databaseDidChange(with event: DatabaseEvent) {
            lo = min(lo, event.rowID)
            hi = max(hi, event.rowID)
        }

        func databaseWillCommit() throws {
            guard lo <= hi, !announced else { return }
            announced = true
            memo.commitBegan()
        }

        func databaseDidCommit(_ db: Database) {
            guard announced else { return }
            let new = lo...hi
            finish { [table] pending in
                let old = pending.rows[table] ?? new
                pending.rows[table] = min(old.lowerBound, new.lowerBound)...max(old.upperBound, new.upperBound)
            }
        }

        func databaseDidRollback(_ db: Database) { finish(nil) }

        private func finish(_ change: ((inout Pending) -> Void)?) {
            if announced { memo.commitEnded(change) }
            announced = false
            lo = .max
            hi = .min
        }
    }

    /// The changes a surviving row cannot locate: a delete, a row moved to another device or time, and a
    /// change to what the registry says a device is.
    private final class ResetObserver: TransactionObserver {
        private let memo: StreamFingerprintMemo
        private var changed = false
        private var announced = false

        init(memo: StreamFingerprintMemo) { self.memo = memo }

        func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
            switch eventKind {
            case .insert(let table): return table == "pairedDevice"
            case .delete(let table): return table == "pairedDevice" || tables.contains(table)
            case .update(let table, let columns):
                if table == "pairedDevice" { return !columns.isSubset(of: ignoredRegistryColumns) }
                return tables.contains(table) && !columns.isDisjoint(with: ["deviceId", "ts"])
            }
        }

        func databaseDidChange(with event: DatabaseEvent) {
            changed = true
            stopObservingDatabaseChangesUntilNextTransaction()
        }

        func databaseWillCommit() throws {
            guard changed, !announced else { return }
            announced = true
            memo.commitBegan()
        }

        func databaseDidCommit(_ db: Database) { finish { $0.everything = true } }

        func databaseDidRollback(_ db: Database) { finish(nil) }

        private func finish(_ change: ((inout Pending) -> Void)?) {
            if announced { memo.commitEnded(change) }
            announced = false
            changed = false
        }
    }
}
