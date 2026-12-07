import XCTest
@testable import StrandAnalytics
import WhoopProtocol

/// `RespRateEstimator`: recovery of VARYING injected rates (the AGENTS.md derived-signal bar), sparse
/// 5.0/MG-shaped bursts, no-signal refusal (noise, slow pressure waves, ectopics, over-counted beats),
/// the quiet-window fallback and source precedence.
/// Kotlin twin: `RespRateEstimatorTest`, which shares the generator and pins the same numbers.
final class RespRateEstimatorTests: XCTestCase {

    /// Deterministic generator, identical in the Kotlin twin.
    struct Lcg {
        var s: UInt64
        mutating func next() -> Double {
            s = s &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(s >> 11) / 9_007_199_254_740_992.0
        }
    }

    /// Beats from `start` for `seconds`: mean HR `hr`, RSA of `ampMs` at `bpm` breaths/min plus uniform
    /// jitter. `ts` is the whole second the beat ends in, so beats share timestamps as 5.0/MG records do.
    /// Optional artifacts: a non-breathing AR(2) resonance at `waveHz` (0.03 Hz wide, `waveSdMs`
    /// strong), premature/compensatory beat pairs 20 % deep, and duplicated rows.
    static func beats(start: Int, seconds: Double, hr: Double, bpm: Double, ampMs: Double,
                      jitterMs: Double = 10, seed: UInt64 = 7, waveHz: Double = 0, waveSdMs: Double = 0,
                      ectopicShare: Double = 0, duplicateShare: Double = 0) -> [RRInterval] {
        var rng = Lcg(s: seed)
        var extra = Lcg(s: seed &+ 99_991)
        let r = exp(-Double.pi * 0.03 / 4.0)
        let a1 = 2.0 * r * cos(2.0 * Double.pi * waveHz / 4.0)
        let a2 = -r * r
        let gain = waveSdMs / ((1.0 - a2) / 12.0 / ((1.0 + a2) * ((1.0 - a2) * (1.0 - a2) - a1 * a1))).squareRoot()
        var x1 = 0.0, x2 = 0.0
        var step = -400
        var compensate = false
        var out: [RRInterval] = []
        var t = 0.0
        while t < seconds {
            var rr = 60_000.0 / hr + ampMs * sin(2.0 * Double.pi * bpm / 60.0 * t)
                + jitterMs * (2.0 * rng.next() - 1.0)
            if waveSdMs > 0 {
                while step <= Int(t * 4.0) {
                    let x = a1 * x1 + a2 * x2 + extra.next() - 0.5
                    x2 = x1; x1 = x; step += 1
                }
                rr += gain * x1
            }
            if compensate {
                rr *= 1.2; compensate = false
            } else if ectopicShare > 0 && extra.next() < ectopicShare {
                rr *= 0.8; compensate = true
            }
            let ms = Int(rr.rounded())
            t += Double(ms) / 1000.0
            out.append(RRInterval(ts: start + Int(t), rrMs: ms))
            if duplicateShare > 0 && extra.next() < duplicateShare {
                out.append(RRInterval(ts: start + Int(t), rrMs: ms))
            }
        }
        return out
    }

    /// `count` bursts of `burstS` seconds, one every `everyS` seconds.
    static func bursts(start: Int, count: Int, burstS: Double, everyS: Int, hr: Double, bpm: Double,
                       ampMs: Double) -> [RRInterval] {
        (0..<count).flatMap { i in
            beats(start: start + i * everyS, seconds: burstS, hr: hr, bpm: bpm, ampMs: ampMs,
                  seed: UInt64(100 + i))
        }
    }

    private let t0 = 1_700_006_400   // a UTC midnight

    private func rate(_ rr: [RRInterval], seconds: Int) -> Double? {
        RespRateEstimator.estimate(rr: rr, ranges: [(start: t0, end: t0 + seconds)], source: .sleep).rateBpm
    }

    func testRecoversVaryingRatesAcrossHrAndAmplitude() throws {
        let cases: [(bpm: Double, hr: Double, amp: Double)] = [
            (8.5, 52, 60), (11, 48, 45), (13.5, 65, 30), (16, 58, 25), (19, 72, 40),
            (21.5, 80, 20), (24, 66, 35),
        ]
        for c in cases {
            let rr = Self.beats(start: t0, seconds: 1800, hr: c.hr, bpm: c.bpm, ampMs: c.amp)
            let est = try XCTUnwrap(rate(rr, seconds: 1800), "no estimate for \(c)")
            XCTAssertEqual(est, c.bpm, accuracy: 0.5, "\(c)")
        }
    }

