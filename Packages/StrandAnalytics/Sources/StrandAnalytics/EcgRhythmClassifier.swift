import Foundation

// MARK: - AFib-style rhythm classification of one ECG capture
//
// A fork-only, owner-approved exception to upstream's "no rhythm diagnosis" rule (docs/SCOPE.md).
// UNVALIDATED on the strap and not a medical device: it can miss atrial fibrillation and can raise a
// false alarm. Nothing here may be worded as reassurance.
//
// Beat-to-beat irregularity of the capture's own R-R intervals, after premature beats are taken out,
// scored by a small logistic model fitted on PhysioNet data (Tools/ecg_rhythm_validate.py).
// Only + - * / and square roots on Double in a fixed order (the logarithm and exponential are written
// out here), so the Kotlin twin `com.noop.analytics.EcgRhythmClassifier` produces identical output.

public enum EcgRhythmClass: String, Equatable, Sendable, CaseIterable {
    case possibleAfib
    case sinus
    case inconclusive
    case unreadable
}

/// Why a capture is inconclusive or unreadable.
public enum EcgRhythmReason: String, Equatable, Sendable {
    case none
    case uncalibrated
    case tooShort
    case noisy
    case tooFewBeats
    case heartRate
    case ectopy
    case uncertain
    case pWavesSeen
}

/// Irregularity of the intervals left after premature beats were removed.
public struct EcgRhythmFeatures: Equatable, Sendable {
    public let beats: Int
    public let meanRrMs: Double
    /// RMSSD over mean R-R.
    public let nRmssd: Double
    /// Coefficient of sample entropy (Lake and Moorman), m = 1.
    public let cosEn: Double
    /// Share of interior intervals that are local extrema; 2/3 for a random series.
    public let turningPointRatio: Double
    /// Poincaré short axis over long axis.
    public let sd1sd2: Double
    /// Shannon entropy of the successive-difference histogram, 0...1.
    public let diffEntropy: Double
    /// RMS difference two or three beats apart over one beat apart. Near zero for bigeminy and trigeminy.
    public let patternRatio: Double
    /// Share of in-range intervals removed as premature beats.
    public let ectopicFraction: Double

    public init(beats: Int, meanRrMs: Double, nRmssd: Double, cosEn: Double, turningPointRatio: Double,
                sd1sd2: Double, diffEntropy: Double, patternRatio: Double, ectopicFraction: Double) {
        self.beats = beats
        self.meanRrMs = meanRrMs
        self.nRmssd = nRmssd
        self.cosEn = cosEn
        self.turningPointRatio = turningPointRatio
        self.sd1sd2 = sd1sd2
        self.diffEntropy = diffEntropy
        self.patternRatio = patternRatio
        self.ectopicFraction = ectopicFraction
    }

    /// Model inputs, in the order of `EcgRhythmClassifier.weights`.
    public var vector: [Double] {
        [nRmssd, cosEn, turningPointRatio, sd1sd2, diffEntropy, patternRatio, ectopicFraction]
    }
}

public struct EcgRhythmResult: Equatable, Sendable {
    public let rhythm: EcgRhythmClass
    /// 0...1, how strongly the model holds the stated class; 0 when it states none.
    public let confidence: Double
    public let reason: EcgRhythmReason
    public let features: EcgRhythmFeatures?
    public let modelVersion: String

    public init(rhythm: EcgRhythmClass, confidence: Double, reason: EcgRhythmReason,
                features: EcgRhythmFeatures?, modelVersion: String) {
        self.rhythm = rhythm
        self.confidence = confidence
        self.reason = reason
        self.features = features
        self.modelVersion = modelVersion
    }
}

