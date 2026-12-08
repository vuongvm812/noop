package com.noop.analytics

import com.noop.data.GravitySample
import com.noop.data.HrSample
import com.noop.data.RrInterval
import kotlin.math.max
import kotlin.math.min

/**
 * A 0–100 intraday energy reserve, computed on-device. Swift twin: `BodyBatteryEngine`, whose header
 * and constant docs carry the rationale; docs/ANALYTICS.md carries the same table. Only + − × ÷, min
 * and max touch the numbers, so both platforms produce identical Doubles.
 */
object BodyBatteryEngine {

    const val slotSeconds: Long = 900L
    const val chargeWeight: Double = 0.7
    const val restWeight: Double = 0.3
    const val neutralLevel: Double = 50.0
    const val sleepRechargePerHour: Double = 8.0
    const val restQualityFloor: Double = 0.5
    const val restQualitySpan: Double = 0.75
    const val hrvFactorMin: Double = 0.75
    const val hrvFactorMax: Double = 1.25
    const val calmStressLevel: Double = 1.0
    const val stillFraction: Double = 0.90
    const val calmRechargePerHour: Double = 4.0
    const val awakeDrainPerHour: Double = 0.5
    const val stressDrainPerLevelHour: Double = 1.5
    const val activeDrainPerHour: Double = 2.75
    const val drainPerTrimp: Double = 0.12
    const val nightGapSeconds: Long = 7_200L
    const val morningCutoffSeconds: Long = 54_000L

    /** One sleep span, unix seconds. */
    data class SleepSpan(val start: Long, val end: Long)

    /** See the Swift `Inputs` field docs. */
    data class Inputs(
        val dayStartTs: Long,
        val endTs: Long,
        val charge: Double? = null,
        val rest: Double? = null,
        val previousEnd: Double? = null,
        val hrvRatio: Double? = null,
        val sleeps: List<SleepSpan> = emptyList(),
        val stressHours: List<DaytimeStress.HourPoint> = emptyList(),
        val hr: List<HrSample> = emptyList(),
        val gravity: List<GravitySample> = emptyList(),
        val restingHR: Double = StrainScorer.defaultRestingHR,
        val maxHR: Double = StrainScorer.defaultMaxHR().toDouble(),
    )

    /** Where the start level came from; [raw] matches the Swift raw value. */
    enum class StartSource(val raw: String) {
        CHARGE_AND_REST("chargeAndRest"), CHARGE("charge"), REST("rest"),
        CARRIED("carried"), NEUTRAL("neutral"),
    }

    /** The level at the END of one slot. */
    data class Point(val ts: Long, val level: Double)

    data class Result(
        val points: List<Point>,
        val startLevel: Double,
        val startSource: StartSource,
        val endLevel: Double,
        val charged: Double,
        val drained: Double,
        val overnightRecharge: Double?,
    )

    /** The morning level and its source. Swift twin: `BodyBatteryEngine.startLevel`. */
    fun startLevel(charge: Double?, rest: Double?, previousEnd: Double?): Pair<Double, StartSource> = when {
        charge != null && rest != null ->
            clamp(chargeWeight * charge + restWeight * rest) to StartSource.CHARGE_AND_REST
        charge != null -> clamp(charge) to StartSource.CHARGE
        rest != null -> clamp(rest) to StartSource.REST
        previousEnd != null -> clamp(previousEnd) to StartSource.CARRIED
        else -> neutralLevel to StartSource.NEUTRAL
    }

    /** Sleep recharge multiplier from Rest and HRV-vs-baseline. Swift twin: `BodyBatteryEngine.qualityFactor`. */
    fun qualityFactor(rest: Double?, hrvRatio: Double?): Double {
        val fromRest = rest?.let { restQualityFloor + restQualitySpan * (clamp(it) / 100.0) } ?: 1.0
        val fromHrv = hrvRatio?.let { min(max(it, hrvFactorMin), hrvFactorMax) } ?: 1.0
        return fromRest * fromHrv
    }

    /** [compute] with the stress hours scored from the day's own streams. Swift twin:
     *  `BodyBatteryEngine.computeFromStreams`. */
    fun computeFromStreams(input: Inputs, rr: List<RrInterval>, tzOffsetSeconds: Long): Result? =
        compute(
            input.copy(
                stressHours = DaytimeStress.analyze(input.hr, rr, input.gravity, tzOffsetSeconds).hours,
            ),
        )

