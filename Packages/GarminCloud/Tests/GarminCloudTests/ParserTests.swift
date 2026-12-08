import XCTest
@testable import GarminCloud

final class ParserTests: XCTestCase {
    func testActivityFields() throws {
        let json = """
        [{"activityId": 21517000000, "activityName": "ignored", "startTimeGMT": "2026-01-08 14:10:21",
          "startTimeLocal": "2026-01-08 21:10:21", "activityType": {"typeKey": "trail_running", "typeId": 6},
          "duration": 2223.3, "elapsedDuration": 2349.0, "distance": 5012.4, "averageHR": 151.0, "maxHR": 176.0,
          "calories": 390.0, "aerobicTrainingEffect": 3.2, "anaerobicTrainingEffect": 0.0, "vO2MaxValue": 45.0},
         {"activityId": 2, "duration": 100}]
        """
        let parsed = try GarminParser.activities(Data(json.utf8))
        XCTAssertEqual(parsed.rowCount, 2)
        XCTAssertEqual(parsed.activities, [GarminActivity(
            id: 21_517_000_000, typeKey: "trail_running", startTs: 1_767_881_421, startLocal: "2026-01-08 21:10:21",
            durationS: 2223.3, elapsedS: 2349.0, distanceM: 5012.4, avgHr: 151, maxHr: 176, calories: 390,
            aerobicTE: 3.2, anaerobicTE: nil, vo2max: 45)])
        XCTAssertEqual(parsed.activities[0].endTs, 1_767_881_421 + 2349)
    }

    func testVo2maxPrefersRunningAndThePreciseValue() throws {
        let json = """
        [{"generic": {"calendarDate": "2026-01-08", "vo2MaxPreciseValue": 44.5, "vo2MaxValue": 45.0},
          "cycling": {"calendarDate": "2026-01-08", "vo2MaxValue": 50.0}},
         {"generic": null, "cycling": {"calendarDate": "2026-01-09", "vo2MaxValue": 51.0}},
         {"generic": {"calendarDate": "2026-01-10", "vo2MaxValue": null}}]
        """
        let days = try GarminParser.vo2max(Data(json.utf8))
        XCTAssertEqual(days.map(\.day), ["2026-01-08", "2026-01-09"])
        XCTAssertEqual(days.map(\.value), [44.5, 51.0])
    }

    func testEmptyAndMalformedAnswers() throws {
        XCTAssertEqual(try GarminParser.activities(Data()).rowCount, 0)
        XCTAssertEqual(try GarminParser.vo2max(Data("[]".utf8)), [])
        XCTAssertThrowsError(try GarminParser.activities(Data("<html>".utf8)))
        XCTAssertThrowsError(try GarminParser.vo2max(Data("<html>".utf8)))
    }
}
