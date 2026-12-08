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
| `hrvRmssd`, `hrvSdnn`, `hrvBeats` | Reserved for an ECG HRV reading. |
| `pttMeanMs`, `pttSdMs`, `prMs`, `qrsMs`, `qtMs`, `qtcMs`, `pWaveScore` | Reserved for pulse arrival time and beat morphology. |
| `rhythmClass`, `rhythmConfidence`, `rhythmAlertedAt`, `rhythmModelVersion` | Reserved for rhythm screening. |
| `analysisVersion` | Version of the capture pass that wrote the row. |

Beats are only looked for in stretches of usable records, in calibration as well as in the stored result.
The strap's start-up records (empty or part-filled) are left out of the rate measurement, and an R16
record swinging across more than half of the 18-bit span is scored as artefact.

## When rows are written

`EcgCaptureAnalyzer.refresh` runs after a completed history offload and, on Apple, when the capture list
opens. It is idempotent. Only the first 600 records of a capture are analysed. An uncalibrated capture is
retried for seven days only when its status depends on the heart-rate references, which may arrive later.
When a capture's samples or rate change, the reserved result columns are cleared, except
`rhythmAlertedAt`. When retention removes the front of a reading, the stored row is kept.

## For code building on this

- `WhoopStore.ecgCaptures(deviceId:)` lists captures. A later feature adds its own writer for its result
  columns, on both platforms, together with its first caller.
- `EcgCaptureAnalyzer.load(store:capture:)` returns the samples, per-record quality, beat positions and
  R-R intervals of one capture. The detail view reuses the stored row's calibration.
- `EcgLiveMonitor` (app target) publishes elapsed time, signal quality and a provisional beat count while a
  capture runs. Live R17 samples are held in memory only.

## Validating the beat detector

`python3 Tools/ecg_validate.py` scores `EcgBeatDetector` against the PhysioNet MIT-BIH Arrhythmia and
Normal Sinus Rhythm databases, downloading them to a cache outside the repository.
