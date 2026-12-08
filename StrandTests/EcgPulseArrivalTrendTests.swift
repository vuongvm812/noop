import XCTest
import WhoopStore
@testable import Strand

final class EcgPulseArrivalTrendTests: XCTestCase {
    private func capture(start: Int, ptt: Double?) -> EcgCaptureRow {
        var row = EcgCaptureRow(deviceId: "my-whoop", startTs: start, endTs: start + 30, recordCount: 30,
                                sampleCount: 15_000, sampleRateHz: 500, rateConfidence: 1,
                                rateStatus: "calibrated", quality: 1, usableSeconds: 30, beatCount: 30,
                                meanHr: 60, analysisVersion: 3)
        row.pttMeanMs = ptt
        return row
    }

    func testAveragesEachDayAndSkipsUnmeasuredCaptures() {
        let captures = [capture(start: 200_000, ptt: 260), capture(start: 100, ptt: 240),
                        capture(start: 200, ptt: 250), capture(start: 300_000, ptt: nil)]
        let series = Repository.dailyPulseArrival(captures) { $0 < 86_400 ? "2026-01-01" : "2026-01-03" }
        XCTAssertEqual(series.map(\.day), ["2026-01-01", "2026-01-03"])
        XCTAssertEqual(series.map(\.value), [245, 260])
    }

    @MainActor
    func testFlippingTheSwitchIsNotAnsweredFromTheSeriesCaches() async throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: PuffinExperiment.ecgPulseArrivalKey)
        defer { defaults.set(previous, forKey: PuffinExperiment.ecgPulseArrivalKey) }
        let store = try await WhoopStore.inMemory()
        try await store.upsertDevice(id: "my-whoop", mac: nil, name: "WHOOP")
        try await store.saveDerivedEcgCapture(
            capture(start: Int(Date().timeIntervalSince1970) - 86_400, ptt: 250), replacingStartTs: [])
        let repo = Repository(deviceId: "my-whoop")
        repo.setStoreForTesting(store)
        let key = MetricCatalog.ecgPulseArrivalKey
        let id = try XCTUnwrap(MetricCatalog.all.first { $0.key == key }).id

        for isOn in [false, true, false] {
            defaults.set(isOn, forKey: PuffinExperiment.ecgPulseArrivalKey)
            let expected: [Double] = isOn ? [250] : []
            let series = await repo.exploreSeries(key: key, source: "my-whoop")
            XCTAssertEqual(series.map(\.value), expected)
            let all = await repo.exploreAllSeries()
            XCTAssertEqual(all?[id]?.map(\.value), expected)
        }
    }
}
