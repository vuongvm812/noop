package com.noop.analytics

import com.noop.data.EcgCaptureEntity
import com.noop.data.EcgCaptureStore
import com.noop.data.EcgWaveformSampleEntity
import com.noop.data.PpgWaveformSampleEntity
import com.noop.protocol.EcgCaptureAssembler
import com.noop.protocol.Whoop5Ecg
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Twin of the Swift `EcgCaptureAnalyzerTests` and the store-independent cases of `EcgAnalyticsTests`. */
class EcgCaptureAnalyzerTest {
    private val device = "my-whoop"
    private val base = 1_760_000_000L

    internal class FakeStore : EcgCaptureStore {
        val records = ArrayList<EcgWaveformSampleEntity>()
        val captures = ArrayList<EcgCaptureEntity>()

        var rr = emptyList<Double>()
        var recordReads = 0
        var beatWrites = 0

        override suspend fun ecgRecordTimestamps(deviceId: String) = records.map { it.ts }.sorted()
        override suspend fun ecgCaptures(deviceId: String, limit: Int) =
            captures.sortedByDescending { it.startTs }.take(limit)
        override suspend fun ecgWaveformRecords(deviceId: String, from: Long, to: Long): List<EcgWaveformSampleEntity> {
            recordReads += 1
            return records.filter { it.ts in from..to }.sortedBy { it.ts }
        }
        override suspend fun ecgReferenceRr(deviceId: String, from: Long, to: Long) = rr
        var optical = emptyList<PpgWaveformSampleEntity>()
        var subseconds = emptyMap<Long, Int>()
        override suspend fun ecgOpticalSamples(deviceId: String, from: Long, to: Long, limit: Int) =
            optical.filter { it.ts in from..to }.take(limit)
        override suspend fun ecgOpticalSubseconds(deviceId: String, from: Long, to: Long) = subseconds
        override suspend fun saveEcgBeatMetrics(row: EcgCaptureEntity): Boolean {
            val stored = captures.firstOrNull { it.startTs == row.startTs && it.sameBasis(row) } ?: return false
            val next = stored.copy(
                pttMeanMs = row.pttMeanMs, pttSdMs = row.pttSdMs, prMs = row.prMs, qrsMs = row.qrsMs,
                qtMs = row.qtMs, qtcMs = row.qtcMs, pWaveScore = row.pWaveScore,
            )
            if (next == stored) return false
            captures[captures.indexOf(stored)] = next
            beatWrites += 1
            return true
        }
        private fun put(row: EcgCaptureEntity, replacingStartTs: List<Long>) {
            captures.removeAll { it.startTs == row.startTs || it.startTs in replacingStartTs }
            captures.add(row)
        }
        override suspend fun saveDerivedEcgCapture(fresh: EcgCaptureEntity, replacingStartTs: List<Long>): Boolean {
            val replaced = captures.filter { it.startTs == fresh.startTs || it.startTs in replacingStartTs }
                .sortedByDescending { it.startTs }
            val row = EcgCaptureEntity.derived(fresh, replaced) ?: return false
            put(row, replacingStartTs)
            return true
        }
        override suspend fun saveEcgHrv(
            deviceId: String,
            startTs: Long,
            recordCount: Int,
            rmssd: Double,
            sdnn: Double,
            beats: Int,
        ): Boolean {
            val i = captures.indexOfFirst { it.startTs == startTs && it.recordCount == recordCount }
            if (i < 0) return false
            captures[i] = captures[i].copy(hrvRmssd = rmssd, hrvSdnn = sdnn, hrvBeats = beats)
            return true
        }
    }

