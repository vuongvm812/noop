import XCTest
import StrandAnalytics
import WhoopProtocol

final class BodyBatteryEngineTests: XCTestCase {

    private typealias Cases = BodyBatteryOracleCases

    private func run(_ name: String) throws -> BodyBatteryEngine.Result {
        let input = try XCTUnwrap(Cases.all.first { $0.0 == name }?.1)
        return try XCTUnwrap(BodyBatteryEngine.compute(input))
    }

    func testStressDrainsFasterThanARestfulDay() throws {
        let restful = try run("restful")
        let stressful = try run("stressful")
        XCTAssertGreaterThan(restful.endLevel, stressful.endLevel + 30)
        XCTAssertGreaterThan(stressful.drained, restful.drained + 20)
        XCTAssertEqual(restful.points.count, 96)
        XCTAssertTrue((restful.points + stressful.points).allSatisfy { $0.level >= 0 && $0.level <= 100 })
    }

    func testWorkoutDrainsByLoad() throws {
        let rest = try XCTUnwrap(BodyBatteryEngine.compute(
            Cases.day(name: "a", charge: 70, rest: 75, stress: 1.5).1))
        let workout = try run("workout")
        // Levels at 17:00 match; the hour of zone-4 work costs far more than a desk hour.
        let at17 = 67
        XCTAssertEqual(rest.points[at17].level, workout.points[at17].level, accuracy: 1e-9)
        let deskHour = rest.points[at17].level - rest.points[at17 + 4].level
        let workHour = workout.points[at17].level - workout.points[at17 + 4].level
        XCTAssertGreaterThan(workHour, deskHour + 20)
    }

    func testSleepRaisesTheLevelToTheMorningValue() throws {
        let r = try run("workout")
        XCTAssertEqual(r.startLevel, 0.7 * 70 + 0.3 * 75, accuracy: 1e-9)
        XCTAssertEqual(r.points[27].level, r.startLevel, accuracy: 1e-9)
        XCTAssertLessThan(r.points[0].level, r.points[27].level - 40)
    }

    func testStartLevelFallbacks() {
        XCTAssertEqual(BodyBatteryEngine.startLevel(charge: 60, rest: 80, previousEnd: 5).level, 66, accuracy: 1e-9)
        XCTAssertEqual(BodyBatteryEngine.startLevel(charge: 60, rest: nil, previousEnd: 5).source, .charge)
        XCTAssertEqual(BodyBatteryEngine.startLevel(charge: nil, rest: 80, previousEnd: 5).source, .rest)
        XCTAssertEqual(BodyBatteryEngine.startLevel(charge: nil, rest: nil, previousEnd: 5).level, 5)
        XCTAssertEqual(BodyBatteryEngine.startLevel(charge: nil, rest: nil, previousEnd: nil).level, 50)
    }

    func testMissingDataHoldsFlatAndNothingIsNil() throws {
        let flat = try run("scoreOnly")
        XCTAssertEqual(flat.charged, 0)
        XCTAssertEqual(flat.drained, 0)
        XCTAssertNil(flat.overnightRecharge)
        XCTAssertNil(BodyBatteryEngine.compute(BodyBatteryEngine.Inputs(dayStartTs: 0, endTs: 86_400)))
        XCTAssertNil(BodyBatteryEngine.compute(BodyBatteryEngine.Inputs(dayStartTs: 0, endTs: 0, charge: 50)))
    }

    func testNoGravityGivesNoWakingRecharge() throws {
        let still = Cases.day(name: "a", charge: 50, rest: 50, stress: 0.2).1
        let blind = BodyBatteryEngine.Inputs(
            dayStartTs: still.dayStartTs, endTs: still.endTs, charge: 50, rest: 50,
            sleeps: still.sleeps, stressHours: still.stressHours, hr: still.hr,
            restingHR: still.restingHR, maxHR: still.maxHR)
        let a = try XCTUnwrap(BodyBatteryEngine.compute(still))
        let b = try XCTUnwrap(BodyBatteryEngine.compute(blind))
        XCTAssertGreaterThan(a.endLevel, b.endLevel + 20)
    }

    private func span(_ from: Int, _ to: Int) -> BodyBatteryEngine.SleepSpan {
        BodyBatteryEngine.SleepSpan(start: Cases.at(from), end: Cases.at(to))
    }