    /// The shape of a real 5.0/MG day: ~7k R-R in short historical bursts, shared whole-second stamps.
    func testRecoversVaryingRatesFromSparseBursts() throws {
        for bpm in [9.0, 12.0, 15.0, 18.0, 22.0] {
            let rr = Self.bursts(start: t0, count: 100, burstS: 65, everyS: 288, hr: 62, bpm: bpm, ampMs: 35)
            XCTAssertGreaterThan(rr.count, 6_000)
            XCTAssertLessThan(rr.count, 8_000)
            XCTAssertLessThan(Set(rr.map { $0.ts }).count, rr.count, "fixture must share timestamps")
            let est = try XCTUnwrap(rate(rr, seconds: 86_400), "no estimate at \(bpm)")
            XCTAssertEqual(est, bpm, accuracy: 0.6)
        }
    }

    func testGapsSplicesAndEctopicsDoNotBreakTheEstimate() throws {
        var rr = Self.beats(start: t0, seconds: 200, hr: 60, bpm: 14, ampMs: 40)
        rr += Self.beats(start: t0 + 245, seconds: 200, hr: 60, bpm: 14, ampMs: 40, seed: 8)
        rr += Self.beats(start: t0 + 700, seconds: 200, hr: 60, bpm: 14, ampMs: 40, seed: 9)
        for i in stride(from: 20, to: rr.count, by: 37) {
            rr[i] = RRInterval(ts: rr[i].ts, rrMs: 1700)
        }
        let est = try XCTUnwrap(rate(rr, seconds: 900))
        XCTAssertEqual(est, 14, accuracy: 0.6)
    }

    func testNoRespiratoryModulationReturnsNil() {
        for seed in UInt64(1)...8 {
            for jitter in [5.0, 40.0, 120.0] {
                let rr = Self.beats(start: t0, seconds: 7200, hr: 58, bpm: 0, ampMs: 0,
                                    jitterMs: jitter, seed: seed)
                XCTAssertNil(rate(rr, seconds: 7200), "seed \(seed) jitter \(jitter)")
                let sparse = (0..<40).flatMap { i in
                    Self.beats(start: t0 + i * 600, seconds: 70, hr: 58, bpm: 0, ampMs: 0,
                               jitterMs: jitter, seed: seed * 1000 + UInt64(i))
                }
                XCTAssertNil(rate(sparse, seconds: 86_400), "sparse seed \(seed) jitter \(jitter)")
            }
        }
    }

    /// Slow baseline wander (a random walk, the 1/f part of HRV) must not read as breathing either.
    func testRandomWalkReturnsNil() {
        for seed in UInt64(1)...8 {
            var rng = Lcg(s: seed)
            var level = 1000.0
            var t = 0.0
            var rr: [RRInterval] = []
            while t < 7200 {
                level = min(max(level + 40 * (rng.next() - 0.5), 800), 1300)
                t += level.rounded() / 1000
                rr.append(RRInterval(ts: t0 + Int(t), rrMs: Int(level.rounded())))
            }
            XCTAssertNil(rate(rr, seconds: 7200), "seed \(seed)")
        }
    }

    /// A blood-pressure (Mayer) resonance under the band leaks windows just above 8 bpm.
    func testSlowPressureWaveReturnsNil() {
        for seed in [UInt64(2), 5, 7] {
            for hz in [0.12, 0.13] {
                let rr = Self.beats(start: t0, seconds: 7200, hr: 60, bpm: 0, ampMs: 0, seed: seed,
                                    waveHz: hz, waveSdMs: 30)
                XCTAssertNil(rate(rr, seconds: 7200), "seed \(seed) \(hz) Hz")
                let sparse = (0..<40).flatMap { i in
                    Self.beats(start: t0 + i * 600, seconds: 65, hr: 60, bpm: 0, ampMs: 0,
                               seed: seed * 1000 + UInt64(i), waveHz: hz, waveSdMs: 30)
                }
                XCTAssertNil(rate(sparse, seconds: 86_400), "sparse seed \(seed) \(hz) Hz")
            }
            let weak = Self.beats(start: t0, seconds: 7200, hr: 60, bpm: 15, ampMs: 10, seed: seed,
                                  waveHz: 0.12, waveSdMs: 30)
            XCTAssertNil(rate(weak, seconds: 7200), "weak breathing, seed \(seed)")
        }
    }

    /// The slow-wave guard must not cost real slow breathing.
    func testSlowBreathingBesideASlowWaveIsRecovered() throws {
        for bpm in [8.5, 9.5] {
            let rr = Self.beats(start: t0, seconds: 1800, hr: 55, bpm: bpm, ampMs: 40, waveHz: 0.1, waveSdMs: 20)
            XCTAssertEqual(try XCTUnwrap(rate(rr, seconds: 1800)), bpm, accuracy: 0.5)
        }
    }

