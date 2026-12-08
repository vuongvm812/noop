import Foundation
import WhoopProtocol

// RespRateEstimator.swift — respiratory rate from the R-R stream (respiratory sinus arrhythmia).
// Byte-parity twin of Kotlin `RespRateEstimator`.

/// Respiratory rate (breaths/min) from R-R intervals, for straps whose wire carries no respiration
/// channel (WHOOP 5.0/MG v18). Derived on-device from heart-beat timing; not a cloud or clinical
/// measurement.
///
/// ## Why Lomb–Scargle
/// A beat series is sampled at the beats, so it is unevenly spaced by construction, and a 5.0/MG
/// history offload also arrives in short bursts with holes between them. The Lomb–Scargle periodogram
/// (a least-squares sinusoid fit at each frequency) takes sample times as they are: nothing is
/// interpolated onto a grid, a rejected beat is simply absent, and a hole never has to be filled.
///
/// ## Method
/// 1. Beat times are the cumulative sum of R-R inside each contiguous burst, anchored at the burst's
///    first timestamp. A burst ends where the wall clock outruns the beats by more than
///    `SleepStager.rsaGapToleranceS` (#977). Records share whole-second timestamps, so `ts` is never used per beat.
///    A burst whose beats add up to more time than its timestamps span is over-counted and dropped; when
///    such bursts hold more than `maxOverCountedShare` of the beats, the stream gives no value at all.
///    Ectopic beats are judged against the local beat-to-beat spread, so large breathing swings survive.
/// 2. Bursts are cut into chunks of about `chunkS`. Each chunk is linearly detrended and fitted over
///    0.10–0.42 Hz. Chunks are combined by POWER (not phase) inside a `windowS` analysis window: the
///    whole-second anchors are not precise enough to relate one burst's phase to the next.
/// 3. A window is accepted only if its dominant peak is inside the band (not on an edge), is unlikely
///    to be noise (`maxFalseAlarm`), holds at least `minQuality` of the band power, and lands in
///    `SleepStager.respPlausibleRangeBpm`. Otherwise it contributes nothing.
/// 4. Windows under `slowRateBpm` are dropped unless they outnumber, `slowPerBelow` to one, the windows
///    peaking below `belowBandBpm`: otherwise they are the upper tail of a slow blood-pressure (Mayer)
///    oscillation. Fewer than `minAcceptedFraction` of the analysed windows accepted gives no value.
/// 5. The result is the quality-weighted median of the accepted windows.
///
/// A narrow non-breathing oscillation centred inside the band (about 0.135 Hz and up) cannot be told
/// from slow breathing by beat timing alone and is reported as such.
///
/// The beat-accuracy gate (#882/#883) still applies per range: a banked stream whose intervals are not
/// beat-to-beat measurements carries no breathing information and is refused whole.
public enum RespRateEstimator {

    /// Analysis window (seconds).
    static let windowS = 300
    /// Target chunk length (seconds) inside a burst.
    static let chunkS = 60.0
    /// A chunk shorter than this (seconds) or with fewer beats cannot resolve a breathing rate.
    static let minChunkSpanS = 25.0
    static let minChunkBeats = 20
    /// A window needs this much usable data across its chunks.
    static let minWindowBeats = 45
    static let minWindowSpanS = 50.0
    /// An R-R longer than this does not advance the beat clock; the wall clock then shows the hole.
    static let maxAdvanceMs = 3_000
    /// A burst is over-counted when its beat time exceeds `wall span * ratio + slack` (seconds); the
    /// slack covers whole-second timestamps.
    static let burstOverrunRatio = 1.05
    static let burstOverrunSlackS = 2.0
    /// Share of beats in over-counted bursts above which the surviving bursts are not trusted either.
    static let maxOverCountedShare = 0.25
    /// Fractional departure from the 5-beat local median that marks an ectopic/artifact beat:
    /// `ectopicSpread` times the median departure of the beats within `ectopicSpreadBeats` either side,
    /// held between `ectopicFloor` and `ectopicFraction`.
    static let ectopicFraction = 0.3
    static let ectopicFloor = 0.12
    static let ectopicSpread = 4.0
    static let ectopicSpreadBeats = 15