public enum EcgRhythmClassifier {
    public static let baseModelVersion = "rr-1"
    public static let minUsableSeconds = 30.0
    public static let minBeats = 20
    public static let minHr = 40.0
    public static let maxHr = 150.0
    /// Share of intervals outside 270...2000 ms above which the beats are taken to be noise.
    public static let maxImplausibleFraction = 0.10
    /// Above this share of premature beats a non-AFib reading is not called.
    public static let maxEctopicFraction = 0.25
    /// A non-AFib reading this irregular (`nRmssd` at least this) that also repeats every two or three beats
    /// (`patternRatio` at most `patternedMaxPatternRatio`) is a patterned rhythm and is not called.
    public static let patternedMinNRmssd = 0.12
    public static let patternedMaxPatternRatio = 0.5
    /// A P-wave score at least this high holds back an AFib call. 0...1, higher is a clearer P wave.
    public static let pWaveVeto = 0.8

    public static let bias = -2.8963
    public static let weights: [Double] = [2.2803, 3.2881, 2.0729, -0.4956, 8.5494, 0.0, 0.8818]
    /// Probability at or above which the class is `possibleAfib`.
    public static let afibThreshold = 0.7
    /// Probability at or below which the class is `sinus`.
    public static let sinusThreshold = 0.3
    /// Confidence a `possibleAfib` result needs before a notification is raised.
    public static let alertThreshold = 0.9

    /// The version a result computed with this P-wave input carries.
    /// Kotlin twin: `EcgRhythmClassifier.modelVersion`.
    public static func modelVersion(pWaveScore: Double?) -> String {
        pWaveScore == nil ? baseModelVersion : baseModelVersion + "+p"
    }

    /// Kotlin twin: `EcgRhythmClassifier.classify`.
    public static func classify(stretches: [[Double]], usableSeconds: Double, calibrated: Bool,
                                pWaveScore: Double? = nil) -> EcgRhythmResult {
        let version = modelVersion(pWaveScore: pWaveScore)
        // Kotlin twin: `EcgRhythmClassifier.refused`.
        func refused(_ rhythm: EcgRhythmClass, _ reason: EcgRhythmReason,
                     _ features: EcgRhythmFeatures? = nil) -> EcgRhythmResult {
            EcgRhythmResult(rhythm: rhythm, confidence: 0, reason: reason, features: features,
                            modelVersion: version)
        }
        if !calibrated { return refused(.unreadable, .uncalibrated) }
        if usableSeconds < minUsableSeconds { return refused(.unreadable, .tooShort) }
        var total = 0
        var implausible = 0
        for stretch in stretches {
            for rr in stretch {
                total += 1
                if !(rr >= 270 && rr <= 2000) { implausible += 1 }
            }
        }
        if total == 0 { return refused(.unreadable, .tooFewBeats) }
        if Double(implausible) / Double(total) > maxImplausibleFraction { return refused(.unreadable, .noisy) }
        guard let f = features(stretches: stretches) else { return refused(.unreadable, .tooFewBeats) }
        let hr = 60000.0 / f.meanRrMs
        if hr < minHr || hr > maxHr { return refused(.inconclusive, .heartRate, f) }

        let p = probability(f)
        if p >= afibThreshold {
            if let wave = pWaveScore, wave >= pWaveVeto { return refused(.inconclusive, .pWavesSeen, f) }
            return EcgRhythmResult(rhythm: .possibleAfib, confidence: p, reason: .none, features: f,
                                   modelVersion: version)
        }
        let patterned = f.nRmssd >= patternedMinNRmssd && f.patternRatio <= patternedMaxPatternRatio
        if f.ectopicFraction > maxEctopicFraction || patterned { return refused(.inconclusive, .ectopy, f) }
        if p <= sinusThreshold {
            return EcgRhythmResult(rhythm: .sinus, confidence: 1.0 - p, reason: .none, features: f,
                                   modelVersion: version)
        }
        return refused(.inconclusive, .uncertain, f)
    }

    /// The model's probability for atrial fibrillation.
    /// Kotlin twin: `EcgRhythmClassifier.probability`.
    public static func probability(_ features: EcgRhythmFeatures) -> Double {
        var z = bias
        let x = features.vector
        for i in 0..<weights.count { z += weights[i] * x[i] }
        return 1.0 / (1.0 + exponential(-z))
    }

