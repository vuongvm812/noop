package com.noop.data

import com.noop.protocol.RrSourceChannel
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.lang.reflect.Proxy

/** The repository's ECG capture reads and writes, through a Proxy [WhoopDao] with no DB. */
class EcgCaptureRepositoryTest {

    private fun dao(handler: (String, Array<Any?>) -> Any?): WhoopDao =
        Proxy.newProxyInstance(WhoopDao::class.java.classLoader, arrayOf(WhoopDao::class.java)) { _, m, args ->
            handler(m.name, args ?: emptyArray())
        } as WhoopDao

    private fun reference(standard: List<Int>, historical: List<Int>): List<Double> = runBlocking {
        val repo = WhoopRepository(
            dao { name, args ->
                check(name == "ecgReferenceRr") { name }
                if (args[3] == RrSourceChannel.WHOOP5_STANDARD.code) standard else historical
            },
        )
        repo.ecgReferenceRr("d", 0, 10)
    }

    private fun doubles(values: List<Int>) = values.map { it.toDouble() }

    @Test
    fun referenceRrComesFromOneChannel() {
        val enough = List(8) { 900 }
        val other = List(12) { 800 }
        assertEquals(doubles(enough), reference(enough, other))

        // Too few plausible standard intervals; all rows of the chosen channel are returned.
        val short = List(7) { 900 } + 100
        val history = other + 5_000
        assertEquals(doubles(history), reference(short, history))

        // Neither has enough: the most plausible intervals win, a tie goes to standard.
        assertEquals(doubles(List(5) { 800 }), reference(List(3) { 900 }, List(5) { 800 }))
        assertEquals(doubles(listOf(270, 2000)), reference(listOf(270, 2000), listOf(800, 800)))
        assertEquals(emptyList<Double>(), reference(emptyList(), emptyList()))
    }

    private fun capture(startTs: Long, records: Int, alertedAt: Long? = null) = EcgCaptureEntity(
        deviceId = "d", startTs = startTs, endTs = startTs + records - 1, recordCount = records,
        sampleCount = records * 500, sampleRateHz = null, rateConfidence = 0.0, rateStatus = "no_reference",
        quality = 1.0, usableSeconds = 0.0, beatCount = null, meanHr = null, rhythmAlertedAt = alertedAt,
        analysisVersion = 1,
    )

    @Test
    fun derivedSaveMergesSupersededRowsAndSkipsNoChange() = runBlocking {
        val stored = sortedMapOf(10L to capture(10, 5, alertedAt = 50), 20L to capture(20, 3, alertedAt = 90))
        var writes = 0
        val repo = WhoopRepository(
            dao { name, args ->
                when (name) {
                    "ecgCapturesAt" -> (args[1] as List<*>).let { starts ->
                        stored.values.filter { it.startTs in starts }.sortedByDescending { it.startTs }
                    }
                    "deleteEcgCapture" -> { stored.remove(args[1] as Long); Unit }
                    "upsertEcgCapture" -> {
                        val row = args[0] as EcgCaptureEntity
                        stored[row.startTs] = row
                        writes += 1
                        Unit
                    }
                    else -> error(name)
                }
            },
        )
        assertTrue(repo.saveDerivedEcgCapture(capture(10, 14), listOf(10L, 20L)))
        assertEquals(listOf(capture(10, 14, alertedAt = 90)), stored.values.toList())
        assertFalse(repo.saveDerivedEcgCapture(capture(10, 14), listOf(10L)))
        assertEquals(1, writes)
    }

    @Test
    fun hrvWriteReportsWhetherARowStillMatched() = runBlocking {
        val calls = mutableListOf<List<Any?>>()
        var matching = 1
        val repo = WhoopRepository(
            dao { name, args ->
                check(name == "updateEcgHrv") { name }
                calls.add(args.take(6))
                matching
            },
        )
        assertTrue(repo.saveEcgHrv("d", 10, 60, 31.5, 40.0, 58))
        assertTrue(repo.saveEcgHrv("d", 10, 60, 31.5, 40.0, 58))
        matching = 0
        assertFalse(repo.saveEcgHrv("d", 10, 61, 31.5, 40.0, 58))
        assertEquals(listOf<Any?>("d", 10L, 60, 31.5, 40.0, 58), calls.first())
        assertEquals(calls[0], calls[1])
    }

    /** One write carries a derived row's pulse and morphology; what it could not compute is kept. */
    @Test
    fun mergeLetsFreshPulseAndMorphologyWinAndKeepsTheRest() {
        val plain = capture(10, 10).copy(analysisVersion = 3)
        val old = plain.copy(pttMeanMs = 200.0, pttSdMs = 5.0, prMs = 160.0, hrvRmssd = 30.0)
        val fresh = plain.copy(prMs = 170.0, qrsMs = 90.0)
        val row = EcgCaptureEntity.merged(fresh, old)
        assertEquals(
            listOf(200.0, 5.0, 170.0, 90.0, null, 30.0),
            listOf(row.pttMeanMs, row.pttSdMs, row.prMs, row.qrsMs, row.qtMs, row.hrvRmssd),
        )
        val dropped = EcgCaptureEntity.merged(fresh.copy(analysisVersion = 4), old)
        assertEquals(listOf(null, 170.0, null), listOf(dropped.pttMeanMs, dropped.prMs, dropped.hrvRmssd))
    }

    @Test
    fun rhythmSaveNeedsTheSameBasisAndSkipsNoChange() = runBlocking {
        var stored = capture(10, 5, alertedAt = 50)
        var writes = 0
        val repo = WhoopRepository(
            dao { name, args ->
                when (name) {
                    "ecgCapturesAt" -> listOf(stored)
                    "upsertEcgCapture" -> { stored = args[0] as EcgCaptureEntity; writes += 1; Unit }
                    else -> error(name)
                }
            },
        )
        val basis = stored
        assertTrue(repo.saveEcgRhythm(basis, "sinus", 0.9, "rr-1"))
        assertFalse(repo.saveEcgRhythm(basis, "sinus", 0.9, "rr-1"))
        assertFalse(repo.saveEcgRhythm(capture(10, 6), "possibleAfib", 1.0, "rr-1"))
        assertEquals(1, writes)
        assertEquals("sinus", stored.rhythmClass)
        assertEquals(50L, stored.rhythmAlertedAt)
    }
}
