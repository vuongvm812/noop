package com.noop.data

import android.content.Context
import android.content.SharedPreferences
import com.noop.ai.AiKeyStore
import com.noop.ai.AiProvider
import com.noop.ui.CoachBriefSettings
import com.noop.ui.NoopPrefs
import com.noop.ui.ProfileStore
import org.json.JSONObject

/**
 * The `settings.json` payload inside a `.noopbak` backup (#1000) — the Android twin of the Apple
 * `BackupSettings` in Packages/WhoopStore.
 *
 * A `.noopbak` is a ZIP whose first entry is the SQLite database. That round-trips every row, but the
 * user's profile (age / sex / weight / height / HR-max override) and display preferences live in
 * SharedPreferences (UserDefaults on Apple), so a restore onto a fresh device silently reset them —
 * the "restore doesn't bring back settings/weight/height" half of #1000. This adds a SECOND, optional
 * ZIP entry — `settings.json`, a flat JSON object — carrying exactly one WHITELISTED set of keys.
 *
 * The whitelist is the contract, defined once per platform and mirrored byte-for-byte by the Apple
 * `BackupSettings.whitelist` (same canonical key strings, same JSON kinds). Only stable, user-set,
 * non-device-specific values are allowed. NEVER add device ids, peripheral ids, tokens, sync cursors,
 * or anything anonymity-sensitive: backups get copied into cloud folders and attached to GitHub
 * issues, so this file must stay safe to share. Unknown keys in an incoming `settings.json` are
 * dropped; a backup with no `settings.json` (every pre-#1000 backup) is a DB-only restore, as before.
 *
 * [BackupSettingsCodec] is pure JSON + whitelist (plain-JVM unit-testable, no Context); the
 * SharedPreferences boundary lives in [BackupSettingsBridge] below.
 */
object BackupSettingsCodec {

    /** Canonical entry name inside the `.noopbak` ZIP. Matches the Apple exporter byte-for-byte. */
    const val ENTRY_NAME = "settings.json"

    /** The JSON kind a whitelisted key must decode to. Anything else is dropped, never guessed at. */
    enum class Kind { INT, DOUBLE, STRING }