    /// Frequency grid: `fLowHz + k * fStepHz`, k in 0..<fCount (0.10 … 0.42 Hz).
    static let fLowHz = 0.10
    static let fStepHz = 0.002
    static let fCount = 161
    /// Half-width (grid steps) of the peak lobe used by the quality score: ±0.02 Hz.
    static let lobeSteps = 10
    /// Smallest share of band power the peak lobe must hold.
    static let minQuality = 0.3
    /// Largest tolerated probability that the peak is white noise.
    static let maxFalseAlarm = 1e-5
    /// Slow-wave guard (method step 4). `belowBandBpm` sits just under the plausible band so that
    /// breathing at its 8 bpm edge does not count against itself.
    static let belowBandBpm = 7.9
    static let slowRateBpm = 10.0
    static let slowPerBelow = 2
    /// Smallest share of the analysed windows that must be accepted.
    static let minAcceptedFraction = 0.1

    /// Quiet-segment rule (no sleep session): tile median HR at most this far above the day's floor.
    static let quietHrMarginBpm = 10.0
    /// Day HR floor percentile.
    static let quietHrFloorPercentile = 5.0
    /// Fraction of a tile's gravity samples that must be still.
    static let quietStillFraction = 0.9
    static let quietMinGravitySamples = 30
    /// Minutes of a tile that must hold a gravity sample.
    static let quietMinGravityMinutes = 4

    /// Where a day's value came from. Raw values are logged.
    public enum Source: String, Equatable, Sendable {
        case vendor, sleep, quiet
    }

    /// A day's (or range set's) estimate plus the counts that explain it.
    public struct Estimate: Equatable, Sendable {
        /// Breaths/min rounded to 0.01, or nil when nothing qualified.
        public let rateBpm: Double?
        public let source: Source
        public let windowsAccepted: Int
        public let windowsRejected: Int
        /// Median quality of the accepted windows, or nil.
        public let quality: Double?
        /// Ranges refused by the beat-accuracy (banked stream) gate.
        public let bankedRanges: Int

        public init(rateBpm: Double?, source: Source, windowsAccepted: Int = 0,
                    windowsRejected: Int = 0, quality: Double? = nil, bankedRanges: Int = 0) {
            self.rateBpm = rateBpm; self.source = source
            self.windowsAccepted = windowsAccepted; self.windowsRejected = windowsRejected
            self.quality = quality; self.bankedRanges = bankedRanges
        }
    }

    private struct Chunk {
        let startS: Double
        let t: [Double]
        let y: [Double]
        let sumSq: Double
        let spanS: Double
    }

    // MARK: - Entry points

    /// Estimate over inclusive `[start, end]` ranges (unix seconds), pooling every accepted window.
    /// Kotlin twin: `RespRateEstimator.estimate`.
    public static func estimate(rr: [RRInterval], ranges: [(start: Int, end: Int)],
                                source: Source) -> Estimate {
        let sorted = rr.sortedByTsStable()
        var accepted: [(rate: Double, quality: Double)] = []
        var rejected = 0
        var banked = 0
        var analysed = 0
        var below = 0
        var tally = (beats: 0, overCounted: 0)
        for range in ranges where range.end > range.start {
            let rows = slice(sorted, from: range.start, to: range.end)
            if rows.isEmpty { continue }
            let inRange = rows.filter(isInRange)
            if inRange.count >= 30 {
                let fraction = HRVAnalyzer.beatAccurateFraction(tsSec: inRange.map { $0.ts },
                                                                rrMs: inRange.map { Double($0.rrMs) })
                if !HRVAnalyzer.beatValuesAreTrustworthy(beatAccurateFraction: fraction) {
                    banked += 1
                    continue
                }
            }
            var byWindow: [Int: [Chunk]] = [:]
            for c in chunks(rows, tally: &tally) {
                let index = Int(((c.startS - Double(range.start)) / Double(windowS)).rounded(.down))
                byWindow[index, default: []].append(c)
            }
            // Every window that held R-R counts, so "rejected" also covers windows too thin to chunk.
            let seen = Set(rows.map { ($0.ts - range.start) / windowS })
            var acceptedHere = 0
            for index in byWindow.keys.sorted() {
                guard let w = analyzeWindow(byWindow[index] ?? []) else { continue }
                analysed += 1
                if w.quality <= 0 { continue }
                if SleepStager.respPlausibleRangeBpm.contains(w.rate) {
                    accepted.append(w)
                    acceptedHere += 1
                } else if w.rate < belowBandBpm {
                    below += 1
                }
            }
            rejected += max(0, seen.count - acceptedHere)
        }
        let found = accepted.count
        if below > 0 && accepted.filter({ $0.rate < slowRateBpm }).count <= slowPerBelow * below {
            accepted.removeAll { $0.rate < slowRateBpm }
        }
        if Double(accepted.count) < minAcceptedFraction * Double(analysed)
            || Double(tally.overCounted) > maxOverCountedShare * Double(tally.beats) {
            accepted.removeAll()
        }
        rejected += found - accepted.count
        let rate = weightedMedian(accepted)
        return Estimate(rateBpm: rate.map { ($0 * 100.0).rounded() / 100.0 },
                        source: source,
                        windowsAccepted: accepted.count,
                        windowsRejected: rejected,
                        quality: accepted.isEmpty ? nil : HRVAnalyzer.median(accepted.map { $0.quality }),
                        bankedRanges: banked)
    }

