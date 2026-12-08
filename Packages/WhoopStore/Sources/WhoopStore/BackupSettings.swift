import Foundation

/// The `settings.json` payload inside a `.noopbak` backup (#1000).
///
/// A `.noopbak` is a ZIP whose first entry is the SQLite database. That round-trips every row, but the
/// user's profile (age / sex / weight / height / HR-max override) and display preferences live in
/// UserDefaults (SharedPreferences on Android), so a restore onto a fresh device silently reset them —
/// the "restore doesn't bring back settings/weight/height" half of #1000. This adds a SECOND, optional
/// ZIP entry — `settings.json`, a flat JSON object — carrying exactly one WHITELISTED set of keys.
///
/// The whitelist is the contract, defined once per platform and mirrored byte-for-byte by Android's
/// `BackupSettingsCodec` (same canonical key strings, same JSON kinds). Only stable, user-set,
/// non-device-specific values are allowed. NEVER add device ids, peripheral ids, tokens, sync cursors,
/// or anything anonymity-sensitive: backups get copied into cloud folders and attached to GitHub
/// issues, so this file must stay safe to share. Unknown keys in an incoming `settings.json` are
/// dropped on the floor; a backup with no `settings.json` (every pre-#1000 backup) is simply a
/// DB-only restore, exactly as before.
///
/// Pure JSON + UserDefaults mapping only — no ZIP code here. The container work stays in the app's
/// `DataBackup`; this lives in the package so the codec and the defaults round-trip are unit-testable
/// headlessly (`swift test --filter BackupSettingsTests`).
public enum BackupSettings {

    /// Canonical entry name inside the `.noopbak` ZIP. Matches the Android exporter byte-for-byte.
    public static let entryName = "settings.json"

    /// The JSON kind a whitelisted key must decode to. Anything else (wrong type, JSON bool posing
    /// as a number, nested objects) is dropped rather than guessed at.
    public enum Kind: Sendable {
        case int, double, string
    }