    /**
     * THE whitelist — the only keys `settings.json` may carry, keyed by their CANONICAL names. Mirrors the
     * Apple `BackupSettings.whitelist` exactly; `Tools/test_backup_settings_parity.py` fails on any
     * difference.
     *
     * It carries every user preference that is not a secret and not tied to one device or strap. What stays
     * out, and why, is listed key by key in `BackupKeyRegistryTest`.
     *
     * A key that only one platform has is listed on both: the other simply has no storage for it. A backup
     * only restores on the platform that wrote it, so a value is in the exporting platform's own spelling.
     * Booleans travel as 0/1.
     */
    val WHITELIST: Map<String, Kind> = linkedMapOf(
        "profile.age" to Kind.INT,
        "profile.dateOfBirth" to Kind.DOUBLE,
        "profile.sex" to Kind.STRING,
        "profile.weightKg" to Kind.DOUBLE,
        "profile.heightCm" to Kind.DOUBLE,
        "profile.waistCm" to Kind.DOUBLE,
        "profile.hrMax" to Kind.INT,
        "profile.hrZoneThresholds" to Kind.STRING,
        "units.system" to Kind.STRING,
        "units.distance" to Kind.STRING,
        "units.temperature" to Kind.STRING,
        "units.skinTempDisplay" to Kind.STRING,
        "clockFormatPreference" to Kind.STRING,
        "effort.scale" to Kind.STRING,
        "dayCycle.mode" to Kind.STRING,
        "hrv.window" to Kind.STRING,
        "theme.appearance" to Kind.STRING,
        "accent.color" to Kind.STRING,
        "accent.customHex" to Kind.STRING,
        "chart.style" to Kind.STRING,
        "sleep.chart.style" to Kind.STRING,
        "trend.chart.style" to Kind.STRING,
        "noop.cardOpacityPercent" to Kind.INT,
        "noop.quietMotion" to Kind.INT,
        "noop.skyBehindCards" to Kind.INT,
        "noop.showDayCycleBackground" to Kind.INT,
        "noop.appLanguage" to Kind.STRING,
        "noop.bottomBarAutoHide" to Kind.INT,
        "noop.overlayBottomBar" to Kind.INT,
        "noop.bottomBarOpacityStep" to Kind.INT,
        "noop.bottomBarScale" to Kind.DOUBLE,
        "appearance.gaugeNumerals" to Kind.STRING,
        "noop.todayRingGauges" to Kind.INT,
        "noop.liquidTodayEnabled" to Kind.INT,
        "workoutKeepScreenOn" to Kind.INT,
        "syncKeepScreenOn" to Kind.INT,
        "noopPowerSaving" to Kind.INT,
        "noopPowerSavingBatteryPct" to Kind.INT,
        "noopLowRefresh" to Kind.INT,
        "noopPowerSavingPauseHrvDisabled" to Kind.INT,
        "noop.idleThrottleBatteryPct" to Kind.INT,
        "today.sectionOrder" to Kind.STRING,
        "today.hiddenSections" to Kind.STRING,
        "sleep.sectionOrder" to Kind.STRING,
        "sleep.hiddenSections" to Kind.STRING,
        "today.dashboardCards" to Kind.STRING,
        "today.keyMetrics" to Kind.STRING,
        "today.keyMetricsDetailed" to Kind.INT,
        "today.keyMetricsWindowDays" to Kind.INT,
        "today.hostedCards" to Kind.STRING,
        "today.keyMetrics.migratedBodyBattery" to Kind.INT,
        "today.keyMetrics.migratedStressVo2" to Kind.INT,
        "today.migratedSkinTempEcg" to Kind.INT,
        "journal.collapsedGroups" to Kind.STRING,
        "journal.catalog" to Kind.STRING,
        "journal.customBehaviors" to Kind.STRING,
        "workout.recentSports" to Kind.STRING,
        "compare.selectedIds" to Kind.STRING,
        "compare.rangeRaw" to Kind.STRING,
        "compare.correlationMethod" to Kind.STRING,
        "noop.hydrationTracking" to Kind.INT,
        "noop.hydrationCustomSizeML" to Kind.INT,
        "noop.caffeine.cutoffNudge" to Kind.INT,
        "noop.caffeine.bedtimeMinutes" to Kind.INT,
        "noop.experiment.behaviour" to Kind.STRING,
        "noop.experiment.outcome" to Kind.STRING,
        "noop.experiment.startedDay" to Kind.STRING,
        "noop.experiment.durationDays" to Kind.INT,
        "noop.experiment.baselineDays" to Kind.INT,
        "noopAutoDetectWorkouts" to Kind.INT,
        "noopBanisterEffort" to Kind.INT,
        "noopContinuousHrv" to Kind.INT,
        "noopContinuousHrvOvernightOnly" to Kind.INT,
        "noopExperimentalSleepV2" to Kind.INT,
        "noopMotionAwareWake" to Kind.INT,
        "noopPpgHrSubLagInterp" to Kind.INT,
        "noopSpo2CandidateDisplay" to Kind.INT,
        "noopStressPersonalBaseline" to Kind.INT,
        "noopCycleAwareness" to Kind.INT,
        "noopCycleAwarenessHidden" to Kind.INT,
        "noopRhythmScreening" to Kind.INT,
        "noop.liveSessionsBeta" to Kind.INT,
        "noop.napDetectionEnabled" to Kind.INT,
        "noop.hrvBaselineEpoch" to Kind.DOUBLE,
        "noop.recoveryBaselineEpoch" to Kind.DOUBLE,
        "behavior.doubleTapAction" to Kind.STRING,
        "behavior.doubleTapShortcut" to Kind.STRING,
        "behavior.wristOffShortcut" to Kind.STRING,
        "behavior.wristOnShortcut" to Kind.STRING,
        "behavior.autoLockOnWristOff" to Kind.INT,
        "behavior.zoneCoaching" to Kind.INT,
        "noop.zoneCoachRecovery" to Kind.INT,
        "behavior.illnessWatch" to Kind.INT,
        "behavior.batteryAlerts" to Kind.INT,
        "behavior.batteryPredictiveAlerts" to Kind.INT,
        "behavior.strainTargetNudge" to Kind.INT,
        "behavior.weeklySummaryNudge" to Kind.INT,
        "behavior.morningRecapReport" to Kind.INT,
        "behavior.postWorkoutReport" to Kind.INT,
        "behavior.backupResultNotify" to Kind.INT,
        "behavior.cycleReadingNotify" to Kind.INT,
        "noop.result.nap" to Kind.INT,
        "behavior.smartAlarmEnabled" to Kind.INT,
        "behavior.smartAlarmMinutes" to Kind.INT,
        "behavior.smartAlarmWeekdays" to Kind.STRING,
        "windDown.perDayWakeMinutes" to Kind.STRING,
        "noop.buzzWhoop4WithAlarm" to Kind.INT,
        "alarm.enabled" to Kind.INT,
        "alarm.targetMinutes" to Kind.INT,
        "alarm.windowMinutes" to Kind.INT,
        "alarm.weekdays" to Kind.STRING,
        "alarm.targetOverrides" to Kind.STRING,
        "windDown.enabled" to Kind.INT,
        "windDown.sleepNeedMinutes" to Kind.INT,
        "windDown.leadMinutes" to Kind.INT,
        "windDown.wakeMinutes" to Kind.INT,
        "haptics.breathing" to Kind.INT,
        "haptics.intervals" to Kind.INT,
        "haptics.liveSession" to Kind.INT,
        "haptics.workout" to Kind.INT,
        "haptics.liftRest" to Kind.INT,
        "inactivity.enabled" to Kind.INT,
        "inactivity.thresholdMinutes" to Kind.INT,
        "inactivity.reNudgeMinutes" to Kind.INT,
        "inactivity.buzzLoops" to Kind.INT,
        "inactivity.activeHoursEnabled" to Kind.INT,
        "inactivity.activeStartMinutes" to Kind.INT,
        "inactivity.activeEndMinutes" to Kind.INT,
        "notif.masterEnabled" to Kind.INT,
        "notif.onlyWhenWorn" to Kind.INT,
        "notif.quietHoursEnabled" to Kind.INT,
        "notif.quietStartMinutes" to Kind.INT,
        "notif.quietEndMinutes" to Kind.INT,
        "notif.appPrefs" to Kind.STRING,
        "notif.allOtherApps" to Kind.INT,
        "notif.calls.masterEnabled" to Kind.INT,
        "notif.calls.phoneEnabled" to Kind.INT,
        "notif.calls.voipEnabled" to Kind.INT,
        "notif.alarmTimer" to Kind.INT,
        "notif.calls.pattern" to Kind.STRING,
        "biofeedback.resonanceBpm" to Kind.DOUBLE,
        "biofeedback.resonanceLockedAt" to Kind.DOUBLE,
        "biofeedback.stressCheckIn" to Kind.INT,
        "biofeedback.stressAutoNudge" to Kind.INT,
        "biofeedback.stressQuietHours" to Kind.INT,
        "biofeedback.stressUseResonancePace" to Kind.INT,
        "biofeedback.stressQuietStartMin" to Kind.INT,
        "biofeedback.stressQuietEndMin" to Kind.INT,
        "breathe.audioCues" to Kind.INT,
        "noop.coachEnabled" to Kind.INT,
        "coachBrief.enabled" to Kind.INT,
        "coachBrief.timeMinutes" to Kind.INT,
        "noopJournalReminder" to Kind.INT,
        "updates.autoCheck" to Kind.INT,
        "ai.provider" to Kind.STRING,
        "ai.model" to Kind.STRING,
        "ai.systemPrompt" to Kind.STRING,
        "coach.shareCategories" to Kind.STRING,
        "liveActivity.enabled" to Kind.INT,
        "liveActivity.sync.enabled" to Kind.INT,
        "liveActivity.lift.enabled" to Kind.INT,
    )

