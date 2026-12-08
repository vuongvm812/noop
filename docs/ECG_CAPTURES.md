# ECG captures

What NOOP derives from the MG ECG records it banks. Wire layout and the limits of what is known:
[PROTOCOL_ECG.md](PROTOCOL_ECG.md). None of this is a medical measurement or a diagnosis.

## Storage

- `ecgWaveformSample` holds each history record (R16) verbatim, capped at 36,000 rows per device.
- `ecgCapture` (GRDB `v52-ecg-capture`, Room `MIGRATION_45_46`) holds one row per reading. A reading is a
  run of records no more than 10 seconds apart. Key: `deviceId`, `startTs`.

| Column | Meaning |
|---|---|
| `startTs`, `endTs` | First and last record second, wall clock. |
| `recordCount`, `sampleCount` | Stored records and decoded samples. |
| `sampleRateHz`, `rateConfidence`, `rateStatus` | Measured rate, 0 to 1 confidence, and why. The rate is NULL when uncalibrated. |
| `quality`, `usableSeconds` | Mean record signal score and seconds above the usable threshold. |
| `beatCount`, `meanHr` | From the waveform; NULL when uncalibrated. |
| `hrvRmssd`, `hrvSdnn`, `hrvBeats` | ECG HRV of the capture (`EcgHrv`): RMSSD and SDNN in ms and clean intervals used. NULL when refused. |
| `pttMeanMs`, `pttSdMs` | Pulse arrival time and its beat-to-beat spread; NULL when not measured. |
| `prMs`, `qrsMs`, `qtMs`, `qtcMs` | Intervals of the averaged beat; `qtcMs` uses Fridericia. NULL when not measured. |
| `pWaveScore` | 0 to 1 presence of a repeating P wave; NULL when there is no averaged beat. |
| `rhythmClass`, `rhythmConfidence`, `rhythmAlertedAt`, `rhythmModelVersion` | Reserved for rhythm screening. |
| `analysisVersion` | Version of the capture pass that wrote the row, now 3. A row from an older version is derived again on the next refresh, if its records are still banked. |

Beats are only looked for in stretches of usable records, in calibration as well as in the stored result.
The strap's start-up records (empty or part-filled) are left out of the rate measurement, and an R16
record swinging across more than half of the 18-bit span is scored as artefact.

## When rows are written

`EcgCaptureAnalyzer.refresh` runs after a completed history offload and, on Apple, when the capture list
opens. It is idempotent. Only the first 600 records of a capture are analysed. An uncalibrated capture is
retried for seven days only when its status depends on the heart-rate references, which may arrive later.
When a capture's samples, rate or analysis version change, the earlier result columns are cleared, except
`rhythmAlertedAt`. When retention removes the front of a reading, the stored row is kept.

## ECG HRV

`EcgHrv` takes the R-R intervals found inside usable stretches, never takes a difference across a break
between stretches, applies the same range and ectopic cleaning as every other HRV figure, and refuses an
uncalibrated capture, under 30 usable seconds, under 20 clean intervals or more than 35% rejected. The
capture pass writes the three columns whenever it writes a row.

On Apple, the HRV reading sheet can take one from the clasp: a 60 second capture, stop, a manual-tier sync,
then `EcgHrv` over the banked records. Nothing is shown before that. Saving stores the RMSSD as
`hrv_snapshot` under source `ecg-clasp`, apart from the wrist reading's `manual-hrv`. Android computes and
stores the same columns and lists both sources, but has no clasp reading: its only capture entry is Test
Centre. It is a spot figure, not comparable to overnight HRV.

## Averaged beat and intervals

`EcgMorphologyAnalyzer` needs a calibrated rate of at least 100 Hz and at least 8 alike beats. Beats are
aligned on R, those correlating below 0.85 with the median beat are rejected (at least half must remain),
and the rest are averaged. Edges come from slope and tangent rules on that average. Amplitudes are relative
units, not millivolts.

- PR, QRS and QT are left NULL when an edge is not found or the value falls outside 60–400, 40–250 or
  180–700 ms. PR also needs `pWaveScore` of at least 0.35.
- `qtcMs` stores Fridericia (QT / RR^(1/3), median R-R in seconds) because it depends less on heart rate
  than Bazett. The detail view shows both.

### `pWaveScore`

`clamp((repeatability − 0.5) / 0.4) × clamp((size − 0.02) / 0.05)`, each clamped to 0…1, over the window
250 to 80 ms before R. `repeatability` is the correlation between the average of the odd beats and the
average of the even beats there, each with its straight-line trend removed. `size` is the height of the
averaged beat in that window, trend removed, divided by the QRS height. A high score means a wave that
repeats beat after beat and is large enough to see; it does not identify a rhythm. A weak or noisy lead
also scores low, so a reader must treat a low score as "no P wave seen", not "no P wave".