    /// Nil when too few intervals are left to describe.
    /// Kotlin twin: `EcgRhythmClassifier.features`.
    public static func features(stretches: [[Double]]) -> EcgRhythmFeatures? {
        var inRange = [[Double]]()
        for stretch in stretches {
            var current = [Double]()
            for rr in stretch {
                if rr >= 270 && rr <= 2000 {
                    current.append(rr)
                } else if !current.isEmpty {
                    inRange.append(current)
                    current = []
                }
            }
            if !current.isEmpty { inRange.append(current) }
        }
        var total = 0
        var series = [[Double]]()
        for stretch in inRange {
            total += stretch.count
            series.append(contentsOf: withoutPrematureBeats(stretch))
        }
        var n = 0
        var sum = 0.0
        for s in series {
            n += s.count
            for rr in s { sum += rr }
        }
        if n < minBeats || total == 0 { return nil }
        let mean = sum / Double(n)

        var squares = 0.0
        for s in series { for rr in s { squares += (rr - mean) * (rr - mean) } }
        var pairs = 0
        var diffSum = 0.0
        var diffSquares = 0.0
        var histogram = [Int](repeating: 0, count: diffEdges.count + 1)
        var turns = 0
        var interior = 0
        for s in series where s.count > 1 {
            for i in 1..<s.count {
                let d = s[i] - s[i - 1]
                pairs += 1
                diffSum += d
                diffSquares += d * d
                let relative = d / mean
                var bin = 0
                while bin < diffEdges.count && relative >= diffEdges[bin] { bin += 1 }
                histogram[bin] += 1
            }
            if s.count < 3 { continue }
            for i in 1..<(s.count - 1) {
                interior += 1
                if (s[i] - s[i - 1]) * (s[i + 1] - s[i]) < 0 { turns += 1 }
            }
        }
        if pairs < minBeats / 2 || interior == 0 { return nil }
        let rmssd = (diffSquares / Double(pairs)).squareRoot()
        let diffMean = diffSum / Double(pairs)
        let sd1Square = max(0.0, diffSquares / Double(pairs) - diffMean * diffMean) / 2.0
        let sd2Square = max(0.0, 2.0 * squares / Double(n) - sd1Square)
        let sd1sd2 = sd2Square > 0 ? min(2.0, (sd1Square / sd2Square).squareRoot()) : 0

        var entropy = 0.0
        for count in histogram where count > 0 {
            let share = Double(count) / Double(pairs)
            entropy -= share * logarithm(share)
        }
        entropy /= logarithm(Double(histogram.count))

        var pattern = 1.0
        if rmssd > 0 {
            for lag in 2...3 {
                var count = 0
                var total = 0.0
                for s in series where s.count > lag {
                    for i in lag..<s.count {
                        total += (s[i] - s[i - lag]) * (s[i] - s[i - lag])
                        count += 1
                    }
                }
                if count > 0 {
                    let ratio = (total / Double(count)).squareRoot() / rmssd
                    if lag == 2 || ratio < pattern { pattern = ratio }
                }
            }
        }

        return EcgRhythmFeatures(beats: n, meanRrMs: mean, nRmssd: rmssd / mean,
                                 cosEn: coefficientOfSampleEntropy(series, meanRrMs: mean),
                                 turningPointRatio: Double(turns) / Double(interior), sd1sd2: sd1sd2,
                                 diffEntropy: entropy, patternRatio: min(2.0, pattern),
                                 ectopicFraction: Double(total - n) / Double(total))
    }

    /// Bin edges of the successive difference over mean R-R.
    private static let diffEdges: [Double] = [-0.20, -0.12, -0.07, -0.03, 0.03, 0.07, 0.12, 0.20]
    private static let normalBand = 0.12
    private static let maxPrematureRun = 3
    private static let referenceHalfWindow = 8

