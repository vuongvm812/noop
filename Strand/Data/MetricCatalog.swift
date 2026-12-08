import Foundation
import StrandAnalytics

/// One interrogable metric: how to fetch it (key+source), how to label/format it, and whether
/// higher is better (drives delta tinting). The Metric Explorer + Compare are built from this list.
struct MetricDescriptor: Identifiable, Hashable {
    let key: String
    let title: String
    let category: String
    let unit: String
    let source: String       // "my-whoop" or "apple-health"
    let icon: String
    let decimals: Int
    let higherIsBetter: Bool?
    /// A short, plain-English one-liner for the metric (tile subtitle / catalog blurb). Optional —
    /// only the three headline scores (Charge / Effort / Rest) carry one today; everything else is nil.
    var description: String? = nil
    var id: String { source + ":" + key }

    /// Human label for the metric's source partition (catalog row caption / detail subtitle).
    var sourceLabel: String {
        switch source {
        case "apple-health": return "Apple Health"
        case "xiaomi-band":  return "Mi Band"
        case "garmin-import", "garmin-cloud": return "Garmin"
        case "nutrition-csv": return String(localized: "Nutrition")
        case "noop-mood":    return String(localized: "Mood")
        case HRVSnapshot.sourceId:    return String(localized: "Wrist reading")
        case HRVSnapshot.ecgSourceId: return String(localized: "ECG clasp")
        default:             return "Whoop"   // "my-whoop" + on-device computed sources
        }
    }

    /// True for the Effort metric (#268). Its stored value is 0–100; the effort-scale toggle converts
    /// the DISPLAYED number + unit onto WHOOP's 0–21 axis. Mirrors the Android `MetricSpec.whoopEffort`
    /// gate (`key == "strain"`) — the only value-converting metric in the catalog.
    private var isEffort: Bool { key == "strain" }

    /// #111: the skin_temp metric's stored value is EITHER an absolute skin temperature (WHOOP export gives
    /// absolute °C) OR a signed DEVIATION from the personal baseline (±°C, the live/computed pipeline) —
    /// `VitalBands.isAbsoluteSkinTemp(v)` (v >= 20 °C) tells them apart per value. A DEVIATION must convert
    /// to °F by ×9/5 with NO +32 offset; adding +32 to a deviation produced nonsense ONLY in Fahrenheit
    /// (a −4.2 °C deviation rendered as "24.4 °F" — the bug), while Celsius appended the raw deviation and
    /// looked fine. An ABSOLUTE reading still uses the full C→F (×9/5 + 32). Key-based, mirroring `isEffort`
    /// and the Android HealthScreen per-value branch.
    private var isSkinTemp: Bool { key == "skin_temp" }

    func format(_ v: Double) -> String {
        let n = decimals == 0 ? String(Int(v.rounded())) : String(format: "%.\(decimals)f", v)
        return unit.isEmpty ? n : "\(n) \(unit)"
    }

    /// Effort-aware plain format (#268): the Effort metric's stored 0–100 value is shown on the selected
    /// scale (its number + "/100"→"/21" unit); every other metric is scale-agnostic and falls through to
    /// the unit-less `format` above. Callers that don't carry an effort scale get `.hundred` (no change).
    func format(_ v: Double, effortScale: EffortScale) -> String {
        guard isEffort else { return format(v) }
        let n = UnitFormatter.effortDisplay(v, scale: effortScale)
        return "\(n) \(displayUnit(effortScale: effortScale))"
    }

    /// Unit-aware format: for the three SI-stored metrics that have a non-metric counterpart
    /// (weight/lean_mass in kg, skin_temp in °C) convert + relabel via `UnitFormatter`. The Effort
    /// metric follows its own 0–100↔0–21 scale (#268). Every other metric (%, bpm, ms, min, …) is
    /// scale-agnostic and falls through to the plain `format` above, so each toggle only ever touches
    /// the values that actually have a converted form.
    func format(_ v: Double, system: UnitSystem, temperature: TemperatureUnit,
                effortScale: EffortScale = .hundred) -> String {
        switch unit {
        case "kg":  return UnitFormatter.massFromKilograms(v, system: system)
        case "°C":
            // #111 / #622: skin_temp is bimodal — absolute (import) vs ±deviation (live). Use
            // SkinTempDisplay so deviation units read "Δ°C" / "Δ°F" and stay signed.
            if isSkinTemp {
                return SkinTempDisplay.format(v, fahrenheit: temperature == .fahrenheit, decimals: decimals)
            }
            return UnitFormatter.temperatureFromCelsius(v, unit: temperature, decimals: decimals)
        default:    return isEffort ? format(v, effortScale: effortScale) : format(v)
        }
    }

