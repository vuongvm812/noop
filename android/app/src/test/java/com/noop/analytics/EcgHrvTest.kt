package com.noop.analytics

import com.noop.protocol.EcgRecord
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Locale

/** Kotlin half of the ECG HRV parity oracle. The expected text is the output of `EcgHrvTests.swift`. */
class EcgHrvTest {

    private fun f(x: Double) = String.format(Locale.US, "%.9f", x)

    private fun line(name: String, outcome: EcgHrv.Outcome): String = when (outcome) {
        is EcgHrv.Outcome.Refused -> "$name refused=${outcome.reason.raw}"
        is EcgHrv.Outcome.Value -> outcome.reading.let { r ->
            "$name rmssd=${f(r.rmssd)} sdnn=${f(r.sdnn)} hr=${f(r.meanHr)} beats=${r.beats} usable=${f(r.usableSeconds)}"
        }
    }

    private class Case(val name: String, val n: Int, val ectopic: Int, val stretch: Int, val usable: Double)

    private fun series(n: Int, jitter: Int, ectopic: Int, stretch: Int, seed: Long): Pair<List<Double>, List<Boolean>> {
        val random = EcgTestSignals.Lcg(seed)
        val rr = ArrayList<Double>()
        val follows = ArrayList<Boolean>()
        for (i in 0 until n) {
            var v = (800 + random.next() % (2 * jitter + 1) - jitter).toDouble()
            if (ectopic > 0 && i % ectopic == ectopic - 1) v *= 0.5
            if (stretch > 0 && (i / stretch) % 2 == 1) v += 90
            rr.add(v)
            follows.add(i > 0 && !(stretch > 0 && i % stretch == 0))
        }
        return rr to follows
    }

    private fun report(): String {
        val out = ArrayList<String>()
        for (c in listOf(
            Case("steady", 70, 0, 0, 60.0), Case("ectopic", 70, 9, 0, 60.0), Case("stretches", 70, 0, 12, 60.0),
            Case("few", 19, 0, 0, 60.0), Case("short", 70, 0, 0, 29.9),
        )) {
            val (rr, follows) = series(c.n, 30, c.ectopic, c.stretch, 11)
            out.add(line(c.name, EcgHrv.fromIntervals(rr, follows, c.usable)))
        }
        val (rr, follows) = series(70, 30, 0, 0, 11)
        val noisy = rr.mapIndexed { i, v -> if (i < 40) 100.0 else v }
        out.add(line("noisy", EcgHrv.fromIntervals(noisy, follows, 60.0)))
        for ((name, strapHr) in listOf("capture" to 66, "uncalibrated" to 0)) {
            val signal = EcgTestSignals.ecg(bpm = 66.0, rate = 500.0, seconds = 70.0, noise = 120)
            val records = EcgTestSignals.records(signal.first, 500.0, 500, strapHr).toMutableList()
            for (i in listOf(30, 31)) {
                records[i] = records[i].copy(contact = false)
            }
            val analysis = EcgCaptureAnalysis.analyze(records, emptyList())
            out.add("$name rr=${analysis.rrMs.size} breaks=${analysis.rrFollows.count { !it }}")
            out.add(line(name, EcgHrv.compute(analysis)))
        }
        return out.joinToString("\n")
    }

    @Test
    fun matchesTheSharedOracle() {
        assertEquals(EXPECTED, report())
    }

    @Test
    fun claspCaveatSaysItIsNotOvernightHrv() {
        val caveat = SpotHrvReading.caveatFor(SpotHrvReading.Source.ECG_CLASP)
        assertEquals(
            "From the ECG clasp. This is a 60 s spot reading, not comparable to overnight HRV. " +
                "Compare it only with other clasp readings taken seated, still, and at a similar time of day. " +
                "It is not a medical measurement.",
            caveat,
        )
        assertTrue(caveat.contains("not comparable to overnight HRV"))
    }

    private companion object {
        val EXPECTED = """
steady rmssd=24.579064970 sdnn=16.766333466 hr=74.982593327 beats=70 usable=60.000000000
ectopic rmssd=25.202813696 sdnn=16.164334638 hr=74.893009986 beats=63 usable=60.000000000
stretches rmssd=25.009373243 sdnn=49.051038193 hr=71.098471383 beats=70 usable=60.000000000
few refused=too_few_beats
short refused=too_little_signal
noisy refused=too_noisy
capture rr=73 breaks=2
capture rmssd=2.027973386 sdnn=1.203748584 hr=65.999638358 beats=73 usable=68.000000000
uncalibrated rr=0 breaks=0
uncalibrated refused=uncalibrated
        """.trimIndent()
    }
}
