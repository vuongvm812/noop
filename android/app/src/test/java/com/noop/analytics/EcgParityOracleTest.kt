package com.noop.analytics

import com.noop.protocol.EcgRecord
import com.noop.protocol.EcgRecordKind
import com.noop.protocol.Whoop5Ecg
import org.junit.Assert.assertEquals
import org.junit.Test
import java.math.BigDecimal import java.math.RoundingMode

/** Synthetic ECG built from + - * / only; sample-identical to the Swift `EcgTestSignals`. */
object EcgTestSignals {
    class Lcg(private var state: Long) {
        fun next(): Int {
            state = (state * 1_103_515_245L + 12_345L) % 2_147_483_648L
            return (state shr 16).toInt()
        }
    }

    /** Parabolic bump of [half] seconds either side of [centre]. */
    private fun bump(t: Double, centre: Double, half: Double, height: Double): Double {
        val d = (t - centre) / half
        return if (d > -1 && d < 1) height * (1 - d * d) else 0.0
    }

    /** The samples and the true R-peak sample indices. */
    fun ecg(
        bpm: Double,
        rate: Double,
        seconds: Double,
        noise: Int = 40,
        wander: Double = 600.0,
        polarity: Double = 1.0,
        seed: Long = 7,
    ): Pair<IntArray, List<Int>> {
        val random = Lcg(seed)
        val period = 60.0 / bpm
        val beats = ArrayList<Double>()
        var at = 0.5
        while (at < seconds - 0.2) {
            beats.add(at)
            at += period
        }
        val n = (seconds * rate).toInt()
        val out = IntArray(n)
        for (i in 0 until n) {
            val t = i.toDouble() / rate
            var v = 0.0
            val k = ((t - 0.5) / period).toInt()
            for (j in maxOf(0, k - 1)..(k + 1)) {
                if (j >= beats.size) continue
                val r = beats[j]
                val qt = minOf(0.30, period * 0.45)
                v += bump(t, r - 0.16, 0.05, 120.0)
                v += bump(t, r - 0.035, 0.015, -150.0)
                v += bump(t, r, 0.025, 1200.0)
                v += bump(t, r + 0.035, 0.015, -250.0)
                v += bump(t, r + qt * 0.85, 0.09, 300.0)
            }
            val phase = (t / 3.3) - (t / 3.3).toInt().toDouble()
            v += wander * (if (phase < 0.5) phase * 4 - 1 else 3 - phase * 4)
            v *= polarity
            if (noise > 0) v += (random.next() % (2 * noise + 1) - noise).toDouble()
            out[i] = v.toInt()
        }
        return out to beats.filter { it < seconds }.map { Math.round(it * rate).toInt() }
    }

    /** Cut a signal into records whose clock advances with the sample count at [rate]. */
    fun records(
        samples: IntArray,
        rate: Double,
        perRecord: Int,
        averageHR: Int = 0,
        contact: Boolean = true,
        kind: EcgRecordKind = EcgRecordKind.R16,
    ): List<EcgRecord> {
        val out = ArrayList<EcgRecord>()
        var i = 0
        var seq = 100L
        while (i + perRecord <= samples.size) {
            val time = 1_000_000.0 + i.toDouble() / rate
            val whole = time.toLong()
            out.add(
                EcgRecord(
                    kind = kind, sequence = seq, strapSeconds = whole,
                    subseconds = ((time - whole.toDouble()) * 32768).toInt(),
                    samples = samples.copyOfRange(i, i + perRecord), sampleFlags = IntArray(perRecord),
                    qualityRaw = 3, contact = contact, unreadableRaw = 0, averageHR = averageHR, liveHR = 0,
                ),
            )
            i += perRecord
            seq += 1
        }
        return out
    }
}

/**
 * Kotlin half of the ECG decode / calibration / detector / quality parity oracle. [EXPECTED] is the Swift
 * output of `EcgParityOracleTests` verbatim. Change both together.
 */
class EcgParityOracleTest {

    private fun f(x: Double?): String = if (x == null) "nil" else BigDecimal(x).setScale(9, RoundingMode.HALF_EVEN).toPlainString()

