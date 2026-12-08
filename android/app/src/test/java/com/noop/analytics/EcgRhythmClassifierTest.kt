package com.noop.analytics

import com.noop.data.EcgCaptureEntity
import com.noop.data.EcgRhythmStore
import com.noop.data.EcgWaveformSampleEntity
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Twin of the Swift `EcgRhythmTests`; the oracle literals come from the Swift classifier built with swiftc. */
class EcgRhythmClassifierTest {
    private var state = 0L

    private fun lcg(): Int {
        state = (state * 1_103_515_245L + 12_345L) % 2_147_483_648L
        return (state shr 16).toInt()
    }

    private fun regular(n: Int, seed: Long): List<Double> {
        state = seed
        return List(n) { 850.0 + (lcg() % 31 - 15).toDouble() }
    }

    private fun irregular(n: Int, seed: Long): List<Double> {
        state = seed
        return List(n) { 450.0 + (lcg() % 600).toDouble() }
    }

    private fun ectopy(n: Int, every: Int): List<Double> {
        val out = regular(n, 3).toMutableList()
        var i = 4
        while (i + 1 < n) {
            out[i] = 520.0
            out[i + 1] = 1150.0
            i += every
        }
        return out
    }

    private fun bigeminy(n: Int) = List(n) { if (it % 2 == 0) 620.0 else 1080.0 }

    /** A premature beat, its pause and one normal beat, repeated. */
    private fun trigeminy(n: Int) = List(n) { listOf(620.0, 1080.0, 850.0)[it % 3] }

    /** Two premature beats in a row, then the pause. */
    private fun couplets(n: Int, every: Int): List<Double> {
        val out = regular(n, 3).toMutableList()
        var i = 4
        while (i + 2 < n) {
            out[i] = 520.0
            out[i + 1] = 520.0
            out[i + 2] = 1200.0
            i += every
        }
        return out
    }

    private fun classify(
        stretches: List<List<Double>>,
        usable: Double = 60.0,
        calibrated: Boolean = true,
        pWave: Double? = null,
    ) = EcgRhythmClassifier.classify(stretches, usable, calibrated, pWave)

    private data class Case(
        val stretches: List<List<Double>>,
        val rhythm: EcgRhythmClass,
        val reason: EcgRhythmReason,
        val confidence: Double,
        val values: List<Double>,
    )

    @Test
    fun parityOracle() {
        val cases = listOf(
            Case(
                listOf(regular(60, 7)), EcgRhythmClass.SINUS, EcgRhythmReason.NONE, 0.99998049954966539,
                listOf(
                    60.0, 850.64999999999998, 0.013767371286735938, -2.6516562009060465, 0.62068965517241381,
                    1.1054561474810769, 0.0, 0.83914942744656063, 0.0,
                ),
            ),
            Case(
                listOf(irregular(70, 11)), EcgRhythmClass.POSSIBLE_AFIB, EcgRhythmReason.NONE, 0.98173391074401406,
                listOf(
                    57.0, 827.87719298245611, 0.2951023359244459, -0.62019935229724243, 0.71111111111111114,
                    1.2386909406294817, 0.8448545856737355, 1.0188603150192537, 0.18571428571428572,
                ),
            ),
            Case(
                listOf(ectopy(66, 7)), EcgRhythmClass.INCONCLUSIVE, EcgRhythmReason.ECTOPY, 0.0,
                listOf(
                    48.0, 848.66666666666663, 0.013790544817656764, -2.6493219282271419, 0.5357142857142857,
                    1.026574992008948, 0.055384599250020393, 1.0526537121783379, 0.27272727272727271,
                ),
            ),
            Case(
                listOf(bigeminy(60)), EcgRhythmClass.INCONCLUSIVE, EcgRhythmReason.ECTOPY, 0.0,
                listOf(
                    56.0, 866.42857142857144, 0.5309150865622424, -2.6700351101007369, 1.0, 0.0,
                    0.31537738182592157, 0.0, 0.066666666666666666,
                ),
            ),
            Case(
                listOf(irregular(14, 5), listOf(3000.0, 200.0), irregular(40, 9), regular(25, 2)),
                EcgRhythmClass.SINUS, EcgRhythmReason.NONE, 0.90644528590331896,
                listOf(
                    69.0, 812.8115942028985, 0.21837211681748847, -2.2727159117637781, 0.69090909090909092,
                    0.93283195388526507, 0.76248448217754761, 0.89366323908632739, 0.12658227848101267,
                ),
            ),
        )
        for (case in cases) {
            val result = classify(case.stretches)
            assertEquals(case.rhythm, result.rhythm)
            assertEquals(case.reason, result.reason)
            assertEquals(case.confidence, result.confidence, 0.0)
            val f = result.features!!
            assertEquals(case.values, listOf(f.beats.toDouble(), f.meanRrMs) + f.vector)
        }
        assertEquals(
            listOf(
                -6.9077552789821368, -0.69314718055994529, 0.0, 0.69314718055994529, 2.3025850929940455,
                6.7495798440162611,
            ),
            listOf(0.001, 0.5, 1.0, 2.0, 10.0, 853.7).map { EcgRhythmClassifier.logarithm(it) },
        )
        assertEquals(
            listOf(4.248354255291595e-18, 0.036883167401240015, 1.0, 2.0137527074704771, 148.41315910257663,
                2.3538526683701962e+17),
            listOf(-50.0, -3.3, 0.0, 0.7, 5.0, 50.0).map { EcgRhythmClassifier.exponential(it) },
        )
    }