## Pulse arrival time

The delay from each R peak to the foot (intersecting tangents) of the pulse in the optical waveform. It
includes the heart's pre-ejection period, so it is a relative vascular-timing trend, not a transit time and
not a blood-pressure reading. It is shown only with the Experimental switch, which is off by default.

- The optical waveform is recorded with an ECG only while the raw-data-with-ECG gate is on.
- The history pass banks the sub-second of each optical window (R26 bytes 19–20) in `deviceMetricSample`,
  kind `ppg_window_subsecond`, kept as long as the window. Windows stored before that cannot be timed.
- The optical rate is measured from the window clock and cross-checked against the ECG beat rate.
- The ECG beat times come from a clock fitted to each run of records. A record more than 50 ms from its
  run's fit refuses the capture as `irregular_timing`; real captures stay within 16 ms.
- `no_optical` means no optical window overlaps the capture. Windows that exist but cannot be reconstructed
  give `too_few_windows`.
- Delays outside 100–450 ms and beats with a weak or outlying pulse are dropped. A result needs 20 beats,
  half of those eligible, and an SD of at most 60 ms. `EcgPulseArrivalStatus` names each refusal.

Not yet verified on a strap: that the sub-second word counts 1/32768 s, and that the ECG and optical record
times both mark the first sample.

## For code building on this

- `WhoopStore.ecgCaptures(deviceId:)` lists captures. A later feature adds its own writer for its result
  columns, on both platforms, together with its first caller.
- `EcgCaptureAnalyzer.load(store:capture:)` returns the samples, per-record quality, beat positions and
  R-R intervals of one capture. The detail view reuses the stored row's calibration.
- The capture pass computes the pulse and morphology columns with the row and stores them in the same write.
  A value it cannot compute again leaves the stored one, while the basis is unchanged. `EcgBeatMetrics.update`
  retries a settled, recent capture without a pulse arrival time once optical windows exist, writing through
  `saveEcgBeatMetrics`. `analysisVersion` is 3 so that earlier rows are computed.
- `EcgLiveMonitor` (app target) publishes elapsed time, signal quality and a provisional beat count while a
  capture runs. Live R17 samples are held in memory only.

## Validating the beat detector

`python3 Tools/ecg_validate.py` scores `EcgBeatDetector` against the PhysioNet MIT-BIH Arrhythmia and
Normal Sinus Rhythm databases, downloading them to a cache outside the repository.

## Validating intervals and pulse arrival time

`python3 Tools/ecg_morphology_validate.py` and `python3 Tools/ecg_ptt_validate.py` compile the Swift sources
and score them on public PhysioNet data, cached outside the repository. The morphology thresholds were tuned
on these same sets, so the figures are optimistic for unseen data.

| Intervals, [QT Database](https://physionet.org/content/qtdb/1.0.0/) resampled to 500 Hz, 105 records | compared | not reported | mean absolute error | median | bias |
|---|---|---|---|---|---|
| PR | 82 | 15 | 7.7 ms | 6 ms | −0.9 ms |
| QRS | 100 | 4 | 14.2 ms | 8 ms | +0.8 ms |
| QT | 92 | 10 | 35.3 ms | 13 ms | −6.1 ms |

`pWaveScore` on 60 s windows: sinus rhythm in the
[AF Database](https://physionet.org/content/afdb/1.0.0/) is at least 0.35 in 89 % of windows and atrial
fibrillation in 10 %; sinus rhythm in the [Normal Sinus Rhythm
Database](https://physionet.org/content/nsrdb/1.0.0/) in 100 %. Area under the ROC curve, sinus against
atrial fibrillation: 0.983.

Pulse arrival time: synthetic delays of 150–380 ms are recovered with a mean error of 0.3 ms (maximum
1.4 ms). On 22 seated recordings of the [Pulse Transit Time PPG
Dataset](https://physionet.org/content/pulse-transit-time-ppg/1.1.0/), finger PPG reduced to the strap's
one-second windows of 25 samples agrees with the same measure on the 500 Hz signal within 2.1 ms mean
absolute error (bias −2.1 ms, r = 0.997, delays 183–247 ms). This tests the processing, not the wrist
sensor or the strap's clocks. BIDMC was not usable: its ECG and PPG channels are not time-aligned.

QT Database, AF Database and Normal Sinus Rhythm Database are published under the Open Data Commons
Attribution License v1.0; the Pulse Transit Time dataset under the Open Database License v1.0.