    /// Like `format`, but for a DIFFERENCE between two values (e.g. the Δ StatTile). A temperature
    /// delta scales by 9/5 with NO +32 offset; mass/distance deltas scale by their plain factor; an
    /// Effort delta rescales 0–100→0–21 on the WHOOP scale (#268, no offset — it's a magnitude). The
    /// caller supplies the magnitude (sign is rendered separately).
    func formatDelta(_ v: Double, system: UnitSystem, temperature: TemperatureUnit,
                     effortScale: EffortScale = .hundred) -> String {
        switch unit {
        case "kg":  return UnitFormatter.massFromKilograms(v, system: system)
        case "°C":  return UnitFormatter.temperatureDeltaFromCelsius(v, unit: temperature, decimals: decimals)
        default:
            guard isEffort else { return format(v) }
            // A delta on the 0–100 axis rescales by the same ×21/100 factor (the offset-free `effortValue`).
            let n = UnitFormatter.effortDisplay(v, scale: effortScale)
            return "\(n) \(displayUnit(effortScale: effortScale))"
        }
    }

    /// The unit LABEL as displayed (e.g. the trailing chip in the Metric Explorer list), mapped to the
    /// active system. Only the convertible units change; everything else returns its stored label.
    func displayUnit(system: UnitSystem, temperature: TemperatureUnit,
                     effortScale: EffortScale = .hundred) -> String {
        switch unit {
        case "kg":  return UnitFormatter.massUnit(system)
        case "°C":  return UnitFormatter.temperatureUnit(temperature)
        default:    return isEffort ? displayUnit(effortScale: effortScale) : unit
        }
    }

    /// The Effort metric's unit LABEL on the selected scale — "/100" or "/21" (#268). Non-Effort metrics
    /// return their stored label unchanged. Mirrors the Android `MetricSpec.displayUnit` swap.
    func displayUnit(effortScale: EffortScale) -> String {
        guard isEffort else { return unit }
        return "/" + UnitFormatter.effortScaleMax(effortScale)
    }
}

/// Canonical catalog — mirrors the WHOOP "Trend View" plus Apple Health body metrics.
/// Keys match exactly what the importers write into metricSeries.
enum MetricCatalog {
    static let categories = ["Heart", "Charge", "Rest", "Effort", "Health", "Nutrition", "Mind"]