    func testEctopicPairsAloneReturnNilAndDoNotHideBreathing() throws {
        for seed in [UInt64(1), 2, 8] {
            let rr = Self.beats(start: t0, seconds: 7200, hr: 60, bpm: 0, ampMs: 0, seed: seed, ectopicShare: 0.1)
            XCTAssertNil(rate(rr, seconds: 7200), "seed \(seed)")
        }
        let breathing = Self.beats(start: t0, seconds: 1800, hr: 60, bpm: 15, ampMs: 35, ectopicShare: 0.05)
        XCTAssertEqual(try XCTUnwrap(rate(breathing, seconds: 1800)), 15, accuracy: 0.5)
    }

    /// ±150 ms at ~2 beats per breath swings as far as an ectopic pair does and must survive.
    func testLargeRsaIsNotRejectedAsEctopic() {
        let rr = Self.beats(start: t0, seconds: 1800, hr: 50, bpm: 24, ampMs: 150)
        let est = RespRateEstimator.estimate(rr: rr, ranges: [(start: t0, end: t0 + 1799)], source: .sleep)
        XCTAssertEqual(est.rateBpm ?? 0, 24, accuracy: 0.5)
        XCTAssertEqual(est.windowsAccepted, 6)
    }

    func testOverCountedBeatsAreDroppedAndCleanOnesKept() throws {
        for hr in [45.0, 60, 120] {
            for share in [0.0, 0.1, 0.2, 0.45] {
                let full = Self.beats(start: t0, seconds: 1800, hr: hr, bpm: 15, ampMs: 30, duplicateShare: share)
                let sparse = (0..<20).flatMap { i in
                    Self.beats(start: t0 + i * 600, seconds: 65, hr: hr, bpm: 15, ampMs: 30,
                               seed: UInt64(100 + i), duplicateShare: share)
                }
                if share == 0 {
                    XCTAssertEqual(try XCTUnwrap(rate(full, seconds: 1800)), 15, accuracy: 0.5, "hr \(hr)")
                    XCTAssertEqual(try XCTUnwrap(rate(sparse, seconds: 86_400)), 15, accuracy: 0.5, "hr \(hr)")
                } else {
                    XCTAssertNil(rate(full, seconds: 1800), "hr \(hr) share \(share)")
                    XCTAssertNil(rate(sparse, seconds: 86_400), "sparse hr \(hr) share \(share)")
                }
            }
        }
    }

    func testOneOverCountedFragmentDoesNotVoidCleanData() {
        let clean = Self.beats(start: t0, seconds: 1800, hr: 60, bpm: 15, ampMs: 30)
        let bad = Self.beats(start: t0 + 2400, seconds: 65, hr: 60, bpm: 15, ampMs: 30, duplicateShare: 0.45)
        XCTAssertEqual(rate(clean + bad, seconds: 3000) ?? 0, 15, accuracy: 0.5)
    }

    /// One good window is a value on its own, but not when it is 1 of 12 analysed.
    func testIsolatedWindowAmongManyRejectedGivesNoValue() {
        let good = Self.beats(start: t0, seconds: 290, hr: 60, bpm: 15, ampMs: 40)
        XCTAssertNotNil(rate(good, seconds: 299))
        let noisy = good + (1..<12).flatMap { i in
            Self.beats(start: t0 + i * 300, seconds: 290, hr: 60, bpm: 0, ampMs: 0, jitterMs: 40, seed: UInt64(i))
        }
        let est = RespRateEstimator.estimate(rr: noisy, ranges: [(start: t0, end: t0 + 3599)], source: .sleep)
        XCTAssertNil(est.rateBpm)
        XCTAssertEqual(est.windowsAccepted, 0)
        XCTAssertEqual(est.windowsRejected, 12)
    }

    func testBurstsTooShortReturnNil() {
        let rr = Self.bursts(start: t0, count: 50, burstS: 15, everyS: 300, hr: 60, bpm: 15, ampMs: 40)
        XCTAssertNil(rate(rr, seconds: 86_400))
    }

    func testWindowCountsAndQualityAreReported() {
        let rr = Self.beats(start: t0, seconds: 900, hr: 60, bpm: 15, ampMs: 40)
        let est = RespRateEstimator.estimate(rr: rr, ranges: [(start: t0, end: t0 + 899)], source: .sleep)
        XCTAssertEqual(est.windowsAccepted, 3)
        XCTAssertEqual(est.windowsRejected, 0)
        XCTAssertEqual(est.bankedRanges, 0)
        XCTAssertGreaterThan(est.quality ?? 0, 0.8)
    }

