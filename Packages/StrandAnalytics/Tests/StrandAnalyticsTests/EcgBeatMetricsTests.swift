import XCTest
import GRDB
import WhoopProtocol
@testable import WhoopStore
@testable import StrandAnalytics

final class EcgBeatMetricsTests: XCTestCase {
    private let device = "my-whoop"
    private let base = 1_760_000_000

    private func morphology(bpm: Double, p: Double, noise: Int = 10) -> EcgMorphology? {
        let beats = EcgBeatSignals.beatTimes(bpm: bpm, seconds: 40, seed: 3)
        let signal = EcgBeatSignals.ecg(beats: beats, rate: 500, seconds: 40, pAmplitude: p, noise: noise, seed: 4)
        return EcgMorphologyAnalyzer.analyze(stretches: [EcgStretch(samples: signal.samples, peaks: signal.peaks)],
                                             rateHz: 500)
    }

    func testRecoversTheIntervalsOfASyntheticBeat() throws {
        for bpm in [55.0, 70, 95] {
            let m = try XCTUnwrap(morphology(bpm: bpm, p: 150))
            XCTAssertEqual(m.prMs ?? 0, (EcgBeatSignals.qrsOnset - EcgBeatSignals.pOnset) * 1000, accuracy: 30)
            XCTAssertEqual(m.qrsMs ?? 0, (EcgBeatSignals.qrsOffset - EcgBeatSignals.qrsOnset) * 1000, accuracy: 20)
            XCTAssertEqual(m.qtMs ?? 0, (EcgBeatSignals.tOffset - EcgBeatSignals.qrsOnset) * 1000, accuracy: 35)
            XCTAssertGreaterThan(m.pWaveScore, 0.9)
        }
    }

    func testAMissingPWaveScoresLowAndReportsNoPr() throws {
        let m = try XCTUnwrap(morphology(bpm: 70, p: 0))
        XCTAssertLessThan(m.pWaveScore, EcgMorphologyAnalyzer.minPWaveScoreForPr)
        XCTAssertNil(m.prMs)
        XCTAssertNil(m.fiducials.pOnset)
    }

    func testQtcUsesTheMedianInterval() throws {
        let m = try XCTUnwrap(morphology(bpm: 60, p: 150))
        let qt = try XCTUnwrap(m.qtMs)
        let rr = pow(qt / (m.qtcBazettMs ?? 1), 2)
        XCTAssertEqual(rr, 1.0, accuracy: 0.05)
        XCTAssertEqual(m.qtcFridericiaMs ?? 0, qt / cbrt(rr), accuracy: 1e-6)
    }

    func testRefusesWithoutRateOrBeats() {
        XCTAssertNil(EcgMorphologyAnalyzer.analyze(stretches: [], rateHz: 500))
        let beats = EcgBeatSignals.beatTimes(bpm: 60, seconds: 5, seed: 1)
        let signal = EcgBeatSignals.ecg(beats: beats, rate: 500, seconds: 5, pAmplitude: 150, noise: 0, seed: 1)
        let stretch = EcgStretch(samples: signal.samples, peaks: signal.peaks)
        XCTAssertNil(EcgMorphologyAnalyzer.analyze(stretches: [stretch], rateHz: 500))
        XCTAssertNil(EcgMorphologyAnalyzer.analyze(stretches: [stretch], rateHz: 0))
    }

    private func pulse(delay: Double, bpm: Double, phase: Double) -> EcgPulseArrivalResult {
        let beats = EcgBeatSignals.beatTimes(bpm: bpm, seconds: 90, seed: 9)
        let rr = zip(beats.dropFirst(), beats).map { ($0 - $1) * 1000 }
        return EcgPulseArrival.analyze(rTimes: beats, rrMs: rr, windows: EcgBeatSignals.optical(
            beats: beats, delay: delay, seconds: 90, phase: phase, noise: 20, seed: 2))
    }

    func testRecoversSeveralInjectedDelays() {
        for delay in [0.15, 0.20, 0.27, 0.33, 0.40] {
            for (bpm, phase) in [(55.0, 0.11), (75.0, 0.52), (95.0, 0.93)] {
                let result = pulse(delay: delay, bpm: bpm, phase: phase)
                XCTAssertEqual(result.status, .measured, "\(delay) @ \(bpm)")
                XCTAssertEqual(result.meanMs ?? 0, delay * 1000, accuracy: 8, "\(delay) @ \(bpm)")
                XCTAssertEqual(result.opticalRateHz ?? 0, 25, accuracy: 0.001)
            }
        }
    }

