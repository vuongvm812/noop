package com.noop.analytics

import com.noop.data.EcgWaveformSampleEntity
import com.noop.data.PpgWaveformSampleEntity
import com.noop.data.StreamPersistence
import com.noop.protocol.EcgRecord
import com.noop.protocol.Whoop5Ecg
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The glue between the capture pass and the two analyses. Same signals and expected values as the Swift
 * `EcgBeatMetricsTests`.
 */
class EcgBeatMetricsTest {
    private val device = "my-whoop"
    private val base = 1_760_000_000L

    private fun inner(index: Int, samples: IntArray, ticks: Int): ByteArray {
        val b = ByteArray(Whoop5Ecg.R16_INNER_LENGTH)
        fun put(value: Long, at: Int, bytes: Int) {
            for (i in 0 until bytes) b[at + i] = (value shr (8 * i)).toByte()
        }
        b[0] = 47
        b[1] = 16
        put(1000L + index, 3, 4)
        put(base + index, 7, 4)
        put(ticks.toLong(), 11, 2)
        b[13] = 3
        b[14] = 0x08
        b[19] = 66
        put(samples.size.toLong(), 24, 2)
        for ((i, s) in samples.withIndex()) {
            val raw = s and 0x3FFFF
            val o = 26 + i * 3
            b[o] = (raw shr 16).toByte()
            b[o + 1] = (raw shr 8).toByte()
            b[o + 2] = raw.toByte()
        }
        return b
    }

    /** [ticks] shifts a record's clock; the records in [artefacts] swing across the converter's span. */
    private fun bankEcg(
        store: EcgCaptureAnalyzerTest.FakeStore,
        beats: List<Double>,
        seconds: Int,
        ticks: Map<Int, Int> = emptyMap(),
        artefacts: Set<Int> = emptySet(),
    ) {
        val ecg = EcgBeatSignals.ecg(beats, 500.0, seconds.toDouble(), 150.0, 10, 4).samples
        val signal = IntArray(ecg.size) { (ecg[it] * 10).toInt() }
        val rails = IntArray(500) { if (it % 2 == 0) 100_000 else -100_000 }
        for (i in 0 until seconds) {
            val part = if (i in artefacts) rails else signal.copyOfRange(i * 500, (i + 1) * 500)
            store.records.add(
                EcgWaveformSampleEntity(device, base + i, 1000L + i, inner(i, part, ticks[i] ?: 0)),
            )
        }
    }

    private fun window(ts: Long, deltas: List<Int>, baseCode: Long?) =
        PpgWaveformSampleEntity(device, ts, StreamPersistence.packPpgSamples(deltas), 1, baseCode)

    private fun bankOptical(
        store: EcgCaptureAnalyzerTest.FakeStore,
        beats: List<Double>,
        seconds: Int,
        timed: Boolean = true,
    ) {
        val phase = 0.4375
        val windows = EcgBeatSignals.optical(beats, 0.24, seconds, phase, 5, 6)
        store.optical = windows.mapIndexed { i, w ->
            val codes = w.values.map { it.toInt() }
            window(base + i, (1 until codes.size).map { codes[it] - codes[it - 1] }, codes[0].toLong())
        }
        store.subseconds =
            if (timed) store.optical.associate { it.ts to (phase * 32_768).toInt() } else emptyMap()
    }

    private fun analysis(store: EcgCaptureAnalyzerTest.FakeStore) = EcgCaptureAnalysis.analyze(
        store.records.mapNotNull { EcgRecord.fromStoredR16(it.record) },
        emptyList(),
    )

    private suspend fun status(store: EcgCaptureAnalyzerTest.FakeStore) =
        EcgBeatMetrics.pulseArrival(store, store.captures.single(), analysis(store)).status

    private fun beats(seconds: Int) = EcgBeatSignals.beatTimes(66.0, seconds.toDouble(), 3)

    @Test
    fun thePassWritesPulseAndMorphologyWithTheRow() = runBlocking {
        val store = EcgCaptureAnalyzerTest.FakeStore()
        bankEcg(store, beats(60), 60)
        bankOptical(store, beats(60), 60)
        EcgCaptureAnalyzer.refresh(store, device, base + 100)
        val row = store.captures.single()
        assertEquals(240.886482826, row.pttMeanMs!!, 1e-5)
        assertEquals(1.063953641, row.pttSdMs!!, 1e-5)
        assertEquals(172.0, row.prMs!!, 1e-5)
        assertEquals(90.0, row.qrsMs!!, 1e-5)
        assertEquals(396.0, row.qtMs!!, 1e-5)
        assertEquals(408.198677573, row.qtcMs!!, 1e-5)
        assertEquals(1.0, row.pWaveScore!!, 1e-5)
        // Nothing is left for a second write that the app could die before.
        assertEquals(0, store.beatWrites)
    }

