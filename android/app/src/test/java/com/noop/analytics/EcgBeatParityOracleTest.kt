package com.noop.analytics

import org.junit.Assert.assertEquals
import org.junit.Test
import java.util.Locale

/** Synthetic ECG and optical signals built from polynomials only. Swift twin: `EcgBeatSignals`. */
internal object EcgBeatSignals {
    const val PULSE_RISE = 0.16
    const val PULSE_DECAY = 0.45

    private var state = 0L

    fun seed(value: Long) {
        state = value
    }

    fun lcg(): Int {
        state = (state * 1_103_515_245L + 12_345L) % 2_147_483_648L
        return (state shr 16).toInt()
    }

    private fun bump(t: Double, centre: Double, half: Double): Double {
        val u = (t - centre) / half
        if (u <= -1 || u >= 1) return 0.0
        val v = 1 - u * u
        return v * v
    }

    fun beatTimes(bpm: Double, seconds: Double, seed: Long): List<Double> {
        seed(seed)
        val out = ArrayList<Double>()
        var t = 0.6
        while (t < seconds - 0.8) {
            out.add(t)
            t += 60.0 / bpm * (0.96 + (lcg() % 81).toDouble() / 1000.0)
        }
        return out
    }

    fun ecg(
        beats: List<Double>,
        rate: Double,
        seconds: Double,
        pAmplitude: Double,
        noise: Int,
        seed: Long,
    ): EcgStretch {
        seed(seed)
        val n = (rate * seconds).toInt()
        val out = DoubleArray(n)
        var first = 0
        for (i in 0 until n) {
            val t = i.toDouble() / rate
            while (first < beats.size && beats[first] < t - 0.6) first += 1
            var v = 0.0
            var k = first
            while (k < beats.size && beats[k] < t + 0.4) {
                val d = t - beats[k]
                v += pAmplitude * bump(d, -0.16, 0.05)
                v += -100 * bump(d, -0.025, 0.012)
                v += 1000 * bump(d, 0.0, 0.02)
                v += -200 * bump(d, 0.028, 0.016)
                v += 300 * bump(d, 0.26, 0.10)
                k += 1
            }
            if (noise > 0) v += (lcg() % (2 * noise + 1) - noise).toDouble()
            out[i] = v
        }
        return EcgStretch(out, beats.map { (it * rate + 0.5).toInt() })
    }

    private fun smoothstep(u: Double): Double = u * u * (3 - 2 * u)

    fun optical(
        beats: List<Double>,
        delay: Double,
        seconds: Int,
        phase: Double,
        noise: Int,
        seed: Long,
    ): List<EcgOpticalWindow> {
        seed(seed)
        val onsets = beats.map { it + delay - PULSE_RISE / 6 }
        return (0 until seconds).map { second ->
            val values = DoubleArray(25) { i ->
                val t = second.toDouble() + phase + i.toDouble() / 25.0
                var level = 0.0
                for (onset in onsets) {
                    val d = t - onset
                    if (d <= 0 || d >= PULSE_RISE + PULSE_DECAY) continue
                    level += if (d < PULSE_RISE) {
                        smoothstep(d / PULSE_RISE)
                    } else {
                        1 - smoothstep((d - PULSE_RISE) / PULSE_DECAY)
                    }
                }
                val jitter = lcg() % (2 * noise + 1) - noise
                400_000 - 3_000 * level + jitter.toDouble()
            }
            EcgOpticalWindow(second.toDouble() + phase, values, 1)
        }
    }
}

/** Kotlin half of the parity oracle. [EXPECTED] is the output of `EcgBeatParityOracleTests.swift`. */
class EcgBeatParityOracleTest {
    private fun f(x: Double?) = x?.let { String.format(Locale.US, "%.9f", it) } ?: "nil"
    private fun i(x: Int?) = x?.toString() ?: "nil"

    private data class Morph(val name: String, val bpm: Double, val rate: Double, val p: Double, val noise: Int)

    private data class Pat(val name: String, val bpm: Double, val delay: Double, val phase: Double, val noise: Int)