    /// THE whitelist — the only keys `settings.json` may carry, keyed by their CANONICAL names. Mirrored
    /// exactly by Android's `BackupSettingsCodec.WHITELIST`; `Tools/test_backup_settings_parity.py` fails
    /// on any difference.
    ///
    /// It carries every user preference that is not a secret and not tied to one device or strap. What stays
    /// out, and why, is listed key by key in `BackupKeyRegistryTests`.
    ///
    /// A key that only one platform has is listed on both: the other simply has no storage for it. A backup
    /// only restores on the platform that wrote it (the database is refused otherwise), so a value is in the
    /// exporting platform's own spelling (an enum case, a JSON blob). Booleans travel as 0/1.
    ///
    /// SCOPE of `journal.customBehaviors`: NAMES only, newline-joined, kept for backups made before
    /// `journal.catalog` (the whole catalog) was carried.
    public static let whitelist: [String: Kind] = [
        "profile.age": .int,
        "profile.dateOfBirth": .double,
        "profile.sex": .string,
        "profile.weightKg": .double,
        "profile.heightCm": .double,
        "profile.waistCm": .double,
        "profile.hrMax": .int,
        "profile.hrZoneThresholds": .string,
        "units.system": .string,
        "units.distance": .string,
        "units.temperature": .string,
        "units.skinTempDisplay": .string,
        "clockFormatPreference": .string,
        "effort.scale": .string,
        "dayCycle.mode": .string,
        "hrv.window": .string,
        "theme.appearance": .string,
        "accent.color": .string,
        "accent.customHex": .string,
        "chart.style": .string,
        "sleep.chart.style": .string,
        "trend.chart.style": .string,
        "noop.cardOpacityPercent": .int,
        "noop.quietMotion": .int,
        "noop.skyBehindCards": .int,
        "noop.showDayCycleBackground": .int,
        "noop.appLanguage": .string,
        "noop.bottomBarAutoHide": .int,
        "noop.overlayBottomBar": .int,
        "noop.bottomBarOpacityStep": .int,
        "noop.bottomBarScale": .double,
        "appearance.gaugeNumerals": .string,
        "noop.todayRingGauges": .int,
        "noop.liquidTodayEnabled": .int,
        "workoutKeepScreenOn": .int,
        "syncKeepScreenOn": .int,
        "noopPowerSaving": .int,
        "noopPowerSavingBatteryPct": .int,
        "noopLowRefresh": .int,
        "noopPowerSavingPauseHrvDisabled": .int,
        "noop.idleThrottleBatteryPct": .int,
        "today.sectionOrder": .string,
        "today.hiddenSections": .string,
        "sleep.sectionOrder": .string,
        "sleep.hiddenSections": .string,
        "today.dashboardCards": .string,
        "today.keyMetrics": .string,
        "today.keyMetricsDetailed": .int,
        "today.keyMetricsWindowDays": .int,
        "today.hostedCards": .string,
        "today.keyMetrics.migratedBodyBattery": .int,
        "today.keyMetrics.migratedStressVo2": .int,
        "today.migratedSkinTempEcg": .int,
        "journal.collapsedGroups": .string,
        "journal.catalog": .string,
        "journal.customBehaviors": .string,
        "workout.recentSports": .string,
        "compare.selectedIds": .string,
        "compare.rangeRaw": .string,
        "compare.correlationMethod": .string,
        "noop.hydrationTracking": .int,
        "noop.hydrationCustomSizeML": .int,
        "noop.caffeine.cutoffNudge": .int,
        "noop.caffeine.bedtimeMinutes": .int,
        "noop.experiment.behaviour": .string,
        "noop.experiment.outcome": .string,
        "noop.experiment.startedDay": .string,
        "noop.experiment.durationDays": .int,
        "noop.experiment.baselineDays": .int,
        "noopAutoDetectWorkouts": .int,
        "noopBanisterEffort": .int,
        "noopContinuousHrv": .int,
        "noopContinuousHrvOvernightOnly": .int,
        "noopExperimentalSleepV2": .int,
        "noopMotionAwareWake": .int,
        "noopPpgHrSubLagInterp": .int,
        "noopSpo2CandidateDisplay": .int,
        "noopStressPersonalBaseline": .int,
        "noopCycleAwareness": .int,
        "noopCycleAwarenessHidden": .int,
        "noopRhythmScreening": .int,
        "noop.liveSessionsBeta": .int,
        "noop.napDetectionEnabled": .int,
        "noop.hrvBaselineEpoch": .double,
        "noop.recoveryBaselineEpoch": .double,
        "behavior.doubleTapAction": .string,
        "behavior.doubleTapShortcut": .string,
        "behavior.wristOffShortcut": .string,
        "behavior.wristOnShortcut": .string,
        "behavior.autoLockOnWristOff": .int,
        "behavior.zoneCoaching": .int,
        "noop.zoneCoachRecovery": .int,
        "behavior.illnessWatch": .int,
        "behavior.batteryAlerts": .int,
        "behavior.batteryPredictiveAlerts": .int,
        "behavior.strainTargetNudge": .int,
        "behavior.weeklySummaryNudge": .int,
        "behavior.morningRecapReport": .int,
        "behavior.postWorkoutReport": .int,
        "behavior.backupResultNotify": .int,
        "behavior.cycleReadingNotify": .int,
        "noop.result.nap": .int,
        "behavior.smartAlarmEnabled": .int,
        "behavior.smartAlarmMinutes": .int,
        "behavior.smartAlarmWeekdays": .string,
        "windDown.perDayWakeMinutes": .string,
        "noop.buzzWhoop4WithAlarm": .int,
        "alarm.enabled": .int,
        "alarm.targetMinutes": .int,
        "alarm.windowMinutes": .int,
        "alarm.weekdays": .string,
        "alarm.targetOverrides": .string,
        "windDown.enabled": .int,
        "windDown.sleepNeedMinutes": .int,
        "windDown.leadMinutes": .int,
        "windDown.wakeMinutes": .int,
        "haptics.breathing": .int,
        "haptics.intervals": .int,
        "haptics.liveSession": .int,
        "haptics.workout": .int,
        "haptics.liftRest": .int,
        "inactivity.enabled": .int,
        "inactivity.thresholdMinutes": .int,
        "inactivity.reNudgeMinutes": .int,
        "inactivity.buzzLoops": .int,
        "inactivity.activeHoursEnabled": .int,
        "inactivity.activeStartMinutes": .int,
        "inactivity.activeEndMinutes": .int,
        "notif.masterEnabled": .int,
        "notif.onlyWhenWorn": .int,
        "notif.quietHoursEnabled": .int,
        "notif.quietStartMinutes": .int,
        "notif.quietEndMinutes": .int,
        "notif.appPrefs": .string,
        "notif.allOtherApps": .int,
        "notif.calls.masterEnabled": .int,
        "notif.calls.phoneEnabled": .int,
        "notif.calls.voipEnabled": .int,
        "notif.alarmTimer": .int,
        "notif.calls.pattern": .string,
        "biofeedback.resonanceBpm": .double,
        "biofeedback.resonanceLockedAt": .double,
        "biofeedback.stressCheckIn": .int,
        "biofeedback.stressAutoNudge": .int,
        "biofeedback.stressQuietHours": .int,
        "biofeedback.stressUseResonancePace": .int,
        "biofeedback.stressQuietStartMin": .int,
        "biofeedback.stressQuietEndMin": .int,
        "breathe.audioCues": .int,
        "noop.coachEnabled": .int,
        "coachBrief.enabled": .int,
        "coachBrief.timeMinutes": .int,
        "noopJournalReminder": .int,
        "updates.autoCheck": .int,
        "ai.provider": .string,
        "ai.model": .string,
        "ai.systemPrompt": .string,
        "coach.shareCategories": .string,
        "liveActivity.enabled": .int,
        "liveActivity.sync.enabled": .int,
        "liveActivity.lift.enabled": .int,
    ]

