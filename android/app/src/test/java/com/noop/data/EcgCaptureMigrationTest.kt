package com.noop.data

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** The additive v45 -> v46 migration (`ecgCapture`), twin of the Swift `v52-ecg-capture`. */
class EcgCaptureMigrationTest {

    @Test
    fun migrationIsAdditiveAndSpans45To46() {
        val sql = WhoopDatabase.ECG_CAPTURE_MIGRATION_SQL.single()
        assertTrue(sql.startsWith("CREATE TABLE IF NOT EXISTS `ecgCapture`"))
        assertEquals(45, WhoopDatabase.MIGRATION_45_46.startVersion)
        assertEquals(46, WhoopDatabase.MIGRATION_45_46.endVersion)
    }

    @Test
    fun migrationColumnsFollowTheEntityFieldOrder() {
        val columns = Regex("`(\\w+)` (?:TEXT|INTEGER|REAL)")
            .findAll(WhoopDatabase.ECG_CAPTURE_MIGRATION_SQL.single())
            .map { it.groupValues[1] }.toList()
        val fields = EcgCaptureEntity::class.java.declaredFields
            .map { it.name }.filter { it != "Companion" && !it.startsWith("$") }
        assertEquals(fields, columns)
    }
}