    /** The day's series, or null when there is nothing at all to model. Swift twin: `BodyBatteryEngine.compute`. */
    fun compute(input: Inputs): Result? {
        val span = input.endTs - input.dayStartTs
        if (span <= 0) return null
        val sleeps = mergedSleeps(input.sleeps)
        val hr = input.hr.filter { it.ts >= input.dayStartTs && it.ts < input.endTs }.sortedBy { it.ts }
        val slotCount = ((span + slotSeconds - 1) / slotSeconds).toInt()
        val daySleeps = sleeps.filter { it.end > input.dayStartTs && it.start < input.endTs }
        if (hr.isEmpty() && daySleeps.isEmpty() && input.charge == null && input.rest == null) return null

        // Cardiac load per slot, awake samples only.
        val trimp = DoubleArray(slotCount)
        val worn = BooleanArray(slotCount)
        val reserve = input.maxHR - input.restingHR
        val durations = StrainScorer.sampleDurationsMinutes(hr)
        var sleepIndex = 0
        for (i in hr.indices) {
            val ts = hr[i].ts
            val slot = ((ts - input.dayStartTs) / slotSeconds).toInt()
            worn[slot] = true
            while (sleepIndex < daySleeps.size && daySleeps[sleepIndex].end <= ts) sleepIndex += 1
            val asleep = sleepIndex < daySleeps.size && daySleeps[sleepIndex].start <= ts
            if (!asleep && reserve > 0) {
                trimp[slot] += StrainScorer.zoneWeight(hr[i].bpm.toDouble(), input.restingHR, reserve)
                    .toDouble() * durations[i]
            }
        }

        // Stillness per slot.
        val motionRecords = IntArray(slotCount)
        val stillRecords = IntArray(slotCount)
        for (p in WorkoutDetector.activitySeries(input.gravity)) {
            if (p.ts < input.dayStartTs || p.ts >= input.endTs) continue
            val slot = ((p.ts - input.dayStartTs) / slotSeconds).toInt()
            motionRecords[slot] += 1
            if (p.intensity <= WorkoutDetector.motionThreshold) stillRecords[slot] += 1
        }

        val quality = qualityFactor(input.rest, input.hrvRatio)
        val hours = input.stressHours.sortedBy { it.startTs }
        var hourIndex = 0
        val deltas = DoubleArray(slotCount)
        for (slot in 0 until slotCount) {
            val from = input.dayStartTs + slot * slotSeconds
            val to = min(from + slotSeconds, input.endTs)
            val seconds = to - from
            var asleepSeconds = 0L
            for (s in daySleeps) asleepSeconds += max(0L, min(s.end, to) - max(s.start, from))
            var delta = sleepRechargePerHour * quality * (asleepSeconds.toDouble() / 3600.0)
            val awakeHours = (seconds - asleepSeconds).toDouble() / 3600.0
            while (hourIndex < hours.size && hours[hourIndex].startTs + DaytimeStress.bucketSeconds <= from) {
                hourIndex += 1
            }
            val hour = if (hourIndex < hours.size && hours[hourIndex].startTs <= from) hours[hourIndex] else null
            if (awakeHours > 0 && worn[slot]) {
                val still = motionRecords[slot] > 0 &&
                    stillRecords[slot].toDouble() / motionRecords[slot].toDouble() >= stillFraction
                val level = hour?.level
                if (hour?.maskedForActivity == true) {
                    delta -= activeDrainPerHour * awakeHours
                } else if (level != null && level < calmStressLevel && still && trimp[slot] == 0.0) {
                    delta += calmRechargePerHour * ((calmStressLevel - level) / calmStressLevel) * awakeHours
                } else {
                    delta -= (awakeDrainPerHour + stressDrainPerLevelHour * (level ?: 0.0)) * awakeHours
                }
                delta -= drainPerTrimp * trimp[slot]
            }
            deltas[slot] = delta
        }

        val night = mainNight(sleeps, input.dayStartTs, input.endTs)

        val (startValue, startSource) = startLevel(input.charge, input.rest, input.previousEnd)
        val scored = startSource == StartSource.CHARGE_AND_REST || startSource == StartSource.CHARGE ||
            startSource == StartSource.REST
        var anchor = 0
        if (scored) {
            // Without a night sleep the morning is the start of the waking window.
            val wake = night?.end ?: (input.dayStartTs + DaytimeStress.wakingStartHour * 3600L)
            anchor = ((wake - input.dayStartTs + slotSeconds / 2) / slotSeconds)
                .coerceIn(0L, slotCount.toLong()).toInt()
        }

        // levels[i] is the level at the start of slot i; levels[slotCount] at endTs.
        val levels = DoubleArray(slotCount + 1)
        levels[anchor] = startValue
        for (i in anchor until slotCount) levels[i + 1] = clamp(levels[i] + deltas[i])
        for (i in anchor - 1 downTo 0) levels[i] = clamp(levels[i + 1] - deltas[i])
        // Continue from yesterday: shift the pre-wake path onto its end level, fading out toward wake.
        val carried = input.previousEnd
        if (scored && carried != null && anchor > 0) {
            val offset = clamp(carried) - levels[0]
            for (i in 0 until anchor) {
                levels[i] = clamp(levels[i] + offset * ((anchor - i).toDouble() / anchor.toDouble()))
            }
        }

        var charged = 0.0
        var drained = 0.0
        val points = ArrayList<Point>(slotCount)
        for (i in 0 until slotCount) {
            val change = levels[i + 1] - levels[i]
            if (change > 0) charged += change else drained -= change
            points.add(Point(min(input.dayStartTs + (i + 1) * slotSeconds, input.endTs), levels[i + 1]))
        }

        var overnight: Double? = null
        val n = night
        if (scored && n != null) {
            val p = input.previousEnd
            overnight = if (p != null) {
                val beforeMidnight = sleepRechargePerHour * quality * (n.secondsBeforeDay.toDouble() / 3600.0)
                min(startValue, max(0.0, startValue - clamp(p) + beforeMidnight))
            } else {
                min(startValue, sleepRechargePerHour * quality * (n.asleepSeconds.toDouble() / 3600.0))
            }
        }

        return Result(points, startValue, startSource, levels[slotCount], charged, drained, overnight)
    }