    /// Canonical JSON key → this platform's UserDefaults key, for the keys this platform stores.
    /// `journal.customBehaviors` has none: the app layer (`DataBackup`) derives it from the catalog.
    public static let appleDefaultsKey: [String: String] = [
        "profile.age": "profile.age",
        "profile.dateOfBirth": "profile.dateOfBirth",
        "profile.sex": "profile.sex",
        "profile.weightKg": "profile.weightKg",
        "profile.heightCm": "profile.heightCm",
        "profile.waistCm": "profile.waistCm",
        "profile.hrMax": "profile.hrMaxOverride",
        "profile.hrZoneThresholds": "profile.hrZoneThresholds",
        "units.system": "units.system",
        "units.distance": "units.distance",
        "units.temperature": "units.temperature",
        "units.skinTempDisplay": "units.skinTempDisplay",
        "clockFormatPreference": "clockFormatPreference",
        "effort.scale": "effort.scale",
        "dayCycle.mode": "noop.dayCycleMode",
        "hrv.window": "hrv.window",
        "theme.appearance": "theme.appearance",
        "accent.color": "accent.color",
        "accent.customHex": "accent.customHex",
        "chart.style": "chart.style",
        "sleep.chart.style": "sleep.chart.style",
        "trend.chart.style": "trend.chart.style",
        "noop.cardOpacityPercent": "noop.cardOpacityPercent",
        "noop.quietMotion": "noop.quietMotion",
        "noop.skyBehindCards": "noop.skyBehindCards",
        "noop.showDayCycleBackground": "noop.showDayCycleBackground",
        "noop.appLanguage": "noop.appLanguage",
        "noop.bottomBarAutoHide": "noop.bottomBarAutoHide",
        "noop.liquidTodayEnabled": "noop.liquidTodayEnabled",
        "workoutKeepScreenOn": "workoutKeepScreenOn",
        "syncKeepScreenOn": "syncKeepScreenOn",
        "noopPowerSaving": "noopPowerSaving",
        "noopPowerSavingBatteryPct": "noopPowerSavingBatteryPct",
        "noopLowRefresh": "noopLowRefresh",
        "noopPowerSavingPauseHrvDisabled": "noopPowerSavingPauseHrvDisabled",
        "today.sectionOrder": "today.sectionOrder",
        "today.hiddenSections": "today.hiddenSections",
        "sleep.sectionOrder": "sleep.sectionOrder",
        "sleep.hiddenSections": "sleep.hiddenSections",
        "today.dashboardCards": "today.dashboardCards",
        "today.keyMetrics": "today.keyMetrics",
        "today.keyMetricsDetailed": "today.keyMetricsDetailed",
        "today.keyMetricsWindowDays": "today.keyMetricsWindowDays",
        "today.hostedCards": "today.hostedCards",
        "today.keyMetrics.migratedBodyBattery": "today.keyMetrics.migratedBodyBattery",
        "today.keyMetrics.migratedStressVo2": "today.keyMetrics.migratedStressVo2",
        "today.migratedSkinTempEcg": "today.migratedSkinTempEcg",
        "journal.collapsedGroups": "journal.collapsedGroups",
        "journal.catalog": "journal.catalog.v2",
        "workout.recentSports": "workout.recentSports",
        "compare.selectedIds": "compare.selectedIds",
        "compare.rangeRaw": "compare.rangeRaw",
        "compare.correlationMethod": "compare.correlationMethod",
        "noop.hydrationTracking": "noop.hydrationTracking",
        "noop.hydrationCustomSizeML": "noop.hydrationCustomSizeML",
        "noop.caffeine.cutoffNudge": "noop.caffeine.cutoffNudge",
        "noop.caffeine.bedtimeMinutes": "noop.caffeine.bedtimeMinutes",
        "noop.experiment.behaviour": "noop.experiment.behaviour",
        "noop.experiment.outcome": "noop.experiment.outcome",
        "noop.experiment.startedDay": "noop.experiment.startedDay",
        "noop.experiment.durationDays": "noop.experiment.durationDays",
        "noop.experiment.baselineDays": "noop.experiment.baselineDays",
        "noopAutoDetectWorkouts": "noopAutoDetectWorkouts",
        "noopBanisterEffort": "noopBanisterEffort",
        "noopContinuousHrv": "noopContinuousHrv",
        "noopContinuousHrvOvernightOnly": "noopContinuousHrvOvernightOnly",
        "noopExperimentalSleepV2": "noopExperimentalSleepV2",
        "noopMotionAwareWake": "noopMotionAwareWake",
        "noopPpgHrSubLagInterp": "noopPpgHrSubLagInterp",
        "noopSpo2CandidateDisplay": "noopSpo2CandidateDisplay",
        "noopStressPersonalBaseline": "noopStressPersonalBaseline",
        "noopCycleAwareness": "noopCycleAwareness",
        "noopCycleAwarenessHidden": "noopCycleAwarenessHidden",
        "noopRhythmScreening": "noopRhythmScreening",
        "noop.liveSessionsBeta": "noop.liveSessionsBeta",
        "noop.hrvBaselineEpoch": "noop.hrvBaselineEpoch",
        "noop.recoveryBaselineEpoch": "noop.recoveryBaselineEpoch",
        "behavior.doubleTapAction": "behavior.doubleTapAction",
        "behavior.doubleTapShortcut": "behavior.doubleTapShortcut",
        "behavior.wristOffShortcut": "behavior.wristOffShortcut",
        "behavior.wristOnShortcut": "behavior.wristOnShortcut",
        "behavior.autoLockOnWristOff": "behavior.autoLockOnWristOff",
        "behavior.zoneCoaching": "behavior.zoneCoaching",
        "behavior.illnessWatch": "behavior.illnessWatch",
        "behavior.batteryAlerts": "behavior.batteryAlerts",
        "behavior.batteryPredictiveAlerts": "behavior.batteryPredictiveAlerts",
        "behavior.strainTargetNudge": "behavior.strainTargetNudge",
        "behavior.weeklySummaryNudge": "behavior.weeklySummaryNudge",
        "behavior.morningRecapReport": "behavior.morningRecapReport",
        "behavior.postWorkoutReport": "behavior.postWorkoutReport",
        "behavior.backupResultNotify": "behavior.backupResultNotify",
        "behavior.cycleReadingNotify": "behavior.cycleReadingNotify",
        "behavior.smartAlarmEnabled": "behavior.smartAlarmEnabled",
        "behavior.smartAlarmMinutes": "behavior.smartAlarmMinutes",
        "behavior.smartAlarmWeekdays": "behavior.smartAlarmWeekdays",
        "windDown.perDayWakeMinutes": "windDown.perDayWakeMinutes",
        "windDown.enabled": "windDown.enabled",
        "windDown.sleepNeedMinutes": "windDown.sleepNeedMinutes",
        "windDown.leadMinutes": "windDown.leadMinutes",
        "windDown.wakeMinutes": "windDown.wakeMinutes",
        "haptics.breathing": "haptics.breathing",
        "haptics.intervals": "haptics.intervals",
        "haptics.liveSession": "haptics.liveSession",
        "haptics.workout": "haptics.workout",
        "haptics.liftRest": "haptics.liftRest",
        "inactivity.enabled": "inactivity.enabled",
        "inactivity.thresholdMinutes": "inactivity.thresholdMinutes",
        "inactivity.reNudgeMinutes": "inactivity.reNudgeMinutes",
        "inactivity.buzzLoops": "inactivity.buzzLoops",
        "inactivity.activeHoursEnabled": "inactivity.activeHoursEnabled",
        "inactivity.activeStartMinutes": "inactivity.activeStartMinutes",
        "inactivity.activeEndMinutes": "inactivity.activeEndMinutes",
        "notif.masterEnabled": "notif.masterEnabled",
        "notif.onlyWhenWorn": "notif.onlyWhenWorn",
        "notif.quietHoursEnabled": "notif.quietHoursEnabled",
        "notif.quietStartMinutes": "notif.quietStartMinutes",
        "notif.quietEndMinutes": "notif.quietEndMinutes",
        "notif.appPrefs": "notif.appPrefs",
        "biofeedback.resonanceBpm": "biofeedback.resonanceBpm",
        "biofeedback.resonanceLockedAt": "biofeedback.resonanceLockedAt",
        "biofeedback.stressCheckIn": "biofeedback.stressCheckIn",
        "biofeedback.stressAutoNudge": "biofeedback.stressAutoNudge",
        "biofeedback.stressQuietHours": "biofeedback.stressQuietHours",
        "biofeedback.stressUseResonancePace": "biofeedback.stressUseResonancePace",
        "biofeedback.stressQuietStartMin": "biofeedback.stressQuietStartMin",
        "biofeedback.stressQuietEndMin": "biofeedback.stressQuietEndMin",
        "breathe.audioCues": "breathe.audioCues",
        "noop.coachEnabled": "noop.coachEnabled",
        "coachBrief.enabled": "coachBrief.enabled",
        "coachBrief.timeMinutes": "coachBrief.timeMinutes",
        "noopJournalReminder": "noopJournalReminder",
        "updates.autoCheck": "updates.autoCheck",
        "ai.provider": "ai.provider",
        "ai.model": "ai.model",
        "ai.systemPrompt": "ai.systemPrompt",
        "coach.shareCategories": "ai.shareCategories",
        "liveActivity.enabled": "liveActivity.enabled",
        "liveActivity.sync.enabled": "liveActivity.sync.enabled",
        "liveActivity.lift.enabled": "liveActivity.lift.enabled",
    ]