    @Test
    fun theRetryStoresPulseArrivalWhenOpticalArrives() = runBlocking {
        val store = EcgCaptureAnalyzerTest.FakeStore()
        bankEcg(store, beats(60), 60)
        EcgCaptureAnalyzer.refresh(store, device, base + 100)
        assertNotNull(store.captures.single().qrsMs)
        assertNull(store.captures.single().pttMeanMs)

        bankOptical(store, beats(60), 60)
        // Too old to be retried.
        EcgCaptureAnalyzer.refresh(store, device, base + 59 + EcgCaptureAnalyzer.RETRY_SECONDS + 1)
        assertNull(store.captures.single().pttMeanMs)
        EcgCaptureAnalyzer.refresh(store, device, base + 200)
        assertEquals(240.886482826, store.captures.single().pttMeanMs!!, 1e-5)
        assertNotNull(store.captures.single().qrsMs)
        assertEquals(1, store.beatWrites)

        // A measured capture is settled: its records are not read again.
        val reads = store.recordReads
        EcgCaptureAnalyzer.refresh(store, device, base + 200)
        assertEquals(reads, store.recordReads)
    }

    @Test
    fun windowsStoredWithoutTheirSubsecondAreRefused() = runBlocking {
        val store = EcgCaptureAnalyzerTest.FakeStore()
        bankEcg(store, beats(40), 40)
        bankOptical(store, beats(40), 40, timed = false)
        EcgCaptureAnalyzer.refresh(store, device, base + 100)
        assertNull(store.captures.single().pttMeanMs)
        assertEquals(EcgPulseArrivalStatus.NO_SUBSECOND, status(store))
    }

    @Test
    fun stretchesAndBeatTimesSkipUnusableRecords() {
        val store = EcgCaptureAnalyzerTest.FakeStore()
        bankEcg(store, beats(30), 30, artefacts = setOf(10))
        val analysis = analysis(store)
        val stretches = EcgBeatMetrics.stretches(analysis)
        assertEquals(listOf(5_000, 9_500), stretches.map { it.samples.size })
        assertEquals(listOf(11, 20), stretches.map { it.peaks.size })
        val wall = List(30) { (base + it).toDouble() }
        val times = EcgBeatMetrics.rTimes(analysis, wall)!!
        assertEquals(stretches.sumOf { it.peaks.size }, times.size)
        assertEquals(0.6, times.first() - base, 1e-5)
        assertEquals(28.836, times.last() - base, 1e-5)
        assertFalse(times.any { it >= base + 10 && it < base + 11 })
        assertEquals(0, EcgBeatMetrics.rTimes(analysis, emptyList())!!.size)
        val strayed = wall.mapIndexed { i, t -> if (i == 20) t + 0.1 else t }
        assertNull(EcgBeatMetrics.rTimes(analysis, strayed))
    }

    @Test
    fun anEcgRecordClockThatStraysIsRefused() = runBlocking {
        // 524 ticks is the 16 ms real captures reach; 3277 is 100 ms.
        for ((ticks, expected) in listOf(
            524 to EcgPulseArrivalStatus.MEASURED,
            3_277 to EcgPulseArrivalStatus.IRREGULAR_TIMING,
        )) {
            val store = EcgCaptureAnalyzerTest.FakeStore()
            bankEcg(store, beats(60), 60, ticks = mapOf(20 to ticks))
            bankOptical(store, beats(60), 60)
            EcgCaptureAnalyzer.refresh(store, device, base + 100)
            assertEquals("$ticks", expected, status(store))
            val row = store.captures.single()
            assertEquals(expected == EcgPulseArrivalStatus.MEASURED, row.pttMeanMs != null)
            assertNotNull(row.qrsMs)
        }
    }

    @Test
    fun opticalRowsThatCannotBeUsedAreNotReportedAsAbsent() = runBlocking {
        val store = EcgCaptureAnalyzerTest.FakeStore()
        bankEcg(store, beats(30), 30)
        EcgCaptureAnalyzer.refresh(store, device, base + 100)
        assertEquals(EcgPulseArrivalStatus.NO_OPTICAL, status(store))
        val flat = List(24) { 1 }
        val saturated = flat.mapIndexed { i, d -> if (i == 3) Short.MAX_VALUE.toInt() else d }
        store.optical = listOf(
            window(base + 1, flat, null),
            window(base + 2, saturated, 400_000),
            window(base + 3, listOf(1, 2), 400_000),
        )
        store.subseconds = store.optical.associate { it.ts to 0 }
        assertEquals(EcgPulseArrivalStatus.TOO_FEW_WINDOWS, status(store))
    }

    @Test
    fun opticalWindowsArePlacedByTheirSubsecond() {
        val stored = listOf(window(base, List(24) { 1 }, 400_000), window(base + 1, List(24) { 1 }, 400_000))
        val (windows, untimed) = EcgBeatMetrics.opticalWindows(stored, mapOf(base to 16_384))
        assertFalse(untimed)
        assertEquals(base + 0.5, windows.single().time, 1e-6)
        assertEquals(25, windows.single().values.size)
        assertEquals(400_000.0, windows.single().values.first(), 0.0)
        assertEquals(400_024.0, windows.single().values.last(), 0.0)
        assertEquals(1, windows.single().burst)
        // A word outside one second is not a sub-second.
        val (none, allUntimed) = EcgBeatMetrics.opticalWindows(stored, mapOf(base to 32_768))
        assertTrue(none.isEmpty())
        assertTrue(allUntimed)
    }
}