    /**
     * Encode the whitelisted subset of [values] as the flat `settings.json` object, or null when
     * nothing whitelisted is present (the exporter then writes a DB-only backup — indistinguishable
     * from a legacy one, which is exactly the right degrade).
     */
    fun encode(values: Map<String, Any?>): String? {
        val obj = JSONObject()
        for ((key, kind) in WHITELIST) {
            val coerced = coerce(values[key], kind) ?: continue
            obj.put(key, coerced)
        }
        return if (obj.length() == 0) null else obj.toString()
    }

    /**
     * Decode a `settings.json` payload down to its whitelisted, correctly-typed subset. Malformed
     * JSON, unknown keys and wrong-typed values all degrade to "fewer keys" — never an error, because
     * a bad settings entry must not fail a restore whose DB half is fine.
     */
    fun decode(json: String): Map<String, Any> {
        val obj = runCatching { JSONObject(json) }.getOrNull() ?: return emptyMap()
        val out = LinkedHashMap<String, Any>()
        for ((key, kind) in WHITELIST) {
            if (!obj.has(key)) continue
            coerce(obj.opt(key), kind)?.let { out[key] = it }
        }
        return out
    }

    /**
     * Coerce a JSON-decoded (or caller-supplied) value to the whitelist's declared kind, or null.
     * JSON booleans are not [Number]s on the JVM, so `true` can never become age 1 (the Apple side
     * refuses NSNumber-booleans explicitly for the same reason).
     */
    private fun coerce(value: Any?, kind: Kind): Any? = when (kind) {
        Kind.STRING -> value as? String
        Kind.INT -> (value as? Number)?.toInt()
        Kind.DOUBLE -> (value as? Number)?.toDouble()
    }
}

/**
 * The SharedPreferences boundary for [BackupSettingsCodec]: snapshot this device's whitelisted
 * settings for export, and re-apply a restored payload. Kept separate from the codec so the codec
 * stays plain-JVM testable (this object needs a real Context).
 *
 * Storage mapping: `profile.*` goes through [ProfileStore.backupSnapshot]/[ProfileStore.applyBackup]; most
 * other keys are one flat preference listed in [PREFS]; the journal catalog, per-app notification choices
 * and AI provider/model are bridged by hand.
 */
object BackupSettingsBridge {

    /** Journal-catalog storage keys in `noop_prefs` (#1361). The v2 items blob is the LIVE store; the
     *  legacy custom/hidden keys are read ONCE by `JournalCatalog.loadJournalCatalogItems` to migrate into
     *  v2, then never again. So export pulls custom names out of the v2 blob (parsed raw here to avoid a
     *  data→ui dependency — the JSON shape mirrors `JournalCatalog.encodeJournalCatalog`), and restore
     *  writes the names to the legacy custom key and CLEARS the v2 blob so the next load re-migrates them
     *  (a restore requires an app restart, #57). Must match `JournalCatalog`. Mirrors the iOS bridge. */
    private const val JOURNAL_CATALOG_V2_PREF = "noop.journalCatalogV2"
    private const val JOURNAL_LEGACY_CUSTOM_PREF = "noop.journalCustomQuestions"
    private const val JOURNAL_LEGACY_HIDDEN_PREF = "noop.journalHiddenQuestions"

    /** How a value sits in SharedPreferences. */
    internal enum class PrefType { INT, STRING, BOOLEAN, INVERTED_BOOLEAN, LONG, FLOAT, STRING_SET }

    internal data class Pref(val canonical: String, val file: String, val key: String, val type: PrefType)

