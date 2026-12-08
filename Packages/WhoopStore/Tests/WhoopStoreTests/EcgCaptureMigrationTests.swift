import XCTest
import GRDB
@testable import WhoopStore

/// v52 migration: the additive `ecgCapture` table. Kotlin twin: `EcgCaptureMigrationTest`.
final class EcgCaptureMigrationTests: XCTestCase {

    func testAddsTheTableAndKeepsExistingRows() throws {
        let queue = try DatabaseQueue()
        let migrator = WhoopStore.makeMigrator()
        try migrator.migrate(queue, upTo: "v50-garmin-activity-peak-total-energy")
        try queue.write { db in
            try db.execute(sql: "INSERT INTO dailyMetric (deviceId, day, activeKcalEst) VALUES ('d', '2026-12-01', 2000)")
        }
        try migrator.migrate(queue)
        try queue.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM dailyMetric"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ecgCapture"), 0)
            XCTAssertEqual(try db.primaryKey("ecgCapture").columns, ["deviceId", "startTs"])
            let columns = try db.columns(in: "ecgCapture")
            for name in ["sampleRateHz", "hrvRmssd", "pttMeanMs", "rhythmClass", "rhythmAlertedAt"] {
                XCTAssertEqual(columns.first { $0.name == name }?.isNotNull, false, name)
            }
        }
    }
}