    static let all: [MetricDescriptor] = [
        // ── Heart
        d("avg_hr", String(localized: "Average Heart Rate"), "Heart", "bpm", "my-whoop", "heart", 0, nil),
        d("max_hr", String(localized: "Max Heart Rate"), "Heart", "bpm", "my-whoop", "bolt.heart", 0, nil),
        d("energy_kcal", String(localized: "Calories"), "Heart", "kcal", "my-whoop", "flame", 0, nil),
        d("vo2max", String(localized: "VO₂ Max"), "Heart", "", "apple-health", "lungs.fill", 1, true),
        d("fitness_age", String(localized: "Fitness Age"), "Heart", "yrs", "my-whoop", "figure.run", 0, false),
        d("vo2max_est", String(localized: "VO₂ Max (estimated)"), "Heart", "", "my-whoop", "lungs", 1, true),
        d("vitality", String(localized: "Vitality"), "Heart", "", "my-whoop", "sparkles", 0, true),
        d("body_age", String(localized: "Body Age"), "Heart", "yrs", "my-whoop", "figure.stand", 0, false),
        // NOOP's own race predictions (`RacePredictor` history, computed "-noop" id), beside Garmin's race_*_s.
        d("race_pred_5k_s", String(localized: "NOOP 5K prediction"), "Heart", "s", "my-whoop", "stopwatch", 0, false),
        d("race_pred_10k_s", String(localized: "NOOP 10K prediction"), "Heart", "s", "my-whoop", "stopwatch", 0, false),
        d("race_pred_half_s", String(localized: "NOOP half marathon prediction"), "Heart", "s", "my-whoop", "stopwatch", 0, false),
        d("race_pred_marathon_s", String(localized: "NOOP marathon prediction"), "Heart", "s", "my-whoop", "stopwatch", 0, false),

        // Spot HRV readings, one entry per way of taking them; never merged with the overnight "hrv".
        d(HRVSnapshot.metricKey, String(localized: "HRV reading (wrist)"), "Heart", "ms", HRVSnapshot.sourceId, "waveform.path", 0, true),
        d(HRVSnapshot.metricKey, String(localized: "HRV reading (ECG clasp)"), "Heart", "ms", HRVSnapshot.ecgSourceId, "waveform.path.ecg", 0, true),
        // Derived on read from `ecgCapture` (see `Repository.ecgPulseArrivalSeries`); hidden until its
        // Experimental switch is on.
        d(ecgPulseArrivalKey, String(localized: "Pulse arrival time"), "Heart", "ms", "my-whoop", "waveform.path.ecg", 0, nil,
          String(localized: "Relative vascular timing from your ECG captures. Compare it only with your own readings.")),

        // ── Charge (was Recovery)
        d("recovery", String(localized: "Charge"), "Charge", "%", "my-whoop", "heart.circle", 0, true,
          String(localized: "How recovered you are, led by HRV versus your personal baseline.")),
        d("hrv", String(localized: "Heart Rate Variability"), "Charge", "ms", "my-whoop", "waveform.path.ecg", 0, true),
        d("rhr", String(localized: "Resting Heart Rate"), "Charge", "bpm", "my-whoop", "heart", 0, false),
        d("resp_rate", String(localized: "Respiratory Rate"), "Charge", "rpm", "my-whoop", "lungs", 1, nil),
        d("spo2", String(localized: "Blood Oxygen"), "Charge", "%", "my-whoop", "drop", 0, true),
        d("skin_temp", String(localized: "Skin Temperature"), "Charge", "°C", "my-whoop", "thermometer", 1, nil),

        // ── Rest (was Sleep)
        d("sleep_performance", String(localized: "Rest"), "Rest", "%", "my-whoop", "moon.stars", 0, true,
          String(localized: "How restorative your sleep was: duration, efficiency, deep+REM, timing.")),
        d("in_bed_min", String(localized: "Time in Bed"), "Rest", "min", "my-whoop", "bed.double", 0, nil),
        d("sleep_total_min", String(localized: "Asleep Time"), "Rest", "min", "my-whoop", "moon.zzz", 0, true),
        d("hours_vs_needed_pct", String(localized: "Hours vs Needed"), "Rest", "%", "my-whoop", "gauge.medium", 0, true),
        d("sleep_consistency", String(localized: "Sleep Consistency"), "Rest", "%", "my-whoop", "calendar", 0, true),
        d("restorative_pct", String(localized: "Restorative Sleep"), "Rest", "%", "my-whoop", "sparkles", 0, true),
        d("restorative_min", String(localized: "Restorative Sleep"), "Rest", "min", "my-whoop", "sparkles", 0, true),
        d("sleep_efficiency", String(localized: "Sleep Efficiency"), "Rest", "%", "my-whoop", "bed.double.fill", 0, true),
        d("sleep_deep_min", String(localized: "Deep (SWS) Sleep"), "Rest", "min", "my-whoop", "moon.fill", 0, true),
        d("sleep_rem_min", String(localized: "REM Sleep"), "Rest", "min", "my-whoop", "moon.haze", 0, true),
        d("sleep_light_min", String(localized: "Light Sleep"), "Rest", "min", "my-whoop", "moon", 0, nil),
        d("sleep_need_min", String(localized: "Sleep Need"), "Rest", "min", "my-whoop", "gauge", 0, nil),
        d("sleep_debt_min", String(localized: "Sleep Debt"), "Rest", "min", "my-whoop", "exclamationmark.circle", 0, false),

        // ── Effort (was Strain)
        d("strain", String(localized: "Effort"), "Effort", "/100", "my-whoop", "flame", 1, nil,
          String(localized: "Cardiovascular load for the day, on a 0-100 scale (was 0-21).")),
        d("steps", String(localized: "Steps"), "Effort", "", "apple-health", "figure.walk", 0, true),
        // WHOOP 5.0 / MG exposes a measured daily step count. Declared AFTER apple-health on purpose:
        // the bare-key `first { key == "steps" }` resolvers (LabBookView, CompareView, the TabRoute
        // `.metric` fallback) keep their prior apple-health default, so this entry's position never
        // changes where any of them tap through. The Today card/tile route to it EXPLICITLY by source
        // (`.metricSourced` / `todayStepsMetric`), which is what actually needs it.
        d("steps", String(localized: "Steps"), "Effort", "steps", "my-whoop", "figure.walk", 0, true),
        // On-device steps ESTIMATE for a WHOOP 4.0 (no real step count over BLE): the strap's daily
        // motion volume scaled by a personal calibration. Stored under the computed "-noop" source, so
        // it reads through the same exploreSeries fallback fitness_age/vitality use. Distinct from the
        // real "steps" above — labelled "(estimated)" so it's never mistaken for a measured count.
        d("steps_est", String(localized: "Steps (estimated)"), "Effort", "steps", "my-whoop", "figure.walk.motion", 0, true,
          String(localized: "Estimated from your WHOOP's motion, calibrated to your phone. Not a measured step count.")),
        d("hr_zones13_min", String(localized: "HR Zones 1-3"), "Effort", "min", "my-whoop", "heart", 0, nil),
        d("hr_zones45_min", String(localized: "HR Zones 4-5"), "Effort", "min", "my-whoop", "heart.fill", 0, nil),
        d("hr_zones_all_min", String(localized: "HR Zones (All)"), "Effort", "min", "my-whoop", "heart.text.square", 0, nil),
        d("strength_min", String(localized: "Strength Activity Time"), "Effort", "min", "my-whoop", "dumbbell", 0, nil),
        d("active_kcal", String(localized: "Active Energy"), "Effort", "kcal", "apple-health", "flame.fill", 0, nil),

        // ── Health / Body
        d("weight", String(localized: "Weight"), "Health", "kg", "apple-health", "scalemass", 1, nil),
        d("body_fat", String(localized: "Body Fat"), "Health", "%", "apple-health", "percent", 1, false),
        d("lean_mass", String(localized: "Lean Body Mass"), "Health", "kg", "apple-health", "figure.arms.open", 1, true),
        d("bmi", "BMI", "Health", "", "apple-health", "figure", 1, nil),
        d("stress", String(localized: "Day Stress"), "Health", "/3", "my-whoop", "gauge.with.dots.needle.50percent", 1, false),

        // ── Nutrition (imported from a food-tracker CSV: calories-in alongside calories-out)
        d("calories_in", String(localized: "Calories In"), "Nutrition", "kcal", "nutrition-csv", "fork.knife", 0, nil),
        d("protein_g", String(localized: "Protein"), "Nutrition", "g", "nutrition-csv", "p.circle", 0, nil),
        d("carbs_g", String(localized: "Carbs"), "Nutrition", "g", "nutrition-csv", "c.circle", 0, nil),
        d("fat_g", String(localized: "Fat"), "Nutrition", "g", "nutrition-csv", "f.circle", 0, nil),

        // ── Mind (daily mood check-in, 1–5; non-clinical self-tracking)
        d("mood", String(localized: "Mood"), "Mind", "/5", "noop-mood", "face.smiling", 0, true),

        // ── Garmin Connect export (garmin-import): the series its JSON files add beyond the daily rollups.
        d("sleep_awake_count", String(localized: "Awakenings"), "Rest", "", "garmin-import", "moon.zzz", 0, false),
        d("sleep_restless_moments", String(localized: "Restless moments"), "Rest", "", "garmin-import", "moon.zzz", 0, false),
        d("sleep_stress", String(localized: "Sleep stress"), "Rest", "", "garmin-import", "waveform.path.ecg", 0, false),
        d("sleep_awake_min", String(localized: "Awake during sleep"), "Rest", "min", "garmin-import", "moon.zzz", 0, false),
        d("nap_min", String(localized: "Naps"), "Rest", "min", "garmin-import", "powersleep", 0, nil),
        d("sleep_score_quality", String(localized: "Sleep quality score"), "Rest", "", "garmin-import", "moon.stars", 0, true),
        d("sleep_score_duration", String(localized: "Sleep duration score"), "Rest", "", "garmin-import", "moon.stars", 0, true),
        d("sleep_score_recovery", String(localized: "Sleep recovery score"), "Rest", "", "garmin-import", "moon.stars", 0, true),
        d("sleep_score_deep", String(localized: "Deep sleep score"), "Rest", "", "garmin-import", "moon.fill", 0, true),
        d("sleep_score_rem", String(localized: "REM sleep score"), "Rest", "", "garmin-import", "moon.haze", 0, true),
        d("sleep_score_restfulness", String(localized: "Sleep restfulness score"), "Rest", "", "garmin-import", "moon.stars", 0, true),
        d("hr_min", String(localized: "Min heart rate"), "Heart", "bpm", "garmin-import", "heart", 0, nil),
        d("hr_overnight", String(localized: "Overnight heart rate"), "Heart", "bpm", "garmin-import", "heart", 0, false),
        d("resp_overnight", String(localized: "Overnight respiratory rate"), "Heart", "rpm", "garmin-import", "lungs", 1, nil),
        d("spo2_min", String(localized: "Lowest blood oxygen"), "Heart", "%", "garmin-import", "drop", 0, true),
        d("bmr_kcal", String(localized: "Resting calories"), "Effort", "kcal", "garmin-import", "flame", 0, nil),
        d("floors_ascended_m", String(localized: "Floors climbed"), "Effort", "m", "garmin-import", "figure.stairs", 0, nil),
        d("moderate_min", String(localized: "Moderate intensity"), "Effort", "min", "garmin-import", "figure.walk", 0, true),
        d("vigorous_min", String(localized: "Vigorous intensity"), "Effort", "min", "garmin-import", "figure.run", 0, true),
        d("height_m", String(localized: "Height"), "Health", "m", "garmin-import", "ruler", 2, nil),
        d("ftp_w", String(localized: "Functional threshold power"), "Heart", "W", "garmin-import", "bolt", 0, true),
        d("lactate_threshold_hr", String(localized: "Lactate threshold heart rate"), "Heart", "bpm", "garmin-import", "heart", 0, nil),
        d("race_5k_s", String(localized: "5K race prediction"), "Heart", "s", "garmin-import", "stopwatch", 0, false),
        d("race_10k_s", String(localized: "10K race prediction"), "Heart", "s", "garmin-import", "stopwatch", 0, false),
        d("race_half_s", String(localized: "Half marathon prediction"), "Heart", "s", "garmin-import", "stopwatch", 0, false),
        d("race_marathon_s", String(localized: "Marathon prediction"), "Heart", "s", "garmin-import", "stopwatch", 0, false),
        d("stress_max", String(localized: "Max stress"), "Charge", "", "garmin-import", "waveform.path.ecg", 0, false),
        d("stress_low_min", String(localized: "Low stress time"), "Charge", "min", "garmin-import", "waveform.path.ecg", 0, true),
        d("stress_medium_min", String(localized: "Medium stress time"), "Charge", "min", "garmin-import", "waveform.path.ecg", 0, nil),
        d("stress_high_min", String(localized: "High stress time"), "Charge", "min", "garmin-import", "waveform.path.ecg", 0, false),
        d("body_battery_charged", String(localized: "Body Battery charged"), "Charge", "", "garmin-import", "battery.100", 0, true),
        d("body_battery_drained", String(localized: "Body Battery drained"), "Charge", "", "garmin-import", "battery.25", 0, nil),
        d("sweat_loss_ml", String(localized: "Sweat loss"), "Effort", "ml", "garmin-import", "drop.fill", 0, nil),

        // ── Body Battery computed on-device (`BodyBatteryEngine`), stored under the "-noop" source.
        d("body_battery_end", String(localized: "Body Battery"), "Charge", "", "my-whoop", "battery.75", 0, true),
        d("body_battery_charged", String(localized: "Body Battery charged"), "Charge", "", "my-whoop", "battery.100", 0, true),
        d("body_battery_drained", String(localized: "Body Battery drained"), "Charge", "", "my-whoop", "battery.25", 0, nil),
        d("body_battery_recharge", String(localized: "Body Battery recharge"), "Charge", "", "my-whoop", "battery.100.bolt", 0, true),

        // ── Mi Band (imported from Mi Fitness). Same metricSeries mechanism as Apple Health /
        //    Nutrition, so these light up Explore, Compare and the correlation scan. Distinct
        //    `source` keeps them comparable against the WHOOP/Apple versions rather than colliding.
        d("avg_hr", String(localized: "Average Heart Rate"), "Heart", "bpm", "xiaomi-band", "heart", 0, nil),
        d("max_hr", String(localized: "Max Heart Rate"), "Heart", "bpm", "xiaomi-band", "bolt.heart", 0, nil),
        d("active_kcal", String(localized: "Active Energy"), "Effort", "kcal", "xiaomi-band", "flame.fill", 0, nil),
        d("vitality", String(localized: "Vitality"), "Heart", "", "xiaomi-band", "sparkles", 0, true),
        d("rhr", String(localized: "Resting Heart Rate"), "Charge", "bpm", "xiaomi-band", "heart", 0, false),
        d("spo2", String(localized: "Blood Oxygen"), "Charge", "%", "xiaomi-band", "drop", 0, true),
        d("sleep_total_min", String(localized: "Asleep Time"), "Rest", "min", "xiaomi-band", "moon.zzz", 0, true),
        d("sleep_deep_min", String(localized: "Deep (SWS) Sleep"), "Rest", "min", "xiaomi-band", "moon.fill", 0, true),
        d("sleep_rem_min", String(localized: "REM Sleep"), "Rest", "min", "xiaomi-band", "moon.haze", 0, true),
        d("sleep_light_min", String(localized: "Light Sleep"), "Rest", "min", "xiaomi-band", "moon", 0, nil),
        d("sleep_score", String(localized: "Sleep Score"), "Rest", "", "xiaomi-band", "moon.stars", 0, true),
        d("steps", String(localized: "Steps"), "Effort", "", "xiaomi-band", "figure.walk", 0, true),
        d("intensity_min", String(localized: "Intensity Minutes"), "Effort", "min", "xiaomi-band", "figure.run", 0, true),
        d("stress", String(localized: "Stress"), "Health", "/100", "xiaomi-band", "gauge.with.dots.needle.50percent", 0, false),
    ]