    /// How a value sits in UserDefaults when that differs from its JSON kind.
    enum AppleStorage {
        /// `Bool`, carried as 0/1.
        case bool
        /// A `Data` blob of JSON, carried as its text.
        case jsonData
        /// `[Int]`, carried as a JSON array string.
        case intArray
        /// `Date`, carried as epoch seconds.
        case date
    }

    static let appleStorage: [String: AppleStorage] = [
        "profile.dateOfBirth": .date,
        "noop.quietMotion": .bool,
        "noop.skyBehindCards": .bool,
        "noop.showDayCycleBackground": .bool,
        "noop.bottomBarAutoHide": .bool,
        "noop.liquidTodayEnabled": .bool,
        "workoutKeepScreenOn": .bool,
        "syncKeepScreenOn": .bool,
        "noopPowerSaving": .bool,
        "noopLowRefresh": .bool,
        "noopPowerSavingPauseHrvDisabled": .bool,
        "today.keyMetricsDetailed": .bool,
        "today.keyMetrics.migratedBodyBattery": .bool,
        "today.keyMetrics.migratedStressVo2": .bool,
        "today.migratedSkinTempEcg": .bool,
        "journal.catalog": .jsonData,
        "noop.hydrationTracking": .bool,
        "noop.caffeine.cutoffNudge": .bool,
        "noopAutoDetectWorkouts": .bool,
        "noopBanisterEffort": .bool,
        "noopContinuousHrv": .bool,
        "noopContinuousHrvOvernightOnly": .bool,
        "noopExperimentalSleepV2": .bool,
        "noopMotionAwareWake": .bool,
        "noopPpgHrSubLagInterp": .bool,
        "noopSpo2CandidateDisplay": .bool,
        "noopStressPersonalBaseline": .bool,
        "noopCycleAwareness": .bool,
        "noopCycleAwarenessHidden": .bool,
        "noopRhythmScreening": .bool,
        "noop.liveSessionsBeta": .bool,
        "behavior.autoLockOnWristOff": .bool,
        "behavior.zoneCoaching": .bool,
        "behavior.illnessWatch": .bool,
        "behavior.batteryAlerts": .bool,
        "behavior.batteryPredictiveAlerts": .bool,
        "behavior.strainTargetNudge": .bool,
        "behavior.weeklySummaryNudge": .bool,
        "behavior.morningRecapReport": .bool,
        "behavior.postWorkoutReport": .bool,
        "behavior.backupResultNotify": .bool,
        "behavior.cycleReadingNotify": .bool,
        "behavior.smartAlarmEnabled": .bool,
        "behavior.smartAlarmWeekdays": .intArray,
        "windDown.perDayWakeMinutes": .jsonData,
        "windDown.enabled": .bool,
        "haptics.breathing": .bool,
        "haptics.intervals": .bool,
        "haptics.liveSession": .bool,
        "haptics.workout": .bool,
        "haptics.liftRest": .bool,
        "inactivity.enabled": .bool,
        "inactivity.activeHoursEnabled": .bool,
        "notif.masterEnabled": .bool,
        "notif.onlyWhenWorn": .bool,
        "notif.quietHoursEnabled": .bool,
        "notif.appPrefs": .jsonData,
        "biofeedback.stressCheckIn": .bool,
        "biofeedback.stressAutoNudge": .bool,
        "biofeedback.stressQuietHours": .bool,
        "biofeedback.stressUseResonancePace": .bool,
        "breathe.audioCues": .bool,
        "noop.coachEnabled": .bool,
        "coachBrief.enabled": .bool,
        "noopJournalReminder": .bool,
        "updates.autoCheck": .bool,
        "liveActivity.enabled": .bool,
        "liveActivity.sync.enabled": .bool,
        "liveActivity.lift.enabled": .bool,
    ]

