package com.noop.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Test

/** Explore offers both spot HRV sources, each under its own label. Twin of `HrvReadingCatalogTests.swift`. */
class HrvReadingCatalogTest {

    @Test
    fun bothSourcesAreSurfacedAndLabelledApart() {
        assertEquals("manual-hrv", HRV_SNAPSHOT_SOURCE_ID)
        assertEquals("ecg-clasp", HRV_SNAPSHOT_ECG_SOURCE_ID)
        assertEquals(setOf("manual-hrv", "ecg-clasp"), hrvReadingTitles.keys)
        assertNotEquals(hrvReadingTitles["manual-hrv"], hrvReadingTitles["ecg-clasp"])
    }
}