    static let ecgPulseArrivalKey = "ecg_pat_ms"

    static func inCategory(_ c: String) -> [MetricDescriptor] {
        let showsPulse = UserDefaults.standard.bool(forKey: PuffinExperiment.ecgPulseArrivalKey)
        return all.filter { $0.category == c && (showsPulse || $0.key != ecgPulseArrivalKey) }
    }

    /// Explicit fused view for the rolling-average tile, not a replacement for source-specific entries.
    static let combinedStepsSource = "noop-combined-steps"

    static func metric(key: String, source: String) -> MetricDescriptor? {
        if key == "steps", source == combinedStepsSource {
            return d("steps", String(localized: "Steps"), "Effort", "", source, "figure.walk", 0, true)
        }
        return all.first { $0.key == key && $0.source == source }
    }

    /// The source the Today steps tile taps through to, matching the value it displays. Precedence
    /// mirrors Android's `TodayScreen` (#377): the measured WHOOP 5.0 / MG count, else the imported
    /// Apple Health count, else the WHOOP 4.0 motion estimate. `hasImportedSteps` defaults false so
    /// existing callers keep the measured-or-estimate behaviour unchanged.
    static func todayStepsMetric(hasMeasuredSteps: Bool, hasImportedSteps: Bool = false) -> MetricDescriptor? {
        if hasMeasuredSteps { return metric(key: "steps", source: "my-whoop") }
        if hasImportedSteps { return metric(key: "steps", source: "apple-health") }
        return metric(key: "steps_est", source: "my-whoop")
    }

