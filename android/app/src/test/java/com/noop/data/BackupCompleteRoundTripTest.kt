package com.noop.data

import android.app.AlarmManager
import android.content.Context
import android.content.SharedPreferences
import android.net.Uri
import androidx.sqlite.db.SupportSQLiteDatabase
import androidx.test.platform.app.InstrumentationRegistry
import com.noop.ai.AiKeyStore
import com.noop.ai.AiProvider
import com.noop.alarm.SmartAlarmStore
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowAlarmManager
import java.io.File

/**
 * The `.noopbak` carries everything: a real Room database with a row in EVERY table, plus every flat
 * preference the whitelist maps, goes through export → wipe → restore and comes back unchanged. Swift
 * twin: `BackupCompleteRoundTripTests`.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class BackupCompleteRoundTripTest {

    private val context: Context = InstrumentationRegistry.getInstrumentation().targetContext
    private val backup = File(context.cacheDir, "full.noopbak")

    /** Off the main thread, where the app calls both. */
    private fun <T> background(block: () -> T): T = runBlocking(Dispatchers.IO) { block() }

    private fun export() = background { DataBackup.exportTo(context, Uri.fromFile(backup)) }

    private fun restore() = background { DataBackup.importFrom(context, Uri.fromFile(backup)) }

    private fun db(): SupportSQLiteDatabase = WhoopDatabase.get(context).openHelper.writableDatabase

    private val files = (BackupSettingsBridge.PREFS.map { it.file } + "noop_prefs" + "noop_auto_workout_prefs")
        .distinct()

    private fun prefs(file: String) = context.getSharedPreferences(file, Context.MODE_PRIVATE)

    @After
    fun wipe() {
        WhoopDatabase.close()
        context.deleteDatabase(WhoopDatabase.DB_NAME)
        files.forEach { prefs(it).edit().clear().commit() }
        backup.delete()
    }

    private fun rows(sql: String): List<String> = db().query(sql).use { c ->
        buildList {
            while (c.moveToNext()) {
                add((0 until c.columnCount).joinToString("|") { i ->
                    val value = if (c.getType(i) == android.database.Cursor.FIELD_TYPE_BLOB) {
                        c.getBlob(i).joinToString(",")
                    } else {
                        c.getString(i)
                    }
                    "${c.getColumnName(i)}=$value"
                })
            }
        }
    }

    private fun tables(): List<String> = rows(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' " +
            "AND name NOT IN ('android_metadata', 'room_master_table') ORDER BY name",
    ).map { it.removePrefix("name=") }

    private fun seedEveryTable() {
        db().execSQL("PRAGMA foreign_keys = OFF")
        for (table in tables()) {
            val columns = db().query("PRAGMA table_info(`$table`)").use { c ->
                buildList { while (c.moveToNext()) add(c.getString(1) to c.getString(2).uppercase()) }
            }
            val names = columns.joinToString { "`${it.first}`" }
            val values = columns.joinToString { (name, type) ->
                when {
                    "INT" in type || "BOOL" in type -> "1"
                    "REAL" in type -> "1.5"
                    "BLOB" in type -> "x'010203'"
                    else -> "'seed-$name'"
                }
            }
            db().execSQL("INSERT OR REPLACE INTO `$table` ($names) VALUES ($values)")
        }
        db().execSQL("PRAGMA foreign_keys = ON")
    }

    private fun dump(): Map<String, List<String>> =
        tables().associateWith { rows("SELECT * FROM `$it`").sorted() }

    private fun seedPrefs() {
        for (pref in BackupSettingsBridge.PREFS) {
            val editor = prefs(pref.file).edit()
            when (pref.type) {
                BackupSettingsBridge.PrefType.INT -> editor.putInt(pref.key, 7)
                BackupSettingsBridge.PrefType.STRING -> editor.putString(pref.key, "value-${pref.key}")
                BackupSettingsBridge.PrefType.BOOLEAN,
                BackupSettingsBridge.PrefType.INVERTED_BOOLEAN,
                -> editor.putBoolean(pref.key, true)
                BackupSettingsBridge.PrefType.LONG -> editor.putLong(pref.key, 1_700_000_000L)
                BackupSettingsBridge.PrefType.FLOAT -> editor.putFloat(pref.key, 1.5f)
                BackupSettingsBridge.PrefType.STRING_SET -> editor.putStringSet(pref.key, setOf("2", "3"))
            }
            if (pref.canonical == "coach.shareCategories") editor.putString(pref.key, "")
            editor.commit()
        }
    }

    private fun mappedPrefs(): Map<String, Any?> =
        BackupSettingsBridge.PREFS.associate { it.canonical to prefs(it.file).all[it.key] }

    @Test
    fun everyTableAndSettingSurvivesExportWipeRestore() {
        seedEveryTable()
        seedPrefs()
        val before = dump()
        before.forEach { (table, rows) -> assertFalse("$table was not seeded", rows.isEmpty()) }
        val prefsBefore = mappedPrefs()

        export()
        wipeLive()
        val result = restore()

        assertEquals(DataBackup.ImportResult.NeedsRestart, result)
        assertEquals(before, dump())
        assertEquals(prefsBefore, mappedPrefs())
    }

    private fun wipeLive() {
        WhoopDatabase.close()
        context.deleteDatabase(WhoopDatabase.DB_NAME)
        files.forEach { prefs(it).edit().clear().commit() }
    }

    @Test
    fun prefsDataStillWaitingMovesIntoTheBackup() = runBlocking {
        prefs("noop_prefs").edit()
            .putString(UserDataPrefsMigration.LEGACY_CAFFEINE_ENTRY, """[{"id":"a","at":1700000000,"mg":80}]""")
            .commit()
        prefs("noop_auto_workout_prefs").edit()
            .putStringSet(UserDataPrefsMigration.SUGGESTION_KEY, setOf("10:20", "bad"))
            .commit()
        db()
        export()
        wipeLive()
        restore()

        val dao = WhoopDatabase.get(context).userDataDao()
        assertEquals(listOf(CaffeineIntakeRow("a", 1_700_000_000L, 80.0)), dao.caffeineSince(0))
        assertEquals(listOf(DismissedSuggestion(10, 20)), dao.dismissedSuggestions())
        assertFalse(prefs("noop_prefs").contains(UserDataPrefsMigration.LEGACY_CAFFEINE_ENTRY))
    }

    @Test
    fun aBackupFromANewerSchemaIsRefusedAndTheLiveDataKept() {
        db().execSQL("PRAGMA user_version = ${WhoopDatabase.SCHEMA_VERSION + 1}")
        db().query("PRAGMA wal_checkpoint(TRUNCATE)").use { it.moveToFirst() }
        val newer = File(context.cacheDir, "newer.sqlite")
        context.getDatabasePath(WhoopDatabase.DB_NAME).copyTo(newer, overwrite = true)
        DataBackup.writeBackupZip(newer, backup)
        wipeLive()
        db().execSQL("INSERT INTO moment (ts) VALUES (42)")

        val result = restore()

        assertTrue(result.toString(), result is DataBackup.ImportResult.Failed && "newer version" in result.message)
        assertEquals(listOf("ts=42"), rows("SELECT * FROM moment"))
        newer.delete()
    }

    @Test
    fun restoringABackupOlderThanTheUserDataTablesKeepsThisInstallsRows() = runBlocking {
        // A v44 database: no user-data tables and no workout route column.
        listOf("caffeineIntake", "dismissedSuggestion", "unmatchedRoute", "hydrationEntry", "moment", "sleepMark")
            .forEach { db().execSQL("DROP TABLE $it") }
        // This SQLite has no DROP COLUMN, so the empty table is created again without it.
        val workout = rows("SELECT sql FROM sqlite_master WHERE tbl_name = 'workout' AND sql IS NOT NULL ORDER BY type DESC")
            .map { it.removePrefix("sql=").replace("`routePointsJSON` TEXT, ", "") }
        db().execSQL("DROP TABLE workout")
        workout.forEach { db().execSQL(it) }
        db().execSQL("PRAGMA user_version = 44")
        db().query("PRAGMA wal_checkpoint(TRUNCATE)").use { it.moveToFirst() }
        val old = File(context.cacheDir, "v44.sqlite")
        context.getDatabasePath(WhoopDatabase.DB_NAME).copyTo(old, overwrite = true)
        DataBackup.writeBackupZip(old, backup)
        old.delete()
        wipeLive()
        val intakes = listOf(CaffeineIntakeRow("b", 1_700_000_100L, null), CaffeineIntakeRow("a", 1_700_000_000L, 80.0))
        WhoopDatabase.get(context).userDataDao().upsertCaffeine(intakes)
        WhoopDatabase.get(context).userDataDao().addDismissedSuggestions(listOf(DismissedSuggestion(10, 20)))

        assertEquals(DataBackup.ImportResult.NeedsRestart, restore())

        // What the next launch does.
        UserDataPrefsMigration.run(context)
        val dao = WhoopDatabase.get(context).userDataDao()
        assertEquals(intakes, dao.caffeineSince(0))
        assertEquals(listOf(DismissedSuggestion(10, 20)), dao.dismissedSuggestions())
    }

    @Test
    fun aRefusedRestoreLeavesTheLegacyKeysAlone() = runBlocking {
        WhoopDatabase.get(context).userDataDao().upsertCaffeine(listOf(CaffeineIntakeRow("a", 1L, 80.0)))
        backup.writeText("not a backup")

        assertTrue(restore() is DataBackup.ImportResult.Failed)
        assertFalse(prefs("noop_prefs").contains(UserDataPrefsMigration.LEGACY_CAFFEINE_ENTRY))
    }

    @Test
    fun anExportThatCannotMoveTheWaitingDataFails() {
        db().execSQL("CREATE TRIGGER refuse BEFORE INSERT ON caffeineIntake BEGIN SELECT RAISE(ABORT, 'no'); END")
        prefs("noop_prefs").edit()
            .putString(UserDataPrefsMigration.LEGACY_CAFFEINE_ENTRY, """[{"id":"a","at":1700000000,"mg":80}]""")
            .commit()

        assertTrue(runCatching { export() }.isFailure)
        assertFalse(backup.exists())
    }

    private fun restoreSettings(json: String) {
        db().query("PRAGMA wal_checkpoint(TRUNCATE)").use { it.moveToFirst() }
        val copy = File(context.cacheDir, "settings-only.sqlite")
        context.getDatabasePath(WhoopDatabase.DB_NAME).copyTo(copy, overwrite = true)
        DataBackup.writeBackupZip(copy, backup, json)
        copy.delete()
        assertEquals(DataBackup.ImportResult.NeedsRestart, restore())
    }

    @Test
    fun restoredAlarmAndWindDownAreScheduledAndCancelled() {
        ShadowAlarmManager.setCanScheduleExactAlarms(true)
        val alarms = shadowOf(context.getSystemService(AlarmManager::class.java))

        restoreSettings("""{"alarm.enabled":1,"alarm.targetMinutes":420,"windDown.enabled":1}""")
        assertEquals(2, alarms.scheduledAlarms.size)
        assertTrue(SmartAlarmStore.from(context).scheduledDeadlineMs > System.currentTimeMillis())

        restoreSettings("""{"alarm.enabled":0,"windDown.enabled":0}""")
        assertEquals(0, alarms.scheduledAlarms.size)
        assertEquals(0L, SmartAlarmStore.from(context).scheduledDeadlineMs)
    }

    @Test
    fun aRestoredAlarmIsNotScheduledWithoutTheExactAlarmPermission() {
        ShadowAlarmManager.setCanScheduleExactAlarms(false)

        restoreSettings("""{"alarm.enabled":1}""")

        assertEquals(0, shadowOf(context.getSystemService(AlarmManager::class.java)).scheduledAlarms.size)
    }

    /** The Keystore is not available here, so a plain file stands in for the encrypted AI store. */
    @Suppress("UNCHECKED_CAST")
    private fun withPlainAiStore(block: () -> Unit) {
        val cache = SecurePrefs::class.java.getDeclaredField("cache")
            .apply { isAccessible = true }
            .get(SecurePrefs) as MutableMap<String, SharedPreferences>
        val plain = prefs("test_ai_store")
        cache["noop_ai_secure_prefs"] = plain
        try {
            block()
        } finally {
            cache.remove("noop_ai_secure_prefs")
            plain.edit().clear().commit()
        }
    }

    @Test
    fun aRestoreThatStartsOrRedirectsAiSendsClearsTheConsent() = withPlainAiStore {
        fun consentAfter(json: String): Boolean {
            AiKeyStore.saveConsent(context, true)
            restoreSettings(json)
            return AiKeyStore.readConsent(context)
        }
        AiKeyStore.saveProvider(context, AiProvider.OPENAI)

        assertTrue(consentAfter("""{"ai.provider":"OPENAI","coachBrief.enabled":0}"""))
        assertFalse(consentAfter("""{"ai.provider":"CUSTOM"}"""))
        assertFalse(consentAfter("""{"coachBrief.enabled":1}"""))
        // Already on, so nothing new starts.
        assertTrue(consentAfter("""{"coachBrief.enabled":1}"""))
    }
}

