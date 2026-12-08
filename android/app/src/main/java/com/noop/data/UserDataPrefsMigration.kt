package com.noop.data

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

/**
 * Moves the user data that lived in SharedPreferences into the v45 tables, so a `.noopbak` carries it.
 * Swift twin: WhoopStore `UserDataMigration`.
 *
 * Runs whenever a legacy key is present rather than once behind a flag, so a restored pre-v45 database
 * still receives what this install holds. A key is removed only after its values are stored, and a value
 * that does not parse keeps its key.
 */
object UserDataPrefsMigration {
    const val CAFFEINE_PREFS = "noop_prefs"
    const val LEGACY_CAFFEINE_ENTRY = "noop.caffeineIntakes"
    const val SUGGESTION_PREFS = "noop_auto_workout_prefs"
    const val SUGGESTION_KEY = "workouts.autoDetectDismissed"

    /** The first Room schema with the tables; an older database has nowhere to hold this data. */
    const val FIRST_SCHEMA = 45

    suspend fun run(context: Context, dao: UserDataDao = WhoopDatabase.get(context).userDataDao()) {
        val caffeine = context.getSharedPreferences(CAFFEINE_PREFS, Context.MODE_PRIVATE)
        caffeine.getString(LEGACY_CAFFEINE_ENTRY, null)?.let { raw ->
            val rows = parseCaffeine(raw) ?: return@let
            if (rows.isNotEmpty()) dao.upsertCaffeine(rows)
            caffeine.edit().remove(LEGACY_CAFFEINE_ENTRY).apply()
        }
        val suggestions = context.getSharedPreferences(SUGGESTION_PREFS, Context.MODE_PRIVATE)
        suggestions.getStringSet(SUGGESTION_KEY, null)?.toSet()?.let { tokens ->
            dao.addDismissedSuggestions(parseSuggestions(tokens))
            suggestions.edit().remove(SUGGESTION_KEY).apply()
        }
    }

    /**
     * The reverse of [run], for a restore that replaces the database with one older than [FIRST_SCHEMA]:
     * the rows go back into the legacy keys, beside anything still waiting there, so [run] moves them into
     * the restored database after the restart.
     */
    internal fun stash(context: Context, caffeine: List<CaffeineIntakeRow>, suggestions: List<DismissedSuggestion>) {
        if (caffeine.isNotEmpty()) {
            val prefs = context.getSharedPreferences(CAFFEINE_PREFS, Context.MODE_PRIVATE)
            val waiting = prefs.getString(LEGACY_CAFFEINE_ENTRY, null)?.let(::parseCaffeine).orEmpty()
            val arr = JSONArray()
            for (row in (waiting + caffeine).associateBy { it.id }.values) {
                arr.put(JSONObject().put("id", row.id).put("at", row.ts).putOpt("mg", row.mg))
            }
            prefs.edit().putString(LEGACY_CAFFEINE_ENTRY, arr.toString()).commit()
        }
        if (suggestions.isNotEmpty()) {
            val prefs = context.getSharedPreferences(SUGGESTION_PREFS, Context.MODE_PRIVATE)
            val waiting = prefs.getStringSet(SUGGESTION_KEY, null).orEmpty()
            prefs.edit()
                .putStringSet(SUGGESTION_KEY, waiting + suggestions.map { "${it.startTs}:${it.endTs}" })
                .commit()
        }
    }

    /** The legacy `[{id, at, mg}]` blob, or null when it is not that. */
    internal fun parseCaffeine(raw: String): List<CaffeineIntakeRow>? = runCatching {
        val arr = JSONArray(raw)
        (0 until arr.length()).mapNotNull { i ->
            val o = arr.optJSONObject(i) ?: return@mapNotNull null
            val at = o.optLong("at", Long.MIN_VALUE)
            if (at == Long.MIN_VALUE) return@mapNotNull null
            CaffeineIntakeRow(
                id = o.optString("id", UUID.randomUUID().toString()),
                ts = at,
                mg = if (o.has("mg") && !o.isNull("mg")) o.optDouble("mg") else null,
            )
        }
    }.getOrNull()

    /** "startSec:endSec" tokens; a malformed or empty span is dropped. */
    internal fun parseSuggestions(tokens: Set<String>): List<DismissedSuggestion> = tokens.mapNotNull { t ->
        val parts = t.split(":")
        val start = parts.getOrNull(0)?.toLongOrNull()
        val end = parts.getOrNull(1)?.toLongOrNull()
        if (parts.size != 2 || start == null || end == null || end <= start) null
        else DismissedSuggestion(start, end)
    }
}