    private fun fnv(values: List<Int>): String {
        var h = 2_166_136_261L.toInt()
        for (v in values) {
            for (shift in intArrayOf(0, 8, 16, 24)) {
                h = h xor ((v ushr shift) and 0xFF)
                h *= 16_777_619
            }
        }
        return Integer.toHexString(h)
    }

    /** An inner record with pseudo-random slots and status bytes. */
    private fun inner(revision: Int, seed: Long): List<Int> {
        val random = EcgTestSignals.Lcg(seed)
        val r16 = revision == 16
        val b = MutableList(if (r16) Whoop5Ecg.R16_INNER_LENGTH else 228) { 0 }
        for (i in b.indices) b[i] = random.next() and 0xFF
        b[0] = if (r16) 47 else 43
        b[1] = revision
        val count = if (r16) 500 else 100
        b[24] = count and 0xFF
        b[25] = count shr 8
        return b
    }

    private fun line(name: String, r: EcgRecord): String {
        val quality = EcgQuality.score(r)
        return "$name seq=${r.sequence} t=${f(r.time)} n=${r.samples.size} samples=${fnv(r.samples.toList())}" +
            " flags=${fnv(r.sampleFlags.toList())} q=${r.qualityRaw} contact=${r.contact}" +
            " unreadable=${r.unreadableRaw} hr=${r.averageHR}/${r.liveHR} lead=${r.leadsOffCount ?: -1}" +
            " iq=${fnv(r.leadsOffI + r.leadsOffQ)} score=${f(quality.score)}" +
            " issues=${quality.issues.joinToString(",") { it.wire }}"
    }

    private data class Detect(val bpm: Double, val rate: Double, val polarity: Double, val noise: Int)

    private data class Capture(
        val name: String,
        val rate: Double,
        val clock: Double,
        val strapHr: Int,
        val rrBpm: Double,
        val drop: Int,
    )

    private fun report(): String {
        val out = ArrayList<String>()
        for (seed in longArrayOf(1, 99)) {
            out.add(line("r16", EcgRecord.of(Whoop5Ecg.parseR16(inner(16, seed))!!)))
            out.add(line("r17", EcgRecord.of(Whoop5Ecg.parseR17(inner(17, seed))!!)))
        }
        for (c in listOf(
            Detect(40.0, 100.0, 1.0, 40), Detect(72.0, 250.0, -1.0, 120), Detect(110.0, 500.0, 1.0, 40),
            Detect(180.0, 500.0, 1.0, 300), Detect(63.0, 437.0, 1.0, 600),
        )) {
            val signal = EcgTestSignals.ecg(c.bpm, c.rate, 20.0, noise = c.noise, polarity = c.polarity).first
            val beats = EcgBeatDetector.detect(DoubleArray(signal.size) { signal[it].toDouble() }, c.rate)
            var conf = 0.0
            for (v in beats.confidences) conf += v
            var rr = 0.0
            for (v in beats.rrMs) rr += v
            out.add(
                "detect ${c.bpm.toInt()}@${c.rate.toInt()} input=${fnv(signal.toList())}" +
                    " n=${beats.peaks.size} peaks=${fnv(beats.peaks)} conf=${f(conf)} rr=${f(rr)}",
            )
        }
        for (c in listOf(
            Capture("agree", 500.0, 500.0, 66, 66.0, -1), Capture("slow", 250.0, 250.0, 0, 67.0, 7),
            Capture("badclock", 500.0, 400.0, 66, 66.0, -1), Capture("startup", 500.0, 500.0, 66, 66.0, -1),
            Capture("noref", 500.0, 500.0, 0, 0.0, -1),
            Capture("refs", 500.0, 500.0, 66, 90.0, -1),
        )) {
            val signal = EcgTestSignals.ecg(66.0, c.rate, 24.0).first
            val records = EcgTestSignals.records(signal, c.clock, c.rate.toInt(), averageHR = c.strapHr)
                .toMutableList()
            if (c.drop >= 0) records.removeAt(c.drop)
            if (c.name == "startup") {
                // An empty record, a half record and one without contact.
                for ((i, count, contact) in listOf(
                    Triple(0, 0, false), Triple(1, c.rate.toInt() / 2, true), Triple(10, c.rate.toInt(), false),
                )) {
                    val r = records[i]
                    records[i] = r.copy(
                        samples = r.samples.copyOfRange(0, count), sampleFlags = IntArray(count), contact = contact,
                    )
                }
            }
            val rr = if (c.rrBpm > 0) List(20) { 60_000 / c.rrBpm } else emptyList()
            val a = EcgCaptureAnalysis.analyze(records, rr)
            var scores = 0.0
            for (span in a.spans) scores += span.quality.score
            out.add(
                "capture ${c.name} status=${a.calibration.status.wire} rate=${f(a.calibration.rateHz)}" +
                    " conf=${f(a.calibration.confidence)} timing=${f(a.calibration.timingRateHz)}" +
                    " wave=${f(a.calibration.waveformHr)} quality=${f(a.quality)} usable=${f(a.usableSeconds)}" +
                    " beats=${a.beatCount ?: -1} hr=${f(a.meanHr)} peaks=${fnv(a.peaks)} scores=${f(scores)}" +
                    " runs=${a.spans.count { it.startsRun }}",
            )
        }
        return out.joinToString("\n")
    }