    // MARK: - Snapshot / apply (UserDefaults boundary)

    /// The whitelisted values currently SET in `defaults`, keyed canonically — the export-side
    /// snapshot. Keys the user never touched are omitted (not defaulted), so restoring this backup
    /// on another device only overwrites what was genuinely set here and leaves the rest of the
    /// target's settings alone.
    public static func snapshot(from defaults: UserDefaults) -> [String: Any] {
        var out: [String: Any] = [:]
        for (canonical, kind) in whitelist {
            guard let storageKey = appleDefaultsKey[canonical],
                  let stored = defaults.object(forKey: storageKey),
                  let raw = wireValue(stored, appleStorage[canonical]),
                  let coerced = coerce(raw, to: kind) else { continue }
            out[canonical] = coerced
        }
        return out
    }

    /// Write the whitelisted `values` (canonical keys) into `defaults` under this platform's storage
    /// keys — the restore-side apply. Non-whitelisted keys and wrong-typed values are ignored. The
    /// caller decides WHEN (DataBackup applies only after a successful DB swap, never on a failed or
    /// rolled-back restore).
    public static func apply(_ values: [String: Any], to defaults: UserDefaults) {
        for (canonical, kind) in whitelist {
            guard let raw = values[canonical],
                  let coerced = coerce(raw, to: kind),
                  let storageKey = appleDefaultsKey[canonical] else { continue }
            guard let stored = storedValue(coerced, appleStorage[canonical]) else { continue }
            defaults.set(stored, forKey: storageKey)
        }
        // #146: a backup made before the date of birth travelled carries only an age. Clear any stale local
        // date of birth then, so `ProfileStore` re-derives it from the RESTORED age on the relaunch a
        // restore forces.
        if values["profile.age"] != nil, values["profile.dateOfBirth"] == nil {
            defaults.removeObject(forKey: dobDefaultsKey)
        }
    }