    /** Every whitelisted key that is one flat preference here. The rest are bridged by hand below. */
    internal val PREFS: List<Pref> = listOf(
        Pref("units.system", "noop_prefs", "units.system", PrefType.STRING),
        Pref("units.distance", "noop_prefs", "units.distance", PrefType.STRING),
        Pref("units.temperature", "noop_prefs", "units.temperature", PrefType.STRING),
        Pref("units.skinTempDisplay", "noop_prefs", "units.skinTempDisplay", PrefType.STRING),
        Pref("clockFormatPreference", "noop_prefs", "clockFormatPreference", PrefType.STRING),
        Pref("effort.scale", "noop_prefs", "effort.scale", PrefType.STRING),
        Pref("dayCycle.mode", "noop_prefs", "noop.dayCycleMode", PrefType.STRING),
        Pref("hrv.window", "noop_prefs", "hrv.window", PrefType.STRING),
        Pref("theme.appearance", "noop_prefs", "theme.appearance", PrefType.STRING),
        Pref("accent.color", "noop_prefs", "accent.color", PrefType.STRING),
        Pref("accent.customHex", "noop_prefs", "accent.customHex", PrefType.STRING),
        Pref("chart.style", "noop_prefs", "chart.style", PrefType.STRING),
        Pref("sleep.chart.style", "noop_prefs", "sleep.chart.style", PrefType.STRING),
        Pref("trend.chart.style", "noop_prefs", "trend.chart.style", PrefType.STRING),
        Pref("noop.cardOpacityPercent", "noop_prefs", "noop.cardOpacityPercent", PrefType.INT),
        Pref("noop.quietMotion", "noop_prefs", "noop.quietMotion", PrefType.BOOLEAN),
        Pref("noop.skyBehindCards", "noop_prefs", "noop.skyBehindCards", PrefType.BOOLEAN),
        Pref("noop.showDayCycleBackground", "noop_prefs", "noop.showDayCycleBackground", PrefType.BOOLEAN),
        Pref("noop.appLanguage", "noop_prefs", "noop.appLanguage", PrefType.STRING),
        Pref("noop.bottomBarAutoHide", "noop_prefs", "noop.bottomBarAutoHide", PrefType.BOOLEAN),
        Pref("noop.overlayBottomBar", "noop_prefs", "noop.overlayBottomBar", PrefType.BOOLEAN),
        Pref("noop.bottomBarOpacityStep", "noop_prefs", "noop.bottomBarOpacityStep", PrefType.INT),
        Pref("noop.bottomBarScale", "noop_prefs", "noop.bottomBarScale", PrefType.FLOAT),
        Pref("appearance.gaugeNumerals", "noop_prefs", "appearance.gaugeNumerals", PrefType.STRING),
        Pref("noop.todayRingGauges", "noop_prefs", "noop.todayRingGauges", PrefType.BOOLEAN),
        Pref("workoutKeepScreenOn", "noop_prefs", "workoutKeepScreenOn", PrefType.BOOLEAN),
        Pref("noopPowerSaving", "noop_prefs", "noop.powerSaving", PrefType.BOOLEAN),
        Pref("noopPowerSavingBatteryPct", "noop_prefs", "noop.powerSavingBatteryPct", PrefType.INT),
        Pref("noopLowRefresh", "noop_prefs", "low_refresh", PrefType.BOOLEAN),
        Pref("noopPowerSavingPauseHrvDisabled", "noop_prefs", "noop.pauseHrvOnPowerSave", PrefType.INVERTED_BOOLEAN),
        Pref("noop.idleThrottleBatteryPct", "noop_prefs", "noop.idleThrottleBatteryPct", PrefType.INT),
        Pref("today.sectionOrder", "noop_prefs", "today.sectionOrder", PrefType.STRING),
        Pref("today.hiddenSections", "noop_prefs", "today.hiddenSections", PrefType.STRING),
        Pref("sleep.sectionOrder", "noop_prefs", "sleep.sectionOrder", PrefType.STRING),
        Pref("sleep.hiddenSections", "noop_prefs", "sleep.hiddenSections", PrefType.STRING),
        Pref("today.dashboardCards", "noop_prefs", "today.dashboardCards", PrefType.STRING),
        Pref("today.keyMetrics", "noop_prefs", "today.keyMetrics", PrefType.STRING),
        Pref("today.keyMetricsDetailed", "noop_prefs", "today.keyMetricsDetailed", PrefType.BOOLEAN),
        Pref("today.keyMetricsWindowDays", "noop_prefs", "today.keyMetricsWindowDays", PrefType.INT),
        Pref("today.hostedCards", "noop_prefs", "today.hostedCards", PrefType.STRING),
        Pref("today.keyMetrics.migratedStressVo2", "noop_prefs", "today.keyMetrics.migratedStressVo2", PrefType.BOOLEAN),
        Pref("today.migratedSkinTempEcg", "noop_prefs", "today.migratedSkinTempEcg", PrefType.BOOLEAN),
        Pref("workout.recentSports", "noop_prefs", "workout.recentSports", PrefType.STRING),
        Pref("compare.selectedIds", "noop_prefs", "compare.selectedMetrics", PrefType.STRING),
        Pref("compare.rangeRaw", "noop_prefs", "compare.range", PrefType.STRING),
        Pref("compare.correlationMethod", "noop_prefs", "compare.correlationMethod", PrefType.STRING),
        Pref("noop.hydrationTracking", "noop_prefs", "noop.hydrationTracking", PrefType.BOOLEAN),
        Pref("noop.caffeine.cutoffNudge", "noop_prefs", "noop.caffeine.cutoffNudge", PrefType.BOOLEAN),
        Pref("noop.caffeine.bedtimeMinutes", "noop_prefs", "noop.caffeine.bedtimeMinutes", PrefType.INT),
        Pref("noop.experiment.behaviour", "noop_prefs", "noop.experiment.behaviour", PrefType.STRING),
        Pref("noop.experiment.outcome", "noop_prefs", "noop.experiment.outcome", PrefType.STRING),
        Pref("noop.experiment.startedDay", "noop_prefs", "noop.experiment.startedDay", PrefType.STRING),
        Pref("noop.experiment.durationDays", "noop_prefs", "noop.experiment.durationDays", PrefType.INT),
        Pref("noop.experiment.baselineDays", "noop_prefs", "noop.experiment.baselineDays", PrefType.INT),
        Pref("noopAutoDetectWorkouts", "noop_prefs", "noop.autoDetectWorkouts", PrefType.BOOLEAN),
        Pref("noopBanisterEffort", "noop_prefs", "noop.banisterEffort", PrefType.BOOLEAN),
        Pref("noopContinuousHrv", "noop_prefs", "noop.continuousHrv", PrefType.BOOLEAN),
        Pref("noopContinuousHrvOvernightOnly", "noop_prefs", "noop.continuousHrvOvernight", PrefType.BOOLEAN),
        Pref("noopExperimentalSleepV2", "noop_experiments", "noopExperimentalSleepV2", PrefType.BOOLEAN),
        Pref("noopMotionAwareWake", "noop_experiments", "noopMotionAwareWake", PrefType.BOOLEAN),
        Pref("noopPpgHrSubLagInterp", "noop_experiments", "noopPpgHrSubLagInterp", PrefType.BOOLEAN),
        Pref("noopSpo2CandidateDisplay", "noop_prefs", "noop.spo2CandidateDisplay", PrefType.BOOLEAN),
        Pref("noopStressPersonalBaseline", "noop_prefs", "noop.stressPersonalBaseline", PrefType.BOOLEAN),
        Pref("noopCycleAwareness", "noop_prefs", "noop.cycleTracking", PrefType.BOOLEAN),
        Pref("noopCycleAwarenessHidden", "noop_prefs", "noop.cycleAwarenessHidden", PrefType.BOOLEAN),
        Pref("noopRhythmScreening", "noop_prefs", "noop.rhythmScreening", PrefType.BOOLEAN),
        Pref("noop.liveSessionsBeta", "noop_prefs", "live_sessions_beta", PrefType.BOOLEAN),
        Pref("noop.napDetectionEnabled", "noop_prefs", "noop.napDetectionEnabled", PrefType.BOOLEAN),
        Pref("noop.hrvBaselineEpoch", "noop_prefs", "noop.hrvBaselineEpoch", PrefType.LONG),
        Pref("noop.recoveryBaselineEpoch", "noop_prefs", "noop.recoveryBaselineEpoch", PrefType.LONG),
        Pref("behavior.doubleTapAction", "noop_prefs", "noop.doubleTapAction", PrefType.STRING),
        Pref("behavior.zoneCoaching", "noop_prefs", "noop.zoneCoaching", PrefType.BOOLEAN),
        Pref("noop.zoneCoachRecovery", "noop_prefs", "noop.zoneCoachRecovery", PrefType.BOOLEAN),
        Pref("behavior.illnessWatch", "noop_prefs", "noop.illnessWatch", PrefType.BOOLEAN),
        Pref("behavior.batteryAlerts", "noop_prefs", "noop.batteryAlerts", PrefType.BOOLEAN),
        Pref("behavior.batteryPredictiveAlerts", "noop_prefs", "noop.batteryPredictiveAlerts", PrefType.BOOLEAN),
        Pref("behavior.strainTargetNudge", "noop_prefs", "noop.report.strainTarget", PrefType.BOOLEAN),
        Pref("behavior.weeklySummaryNudge", "noop_prefs", "noop.report.weeklySummary", PrefType.BOOLEAN),
        Pref("behavior.morningRecapReport", "noop_prefs", "noop.report.morningRecap", PrefType.BOOLEAN),
        Pref("behavior.postWorkoutReport", "noop_prefs", "noop.report.postWorkout", PrefType.BOOLEAN),
        Pref("behavior.backupResultNotify", "noop_prefs", "noop.result.backup", PrefType.BOOLEAN),
        Pref("behavior.cycleReadingNotify", "noop_prefs", "noop.result.cycle", PrefType.BOOLEAN),
        Pref("noop.result.nap", "noop_prefs", "noop.result.nap", PrefType.BOOLEAN),
        Pref("behavior.smartAlarmEnabled", "noop_prefs", "noop.smartAlarmEnabled", PrefType.BOOLEAN),
        Pref("behavior.smartAlarmMinutes", "noop_prefs", "noop.smartAlarmMinutes", PrefType.INT),
        Pref("behavior.smartAlarmWeekdays", "noop_prefs", "noop.smartAlarmWeekdays", PrefType.STRING_SET),
        Pref("windDown.perDayWakeMinutes", "noop_prefs", "noop.smartAlarmDayOverrides", PrefType.STRING_SET),
        Pref("noop.buzzWhoop4WithAlarm", "noop_prefs", "noop.buzzWhoop4WithAlarm", PrefType.BOOLEAN),
        Pref("alarm.enabled", "noop_smart_alarm", "alarm.enabled", PrefType.BOOLEAN),
        Pref("alarm.targetMinutes", "noop_smart_alarm", "alarm.targetMinutes", PrefType.INT),
        Pref("alarm.windowMinutes", "noop_smart_alarm", "alarm.windowMinutes", PrefType.INT),
        Pref("alarm.weekdays", "noop_smart_alarm", "alarm.weekdays", PrefType.STRING_SET),
        Pref("alarm.targetOverrides", "noop_smart_alarm", "alarm.targetOverrides", PrefType.STRING_SET),
        Pref("windDown.enabled", "noop_wind_down", "windDown.enabled", PrefType.BOOLEAN),
        Pref("windDown.sleepNeedMinutes", "noop_wind_down", "windDown.sleepNeedMinutes", PrefType.INT),
        Pref("windDown.leadMinutes", "noop_wind_down", "windDown.leadMinutes", PrefType.INT),
        Pref("haptics.breathing", "noop_haptics_prefs", "haptics.breathing", PrefType.BOOLEAN),
        Pref("haptics.intervals", "noop_haptics_prefs", "haptics.intervals", PrefType.BOOLEAN),
        Pref("haptics.liveSession", "noop_haptics_prefs", "haptics.liveSession", PrefType.BOOLEAN),
        Pref("haptics.workout", "noop_haptics_prefs", "haptics.workout", PrefType.BOOLEAN),
        Pref("inactivity.enabled", "noop_inactivity_prefs", "inactivity.enabled", PrefType.BOOLEAN),
        Pref("inactivity.thresholdMinutes", "noop_inactivity_prefs", "inactivity.thresholdMinutes", PrefType.INT),
        Pref("inactivity.reNudgeMinutes", "noop_inactivity_prefs", "inactivity.reNudgeMinutes", PrefType.INT),
        Pref("inactivity.buzzLoops", "noop_inactivity_prefs", "inactivity.buzzLoops", PrefType.INT),
        Pref("inactivity.activeHoursEnabled", "noop_inactivity_prefs", "inactivity.activeHoursEnabled", PrefType.BOOLEAN),
        Pref("inactivity.activeStartMinutes", "noop_inactivity_prefs", "inactivity.activeStartMinutes", PrefType.INT),
        Pref("inactivity.activeEndMinutes", "noop_inactivity_prefs", "inactivity.activeEndMinutes", PrefType.INT),
        Pref("notif.masterEnabled", "noop_notif_prefs", "notif.masterEnabled", PrefType.BOOLEAN),
        Pref("notif.onlyWhenWorn", "noop_notif_prefs", "notif.onlyWhenWorn", PrefType.BOOLEAN),
        Pref("notif.quietHoursEnabled", "noop_notif_prefs", "notif.quietHoursEnabled", PrefType.BOOLEAN),
        Pref("notif.quietStartMinutes", "noop_notif_prefs", "notif.quietStartMinutes", PrefType.INT),
        Pref("notif.quietEndMinutes", "noop_notif_prefs", "notif.quietEndMinutes", PrefType.INT),
        Pref("notif.allOtherApps", "noop_notif_prefs", "notif.allOtherApps", PrefType.BOOLEAN),
        Pref("notif.calls.masterEnabled", "noop_notif_prefs", "notif.calls.masterEnabled", PrefType.BOOLEAN),
        Pref("notif.calls.phoneEnabled", "noop_notif_prefs", "notif.calls.phoneEnabled", PrefType.BOOLEAN),
        Pref("notif.calls.voipEnabled", "noop_notif_prefs", "notif.calls.voipEnabled", PrefType.BOOLEAN),
        Pref("notif.alarmTimer", "noop_notif_prefs", "notif.alarmTimer", PrefType.BOOLEAN),
        Pref("notif.calls.pattern", "noop_notif_prefs", "notif.calls.pattern", PrefType.STRING),
        Pref("biofeedback.resonanceBpm", "noop_prefs", "biofeedback.resonanceBpm", PrefType.FLOAT),
        Pref("biofeedback.resonanceLockedAt", "noop_prefs", "biofeedback.resonanceLockedAt", PrefType.LONG),
        Pref("biofeedback.stressCheckIn", "noop_prefs", "biofeedback.stressCheckIn", PrefType.BOOLEAN),
        Pref("biofeedback.stressAutoNudge", "noop_prefs", "biofeedback.stressAutoNudge", PrefType.BOOLEAN),
        Pref("biofeedback.stressQuietHours", "noop_prefs", "biofeedback.stressQuietHours", PrefType.BOOLEAN),
        Pref("biofeedback.stressUseResonancePace", "noop_prefs", "biofeedback.stressUseResonancePace", PrefType.BOOLEAN),
        Pref("biofeedback.stressQuietStartMin", "noop_prefs", "biofeedback.stressQuietStartMin", PrefType.INT),
        Pref("biofeedback.stressQuietEndMin", "noop_prefs", "biofeedback.stressQuietEndMin", PrefType.INT),
        Pref("breathe.audioCues", "noop_prefs", "breathe.audioCues", PrefType.BOOLEAN),
        Pref("noop.coachEnabled", "noop_prefs", "noop.coachEnabled", PrefType.BOOLEAN),
        Pref("coachBrief.enabled", "noop_coach_brief", "coachBrief.enabled", PrefType.BOOLEAN),
        Pref("coachBrief.timeMinutes", "noop_coach_brief", "coachBrief.timeMinutes", PrefType.INT),
        Pref("noopJournalReminder", "noop_prefs", "noop.journalReminder", PrefType.BOOLEAN),
        Pref("updates.autoCheck", "noop_prefs", "updates.autoCheck", PrefType.BOOLEAN),
        Pref("ai.systemPrompt", "noop_prefs", "noop.coachSystemPrompt", PrefType.STRING),
        Pref("coach.shareCategories", "noop_prefs", "noop.coachShareCategories", PrefType.STRING),
    )