    /** One night: spans chained across gaps of at most [nightGapSeconds]. See the Swift `Night` docs. */
    internal data class Night(val end: Long, val asleepSeconds: Long, val secondsBeforeDay: Long)

    /** The day's night, for the wake anchor and overnight recharge only. Swift twin:
     *  `BodyBatteryEngine.mainNight`. */
    internal fun mainNight(sleeps: List<SleepSpan>, dayStartTs: Long, endTs: Long): Night? {
        val nights = ArrayList<Night>()
        for (s in sleeps) {
            if (s.start >= endTs) continue
            val seconds = s.end - s.start
            val before = max(0L, min(s.end, dayStartTs) - s.start)
            val last = nights.lastOrNull()
            if (last != null && s.start - last.end <= nightGapSeconds) {
                nights[nights.size - 1] =
                    Night(s.end, last.asleepSeconds + seconds, last.secondsBeforeDay + before)
            } else {
                nights.add(Night(s.end, seconds, before))
            }
        }
        val ending = nights.filter { it.end > dayStartTs && it.end <= endTs }
        val morning = ending.filter { it.end < dayStartTs + morningCutoffSeconds }
        var best: Night? = null
        for (n in morning.ifEmpty { ending }) {
            val b = best
            if (b != null && b.asleepSeconds >= n.asleepSeconds) continue
            best = n
        }
        return best
    }

    /** Swift twin: `BodyBatteryEngine.clamp`. */
    internal fun clamp(v: Double): Double = min(max(v, 0.0), 100.0)

    /** Sleep spans sorted and merged. Swift twin: `BodyBatteryEngine.mergedSleeps`. */
    internal fun mergedSleeps(sleeps: List<SleepSpan>): List<SleepSpan> {
        val out = ArrayList<SleepSpan>()
        for (s in sleeps.filter { it.end > it.start }.sortedWith(compareBy({ it.start }, { it.end }))) {
            val last = out.lastOrNull()
            if (last != null && s.start <= last.end) {
                out[out.size - 1] = SleepSpan(last.start, max(last.end, s.end))
            } else {
                out.add(s)
            }
        }
        return out
    }
}
