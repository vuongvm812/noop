package com.noop.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Pure-logic coverage for the Today section-order persistence (#today-layout): default order, encode/decode
 * round-trip, reorder, and the never-hide "insert missing section at its default position" invariant. No
 * Android context — these are the pure functions the editor + Today render rely on. Mirrors the macOS
 * TodayLayoutPrefs tests.
 */
class TodayLayoutPrefsTest {

    @Test
    fun emptyOrUnset_yieldsDefaultOrder() {
        assertEquals(TodaySection.defaultOrder, TodayLayoutPrefs.decodeOrder(null))
        assertEquals(TodaySection.defaultOrder, TodayLayoutPrefs.decodeOrder(""))
        assertEquals(TodaySection.defaultOrder, TodayLayoutPrefs.decodeOrder("   "))
    }

    @Test
    fun encodeDecode_roundTripsAReorderedList() {
        val reordered = listOf(
            TodaySection.HEART_RATE, TodaySection.HERO, TodaySection.YOUR_CARDS,
            TodaySection.LIVE_SESSION, TodaySection.SYNTHESIS, TodaySection.KEY_METRICS,
            TodaySection.WORKOUTS, TodaySection.RECOVERY_VITALS, TodaySection.WHAT_AFFECTS, TodaySection.JOURNAL,
            TodaySection.MENSTRUAL_CYCLE, TodaySection.SUPPLEMENTS, TodaySection.TOMORROW_CHARGE, TodaySection.ADDED_CARDS,
        )
        val encoded = TodayLayoutPrefs.encode(reordered)
        assertEquals(
            "heartRate,hero,yourCards,liveSession,synthesis,keyMetrics,workouts,recoveryVitals,whatAffects,journal,menstrualCycle,supplements,tomorrowCharge,addedCards",
            encoded,
        )
        assertEquals(reordered, TodayLayoutPrefs.decodeOrder(encoded))
    }

    /** The v1 upgrade path: an order saved by the FIRST cut (6 sections — no hero/liveSession, which were
     *  pinned then) must surface the two new sections at the TOP (their default position), not teleport
     *  them to the bottom of the user's saved order. */
    @Test
    fun decode_savedOrderFromFirstCut_insertsHeroAndSessionAtTheirDefaultPosition() {
        val firstCut = "synthesis,keyMetrics,workouts,heartRate,recoveryVitals,yourCards"
        assertEquals(
            listOf(
                TodaySection.HERO, TodaySection.LIVE_SESSION,
                TodaySection.SYNTHESIS, TodaySection.TOMORROW_CHARGE, TodaySection.KEY_METRICS, TodaySection.WORKOUTS,
                TodaySection.HEART_RATE, TodaySection.RECOVERY_VITALS, TodaySection.WHAT_AFFECTS, TodaySection.YOUR_CARDS,
                TodaySection.MENSTRUAL_CYCLE, TodaySection.JOURNAL, TodaySection.SUPPLEMENTS, TodaySection.ADDED_CARDS,
            ),
            TodayLayoutPrefs.decodeOrder(firstCut),
        )
    }

    @Test
    fun decode_insertsAnyMissingSectionAtItsDefaultPositionRelativeToSaved_neverHides() {
        // A saved order that omits WORKOUTS + YOUR_CARDS (and the newer hero/liveSession) must still
        // surface all of them, each before the first saved section that follows it in the default order.
        val partial = "heartRate,synthesis,keyMetrics,recoveryVitals"
        val decoded = TodayLayoutPrefs.decodeOrder(partial)
        assertEquals(TodaySection.entries.size, decoded.size)
        assertEquals(
            listOf(
                // hero(0), liveSession(1), workouts(4) all precede heartRate(5) in default order, so all
                // insert before the saved heartRate, in default order among themselves:
                TodaySection.HERO, TodaySection.LIVE_SESSION, TodaySection.TOMORROW_CHARGE, TodaySection.WORKOUTS,
                TodaySection.HEART_RATE, TodaySection.SYNTHESIS, TodaySection.KEY_METRICS,
                TodaySection.RECOVERY_VITALS, TodaySection.WHAT_AFFECTS,
                TodaySection.YOUR_CARDS, TodaySection.MENSTRUAL_CYCLE, TodaySection.JOURNAL,
                TodaySection.SUPPLEMENTS, TodaySection.ADDED_CARDS,
            ),
            decoded,
        )
    }

    @Test
    fun decode_dropsUnknownTokensAndCollapsesDuplicates() {
        val messy = "yourCards,BOGUS,yourCards,heartRate, ,heartRate"
        val decoded = TodayLayoutPrefs.decodeOrder(messy)
        assertEquals(TodaySection.entries.size, decoded.size)
        assertEquals(
            listOf(
                // Every missing section's default index precedes yourCards(8), so each inserts before it,
                // accumulating in default order; the saved yourCards→heartRate order is preserved at the end.
                TodaySection.HERO, TodaySection.LIVE_SESSION, TodaySection.SYNTHESIS, TodaySection.TOMORROW_CHARGE,
                TodaySection.KEY_METRICS, TodaySection.WORKOUTS, TodaySection.RECOVERY_VITALS,
                TodaySection.WHAT_AFFECTS, TodaySection.YOUR_CARDS, TodaySection.HEART_RATE,
                TodaySection.MENSTRUAL_CYCLE, TodaySection.JOURNAL, TodaySection.SUPPLEMENTS, TodaySection.ADDED_CARDS,
            ),
            decoded,
        )
    }

    @Test
    fun allJunk_yieldsDefaultOrder() {
        assertEquals(TodaySection.defaultOrder, TodayLayoutPrefs.decodeOrder("nope,,zzz"))
    }

    @Test
    fun hiddenSections_areExplicitReversibleAndDeduplicated() {
        val hidden = TodayLayoutPrefs.decodeHidden("workouts,BOGUS,workouts,journal")
        assertEquals(listOf(TodaySection.WORKOUTS, TodaySection.JOURNAL), hidden)
        assertEquals("workouts,journal", TodayLayoutPrefs.encodeHidden(hidden))
    }

    @Test
    fun visibleOrder_filtersHiddenWithoutChangingSavedOrder() {
        val order = "heartRate,hero,yourCards,liveSession,synthesis,keyMetrics,workouts,recoveryVitals,journal"
        assertEquals(
            listOf(
                TodaySection.TOMORROW_CHARGE, TodaySection.HEART_RATE, TodaySection.WHAT_AFFECTS, TodaySection.YOUR_CARDS, TodaySection.LIVE_SESSION,
                TodaySection.SYNTHESIS, TodaySection.KEY_METRICS, TodaySection.RECOVERY_VITALS,
                TodaySection.MENSTRUAL_CYCLE, TodaySection.JOURNAL, TodaySection.SUPPLEMENTS, TodaySection.ADDED_CARDS,
            ),
            TodayLayoutPrefs.visibleOrder(order, "hero,workouts"),
        )
        assertEquals(TodaySection.entries.size, TodayLayoutPrefs.decodeOrder(order).size)
    }

    @Test
    fun newOrPreviouslyMissingSections_defaultToVisible() {
        val visible = TodayLayoutPrefs.visibleOrder(
            "synthesis,keyMetrics,workouts,heartRate,recoveryVitals,yourCards",
            "workouts",
        )
        assertEquals(true, TodaySection.JOURNAL in visible)
    }

    /** #33: a layout saved before the Supplements section existed surfaces it right after the journal
     *  widget (its default slot), visible, without disturbing the rest of the saved order. Twin of the
     *  Swift test. */
    @Test
    fun supplements_insertsAfterJournalForASavedOrderThatPredatesIt() {
        val saved = "journal,hero,liveSession,synthesis,keyMetrics,workouts,heartRate,recoveryVitals,yourCards,menstrualCycle,addedCards"
        assertEquals(
            listOf(
                // TOMORROW_CHARGE (default 3) and WHAT_AFFECTS (default 8) also predate this saved order; each lands
                // before the first saved section with a later default index, which is the leading journal (11).
                TodaySection.TOMORROW_CHARGE, TodaySection.WHAT_AFFECTS,
                TodaySection.JOURNAL, TodaySection.HERO, TodaySection.LIVE_SESSION, TodaySection.SYNTHESIS,
                TodaySection.KEY_METRICS, TodaySection.WORKOUTS, TodaySection.HEART_RATE,
                TodaySection.RECOVERY_VITALS, TodaySection.YOUR_CARDS, TodaySection.MENSTRUAL_CYCLE,
                TodaySection.SUPPLEMENTS, TodaySection.ADDED_CARDS,
            ),
            TodayLayoutPrefs.decodeOrder(saved),
        )
        assertTrue(TodaySection.SUPPLEMENTS in TodayLayoutPrefs.visibleOrder(saved, "journal"))
        assertEquals(listOf(TodaySection.SUPPLEMENTS), TodayLayoutPrefs.decodeHidden("supplements"))
    }

    /** defaultOrder must cover EVERY entry: the never-hide merge sorts by default index, so an entry
     *  missing from the default order could otherwise be dropped or mis-sorted. Twin of the Swift test. */
    @Test
    fun defaultOrderCoversEveryEntry() {
        assertEquals(TodaySection.entries.toSet(), TodaySection.defaultOrder.toSet())
        assertEquals(TodaySection.entries.size, TodaySection.defaultOrder.size)
    }

    @Test
    fun sectionRawKeysAreStableAndUnique() {
        val raws = TodaySection.entries.map { it.raw }
        assertEquals("raw keys must be unique (they're the persisted identity)", raws.size, raws.toSet().size)
        // Pin the exact wire strings — they cross the .noopbak boundary and must match macOS byte-for-byte.
        assertEquals(
            listOf(
                "hero", "liveSession", "synthesis", "tomorrowCharge", "keyMetrics",
                "workouts", "heartRate", "recoveryVitals", "whatAffects", "yourCards", "menstrualCycle", "journal",
                "supplements", "addedCards",
            ),
            raws,
        )
    }

    /** #57: the #42 `stress` section is retired (its value moved to a Key Metrics tile). A saved order or
     *  hidden set that still carries it decodes as if it were absent, and `stripRetired` removes it.
     *  Twin of the Swift `testRetiredStressSectionIsDroppedAndStripped`. */
    @Test
    fun retiredStressSection_isDroppedAndStripped() {
        assertEquals(null, TodaySection.fromRaw("stress"))
        val saved = "hero,liveSession,synthesis,keyMetrics,workouts,heartRate,stress,recoveryVitals,yourCards,menstrualCycle,journal,supplements,addedCards"
        assertEquals(TodaySection.defaultOrder, TodayLayoutPrefs.decodeOrder(saved))
        assertEquals(listOf(TodaySection.JOURNAL), TodayLayoutPrefs.decodeHidden("stress,journal"))
        assertEquals(
            "hero,liveSession,synthesis,keyMetrics,workouts,heartRate,recoveryVitals,yourCards,menstrualCycle,journal,supplements,addedCards",
            TodayLayoutPrefs.stripRetired(saved),
        )
        assertEquals("", TodayLayoutPrefs.stripRetired("stress"))
        assertEquals("journal,hero", TodayLayoutPrefs.stripRetired("journal, stress ,hero"))
    }

    /** #57: a customised Key Metrics layout gains the Stress tile (unless the old Stress card was hidden)
     *  and VO₂max, once. Twin of the Swift `testKeyMetricsMigrationAddsStressAndVo2`. */
    @Test
    fun keyMetricsMigration_addsStressAndVo2() {
        assertEquals(null, KeyMetricPrefs.migratedForStressVo2("", ""))
        assertEquals(null, KeyMetricPrefs.migratedForStressVo2(null, null))
        assertEquals("charge,hrv,stress,vo2max", KeyMetricPrefs.migratedForStressVo2("charge,hrv", ""))
        assertEquals("charge,hrv,vo2max", KeyMetricPrefs.migratedForStressVo2("charge,hrv", "journal,stress"))
        assertEquals(null, KeyMetricPrefs.migratedForStressVo2("vo2max,stress", ""))
        assertEquals(null, KeyMetricPrefs.migratedForStressVo2("bogus", ""))
        assertEquals(listOf(KeyMetric.STRESS, KeyMetric.VO2MAX, KeyMetric.SKIN_TEMP), KeyMetric.defaultOrder.takeLast(3))
        assertEquals("stress", KeyMetric.STRESS.raw)
        assertEquals("vo2max", KeyMetric.VO2MAX.raw)
    }
}