    /// UserDefaults key `ProfileStore` stores the #146 date of birth under. Must match
    /// `ProfileStore.K.dateOfBirth`.
    static let dobDefaultsKey = "profile.dateOfBirth"

    private static func wireValue(_ stored: Any, _ storage: AppleStorage?) -> Any? {
        switch storage {
        case nil: return stored
        case .bool: return (stored as? Bool).map { $0 ? 1 : 0 }
        case .jsonData: return (stored as? Data).flatMap { String(data: $0, encoding: .utf8) }
        case .intArray:
            guard let ints = stored as? [Int],
                  let data = try? JSONSerialization.data(withJSONObject: ints) else { return nil }
            return String(data: data, encoding: .utf8)
        case .date: return (stored as? Date)?.timeIntervalSince1970
        }
    }

    private static func storedValue(_ wire: Any, _ storage: AppleStorage?) -> Any? {
        switch storage {
        case nil: return wire
        case .bool: return (wire as? Int).map { $0 != 0 }
        case .jsonData: return (wire as? String).map { Data($0.utf8) }
        case .intArray:
            return (wire as? String).flatMap {
                (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [Int]
            }
        case .date: return (wire as? Double).map { Date(timeIntervalSince1970: $0) }
        }
    }

    // MARK: - JSON codec

    /// Encode the whitelisted subset of `values` as the flat `settings.json` object. Returns nil when
    /// nothing whitelisted is present (the exporter then writes a DB-only backup — indistinguishable
    /// from a legacy one, which is exactly the right degrade). `.sortedKeys` keeps the output
    /// deterministic so identical settings always produce identical bytes.
    public static func encode(_ values: [String: Any]) -> Data? {
        var filtered: [String: Any] = [:]
        for (key, kind) in whitelist {
            guard let raw = values[key], let coerced = coerce(raw, to: kind) else { continue }
            filtered[key] = coerced
        }
        guard !filtered.isEmpty else { return nil }
        return try? JSONSerialization.data(withJSONObject: filtered, options: [.sortedKeys])
    }

    /// Decode a `settings.json` payload down to its whitelisted, correctly-typed subset. Malformed
    /// JSON, a non-object root, unknown keys, and wrong-typed values all degrade to "fewer keys" —
    /// never an error, because a bad settings entry must not fail a restore whose DB half is fine.
    public static func decode(_ data: Data) -> [String: Any] {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        var out: [String: Any] = [:]
        for (key, kind) in whitelist {
            guard let raw = obj[key], let coerced = coerce(raw, to: kind) else { continue }
            out[key] = coerced
        }
        return out
    }

    // MARK: - Coercion

    /// Coerce a JSON-decoded (or caller-supplied) value to the whitelist's declared kind, or nil if
    /// it can't represent one. JSON booleans arrive as `NSNumber` too, so they are explicitly refused
    /// for numeric kinds — `true` must never become age 1.
    private static func coerce(_ value: Any, to kind: Kind) -> Any? {
        switch kind {
        case .string:
            return value as? String
        case .int:
            guard let n = value as? NSNumber, !isBoolean(n) else { return nil }
            return n.intValue
        case .double:
            guard let n = value as? NSNumber, !isBoolean(n) else { return nil }
            return n.doubleValue
        }
    }

    private static func isBoolean(_ n: NSNumber) -> Bool {
#if canImport(Darwin)
        CFGetTypeID(n) == CFBooleanGetTypeID()
#else
        // corelibs Foundation boxes JSON booleans with the Objective-C `c` type encoding.
        String(cString: n.objCType) == "c"
#endif
    }
}
