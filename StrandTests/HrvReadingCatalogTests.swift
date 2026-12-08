import XCTest
@testable import Strand

/// Explore and Compare offer both spot HRV sources, each under its own label. Twin of
/// `HrvReadingCatalogTest.kt`.
final class HrvReadingCatalogTests: XCTestCase {
    func testBothSourcesAreSurfacedAndLabelledApart() throws {
        let wrist = try XCTUnwrap(MetricCatalog.metric(key: "hrv_snapshot", source: "manual-hrv"))
        let clasp = try XCTUnwrap(MetricCatalog.metric(key: "hrv_snapshot", source: "ecg-clasp"))
        XCTAssertEqual(HRVSnapshot.sourceId, "manual-hrv")
        XCTAssertEqual(HRVSnapshot.ecgSourceId, "ecg-clasp")
        XCTAssertNotEqual(wrist.title, clasp.title)
        XCTAssertNotEqual(wrist.sourceLabel, clasp.sourceLabel)
        XCTAssertNotEqual(wrist.id, clasp.id)
        // The overnight entry is still the first one a key-only lookup finds.
        XCTAssertEqual(MetricCatalog.all.first { $0.key == "hrv" }?.source, "my-whoop")
    }
}