    func testRefusals() {
        XCTAssertEqual(EcgPulseArrival.analyze(rTimes: [1], rrMs: [900], windows: []).status, .noOptical)
        XCTAssertNotEqual(pulse(delay: 0.62, bpm: 60, phase: 0.2).status, .measured)
        let beats = EcgBeatSignals.beatTimes(bpm: 60, seconds: 60, seed: 9)
        let windows = EcgBeatSignals.optical(beats: beats, delay: 0.25, seconds: 60, phase: 0, noise: 5, seed: 2)
        // An ECG at a heart rate the optical signal does not show.
        let wrong = EcgPulseArrival.analyze(rTimes: beats, rrMs: [Double](repeating: 600, count: 40),
                                            windows: windows)
        XCTAssertEqual(wrong.status, .rateDisagrees)
        // Windows whose clock wanders cannot be calibrated.
        let jittered = windows.enumerated().map { i, w in
            EcgOpticalWindow(time: w.time + (i % 2 == 0 ? 0.1 : -0.1), values: w.values, burst: w.burst)
        }
        let rr = zip(beats.dropFirst(), beats).map { ($0 - $1) * 1000 }
        XCTAssertEqual(EcgPulseArrival.analyze(rTimes: beats, rrMs: rr, windows: jittered).status, .irregularTiming)
    }

    // MARK: Through the capture pass