    /// The day's quiet windows, used only when the day has NO sleep session: `windowS` tiles from local
    /// midnight that are (1) gravity-still across at least `quietMinGravityMinutes` of their minutes, (2) at a median HR within `quietHrMarginBpm` of the day's
    /// 5th-percentile HR, and (3) clear of detected workouts and off-wrist intervals. A tile without
    /// HR or enough gravity cannot be vouched for and is left out.
    /// Kotlin twin: `RespRateEstimator.quietRanges`.
    public static func quietRanges(dayStart: Int, hr: [HRSample], gravity: [GravitySample],
                                   workouts: [(start: Int, end: Int)],
                                   wristOff: [(start: Int, end: Int)]) -> [(start: Int, end: Int)] {
        let dayEnd = dayStart + 86_400
        var hrByTile: [Int: [Double]] = [:]
        var all: [Double] = []
        for s in hr where s.ts >= dayStart && s.ts < dayEnd {
            hrByTile[(s.ts - dayStart) / windowS, default: []].append(Double(s.bpm))
            all.append(Double(s.bpm))
        }
        if all.isEmpty { return [] }
        all.sort()
        let rank = max(1, Int((quietHrFloorPercentile / 100.0 * Double(all.count)).rounded(.up)))
        let ceiling = all[rank - 1] + quietHrMarginBpm

        let grav = gravity.filter { $0.ts >= dayStart && $0.ts < dayEnd }
            .enumerated()
            .sorted { ($0.element.ts, $0.offset) < ($1.element.ts, $1.offset) }
            .map { $0.element }
        let deltas = SleepStager.gravityDeltas(grav)
        var total: [Int: Int] = [:]
        var still: [Int: Int] = [:]
        var minutes: [Int: Set<Int>] = [:]
        for (i, g) in grav.enumerated() {
            let tile = (g.ts - dayStart) / windowS
            total[tile, default: 0] += 1
            minutes[tile, default: []].insert((g.ts - dayStart) % windowS / 60)
            if deltas[i] < SleepStager.gravityStillThresholdG { still[tile, default: 0] += 1 }
        }

        var out: [(start: Int, end: Int)] = []
        for tile in hrByTile.keys.sorted() {
            let n = total[tile] ?? 0
            if n < quietMinGravitySamples || (minutes[tile]?.count ?? 0) < quietMinGravityMinutes { continue }
            if Double(still[tile] ?? 0) / Double(n) < quietStillFraction { continue }
            if HRVAnalyzer.median(hrByTile[tile] ?? []) > ceiling { continue }
            let start = dayStart + tile * windowS
            let end = start + windowS - 1
            if workouts.contains(where: { $0.start <= end && start <= $0.end }) { continue }
            if wristOff.contains(where: { $0.start <= end && start < $0.end }) { continue }
            out.append((start: start, end: end))
        }
        return out
    }

    // MARK: - Internals

    /// Kotlin twin: `RespRateEstimator.isInRange`.
    private static func isInRange(_ r: RRInterval) -> Bool {
        Double(r.rrMs) >= HRVAnalyzer.rrMinMs && Double(r.rrMs) <= HRVAnalyzer.rrMaxMs
    }