    /** "" is the Apple side's "follow body measurements"; here that state is key-absent. */
    private val EMPTY_MEANS_ABSENT = setOf("units.temperature", "units.skinTempDisplay")

    private const val NOTIF_FILE = "noop_notif_prefs"

    /** The preference keys [snapshotJson] reads by hand: with [PREFS], what the backup carries. */
    internal val BRIDGED_KEYS: Set<String> = setOf(
        "date_of_birth", "age", "sex", "weight_kg", "height_cm", "waist_cm", "hr_max_override",
        "hr_zone_thresholds", JOURNAL_CATALOG_V2_PREF, JOURNAL_LEGACY_CUSTOM_PREF, JOURNAL_LEGACY_HIDDEN_PREF,
        "provider",
    )

    private fun prefs(context: Context, file: String) =
        context.applicationContext.getSharedPreferences(file, Context.MODE_PRIVATE)

    internal fun wireValue(stored: Any?, type: PrefType): Any? = when (type) {
        PrefType.INT -> stored as? Int
        PrefType.STRING -> stored as? String
        PrefType.BOOLEAN -> (stored as? Boolean)?.let { if (it) 1 else 0 }
        PrefType.INVERTED_BOOLEAN -> (stored as? Boolean)?.let { if (it) 0 else 1 }
        PrefType.LONG -> (stored as? Long)?.toDouble()
        PrefType.FLOAT -> (stored as? Float)?.toDouble()
        PrefType.STRING_SET -> (stored as? Set<*>)?.let { set ->
            org.json.JSONArray(set.map { it.toString() }.sorted()).toString()
        }
    }

