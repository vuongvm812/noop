package com.noop.ui

import android.content.Context

/**
 * One-time insertion of the Skin Temp tile and card into layouts saved before they became defaults. An
 * unset layout already reads the defaults and is left alone. The flag is set on the first run, so an item
 * the user removes afterwards stays removed.
 *
 * Twin of the Swift `SkinTempEcgLayoutMigration`, which also adds the Apple-only `ecg` card.
 */
object SkinTempLayoutMigration {
    private const val KEY_MIGRATED = "today.migratedSkinTempEcg"
    private const val KEY_METRICS = "today.keyMetrics"
    private const val KEY_CARDS = "today.dashboardCards"

    /** The Key Metrics string a customised layout should hold, or null when nothing changes. */
    fun migratedKeyMetrics(raw: String?): String? {
        // Not decodeEnabled: its fallback would rewrite a garbled saved value with the default order.
        val enabled = raw.orEmpty().split(",").mapNotNull { KeyMetric.fromRaw(it.trim()) }.distinct()
        if (enabled.isEmpty() || KeyMetric.SKIN_TEMP in enabled) return null
        return KeyMetricPrefs.encode(enabled + KeyMetric.SKIN_TEMP)
    }

    /** The Your Cards string a customised layout should hold, or null when nothing changes. */
    fun migratedDashboardCards(raw: String?): String? {
        if (raw.isNullOrBlank()) return null
        val enabled = DashboardCardPrefs.decodeEnabled(raw)
        if (DashboardCard.SKIN_TEMP in enabled) return null
        return DashboardCardPrefs.encode(enabled + DashboardCard.SKIN_TEMP)
    }

    fun run(context: Context) {
        val prefs = NoopPrefs.of(context)
        if (prefs.getBoolean(KEY_MIGRATED, false)) return
        val edit = prefs.edit()
        migratedKeyMetrics(prefs.getString(KEY_METRICS, null))?.let { edit.putString(KEY_METRICS, it) }
        migratedDashboardCards(prefs.getString(KEY_CARDS, null))?.let { edit.putString(KEY_CARDS, it) }
        edit.putBoolean(KEY_MIGRATED, true).apply()
    }
}
