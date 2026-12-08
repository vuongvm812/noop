import Foundation
import WhoopStore

extension Repository {
    /// The Experimental switch. Part of the series cache keys, since flipping it writes nothing to the store.
    var showsEcgPulseArrival: Bool { UserDefaults.standard.bool(forKey: PuffinExperiment.ecgPulseArrivalKey) }

    /// Daily mean pulse arrival time of the ECG captures, derived from `ecgCapture` on every read so the
    /// trend cannot disagree with the captures. Empty while its Experimental switch is off.
    /// Kotlin twin: `ecgPulseArrivalSeries`.
    func ecgPulseArrivalSeries(from: String, to: String) async -> [(day: String, value: Double)] {
        guard showsEcgPulseArrival,
              let store = await storeHandle() else { return [] }
        var captures = [EcgCaptureRow]()
        for id in importedReadIds {
            captures += (try? await store.ecgCaptures(deviceId: id, limit: 5_000)) ?? []
        }
        return Self.dailyPulseArrival(captures) { Self.localDayKey(Date(timeIntervalSince1970: Double($0))) }
            .filter { $0.day >= from && $0.day <= to }
    }

    nonisolated static func dailyPulseArrival(_ captures: [EcgCaptureRow],
                                              day: (Int) -> String) -> [(day: String, value: Double)] {
        var byDay = [String: [Double]]()
        for capture in captures {
            guard let value = capture.pttMeanMs else { continue }
            byDay[day(capture.startTs), default: []].append(value)
        }
        return byDay.sorted { $0.key < $1.key }
            .map { (day: $0.key, value: $0.value.reduce(0, +) / Double($0.value.count)) }
    }
}