    private fun inner(
        index: Int,
        samples: IntArray,
        averageHR: Int,
        clock: Long = base + index,
    ): ByteArray {
        val b = ByteArray(Whoop5Ecg.R16_INNER_LENGTH)
        fun put(value: Long, at: Int, bytes: Int) {
            for (i in 0 until bytes) b[at + i] = (value shr (8 * i)).toByte()
        }
        b[0] = 47
        b[1] = 16
        put(1000L + index, 3, 4)
        put(clock, 7, 4)
        b[13] = 3
        b[14] = 0x08
        b[19] = averageHR.toByte()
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

    private fun bank(store: FakeStore, range: IntRange, averageHR: Int = 66) {
        val signal = EcgTestSignals.ecg(66.0, 500.0, 30.0).first
        for (i in range) {
            val part = signal.copyOfRange(i * 500, (i + 1) * 500)
            store.records.add(EcgWaveformSampleEntity(device, base + i, 1000L + i, inner(i, part, averageHR)))
        }
    }

    @Test
    fun refreshIsIdempotentAndGrowsWithLaterRecords() = runBlocking {
        val store = FakeStore()
        bank(store, 0 until 10)
        assertEquals(1, EcgCaptureAnalyzer.refresh(store, device, base + 100))
        assertEquals(10, store.captures.single().recordCount)
        assertEquals(500.0, store.captures.single().sampleRateHz!!, 1.0)
        assertEquals(0, EcgCaptureAnalyzer.refresh(store, device, base + 100))
        bank(store, 10 until 30)
        assertEquals(1, EcgCaptureAnalyzer.refresh(store, device, base + 100))
        assertEquals(30, store.captures.single().recordCount)
        assertEquals(66.0, store.captures.single().meanHr!!, 2.0)
    }

    @Test
    fun laterResultsSurviveAnUnchangedBasisAndAreDroppedWhenItChanges() = runBlocking {
        val store = FakeStore()
        bank(store, 0 until 20)
        EcgCaptureAnalyzer.refresh(store, device, base + 100)
        store.captures[0] = store.captures[0].copy(hrvRmssd = 42.0, rhythmAlertedAt = 123)
        EcgCaptureAnalyzer.refresh(store, device, base + 100)
        assertEquals(42.0, store.captures.single().hrvRmssd!!, 0.0)
        // Still short of the usable seconds a reading needs, so nothing replaces the dropped result.
        bank(store, 20 until 29)
        EcgCaptureAnalyzer.refresh(store, device, base + 100)
        assertNull(store.captures.single().hrvRmssd)
        assertEquals(123L, store.captures.single().rhythmAlertedAt)
    }

    @Test
    fun refreshWritesTheHrvColumnsOfAReadableCapture() = runBlocking {
        val store = FakeStore()
        bank(store, 0 until 30)
        EcgCaptureAnalyzer.refresh(store, device, base + 100)
        val row = store.captures.single()
        assertTrue(row.hrvRmssd != null && row.hrvSdnn != null)
        assertTrue(row.hrvBeats!! >= HrvAnalyzer.MIN_BEATS)
    }

    @Test
    fun aRowFromAnOlderAnalysisVersionGetsHrvOnTheNextRefresh() = runBlocking {
        val store = FakeStore()
        bank(store, 0 until 30)
        EcgCaptureAnalyzer.refresh(store, device, base + 100)
        val current = store.captures.single()
        store.captures[0] = current.copy(
            analysisVersion = 1, hrvRmssd = null, hrvSdnn = null, hrvBeats = null, rhythmAlertedAt = 123,
        )
        assertEquals(1, EcgCaptureAnalyzer.refresh(store, device, base + 100))
        assertNotNull(store.captures.single().hrvRmssd)
        assertEquals(current.copy(rhythmAlertedAt = 123), store.captures.single())
    }

    @Test
    fun uncalibratedStoresNoBeatsAndAPrunedHeadKeepsTheStoredCapture() = runBlocking {
        val store = FakeStore()
        bank(store, 0 until 10, averageHR = 0)
        EcgCaptureAnalyzer.refresh(store, device, base + 100)
        val row = store.captures.single()
        assertNull(row.sampleRateHz)
        assertNull(row.beatCount)
        assertNull(row.meanHr)
        assertEquals(EcgRateStatus.NO_REFERENCE.wire, row.rateStatus)
        store.records.removeAll { it.ts < base + 4 }
        assertEquals(0, EcgCaptureAnalyzer.refresh(store, device, base + 100))
        assertEquals(10, store.captures.single().recordCount)
    }

    @Test
    fun lateReferenceRrCalibratesWithinTheRetryWindowOnly() = runBlocking {
        val end = base + 9
        for ((now, retried) in listOf(
            end + EcgCaptureAnalyzer.RETRY_SECONDS to true,
            end + EcgCaptureAnalyzer.RETRY_SECONDS + 1 to false,
        )) {
            val store = FakeStore()
            bank(store, 0 until 10, averageHR = 0)
            EcgCaptureAnalyzer.refresh(store, device, base + 100)
            assertEquals(EcgRateStatus.NO_REFERENCE.wire, store.captures.single().rateStatus)
            store.rr = List(20) { 60_000.0 / 66.0 }
            assertEquals(if (retried) 1 else 0, EcgCaptureAnalyzer.refresh(store, device, now))
            assertEquals(retried, store.captures.single().sampleRateHz != null)
        }
    }

    @Test
    fun irregularTimingIsStoredAndNotRetried() = runBlocking {
        val store = FakeStore()
        for (i in 0 until 20) {
            val clock = base + if (i < 10) 0L else 2L * (i - 9)
            store.records.add(
                EcgWaveformSampleEntity(device, base + i, 1000L + i, inner(i, IntArray(500), 66, clock)),
            )
        }
        assertNotRetried(store, EcgRateStatus.IRREGULAR_TIMING)
    }

    @Test
    fun tooFewBeatsIsStoredAndNotRetried() = runBlocking {
        val store = FakeStore()
        for (i in 0 until 10) {
            store.records.add(EcgWaveformSampleEntity(device, base + i, 1000L + i, inner(i, IntArray(500), 66)))
        }
        assertNotRetried(store, EcgRateStatus.TOO_FEW_BEATS)
    }

    private suspend fun assertNotRetried(store: FakeStore, status: EcgRateStatus) {
        assertEquals(1, EcgCaptureAnalyzer.refresh(store, device, base + 100))
        assertEquals(status.wire, store.captures.single().rateStatus)
        assertEquals(0, EcgCaptureAnalyzer.refresh(store, device, base + 100))
        assertEquals(1, store.recordReads)
    }

    @Test
    fun onlyTheFirstRecordsOfALongCaptureAreAnalysed() = runBlocking {
        val store = FakeStore()
        val count = EcgCaptureAnalyzer.MAX_RECORDS + 5
        for (i in 0 until count) {
            store.records.add(EcgWaveformSampleEntity(device, base + i, 1000L + i, inner(i, IntArray(500), 0)))
        }
        EcgCaptureAnalyzer.refresh(store, device, base + 1_000)
        val row = store.captures.single()
        assertEquals(count, row.recordCount)
        assertEquals(EcgCaptureAnalyzer.MAX_RECORDS * 500, row.sampleCount)
    }

    @Test
    fun assemblerSplitsOnGapsLongerThanTheLimit() {
        assertEquals(listOf(0 until 3, 3 until 4), EcgCaptureAssembler.groups(listOf(10L, 11L, 21L, 32L)))
        assertTrue(EcgCaptureAssembler.groups(emptyList()).isEmpty())
    }

    @Test
    fun detectorRecoversManyHeartRates() {
        for (rate in listOf(100.0, 250.0, 500.0)) {
            for (bpm in listOf(40.0, 55.0, 70.0, 90.0, 120.0, 150.0, 180.0)) {
                val signal = EcgTestSignals.ecg(bpm, rate, 30.0).first
                val beats = EcgBeatDetector.detect(DoubleArray(signal.size) { signal[it].toDouble() }, rate)
                val hr = EcgRateCalibrator.medianHr(beats.rrMs, 3)
                assertNotNull("$bpm @ $rate", hr)
                assertEquals("$bpm @ $rate", bpm, hr!!, bpm * 0.03)
            }
        }
    }
}