    private fun put(editor: SharedPreferences.Editor, pref: Pref, value: Any) {
        when (pref.type) {
            PrefType.INT -> editor.putInt(pref.key, value as Int)
            PrefType.STRING -> editor.putString(pref.key, value as String)
            PrefType.BOOLEAN -> editor.putBoolean(pref.key, value as Int != 0)
            PrefType.INVERTED_BOOLEAN -> editor.putBoolean(pref.key, value as Int == 0)
            PrefType.LONG -> editor.putLong(pref.key, (value as Double).toLong())
            PrefType.FLOAT -> editor.putFloat(pref.key, (value as Double).toFloat())
            PrefType.STRING_SET -> runCatching {
                val arr = org.json.JSONArray(value as String)
                (0 until arr.length()).map { arr.getString(it) }.toSet()
            }.getOrNull()?.let { editor.putStringSet(pref.key, it) }
        }
    }

    /** The per-app notification choices (`app.<package>.enabled` / `.pattern`) as one JSON object. */
    private fun appNotificationsJson(context: Context): String? {
        val out = JSONObject()
        for ((key, value) in prefs(context, NOTIF_FILE).all.toSortedMap()) {
            if (!key.startsWith("app.")) continue
            val id = key.removePrefix("app.").substringBeforeLast('.')
            val field = key.substringAfterLast('.')
            val entry = out.optJSONObject(id) ?: JSONObject().also { out.put(id, it) }
            if (value != null) entry.put(field, value)
        }
        return if (out.length() == 0) null else out.toString()
    }