    @Test
    fun trigeminyAndCoupletsAreNeverCalledAfib() {
        assertNotEquals(EcgRhythmClass.POSSIBLE_AFIB, classify(listOf(trigeminy(60))).rhythm)
        for (every in 5..20) {
            assertNotEquals(EcgRhythmClass.POSSIBLE_AFIB, classify(listOf(couplets(70, every))).rhythm)
        }
    }

    @Test
    fun gatesPrematureBeatsAndPWaves() {
        val afib = listOf(irregular(70, 11))
        assertEquals(EcgRhythmReason.UNCALIBRATED, classify(afib, calibrated = false).reason)
        assertEquals(EcgRhythmReason.TOO_SHORT, classify(afib, usable = 29.9).reason)
        assertEquals(EcgRhythmReason.TOO_FEW_BEATS, classify(emptyList()).reason)
        assertEquals(EcgRhythmReason.NOISY, classify(listOf(regular(40, 1) + List(10) { 100.0 })).reason)
        assertEquals(EcgRhythmReason.HEART_RATE, classify(listOf(regular(80, 1).map { it * 0.4 })).reason)
        for (every in 5..20) assertNotEquals(EcgRhythmClass.POSSIBLE_AFIB, classify(listOf(ectopy(70, every))).rhythm)
        assertEquals(EcgRhythmReason.P_WAVES_SEEN, classify(afib, pWave = 0.9).reason)
        assertEquals(EcgRhythmClass.POSSIBLE_AFIB, classify(afib, pWave = 0.1).rhythm)
        assertEquals("rr-1+p", classify(afib, pWave = 0.1).modelVersion)
    }

    /** The veto against the app's own P-wave scorer, not a hand-picked score. */
    @Test
    fun thePWaveScorerHoldsBackOnlyAnIrregularReadingWithPWaves() {
        fun read(intervals: List<Double>, pWave: Boolean): Pair<Double, EcgRhythmResult> {
            val samples = DoubleArray(60 * 500)
            fun bump(centre: Double, half: Double, height: Double) {
                val lo = maxOf(0, ((centre - half) * 500).toInt())
                val hi = minOf(samples.size, ((centre + half) * 500).toInt() + 1)
                for (i in lo until maxOf(lo, hi)) {
                    val d = (i / 500.0 - centre) / half
                    if (d > -1 && d < 1) samples[i] += height * (1 - d * d)
                }
            }
            val peaks = ArrayList<Int>()
            val used = ArrayList<Double>()
            var at = 0.5
            for (interval in intervals) {
                if (at >= 59.5) break
                if (pWave) bump(at - 0.17, 0.05, 150.0)
                bump(at - 0.035, 0.015, -150.0)
                bump(at, 0.025, 1200.0)
                bump(at + 0.035, 0.015, -250.0)
                bump(at + 0.25, 0.08, 250.0)
                if (peaks.isNotEmpty()) used.add((Math.round(at * 500) - peaks.last()) * 2.0)
                peaks.add(Math.round(at * 500).toInt())
                at += interval / 1000
            }
            var seed = 7L
            for (i in samples.indices) {
                seed = (seed * 1_103_515_245L + 12_345L) % 2_147_483_648L
                samples[i] += ((seed shr 16) % 41 - 20).toDouble()
            }
            val score = EcgMorphologyAnalyzer.analyze(listOf(EcgStretch(samples, peaks)), 500.0)!!.pWaveScore
            return score to classify(listOf(used), pWave = score)
        }
        val (sinusScore, sinus) = read(regular(90, 7), pWave = true)
        assertTrue(sinusScore >= EcgRhythmClassifier.P_WAVE_VETO)
        assertEquals(EcgRhythmClass.SINUS, sinus.rhythm)

        val (afibScore, afib) = read(irregular(90, 11), pWave = false)
        assertTrue(afibScore < EcgMorphologyAnalyzer.MIN_P_WAVE_SCORE_FOR_PR)
        assertEquals(EcgRhythmClass.POSSIBLE_AFIB, afib.rhythm)

        val (waveScore, withWaves) = read(irregular(90, 11), pWave = true)
        assertTrue(waveScore >= EcgRhythmClassifier.P_WAVE_VETO)
        assertEquals(EcgRhythmReason.P_WAVES_SEEN, withWaves.reason)
    }