    /// A scored day with no streams: only sleep moves the level.
    private func sleepOnly(_ sleeps: [BodyBatteryEngine.SleepSpan],
                           previousEnd: Double? = nil) throws -> BodyBatteryEngine.Result {
        try XCTUnwrap(BodyBatteryEngine.compute(BodyBatteryEngine.Inputs(
            dayStartTs: Cases.dayStart, endTs: Cases.at(1440), charge: 70, previousEnd: previousEnd,
            sleeps: sleeps)))
    }

    /// The level at the end of the slot that ends at `minute`.
    private func level(_ r: BodyBatteryEngine.Result, _ minute: Int) -> Double { r.points[minute / 15 - 1].level }

    func testSplitNightAnchorsAtTheLastWakeAndCountsOnlySleep() throws {
        let r = try sleepOnly([span(0, 240), span(330, 420)])
        XCTAssertEqual(level(r, 420), 70, accuracy: 1e-9)
        XCTAssertLessThan(level(r, 240), 70)
        XCTAssertEqual(try XCTUnwrap(r.overnightRecharge), 8 * 5.5, accuracy: 1e-9)
    }

    func testALongerAfternoonNapDoesNotBecomeTheMorning() throws {
        let r = try sleepOnly([span(120, 360), span(780, 1080)])
        XCTAssertEqual(level(r, 360), 70, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(r.overnightRecharge), 32, accuracy: 1e-9)
        // With nothing ending before 15:00 the afternoon sleep is the night.
        let late = try sleepOnly([span(780, 1080)])
        XCTAssertEqual(level(late, 1080), 70, accuracy: 1e-9)
    }

    func testPreWakePathContinuesFromThePreviousEnd() throws {
        let r = try sleepOnly([span(-120, 420)], previousEnd: 40)
        // Backward integration alone would start at 70 - 56 = 14; the 26-point shift fades over 28 slots.
        XCTAssertEqual(level(r, 15), 40 + 2 - 26.0 / 28.0, accuracy: 1e-9)
        XCTAssertEqual(level(r, 420), 70, accuracy: 1e-9)
        XCTAssertEqual(r.charged - r.drained, 70 - 40, accuracy: 1e-9)
        // 30 points since midnight plus the two hours slept before it.
        XCTAssertEqual(try XCTUnwrap(r.overnightRecharge), 46, accuracy: 1e-9)
    }

    func testWithoutANightTheScoreIsPinnedAtSix() throws {
        let r = try run("noNight")
        XCTAssertEqual(level(r, 360), r.startLevel, accuracy: 1e-9)
        XCTAssertNil(r.overnightRecharge)
    }

    func testOverlappingSleepSpansCountOnce() throws {
        let merged = try sleepOnly([span(0, 420)])
        let overlapping = try sleepOnly([span(0, 300), span(240, 420), span(60, 120)])
        XCTAssertEqual(merged, overlapping)
    }

    func testHighHeartRateDuringSleepIsNotLoad() throws {
        func night(bpm: Int) throws -> BodyBatteryEngine.Result {
            try XCTUnwrap(BodyBatteryEngine.compute(BodyBatteryEngine.Inputs(
                dayStartTs: Cases.dayStart, endTs: Cases.at(420), charge: 70, sleeps: [span(0, 420)],
                hr: (0..<420).map { HRSample(ts: Cases.at($0), bpm: bpm) }, restingHR: 52, maxHR: 188)))
        }
        XCTAssertEqual(try night(bpm: 52), try night(bpm: 170))
    }

    /// One calm waking hour; returns the change over it.
    private func calmHour(bpm: Int, movingEvery: Int?) throws -> Double {
        let gravity = (0..<60).map { m -> GravitySample in
            let swing = movingEvery.map { m % $0 == 1 } ?? false
            return GravitySample(ts: Cases.at(m), x: swing ? 1.0 : 0.0, y: 0.0, z: swing ? 0.0 : 1.0)
        }
        let r = try XCTUnwrap(BodyBatteryEngine.compute(BodyBatteryEngine.Inputs(
            dayStartTs: Cases.dayStart, endTs: Cases.at(60), previousEnd: 50,
            stressHours: [DaytimeStress.HourPoint(hour: 0, startTs: Cases.at(0), level: 0.5, meanHR: 70,
                                                  rmssd: nil, maskedForActivity: false, asleep: false)],
            hr: (0..<60).map { HRSample(ts: Cases.at($0), bpm: bpm) }, gravity: gravity,
            restingHR: 52, maxHR: 188)))
        return r.endLevel - 50
    }