    private fun report(): String {
        val out = ArrayList<String>()
        for (c in listOf(
            Morph("sinus", 66.0, 500.0, 150.0, 8), Morph("fast", 110.0, 500.0, 150.0, 8),
            Morph("slow", 48.0, 250.0, 120.0, 20), Morph("nop", 75.0, 437.0, 0.0, 30),
            Morph("noisy", 72.0, 500.0, 150.0, 250),
        )) {
            val beats = EcgBeatSignals.beatTimes(c.bpm, 30.0, 7)
            val signal = EcgBeatSignals.ecg(beats, c.rate, 30.0, c.p, c.noise, 11)
            val m = EcgMorphologyAnalyzer.analyze(listOf(signal), c.rate)
            if (m == null) {
                out.add("morph ${c.name} nil")
                continue
            }
            var area = 0.0
            for (v in m.template) area += v * v
            val q = m.fiducials
            out.add(
                "morph ${c.name} used=${m.beatsUsed}/${m.beatsConsidered} r=${m.rIndex} n=${m.template.size}" +
                    " area=${f(area / 1e6)} fid=${i(q.pOnset)},${i(q.pPeak)},${i(q.pOffset)},${i(q.qrsOnset)}" +
                    ",${i(q.qrsOffset)},${i(q.tPeak)},${i(q.tOffset)} pr=${f(m.prMs)} qrs=${f(m.qrsMs)}" +
                    " qt=${f(m.qtMs)} qtcB=${f(m.qtcBazettMs)} qtcF=${f(m.qtcFridericiaMs)}" +
                    " p=${f(m.pWaveScore)}",
            )
        }
        for (c in listOf(
            Pat("short", 60.0, 0.15, 0.1, 10), Pat("mid", 72.0, 0.25, 0.5625, 10),
            Pat("long", 90.0, 0.38, 0.875, 40), Pat("far", 60.0, 0.6, 0.3, 10),
            Pat("noise", 70.0, 0.25, 0.4, 2_500),
        )) {
            val beats = EcgBeatSignals.beatTimes(c.bpm, 60.0, 5)
            val rr = (1 until beats.size).map { (beats[it] - beats[it - 1]) * 1000 }
            val windows = EcgBeatSignals.optical(beats, c.delay, 60, c.phase, c.noise, 13)
            val r = EcgPulseArrival.analyze(beats, rr, windows)
            out.add(
                "pat ${c.name} status=${r.status.wire} rate=${f(r.opticalRateHz)} mean=${f(r.meanMs)}" +
                    " sd=${f(r.sdMs)} beats=${r.beatsUsed}/${r.beatsEligible}",
            )
        }
        return out.joinToString("\n")
    }

    @Test
    fun matchesTheSwiftOutput() {
        assertEquals(EXPECTED, report())
    }

    private companion object {
        val EXPECTED = listOf(
            "morph sinus used=32/32 r=175 n=517 area=10.624794643 fid=70,95,121,155,200,305,353 pr=170.000000000 qrs=90.000000000 qt=396.000000000 qtcB=414.665369209 qtcF=408.347818499 p=1.000000000",
            "morph fast used=53/53 r=175 n=379 area=14.443660524 fid=nil,97,121,155,200,305,355 pr=nil qrs=90.000000000 qt=400.000000000 qtcB=541.331961961 qtcF=489.398285722 p=1.000000000",
            "morph slow used=23/23 r=87 n=262 area=5.479854768 fid=34,47,60,77,99,152,176 pr=172.000000000 qrs=88.000000000 qt=396.000000000 qtcB=354.761240443 qtcF=368.006795660 p=1.000000000",
            "morph nop used=36/36 r=152 n=414 area=9.377067621 fid=nil,nil,nil,135,173,266,308 pr=nil qrs=86.956521739 qt=395.881006865 qtcB=442.355429774 qtcF=426.287368130 p=0.000000000",
            "morph noisy used=35/35 r=175 n=487 area=10.500527537 fid=70,95,118,156,200,306,354 pr=172.000000000 qrs=88.000000000 qt=396.000000000 qtcB=433.622851080 qtcF=420.700636463 p=1.000000000",
            "pat short status=measured rate=25.000000000 mean=150.798598300 sd=1.187186783 beats=59/59",
            "pat mid status=measured rate=25.000000000 mean=250.736925997 sd=1.065489093 beats=71/71",
            "pat long status=measured rate=25.000000000 mean=380.914801053 sd=2.360966604 beats=87/87",
            "pat far status=too_few_beats rate=25.000000000 mean=nil sd=nil beats=0/59",
            "pat noise status=inconsistent rate=25.000000000 mean=nil sd=nil beats=54/69",
        ).joinToString("\n")
    }
}
