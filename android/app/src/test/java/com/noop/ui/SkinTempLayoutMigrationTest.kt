package com.noop.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The literals are the same ones the Swift `HomeSkinTempEcgTests` pins, minus the Apple-only `ecg`. */
class SkinTempLayoutMigrationTest {

    @Test fun unsetLayoutsAreLeftToTheDefaults() {
        assertNull(SkinTempLayoutMigration.migratedKeyMetrics(null))
        assertNull(SkinTempLayoutMigration.migratedKeyMetrics("  "))
        assertNull(SkinTempLayoutMigration.migratedDashboardCards(null))
        assertNull(SkinTempLayoutMigration.migratedDashboardCards(""))
        assertTrue(KeyMetric.SKIN_TEMP in KeyMetricPrefs.decodeEnabled(null))
        assertTrue(DashboardCard.SKIN_TEMP in DashboardCardPrefs.decodeEnabled(null))
    }

    @Test fun savedLayoutsGainSkinTempAtTheEnd() {
        assertEquals("hrv,charge,skinTemp", SkinTempLayoutMigration.migratedKeyMetrics("hrv,charge"))
    }

    @Test fun layoutsThatHaveItAreUnchanged() {
        assertNull(SkinTempLayoutMigration.migratedKeyMetrics("skinTemp,hrv"))
    }

    @Test fun garbledKeyMetricsAreNotRewritten() {
        assertNull(SkinTempLayoutMigration.migratedKeyMetrics("nope"))
    }

    @Test fun defaultsMatchTheSwiftRawValues() {
        assertEquals(
            "charge,effort,rest,hrv,restingHr,bloodOxygen,respiratory,steps,weight,calories,stress,vo2max,skinTemp",
            KeyMetricPrefs.encode(KeyMetric.defaultOrder),
        )
        assertEquals(
            listOf("stress", "fitnessAge", "vitality", "hrv", "restingHr", "skinTemp"),
            DashboardCard.defaultSelection.map { it.raw },
        )
    }
}