    func testCalmRechargeNeedsStillnessAndNoCardiacLoad() throws {
        XCTAssertEqual(try calmHour(bpm: 60, movingEvery: nil), 2, accuracy: 1e-9)
        // A third of the records moving is below the stillness fraction.
        XCTAssertLessThan(try calmHour(bpm: 60, movingEvery: 3), 0)
        // Any TRIMP drains instead.
        XCTAssertLessThan(try calmHour(bpm: 130, movingEvery: nil), -1.25)
    }

    func testHrvFactorIsClamped() {
        XCTAssertEqual(BodyBatteryEngine.qualityFactor(rest: nil, hrvRatio: 3.0), 1.25)
        XCTAssertEqual(BodyBatteryEngine.qualityFactor(rest: nil, hrvRatio: 0.1), 0.75)
        XCTAssertEqual(BodyBatteryEngine.qualityFactor(rest: nil, hrvRatio: 1.1), 1.1)
        XCTAssertEqual(BodyBatteryEngine.qualityFactor(rest: nil, hrvRatio: nil), 1.0)
    }

    func testComputeFromStreamsScoresTheStressHoursItself() throws {
        var input = try XCTUnwrap(Cases.all.first { $0.0 == "workout" }?.1)
        let fromStreams = BodyBatteryEngine.computeFromStreams(input, rr: [], tzOffsetSeconds: 0)
        input.stressHours = DaytimeStress.analyze(hr: input.hr, rr: [], gravity: input.gravity,
                                                  tzOffsetSeconds: 0).hours
        XCTAssertEqual(fromStreams, BodyBatteryEngine.compute(input))
    }

    func testWeeklyDigestFillKeepsTheWatchValue() {
        XCTAssertEqual(WeeklyDigestInputs.filledRecharge(watch: ["a": 40], computed: ["a": 10, "b": 20]),
                       ["a": 40, "b": 20])
    }