    /// The detail the Today Calories tile and card open (#616, #51): the day's TOTAL energy, which
    /// `Repository.exploreSeries` resolves per day through `DayCalories` exactly as the tile does, so the
    /// number and the chart it opens cannot disagree whichever store a day came from.
    static var todayCaloriesMetric: MetricDescriptor { metric(key: "energy_kcal", source: "my-whoop")! }

    /// Localized display name for a catalog category, mapped AT THE RENDER SITE only. The
    /// catalog's `category` VALUES stay English identifiers on purpose (`inCategory` and the
    /// colour-world / gradient switches compare them raw), so screens must never feed this
    /// function's output back into matching logic. Unknown values pass through untranslated.
    static func categoryDisplayName(_ category: String) -> String {
        switch category {
        case "Heart":     return String(localized: "Heart")
        case "Charge":    return String(localized: "Charge")
        case "Rest":      return String(localized: "Rest")
        case "Effort":    return String(localized: "Effort")
        case "Health":    return String(localized: "Health")
        case "Nutrition": return String(localized: "Nutrition")
        case "Mind":      return String(localized: "Mind")
        default:          return category
        }
    }

    private static func d(_ key: String, _ title: String, _ category: String, _ unit: String,
                          _ source: String, _ icon: String, _ decimals: Int,
                          _ higherIsBetter: Bool?, _ description: String? = nil) -> MetricDescriptor {
        MetricDescriptor(key: key, title: title, category: category, unit: unit,
                         source: source, icon: icon, decimals: decimals, higherIsBetter: higherIsBetter,
                         description: description)
    }
}