    /// Rows with `from <= ts <= to` from a ts-sorted array.
    /// Kotlin twin: `RespRateEstimator.slice`.
    private static func slice(_ sorted: [RRInterval], from: Int, to: Int) -> [RRInterval] {
        var lo = 0, hi = sorted.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if sorted[mid].ts < from { lo = mid + 1 } else { hi = mid }
        }
        var end = lo
        while end < sorted.count && sorted[end].ts <= to { end += 1 }
        return Array(sorted[lo..<end])
    }

    /// Split ts-sorted rows into contiguous bursts and cut each into detrended chunks.
    /// Kotlin twin: `RespRateEstimator.chunks`.
    private static func chunks(_ rows: [RRInterval], tally: inout (beats: Int, overCounted: Int)) -> [Chunk] {
        var out: [Chunk] = []
        var times: [Double] = []
        var values: [Double] = []
        var anchor = 0
        var elapsed = 0.0
        var prevTs = 0
        var open = false

        for r in rows {
            if r.rrMs <= 0 || r.rrMs > maxAdvanceMs { continue }
            let s = Double(r.rrMs) / 1000.0
            if open {
                let stepOverrun = Double(r.ts - prevTs) - s
                let drift = Double(r.ts - anchor) - (elapsed + s)
                if stepOverrun > SleepStager.rsaGapToleranceS || drift > SleepStager.rsaGapToleranceS {
                    appendChunks(times, values, anchor: anchor, beatS: elapsed, wallS: Double(prevTs - anchor),
                                 tally: &tally, into: &out)
                    times.removeAll(keepingCapacity: true)
                    values.removeAll(keepingCapacity: true)
                    open = false
                }
            }
            if !open {
                anchor = r.ts
                elapsed = 0.0
                open = true
            } else {
                elapsed += s
            }
            prevTs = r.ts
            if isInRange(r) {
                times.append(elapsed)
                values.append(Double(r.rrMs))
            }
        }
        appendChunks(times, values, anchor: anchor, beatS: elapsed, wallS: Double(prevTs - anchor),
                     tally: &tally, into: &out)
        return out
    }

    /// Kotlin twin: `RespRateEstimator.appendChunks`.
    private static func appendChunks(_ times: [Double], _ values: [Double], anchor: Int,
                                     beatS: Double, wallS: Double, tally: inout (beats: Int, overCounted: Int),
                                     into out: inout [Chunk]) {
        // Duplicated or invented intervals stretch the beat clock and drag the rate down.
        tally.beats += values.count
        if beatS > wallS * burstOverrunRatio + burstOverrunSlackS {
            tally.overCounted += values.count
            return
        }
        // Drop ectopic beats against their 5-beat local median.
        var departure: [Double] = []
        for i in values.indices {
            let local = HRVAnalyzer.median(Array(values[max(0, i - 2)...min(values.count - 1, i + 2)]))
            departure.append(abs(values[i] - local) / local)
        }
        var t: [Double] = []
        var v: [Double] = []
        for i in values.indices {
            let near = max(0, i - ectopicSpreadBeats)...min(values.count - 1, i + ectopicSpreadBeats)
            let spread = HRVAnalyzer.median(Array(departure[near]))
            if departure[i] <= min(ectopicFraction, max(ectopicFloor, ectopicSpread * spread)) {
                t.append(times[i])
                v.append(values[i])
            }
        }
        if t.count < minChunkBeats { return }
        let first = t[0]
        let span = t[t.count - 1] - first
        if span < minChunkSpanS { return }
        let parts = max(1, Int(span / chunkS))
        let length = span / Double(parts)
        var i = 0
        for p in 0..<parts {
            var j = i
            while j < t.count && (p == parts - 1 || t[j] - first < Double(p + 1) * length) { j += 1 }
            if j - i >= minChunkBeats && t[j - 1] - t[i] >= minChunkSpanS {
                let t0 = t[i]
                let ct = (i..<j).map { t[$0] - t0 }
                let cv = (i..<j).map { v[$0] }
                let n = Double(ct.count)
                var meanT = 0.0, meanV = 0.0
                for k in ct.indices { meanT += ct[k]; meanV += cv[k] }
                meanT /= n
                meanV /= n
                var stt = 0.0, stv = 0.0
                for k in ct.indices {
                    stt += (ct[k] - meanT) * (ct[k] - meanT)
                    stv += (ct[k] - meanT) * (cv[k] - meanV)
                }
                let slope = stt > 0 ? stv / stt : 0.0
                var y = [Double](repeating: 0, count: ct.count)
                var sumSq = 0.0
                for k in ct.indices {
                    y[k] = cv[k] - meanV - slope * (ct[k] - meanT)
                    sumSq += y[k] * y[k]
                }
                if sumSq > 1e-6 {
                    out.append(Chunk(startS: Double(anchor) + t0, t: ct, y: y,
                                     sumSq: sumSq, spanS: ct[ct.count - 1]))
                }
            }
            i = j
        }
    }

    /// Fraction of the chunk's variance a least-squares sinusoid at `hz` explains, in [0, 1].
    /// Kotlin twin: `RespRateEstimator.power`.
    private static func power(_ c: Chunk, hz: Double) -> Double {
        let w = 2.0 * Double.pi * hz
        var yc = 0.0, ys = 0.0, cc = 0.0, ss = 0.0, cs = 0.0, sc = 0.0, sn = 0.0
        for k in c.t.indices {
            let cosv = cos(w * c.t[k]), sinv = sin(w * c.t[k])
            yc += c.y[k] * cosv
            ys += c.y[k] * sinv
            cc += cosv * cosv
            ss += sinv * sinv
            cs += cosv * sinv
            sc += cosv
            sn += sinv
        }
        // Floating-mean form: the sinusoid is fitted together with its own offset.
        let n = Double(c.t.count)
        cc -= sc * sc / n
        ss -= sn * sn / n
        cs -= sc * sn / n
        let det = cc * ss - cs * cs
        if det <= 1e-9 { return 0 }
        let p = (ss * yc * yc - 2.0 * cs * yc * ys + cc * ys * ys) / det / c.sumSq
        return min(max(p, 0.0), 1.0)
    }

    /// nil when the window holds too little data to analyse; quality 0 when no peak qualifies. The rate
    /// may lie outside the plausible band: the caller gates it.
    /// Kotlin twin: `RespRateEstimator.analyzeWindow`.
    private static func analyzeWindow(_ chunks: [Chunk]) -> (rate: Double, quality: Double)? {
        var beats = 0
        var span = 0.0
        var longest = 0.0
        for c in chunks {
            beats += c.t.count
            span += c.spanS
            longest = max(longest, c.spanS)
        }
        if beats < minWindowBeats || span < minWindowSpanS { return nil }
        let none = (rate: 0.0, quality: 0.0)

        var spectrum = [Double](repeating: 0, count: fCount)
        var perChunk: [[Double]] = []
        for c in chunks {
            var p = [Double](repeating: 0, count: fCount)
            for k in 0..<fCount {
                p[k] = power(c, hz: fLowHz + Double(k) * fStepHz)
                spectrum[k] += p[k] * Double(c.t.count) / Double(beats)
            }
            perChunk.append(p)
        }
        var peak = 0
        var total = 0.0
        for k in 0..<fCount {
            total += spectrum[k]
            if spectrum[k] > spectrum[peak] { peak = k }
        }
        // An edge maximum is the slope of something outside the band, not a breathing peak. The low
        // edge is still evaluated: it is evidence of a slow wave under the band (method step 4).
        if peak == fCount - 1 || total <= 0 { return none }

        var lobe = 0.0
        for k in max(0, peak - lobeSteps)...min(fCount - 1, peak + lobeSteps) { lobe += spectrum[k] }
        let quality = lobe / total
        if quality < minQuality { return none }

        // For white noise each chunk's statistic is Exp(1), so their sum is Gamma(chunks).
        var z = 0.0
        for (i, c) in chunks.enumerated() {
            z += -(Double(c.t.count - 4) / 2.0) * log(max(1.0 - perChunk[i][peak], 1e-12))
        }
        var term = 1.0, series = 1.0
        for j in 1..<max(1, chunks.count) {
            term *= z / Double(j)
            series += term
        }
        let trials = max(1.0, Double(fCount - 1) * fStepHz * longest)
        if trials * exp(-z) * series > maxFalseAlarm { return none }
        if peak == 0 { return (rate: fLowHz * 60.0, quality: quality) }

        // Parabolic refinement between grid points.
        let a = spectrum[peak - 1], b = spectrum[peak], d = spectrum[peak + 1]
        let curve = a - 2.0 * b + d
        let shift = curve < 0 ? 0.5 * (a - d) / curve : 0.0
        let rate = (fLowHz + (Double(peak) + shift) * fStepHz) * 60.0
        return (rate: rate, quality: quality)
    }

    /// Kotlin twin: `RespRateEstimator.weightedMedian`.
    static func weightedMedian(_ windows: [(rate: Double, quality: Double)]) -> Double? {
        if windows.isEmpty { return nil }
        let sorted = windows.sorted { ($0.rate, $0.quality) < ($1.rate, $1.quality) }
        var total = 0.0
        for w in sorted { total += w.quality }
        let half = total / 2.0
        var acc = 0.0
        for (i, w) in sorted.enumerated() {
            acc += w.quality
            if abs(acc - half) <= 1e-9 && i + 1 < sorted.count { return (w.rate + sorted[i + 1].rate) / 2.0 }
            if acc >= half { return w.rate }
        }
        return sorted[sorted.count - 1].rate
    }
}