    private class Store : EcgRhythmStore {
        val captures = ArrayList<EcgCaptureEntity>()
        var writes = 0
        var timestamps = emptyList<Long>()
        override suspend fun ecgRecordTimestamps(deviceId: String) = timestamps
        override suspend fun ecgCaptures(deviceId: String, limit: Int) = captures.toList()
        override suspend fun ecgWaveformRecords(deviceId: String, from: Long, to: Long) =
            emptyList<EcgWaveformSampleEntity>()
        override suspend fun ecgReferenceRr(deviceId: String, from: Long, to: Long) = emptyList<Double>()
        override suspend fun saveDerivedEcgCapture(fresh: EcgCaptureEntity, replacingStartTs: List<Long>) = false
        override suspend fun saveEcgHrv(
            deviceId: String,
            startTs: Long,
            recordCount: Int,
            rmssd: Double,
            sdnn: Double,
            beats: Int,
        ) = false
        override suspend fun ecgOpticalSamples(deviceId: String, from: Long, to: Long, limit: Int) =
            emptyList<com.noop.data.PpgWaveformSampleEntity>()
        override suspend fun ecgOpticalSubseconds(deviceId: String, from: Long, to: Long) = emptyMap<Long, Int>()
        override suspend fun saveEcgBeatMetrics(row: EcgCaptureEntity) = false
        override suspend fun saveEcgRhythm(
            basis: EcgCaptureEntity,
            rhythmClass: String,
            confidence: Double,
            modelVersion: String,
        ): Boolean {
            captures[0] = captures[0].copy(
                rhythmClass = rhythmClass, rhythmConfidence = confidence, rhythmModelVersion = modelVersion,
            )
            writes += 1
            return true
        }
    }

    @Test
    fun refreshClassifiesOnlyWithConsent() = runBlocking {
        val row = EcgCaptureEntity(
            deviceId = "d", startTs = 1, endTs = 20, recordCount = 20, sampleCount = 10_000, sampleRateHz = 500.0,
            rateConfidence = 1.0, rateStatus = "calibrated", quality = 1.0, usableSeconds = 20.0, beatCount = 22,
            meanHr = 66.0, analysisVersion = EcgCaptureAnalysis.ANALYSIS_VERSION,
        )
        val store = Store().apply {
            captures.add(row)
            timestamps = (1L..20L).toList()
        }
        EcgCaptureAnalyzer.refresh(store, "d", now = 100)
        assertEquals(0, store.writes)
        assertNull(store.captures[0].rhythmClass)
        EcgCaptureAnalyzer.refreshWithRhythm(store, "d", now = 100)
        assertEquals(1, store.writes)
        assertEquals("unreadable", store.captures[0].rhythmClass)
    }

    @Test
    fun passWritesOnceAndLeavesAPrunedCaptureAlone() = runBlocking {
        val row = EcgCaptureEntity(
            deviceId = "d", startTs = 1, endTs = 60, recordCount = 60, sampleCount = 30_000, sampleRateHz = null,
            rateConfidence = 0.0, rateStatus = "no_reference", quality = 1.0, usableSeconds = 0.0, beatCount = null,
            meanHr = null, analysisVersion = 1,
        )
        val store = Store().apply { captures.add(row) }
        assertEquals(1, EcgRhythmPass.run(store, "d"))
        assertEquals("unreadable", store.captures[0].rhythmClass)
        assertEquals(0, EcgRhythmPass.run(store, "d"))

        // Calibrated, but retention has dropped the records: nothing is written.
        store.captures[0] = row.copy(sampleRateHz = 500.0, usableSeconds = 60.0, rateStatus = "calibrated")
        assertEquals(0, EcgRhythmPass.run(store, "d"))
        assertNull(store.captures[0].rhythmClass)
        assertEquals(1, store.writes)
    }
}