    private fun applyAppNotifications(context: Context, json: String) {
        val obj = runCatching { JSONObject(json) }.getOrNull() ?: return
        val editor = prefs(context, NOTIF_FILE).edit()
        for (id in obj.keys()) {
            val entry = obj.optJSONObject(id) ?: continue
            if (entry.has("enabled")) editor.putBoolean("app.$id.enabled", entry.optBoolean("enabled"))
            if (entry.has("pattern")) editor.putString("app.$id.pattern", entry.optString("pattern"))
        }
        editor.apply()
    }

    /** The whitelisted, user-SET settings of this device as the `settings.json` string, or null. */
    fun snapshotJson(context: Context): String? {
        val values = LinkedHashMap<String, Any>()
        values.putAll(ProfileStore.from(context).backupSnapshot())
        val stored = HashMap<String, Map<String, Any?>>()
        for (pref in PREFS) {
            val all = stored.getOrPut(pref.file) { prefs(context, pref.file).all }
            wireValue(all[pref.key], pref.type)?.let { values[pref.canonical] = it }
        }
        val noop = NoopPrefs.of(context)
        noop.getString(JOURNAL_CATALOG_V2_PREF, null)?.let { blob ->
            values["journal.catalog"] = blob
            // #1361: the custom names too, parsed raw to avoid a data→ui dependency.
            val names = runCatching {
                val arr = org.json.JSONArray(blob)
                (0 until arr.length()).mapNotNull { i ->
                    arr.optJSONObject(i)?.takeIf { it.optBoolean("custom", false) }
                        ?.optString("canonical", "")?.takeIf { it.isNotEmpty() }
                }
            }.getOrDefault(emptyList())
            if (names.isNotEmpty()) values["journal.customBehaviors"] = names.joinToString("\n")
        }
        appNotificationsJson(context)?.let { values["notif.appPrefs"] = it }
        // The provider and model share the encrypted store with the API key, which never leaves it. An
        // unreadable store just leaves them out.
        runCatching {
            AiKeyStore.storedProvider(context)?.let { provider ->
                values["ai.provider"] = provider.name
                values["ai.model"] = AiKeyStore.readModel(context, provider)
            }
        }
        return BackupSettingsCodec.encode(values)
    }