    func testWeightedMedianFollowsQuality() {
        XCTAssertEqual(RespRateEstimator.weightedMedian([(10, 0.1), (14, 0.9), (20, 0.1)]), 14)
        XCTAssertEqual(RespRateEstimator.weightedMedian([(10, 0.5), (20, 0.5)]), 15)
        XCTAssertNil(RespRateEstimator.weightedMedian([]))
    }

    // MARK: - Quiet windows and precedence

    private func stillGravity(from: Int, to: Int) -> [GravitySample] {
        (from..<to).map { GravitySample(ts: $0, x: 0, y: 0, z: 1) }
    }

    func testQuietRangesNeedStillnessLowHrNoWorkoutAndWorn() {
        let hr = (0..<1800).map { HRSample(ts: t0 + $0, bpm: $0 >= 300 && $0 < 600 ? 95 : 55) }
        var grav = stillGravity(from: t0, to: t0 + 600)
        grav += (600..<900).map { GravitySample(ts: t0 + $0, x: $0 % 2 == 0 ? 0.5 : 0, y: 0, z: 1) }
        grav += stillGravity(from: t0 + 900, to: t0 + 1800)
        let out = RespRateEstimator.quietRanges(dayStart: t0, hr: hr, gravity: grav,
                                                workouts: [(start: t0 + 950, end: t0 + 1000)],
                                                wristOff: [(start: t0 + 1300, end: t0 + 1400)])
        // 0 quiet; 1 high HR; 2 moving; 3 workout; 4 off-wrist; 5 quiet.
        XCTAssertEqual(out.map { $0.start }, [t0, t0 + 1500])
        XCTAssertTrue(RespRateEstimator.quietRanges(dayStart: t0, hr: hr, gravity: [], workouts: [],
                                                    wristOff: []).isEmpty)
    }

    func testQuietTileNeedsGravityAcrossIt() {
        let hr = (0..<600).map { HRSample(ts: t0 + $0, bpm: 55) }
        // Tile 0 has gravity in its first minute only; tile 1 in four of its five minutes.
        let grav = stillGravity(from: t0, to: t0 + 60) + stillGravity(from: t0 + 360, to: t0 + 600)
        let out = RespRateEstimator.quietRanges(dayStart: t0, hr: hr, gravity: grav, workouts: [], wristOff: [])
        XCTAssertEqual(out.map { $0.start }, [t0 + 300])
    }

    private let profile = UserProfile(weightKg: 75, heightCm: 178, age: 30, sex: "male")

    /// An afternoon with no detectable night still yields a value from the quiet stretch.
    func testNoSleepDayFallsBackToQuietWindows() throws {
        let start = t0 + 14 * 3600
        let rr = Self.beats(start: start, seconds: 900, hr: 60, bpm: 13, ampMs: 40)
        let hr = (0..<900).map { HRSample(ts: start + $0, bpm: 60) }
        let res = AnalyticsEngine.analyzeDay(day: AnalyticsEngine.dayString(start, offsetSec: 0),
                                             rr: rr, dayHr: hr,
                                             dayGravity: stillGravity(from: start, to: start + 900),
                                             profile: profile)
        XCTAssertTrue(res.sleepSessions.isEmpty)
        XCTAssertEqual(res.respEstimate?.source, .quiet)
        XCTAssertEqual(try XCTUnwrap(res.daily.respRateBpm), 13, accuracy: 0.5)
    }

    func testPrecedenceVendorThenSleepThenQuiet() throws {
        let day = AnalyticsEngine.dayString(t0 + 7 * 3600, offsetSec: 0)
        let night = (start: t0 + 3600, end: t0 + 5 * 3600)
        let session = SleepSession(start: night.start, end: night.end, efficiency: 0.9,
                                   stages: [StageSegment(start: night.start, end: night.end, stage: "light")], restingHR: nil, avgHRV: nil)
        // Night breathes at 12; a quiet afternoon stretch breathes at 20.
        let afternoon = t0 + 14 * 3600
        let rr = Self.beats(start: night.start, seconds: 4 * 3600, hr: 55, bpm: 12, ampMs: 40)
            + Self.beats(start: afternoon, seconds: 900, hr: 55, bpm: 20, ampMs: 40)
        let hr = (0..<900).map { HRSample(ts: afternoon + $0, bpm: 55) }
        let grav = stillGravity(from: afternoon, to: afternoon + 900)
        func run(vendor: [RespSample]) -> AnalyticsEngine.DayResult {
            AnalyticsEngine.analyzeDay(day: day, rr: rr, vendorResp: vendor, dayHr: hr, dayGravity: grav,
                                       profile: profile, providedSleep: [session])
        }
        let sleep = run(vendor: [])
        XCTAssertEqual(sleep.respEstimate?.source, .sleep)
        XCTAssertEqual(try XCTUnwrap(sleep.daily.respRateBpm), 12, accuracy: 0.5)

        let vendorRows = stride(from: night.start, through: night.end, by: 300)
            .map { RespSample(ts: $0, raw: 17_000) }
        let vendor = run(vendor: vendorRows)
        XCTAssertEqual(vendor.respEstimate?.source, .vendor)
        XCTAssertEqual(vendor.daily.respRateBpm, 17)
    }