    /// A stretch cut wherever a short burst of premature beats was removed: one to three intervals off the
    /// local rhythm, at least one of them early, with the rhythm back after it (and before it, except at an edge
    /// of the stretch, where only one side exists). In fibrillation there is no steady rhythm to return to, so
    /// little is removed.
    /// Kotlin twin: `EcgRhythmClassifier.withoutPrematureBeats`.
    static func withoutPrematureBeats(_ rr: [Double]) -> [[Double]] {
        let n = rr.count
        var normal = [Bool](repeating: false, count: n)
        var early = [Bool](repeating: false, count: n)
        for i in 0..<n {
            let lo = max(0, i - referenceHalfWindow)
            let hi = min(n, i + referenceHalfWindow + 1)
            let window = rr[lo..<hi].sorted()
            let m = window.count / 2
            let reference = window.count % 2 == 1 ? window[m] : (window[m - 1] + window[m]) / 2.0
            normal[i] = rr[i] >= reference * (1.0 - normalBand) && rr[i] <= reference * (1.0 + normalBand)
            early[i] = rr[i] < reference * (1.0 - normalBand)
        }
        var out = [[Double]]()
        var current = [Double]()
        var i = 0
        while i < n {
            if normal[i] {
                current.append(rr[i])
                i += 1
                continue
            }
            var end = i
            var anyEarly = false
            while end < n && !normal[end] {
                if early[end] { anyEarly = true }
                end += 1
            }
            if anyEarly && end - i <= maxPrematureRun && (i > 0 || end < n) {
                if !current.isEmpty { out.append(current) }
                current = []
            } else {
                current.append(contentsOf: rr[i..<end])
            }
            i = end
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    /// Kotlin twin: `EcgRhythmClassifier.coefficientOfSampleEntropy`.
    private static func coefficientOfSampleEntropy(_ series: [[Double]], meanRrMs: Double) -> Double {
        var first = [Double]()
        var second = [Double]()
        for s in series where s.count > 1 {
            for i in 0..<(s.count - 1) {
                first.append(s[i])
                second.append(s[i + 1])
            }
        }
        let n = first.count
        var tolerance = 30.0
        var single = 0
        var double = 0
        while true {
            single = 0
            double = 0
            for i in 0..<n {
                for j in (i + 1)..<max(i + 1, n) {
                    let a = first[i] - first[j]
                    if a > tolerance || a < -tolerance { continue }
                    single += 1
                    let b = second[i] - second[j]
                    if b <= tolerance && b >= -tolerance { double += 1 }
                }
            }
            if double >= 5 || tolerance >= 400 { break }
            tolerance += 10
        }
        let matches = Double(max(1, double)) / Double(max(1, single))
        return -logarithm(matches) + logarithm(2.0 * tolerance) - logarithm(meanRrMs)
    }

    private static let ln2 = 0.6931471805599453

    /// Natural logarithm of a positive value, the same on every platform.
    /// Kotlin twin: `EcgRhythmClassifier.logarithm`.
    static func logarithm(_ x: Double) -> Double {
        if !(x > 0) { return 0 }
        var m = x
        var k = 0
        while m >= 1.4142135623730951 {
            m /= 2.0
            k += 1
        }
        while m < 0.7071067811865476 {
            m *= 2.0
            k -= 1
        }
        let z = (m - 1.0) / (m + 1.0)
        let square = z * z
        var power = z
        var sum = z
        for i in 1...12 {
            power *= square
            sum += power / Double(2 * i + 1)
        }
        return 2.0 * sum + Double(k) * ln2
    }

    /// Exponential, the same on every platform; the argument is held to -40...40.
    /// Kotlin twin: `EcgRhythmClassifier.exponential`.
    static func exponential(_ x: Double) -> Double {
        let bounded = min(40.0, max(-40.0, x))
        let k = (bounded / ln2 + 0.5).rounded(.down)
        let r = bounded - k * ln2
        var term = 1.0
        var sum = 1.0
        for i in 1...14 {
            term *= r / Double(i)
            sum += term
        }
        var steps = Int(k)
        while steps > 0 {
            sum *= 2.0
            steps -= 1
        }
        while steps < 0 {
            sum /= 2.0
            steps += 1
        }
        return sum
    }
}