    /// Pinned against the Kotlin twin `BodyBatteryEngineTest`.
    func testOracle() {
        XCTAssertEqual(Cases.dump(), """
            restful chargeAndRest start=83.800000000 end=100.000000000 charged=70.000000000 drained=0.000000000 overnight=64.008000000 n=96
            restful levels 37.685714286,45.371428571,53.057142857,60.742857143,68.428571429,76.114285714,83.800000000,86.200000000,88.600000000,91.000000000,93.400000000,95.800000000,98.200000000,100.000000000,100.000000000,100.000000000,100.000000000,100.000000000,100.000000000,100.000000000,100.000000000,100.000000000,100.000000000,100.000000000
            stressful chargeAndRest start=56.500000000 end=6.840000000 charged=33.340000000 drained=56.500000000 overnight=33.340000000 n=96
            stressful levels 33.785714286,37.571428571,41.357142857,45.142857143,48.928571429,52.714285714,56.500000000,52.100000000,47.700000000,43.300000000,38.900000000,34.500000000,30.100000000,25.700000000,21.300000000,16.900000000,12.500000000,8.100000000,3.700000000,0.000000000,0.000000000,0.000000000,0.000000000,6.840000000
            workout chargeAndRest start=71.500000000 end=8.500000000 charged=68.000000000 drained=71.500000000 overnight=68.000000000 n=96
            workout levels 20.500000000,29.000000000,37.500000000,46.000000000,54.500000000,63.000000000,71.500000000,68.750000000,66.000000000,63.250000000,60.500000000,57.750000000,55.000000000,52.250000000,49.500000000,46.750000000,44.000000000,12.450000000,9.700000000,6.950000000,4.200000000,1.450000000,0.000000000,8.500000000
            chargeOnly charge start=64.000000000 end=28.000000000 charged=64.000000000 drained=44.000000000 overnight=64.000000000 n=96
            chargeOnly levels 16.000000000,24.000000000,32.000000000,40.000000000,48.000000000,56.000000000,64.000000000,61.250000000,58.500000000,55.750000000,53.000000000,50.250000000,47.500000000,44.750000000,42.000000000,39.250000000,36.500000000,33.750000000,31.000000000,28.250000000,25.500000000,22.750000000,20.000000000,28.000000000
            restOnly rest start=71.000000000 end=35.260000000 charged=66.080000000 drained=44.000000000 overnight=66.080000000 n=96
            restOnly levels 21.440000000,29.700000000,37.960000000,46.220000000,54.480000000,62.740000000,71.000000000,68.250000000,65.500000000,62.750000000,60.000000000,57.250000000,54.500000000,51.750000000,49.000000000,46.250000000,43.500000000,40.750000000,38.000000000,35.250000000,32.500000000,29.750000000,27.000000000,35.260000000
            carried carried start=22.000000000 end=42.000000000 charged=64.000000000 drained=44.000000000 overnight=nil n=96
            carried levels 30.000000000,38.000000000,46.000000000,54.000000000,62.000000000,70.000000000,78.000000000,75.250000000,72.500000000,69.750000000,67.000000000,64.250000000,61.500000000,58.750000000,56.000000000,53.250000000,50.500000000,47.750000000,45.000000000,42.250000000,39.500000000,36.750000000,34.000000000,42.000000000
            coldStart neutral start=50.000000000 end=64.000000000 charged=58.000000000 drained=44.000000000 overnight=nil n=96
            coldStart levels 58.000000000,66.000000000,74.000000000,82.000000000,90.000000000,98.000000000,100.000000000,97.250000000,94.500000000,91.750000000,89.000000000,86.250000000,83.500000000,80.750000000,78.000000000,75.250000000,72.500000000,69.750000000,67.000000000,64.250000000,61.500000000,58.750000000,56.000000000,64.000000000
            partial chargeAndRest start=71.500000000 end=64.541666667 charged=71.500000000 drained=6.958333333 overnight=71.500000000 n=41
            partial levels 7.750000000,18.375000000,29.000000000,39.625000000,50.250000000,60.875000000,71.500000000,69.200000000,66.900000000,64.600000000
            splitNight chargeAndRest start=71.500000000 end=24.750000000 charged=38.008928571 drained=53.258928571 overnight=44.250000000 n=96
            splitNight levels 46.910714286,53.821428571,60.732142857,56.392857143,57.678571429,64.589285714,71.500000000,68.750000000,66.000000000,63.250000000,60.500000000,57.750000000,55.000000000,52.250000000,49.500000000,46.750000000,44.000000000,41.250000000,38.500000000,35.750000000,33.000000000,30.250000000,27.500000000,24.750000000
            longNap chargeAndRest start=58.500000000 end=59.250000000 charged=65.700000000 drained=41.250000000 overnight=29.200000000 n=96
            longNap levels 32.050000000,29.300000000,36.600000000,43.900000000,51.200000000,58.500000000,55.750000000,53.000000000,50.250000000,47.500000000,44.750000000,42.000000000,39.250000000,46.550000000,53.850000000,61.150000000,68.450000000,75.750000000,73.000000000,70.250000000,67.500000000,64.750000000,62.000000000,59.250000000
            noNight chargeAndRest start=58.500000000 end=9.000000000 charged=18.500000000 drained=49.500000000 overnight=nil n=96
            noNight levels 43.083333333,46.166666667,49.250000000,52.333333333,55.416666667,58.500000000,55.750000000,53.000000000,50.250000000,47.500000000,44.750000000,42.000000000,39.250000000,36.500000000,33.750000000,31.000000000,28.250000000,25.500000000,22.750000000,20.000000000,17.250000000,14.500000000,11.750000000,9.000000000
            overlap chargeAndRest start=71.500000000 end=24.750000000 charged=59.500000000 drained=46.750000000 overnight=59.500000000 n=96
            overlap levels 20.500000000,29.000000000,37.500000000,46.000000000,54.500000000,63.000000000,71.500000000,68.750000000,66.000000000,63.250000000,60.500000000,57.750000000,55.000000000,52.250000000,49.500000000,46.750000000,44.000000000,41.250000000,38.500000000,35.750000000,33.000000000,30.250000000,27.500000000,24.750000000
            scoreOnly charge start=66.000000000 end=66.000000000 charged=0.000000000 drained=0.000000000 overnight=nil n=96
            scoreOnly levels 66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000,66.000000000
            empty nil
            """)
    }
}