    private func inner(index: Int, samples: [Int32], ticks: Int = 0) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: Whoop5Ecg.r16InnerLength)
        b[0] = 47
        b[1] = 16
        func put(_ value: UInt32, at: Int, bytes: Int) {
            for i in 0..<bytes { b[at + i] = UInt8((value >> (8 * UInt32(i))) & 0xFF) }
        }
        put(UInt32(1000 + index), at: 3, bytes: 4)
        put(UInt32(base + index), at: 7, bytes: 4)
        put(UInt32(ticks), at: 11, bytes: 2)
        b[13] = 3
        b[14] = 0x08
        b[19] = 66
        put(UInt32(samples.count), at: 24, bytes: 2)
        for (i, s) in samples.enumerated() {
            let raw = Int(s) & 0x3FFFF
            let o = 26 + i * 3
            b[o] = UInt8(raw >> 16)
            b[o + 1] = UInt8((raw >> 8) & 0xFF)
            b[o + 2] = UInt8(raw & 0xFF)
        }
        return b
    }

    /// `ticks` shifts a record's clock; the records in `artefacts` swing across the converter's span.
    private func bankEcg(_ store: WhoopStore, beats: [Double], seconds: Int, ticks: [Int: Int] = [:],
                         artefacts: Set<Int> = []) async throws {
        let signal = EcgBeatSignals.ecg(beats: beats, rate: 500, seconds: Double(seconds), pAmplitude: 150,
                                        noise: 10, seed: 4).samples.map { Int32($0 * 10) }
        let rails = (0..<500).map { Int32($0 % 2 == 0 ? 100_000 : -100_000) }
        let rows = (0..<seconds).map { i in
            let part = artefacts.contains(i) ? rails : Array(signal[(i * 500)..<((i + 1) * 500)])
            return EcgWaveformSample(ts: base + i, sequence: 1000 + i,
                                     record: inner(index: i, samples: part, ticks: ticks[i] ?? 0))
        }
        _ = try await store.insert(Streams(ecgWaveform: rows), deviceId: device)
    }

    private func bankOptical(_ store: WhoopStore, beats: [Double], delay: Double, seconds: Int,
                             timed: Bool) async throws {
        let phase = 0.4375
        let windows = EcgBeatSignals.optical(beats: beats, delay: delay, seconds: seconds, phase: phase,
                                             noise: 5, seed: 6)
        let rows = windows.enumerated().map { i, w -> PpgWaveformSample in
            let codes = w.values.map { Int($0) }
            return PpgWaveformSample(ts: base + i, samples: zip(codes.dropFirst(), codes).map { $0 - $1 },
                                     burstIndex: 1, baseCode: codes[0],
                                     subseconds: timed ? Int(phase * 32_768) : nil)
        }
        _ = try await store.insert(Streams(ppgWaveform: rows), deviceId: device)
    }

    func testThePassStoresMorphologyThenPulseArrivalWhenOpticalArrives() async throws {
        let store = try await WhoopStore.inMemory()
        let beats = EcgBeatSignals.beatTimes(bpm: 66, seconds: 60, seed: 3)
        try await bankEcg(store, beats: beats, seconds: 60)
        try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        var row = try await store.ecgCaptures(deviceId: device)[0]
        XCTAssertNotNil(row.qrsMs)
        XCTAssertNotNil(row.qtcMs)
        XCTAssertGreaterThan(row.pWaveScore ?? 0, 0.9)
        XCTAssertNil(row.pttMeanMs)

        // The optical windows arrive after the first pass; the retry picks them up.
        try await bankOptical(store, beats: beats, delay: 0.24, seconds: 60, timed: true)
        try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 200)
        row = try await store.ecgCaptures(deviceId: device)[0]
        XCTAssertEqual(row.pttMeanMs ?? 0, 240, accuracy: 8)
        XCTAssertNotNil(row.pttSdMs)
        XCTAssertNotNil(row.qrsMs)
    }

    func testWindowsStoredWithoutTheirSubsecondAreRefused() async throws {
        let store = try await WhoopStore.inMemory()
        let beats = EcgBeatSignals.beatTimes(bpm: 66, seconds: 40, seed: 3)
        try await bankEcg(store, beats: beats, seconds: 40)
        try await bankOptical(store, beats: beats, delay: 0.24, seconds: 40, timed: false)
        try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        let row = try await store.ecgCaptures(deviceId: device)[0]
        XCTAssertNil(row.pttMeanMs)
        let analysis = try await EcgCaptureAnalyzer.load(store: store, capture: row)
        let result = try await EcgBeatMetrics.pulseArrival(store: store, capture: row, analysis: try XCTUnwrap(analysis))
        XCTAssertEqual(result.status, .noSubsecond)
    }

    private func status(_ store: WhoopStore) async throws -> EcgPulseArrivalStatus {
        let row = try await store.ecgCaptures(deviceId: device)[0]
        let loaded = try await EcgCaptureAnalyzer.load(store: store, capture: row)
        return try await EcgBeatMetrics.pulseArrival(store: store, capture: row,
                                                     analysis: try XCTUnwrap(loaded)).status
    }

    func testThePassWritesPulseAndMorphologyWithTheRow() async throws {
        let store = try await WhoopStore.inMemory()
        let beats = EcgBeatSignals.beatTimes(bpm: 66, seconds: 60, seed: 3)
        try await bankEcg(store, beats: beats, seconds: 60)
        try await bankOptical(store, beats: beats, delay: 0.24, seconds: 60, timed: true)
        // A second write of these columns would be lost if the app died before it.
        try await store.syncWrite { db in
            try db.execute(sql: """
                CREATE TRIGGER noSecondWrite BEFORE UPDATE OF pWaveScore ON ecgCapture
                BEGIN SELECT RAISE(ABORT, 'second write'); END
                """)
        }
        try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        let row = try await store.ecgCaptures(deviceId: device)[0]
        XCTAssertEqual(row.pttMeanMs ?? 0, 240.886482826, accuracy: 1e-5)
        XCTAssertEqual(row.pttSdMs ?? 0, 1.063953641, accuracy: 1e-5)
        XCTAssertEqual(row.prMs ?? 0, 172, accuracy: 1e-5)
        XCTAssertEqual(row.qrsMs ?? 0, 90, accuracy: 1e-5)
        XCTAssertEqual(row.qtMs ?? 0, 396, accuracy: 1e-5)
        XCTAssertEqual(row.qtcMs ?? 0, 408.198677573, accuracy: 1e-5)
        XCTAssertEqual(row.pWaveScore ?? 0, 1, accuracy: 1e-5)
    }

    func testStretchesAndBeatTimesSkipUnusableRecords() async throws {
        let store = try await WhoopStore.inMemory()
        let beats = EcgBeatSignals.beatTimes(bpm: 66, seconds: 30, seed: 3)
        try await bankEcg(store, beats: beats, seconds: 30, artefacts: [10])
        try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        let row = try await store.ecgCaptures(deviceId: device)[0]
        let loaded = try await EcgCaptureAnalyzer.load(store: store, capture: row)
        let analysis = try XCTUnwrap(loaded)
        let stretches = EcgBeatMetrics.stretches(analysis)
        XCTAssertEqual(stretches.map(\.samples.count), [5_000, 9_500])
        XCTAssertEqual(stretches.map(\.peaks.count), [11, 20])
        let wall = (0..<30).map { Double(base + $0) }
        let times = try XCTUnwrap(EcgBeatMetrics.rTimes(analysis, wallTimes: wall))
        XCTAssertEqual(times.count, stretches.reduce(0) { $0 + $1.peaks.count })
        XCTAssertEqual((times.first ?? 0) - Double(base), 0.6, accuracy: 1e-5)
        XCTAssertEqual((times.last ?? 0) - Double(base), 28.836, accuracy: 1e-5)
        XCTAssertFalse(times.contains { $0 >= Double(base + 10) && $0 < Double(base + 11) })
        XCTAssertEqual(EcgBeatMetrics.rTimes(analysis, wallTimes: [])?.count, 0)
        var strayed = wall
        strayed[20] += 0.1
        XCTAssertNil(EcgBeatMetrics.rTimes(analysis, wallTimes: strayed))
    }

    func testAnEcgRecordClockThatStraysIsRefused() async throws {
        // 524 ticks is the 16 ms real captures reach; 3277 is 100 ms.
        for (ticks, expected) in [(524, EcgPulseArrivalStatus.measured), (3_277, .irregularTiming)] {
            let store = try await WhoopStore.inMemory()
            let beats = EcgBeatSignals.beatTimes(bpm: 66, seconds: 60, seed: 3)
            try await bankEcg(store, beats: beats, seconds: 60, ticks: [20: ticks])
            try await bankOptical(store, beats: beats, delay: 0.24, seconds: 60, timed: true)
            try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
            let got = try await status(store)
            XCTAssertEqual(got, expected, "\(ticks)")
            let row = try await store.ecgCaptures(deviceId: device)[0]
            XCTAssertEqual(row.pttMeanMs != nil, expected == .measured)
            XCTAssertNotNil(row.qrsMs)
        }
    }

    func testOpticalRowsThatCannotBeUsedAreNotReportedAsAbsent() async throws {
        let store = try await WhoopStore.inMemory()
        let beats = EcgBeatSignals.beatTimes(bpm: 66, seconds: 30, seed: 3)
        try await bankEcg(store, beats: beats, seconds: 30)
        try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        var got = try await status(store)
        XCTAssertEqual(got, .noOptical)
        let flat = [Int](repeating: 1, count: 24)
        var saturated = flat
        saturated[3] = Int(Int16.max)
        _ = try await store.insert(Streams(ppgWaveform: [
            PpgWaveformSample(ts: base + 1, samples: flat, burstIndex: 1, subseconds: 0),
            PpgWaveformSample(ts: base + 2, samples: saturated, burstIndex: 1, baseCode: 400_000, subseconds: 0),
            PpgWaveformSample(ts: base + 3, samples: [1, 2], burstIndex: 1, baseCode: 400_000, subseconds: 0),
        ]), deviceId: device)
        got = try await status(store)
        XCTAssertEqual(got, .tooFewWindows)
    }

    func testOpticalWindowsArePlacedByTheirSubsecond() throws {
        let stored = [0, 1].map {
            PpgWaveformSample(ts: base + $0, samples: [Int](repeating: 1, count: 24), burstIndex: 1,
                              baseCode: 400_000)
        }
        let placed = EcgBeatMetrics.opticalWindows(stored, subseconds: [base: 16_384])
        XCTAssertFalse(placed.untimed)
        XCTAssertEqual(placed.windows.count, 1)
        let window = try XCTUnwrap(placed.windows.first)
        XCTAssertEqual(window.time, Double(base) + 0.5, accuracy: 1e-6)
        XCTAssertEqual(window.values.count, 25)
        XCTAssertEqual(window.values.first, 400_000)
        XCTAssertEqual(window.values.last, 400_024)
        XCTAssertEqual(window.burst, 1)
        // A word outside one second is not a sub-second.
        let none = EcgBeatMetrics.opticalWindows(stored, subseconds: [base: 32_768])
        XCTAssertTrue(none.windows.isEmpty)
        XCTAssertTrue(none.untimed)
    }

    func testAStaleBasisIsNotWritten() async throws {
        let store = try await WhoopStore.inMemory()
        let beats = EcgBeatSignals.beatTimes(bpm: 66, seconds: 30, seed: 3)
        try await bankEcg(store, beats: beats, seconds: 30)
        try await EcgCaptureAnalyzer.refresh(store: store, deviceId: device, now: base + 100)
        var row = try await store.ecgCaptures(deviceId: device)[0]
        row.recordCount -= 1
        row.prMs = 999
        let written = try await store.saveEcgBeatMetrics(row)
        XCTAssertFalse(written)
    }
}