    @Test
    fun matchesTheSwiftOracle() {
        assertEquals(EXPECTED, report())
    }

    companion object {
        private val EXPECTED = """
            r16 seq=3808119659 t=3187037435.975555420 n=500 samples=a4462a03 flags=d1081fe6 q=28 contact=false unreadable=49 hr=222/86 lead=182 iq=f15b45bc score=0.000000000 issues=no_contact,low_amplitude,artefact,lead_change
            r17 seq=3808119659 t=3187037435.975555420 n=100 samples=b938b558 flags=ec3e6705 q=28 contact=false unreadable=49 hr=222/86 lead=-1 iq=811c9dc5 score=0.000000000 issues=no_contact,low_amplitude
            r16 seq=1280641512 t=1825771243.816162109 n=500 samples=8fffbd3 flags=db6d7be5 q=112 contact=true unreadable=138 hr=246/65 lead=61 iq=33246d4b score=0.070000000 issues=noise,artefact,lead_change
            r17 seq=1280641512 t=1825771243.816162109 n=100 samples=833f3008 flags=ec3e6705 q=112 contact=true unreadable=138 hr=246/65 lead=-1 iq=811c9dc5 score=0.500000000 issues=noise
            detect 40@100 input=336e8fe3 n=13 peaks=daf456db conf=13.000000000 rr=18000.000000000
            detect 72@250 input=9d45fb8a n=24 peaks=39d5a7bd conf=23.947852107 rr=19168.000000000
            detect 110@500 input=b57832cc n=36 peaks=9d850df2 conf=35.978258968 rr=19090.000000000
            detect 180@500 input=bbd151ba n=58 peaks=c7143bb0 conf=55.638603102 rr=19002.000000000
            detect 63@437 input=2b462267 n=21 peaks=2fae4196 conf=20.400579638 rr=19043.478260870
            capture agree status=calibrated rate=500.000000000 conf=0.995004995 timing=500.000000000 wave=65.934065934 quality=1.000000000 usable=24.000000000 beats=26 hr=65.997888068 peaks=9d791c64 scores=24.000000000 runs=1
            capture slow status=calibrated rate=250.000000000 conf=0.745032547 timing=250.000000000 wave=66.079295154 quality=1.000000000 usable=23.000000000 beats=25 hr=65.990818669 peaks=49fec375 scores=23.000000000 runs=2
            capture badclock status=beats_disagree rate=nil conf=0.000000000 timing=400.000000000 wave=52.747252747 quality=1.000000000 usable=30.000000000 beats=-1 hr=nil peaks=811c9dc5 scores=24.000000000 runs=1
            capture startup status=calibrated rate=500.000000000 conf=0.995004995 timing=500.000000000 wave=65.934065934 quality=0.916666667 usable=21.500000000 beats=24 hr=67.678424938 peaks=6e07a8a9 scores=22.000000000 runs=1
            capture noref status=no_reference rate=nil conf=0.000000000 timing=500.000000000 wave=nil quality=1.000000000 usable=24.000000000 beats=-1 hr=nil peaks=811c9dc5 scores=24.000000000 runs=1
            capture refs status=references_disagree rate=nil conf=0.000000000 timing=500.000000000 wave=nil quality=1.000000000 usable=24.000000000 beats=-1 hr=nil peaks=811c9dc5 scores=24.000000000 runs=1
        """.trimIndent()
    }
}