    /**
     * A restore must not silently start, widen or redirect AI data sends: when it changes the provider or
     * the shared categories, or turns the daily coach brief on, the data consent has to be given again.
     */
    private fun revokeAiConsentIfSendsChange(context: Context, values: Map<String, Any>) {
        val provider = AiProvider.entries.firstOrNull { it.name == values["ai.provider"] }
        val providerChanges = provider != null &&
            runCatching { AiKeyStore.readProvider(context) != provider }.getOrDefault(true)
        // The brief runs only while the Coach master switch is on too.
        val coachOn = NoopPrefs.coachEnabled(context)
        val briefOn = CoachBriefSettings.from(context).enabled
        val briefStarts = !(coachOn && briefOn) &&
            (values["noop.coachEnabled"]?.let { it != 0 } ?: coachOn) &&
            (values["coachBrief.enabled"]?.let { it != 0 } ?: briefOn)
        val shareChanges = values["coach.shareCategories"]
            ?.let { it != prefs(context, "noop_prefs").getString("noop.coachShareCategories", null) } ?: false
        if (providerChanges || briefStarts || shareChanges) {
            // An unreadable key store reads as no consent, so a failure here sends nothing either.
            runCatching { AiKeyStore.saveConsent(context, false) }
        }
    }

    /**
     * Re-apply a restored `settings.json` to this device. The caller ([DataBackup.importFrom]) invokes
     * this only AFTER the DB swap succeeded — never on a failed or rolled-back restore. Keys absent
     * from the payload leave the device's current values alone; the profile setters clamp to their
     * normal ranges, so a hand-edited payload can't write absurd values.
     */
    fun apply(context: Context, json: String) {
        val values = BackupSettingsCodec.decode(json)
        if (values.isEmpty()) return

        // Before anything is written, while the current provider and brief switch can still be read.
        revokeAiConsentIfSendsChange(context, values)

        ProfileStore.from(context).applyBackup(values)

        PREFS.groupBy { it.file }.forEach { (file, entries) ->
            val editor = prefs(context, file).edit()
            for (pref in entries) {
                val value = values[pref.canonical] ?: continue
                if (pref.canonical in EMPTY_MEANS_ABSENT && value == "") {
                    editor.remove(pref.key)
                } else if (pref.canonical == "coach.shareCategories") {
                    // Re-encoded through the codec so a hand-edited payload can only switch known categories.
                    val categories = com.noop.analytics.CoachMetricContext.parseCategories(value as String)
                    put(editor, pref, com.noop.analytics.CoachMetricContext.encodeCategories(categories))
                } else {
                    put(editor, pref, value)
                }
            }
            editor.apply()
        }
        val editor = NoopPrefs.of(context).edit()
        val catalog = values["journal.catalog"] as? String
        if (catalog != null) {
            editor.putString(JOURNAL_CATALOG_V2_PREF, catalog)
        } else {
            // #1361: an older backup carries only the names — write them to the legacy custom key, clear
            // stale hidden, and drop the v2 blob so the next catalog load re-migrates them (#57).
            (values["journal.customBehaviors"] as? String)?.let { joined ->
                editor.putString(JOURNAL_LEGACY_CUSTOM_PREF, joined)
                editor.remove(JOURNAL_LEGACY_HIDDEN_PREF)
                editor.remove(JOURNAL_CATALOG_V2_PREF)
            }
        }
        editor.apply()
        (values["notif.appPrefs"] as? String)?.let { applyAppNotifications(context, it) }
        runCatching {
            val provider = AiProvider.entries.firstOrNull { it.name == values["ai.provider"] } ?: return@runCatching
            AiKeyStore.saveProvider(context, provider)
            (values["ai.model"] as? String)?.let { AiKeyStore.saveModel(context, provider, it) }
        }
    }
}