    /// A day WITH a session whose R-R yields nothing stays nil: quiet windows never stand in for it.
    func testSleepDayNeverFallsBackToQuiet() {
        let night = (start: t0 + 3600, end: t0 + 5 * 3600)
        let session = SleepSession(start: night.start, end: night.end, efficiency: 0.9,
                                   stages: [StageSegment(start: night.start, end: night.end, stage: "light")], restingHR: nil, avgHRV: nil)
        let afternoon = t0 + 14 * 3600
        let res = AnalyticsEngine.analyzeDay(
            day: AnalyticsEngine.dayString(night.end, offsetSec: 0),
            rr: Self.beats(start: afternoon, seconds: 900, hr: 55, bpm: 20, ampMs: 40),
            dayHr: (0..<900).map { HRSample(ts: afternoon + $0, bpm: 55) },
            dayGravity: stillGravity(from: afternoon, to: afternoon + 900),
            profile: profile, providedSleep: [session])
        XCTAssertNil(res.daily.respRateBpm)
        XCTAssertEqual(res.respEstimate?.source, .sleep)
    }

    /// Swift↔Kotlin oracle: the twin pins these exact values over the same generated input.
    func testOracle() {
        let cases: [(Double, Double, Double)] = [(9, 50, 50), (12.5, 61, 30), (15, 70, 25), (22, 66, 35)]
        var lines: [String] = []
        for c in cases {
            let full = Self.beats(start: t0, seconds: 1500, hr: c.1, bpm: c.0, ampMs: c.2, jitterMs: 30)
            let sparse = Self.bursts(start: t0, count: 20, burstS: 70, everyS: 410, hr: c.1, bpm: c.0,
                                     ampMs: c.2)
            for rr in [full, sparse] {
                let e = RespRateEstimator.estimate(rr: rr, ranges: [(start: t0, end: t0 + 9000)],
                                                   source: .sleep)
                lines.append(String(format: "%.2f %d %d %.4f", e.rateBpm ?? -1, e.windowsAccepted,
                                    e.windowsRejected, e.quality ?? -1))
            }
        }
        // The artifact paths: ectopic threshold, slow-wave guard (value and veto), over-count drop.
        let artifacts = [
            Self.beats(start: t0, seconds: 1500, hr: 60, bpm: 15, ampMs: 35, jitterMs: 30, ectopicShare: 0.1),
            Self.beats(start: t0, seconds: 7200, hr: 60, bpm: 16, ampMs: 22, jitterMs: 30,
                       waveHz: 0.12, waveSdMs: 30),
            Self.beats(start: t0, seconds: 7200, hr: 60, bpm: 16, ampMs: 26, jitterMs: 30,
                       waveHz: 0.12, waveSdMs: 30),
            (0..<20).flatMap { i in
                Self.beats(start: t0 + i * 410, seconds: 70, hr: 60, bpm: 15, ampMs: 30,
                           seed: UInt64(100 + i), duplicateShare: 0.05)
            },
        ]
        for rr in artifacts {
            let e = RespRateEstimator.estimate(rr: rr, ranges: [(start: t0, end: t0 + 9000)], source: .sleep)
            lines.append(String(format: "%.2f %d %d %.4f", e.rateBpm ?? -1, e.windowsAccepted,
                                e.windowsRejected, e.quality ?? -1))
        }
        XCTAssertEqual(lines, [
            "9.01 5 1 0.8024", "9.00 20 5 0.9277",
            "12.50 5 1 0.6805", "12.49 20 5 0.9010",
            "15.01 5 1 0.6513", "15.00 20 5 0.8862",
            "21.98 5 1 0.7477", "22.00 20 5 0.9188",
            "14.97 4 2 0.4259", "-1.00 0 25 -1.0000", "16.01 11 14 0.3258", "14.29 16 9 0.7302",
        ])
    }
}
