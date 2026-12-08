#!/usr/bin/env python3
"""Validate NOOP's averaged-beat morphology against PhysioNet references.

Compiles `EcgBeatDetector.swift` and `EcgMorphology.swift` with a small driver and reports:
  intervals  PR, QRS and QT error against the expert fiducials of the QT Database (first channel,
             resampled to 500 Hz), one averaged beat per annotated stretch;
  pwave      the P-wave presence score on one-minute windows of sinus rhythm and of atrial fibrillation.

Data is downloaded into a local cache outside the repository and is never committed:
  QT Database                       https://physionet.org/content/qtdb/1.0.0/
  MIT-BIH Atrial Fibrillation DB    https://physionet.org/content/afdb/1.0.0/
  MIT-BIH Normal Sinus Rhythm DB    https://physionet.org/content/nsrdb/1.0.0/
All are published under the Open Data Commons Attribution License v1.0; cite PhysioNet
(Goldberger et al., Circulation 101(23):e215, 2000), Laguna et al. (Computers in Cardiology 24, 1997)
and Moody & Mark (Computers in Cardiology 10, 1983).

Usage: python3 Tools/ecg_morphology_validate.py [intervals] [pwave] [--cache DIR] [--per-record]
"""
import argparse
import array
import http.client
import os
import statistics
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

from ecg_validate import BASE, ROOT, SKIP, NUM, SUB, CHN, AUX, fetch, parse_212, resample

SOURCES = [os.path.join(ROOT, "Packages/StrandAnalytics/Sources/StrandAnalytics", name)
           for name in ("EcgBeatDetector.swift", "EcgMorphology.swift")]
RATE = 500
QRS_PEAK, PWAVE, TWAVE, WFON, WFOFF = 1, 24, 27, 39, 40

DRIVER = """
import Foundation
let args = CommandLine.arguments
let rate = Double(args[1])!
let data = FileManager.default.contents(atPath: args[2])!
let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Int32.self)) }.map { Double($0) }
let peaks = EcgBeatDetector.detect(samples: samples, rateHz: rate).peaks
if let m = EcgMorphologyAnalyzer.analyze(stretches: [EcgStretch(samples: samples, peaks: peaks)], rateHz: rate) {
    func show(_ v: Double?) -> String { v.map { String($0) } ?? "-" }
    print(show(m.prMs), show(m.qrsMs), show(m.qtMs), m.pWaveScore, m.beatsUsed)
}
"""

AFDB_RECORDS = ("04015 04043 04048 04126 04746 04908 04936 05091 05121 05261 06426 06453 06995 07162 "
                "07859 07879 07910 08215 08219 08378 08405 08434 08455").split()
NSRDB_RECORDS = ("16265 16272 16273 16420 16483 16539 16773 16786 16795 17052 17453 18177 18184 "
                 "19088 19090 19093 19140 19830").split()
WINDOW_SECONDS = 60
WINDOWS_PER_RECORD = 3


def annotations(data):
    """(sample, code, aux text) for every annotation of an MIT-format file."""
    out = []
    sample = 0
    i = 0
    while i + 1 < len(data):
        word = data[i] | (data[i + 1] << 8)
        i += 2
        code, value = word >> 10, word & 0x3FF
        if code == 0 and value == 0:
            break
        if code == SKIP:
            high = data[i] | (data[i + 1] << 8)
            low = data[i + 2] | (data[i + 3] << 8)
            step = (high << 16) | low
            sample += step - (1 << 32) if step >= (1 << 31) else step
            i += 4
        elif code == AUX:
            if out:
                out[-1] = (out[-1][0], out[-1][1], data[i:i + value].decode("ascii", "replace").strip("\0"))
            i += value + (value & 1)
        elif code in (NUM, SUB, CHN):
            continue
        else:
            sample += value
            out.append((sample, code, ""))
    return out


def expert_beats(marks):
    """Per annotated beat: the sample of each expert fiducial, where present."""
    beats = []
    for i, (sample, code, _) in enumerate(marks):
        if code != QRS_PEAK:
            continue
        beat = {"r": sample}
        if i > 0 and marks[i - 1][1] == WFON:
            beat["qrs_on"] = marks[i - 1][0]
        if i + 1 < len(marks) and marks[i + 1][1] == WFOFF:
            beat["qrs_off"] = marks[i + 1][0]
        # The P wave closes before this QRS opens: `( p )` then `( N`.
        for j in range(i - 1, max(-1, i - 6), -1):
            if marks[j][1] == QRS_PEAK:
                break
            if marks[j][1] == PWAVE and marks[j - 1][1] == WFON:
                beat["p_on"] = marks[j - 1][0]
                break
        for j in range(i + 1, min(len(marks) - 1, i + 6)):
            if marks[j][1] == QRS_PEAK:
                break
            if marks[j][1] == TWAVE and marks[j + 1][1] == WFOFF:
                beat["t_off"] = marks[j + 1][0]
                break
        beats.append(beat)
    return beats


def interval_ms(beats, a, b, fs):
    values = [(x[b] - x[a]) * 1000.0 / fs for x in beats if a in x and b in x]
    return statistics.median(values) if values else None


def build(workdir):
    driver = os.path.join(workdir, "main.swift")
    with open(driver, "w") as handle:
        handle.write(DRIVER)
    binary = os.path.join(workdir, "ecgmorph")
    subprocess.run(["swiftc", "-O", *SOURCES, driver, "-o", binary], check=True)
    return binary


def run(binary, workdir, signal, fs):
    """(pr, qrs, qt, p score, beats) or None when no averaged beat could be built."""
    path = os.path.join(workdir, "signal.i32")
    with open(path, "wb") as handle:
        resample(signal, fs, RATE).tofile(handle)
    out = subprocess.run([binary, str(RATE), path], check=True, capture_output=True, text=True).stdout.split()
    if not out:
        return None
    values = [None if v == "-" else float(v) for v in out]
    return values[0], values[1], values[2], values[3], int(values[4])


def records_of(cache, db):
    return fetch(cache, db, "RECORDS").decode().split()


def intervals(binary, workdir, cache, per_record):
    errors = {"PR": [], "QRS": [], "QT": []}
    missed = {"PR": 0, "QRS": 0, "QT": 0}
    no_template = 0
    records = records_of(cache, "qtdb")
    for record in records:
        fs = 250
        beats = expert_beats(annotations(fetch(cache, "qtdb", record + ".q1c")))
        if not beats:
            continue
        signal = parse_212(fetch(cache, "qtdb", record + ".dat"))
        start = max(0, beats[0]["r"] - 2 * fs)
        end = min(len(signal), beats[-1]["r"] + 2 * fs)
        found = run(binary, workdir, array.array("i", signal[start:end]), fs)
        if found is None:
            no_template += 1
        expert = {"PR": interval_ms(beats, "p_on", "qrs_on", fs),
                  "QRS": interval_ms(beats, "qrs_on", "qrs_off", fs),
                  "QT": interval_ms(beats, "qrs_on", "t_off", fs)}
        ours = dict(zip(("PR", "QRS", "QT"), found[:3])) if found else {}
        for name, truth in expert.items():
            if truth is None:
                continue
            if ours.get(name) is None:
                missed[name] += 1
            else:
                errors[name].append(ours[name] - truth)
        if per_record:
            print(f"  {record}: expert {expert} ours {ours}")
    print(f"qtdb @ {RATE} Hz: records={len(records)} without an averaged beat={no_template}")
    for name, values in errors.items():
        if not values:
            continue
        magnitudes = [abs(v) for v in values]
        print(f"  {name:3}: n={len(values)} not reported={missed[name]} "
              f"MAE={statistics.mean(magnitudes):.1f} ms median AE={statistics.median(magnitudes):.1f} ms "
              f"bias={statistics.mean(values):+.1f} ms SD={statistics.pstdev(values):.1f} ms")


def rhythm_windows(marks, total, fs):
    """Starts of up to `WINDOWS_PER_RECORD` whole windows inside sinus and AF stretches."""
    changes = [(s, aux) for s, _, aux in marks if aux.startswith("(")]
    out = {"(N": [], "(AFIB": []}
    for (start, rhythm), (end, _) in zip(changes, changes[1:] + [(total, "")]):
        if rhythm not in out:
            continue
        at = start + fs
        while at + WINDOW_SECONDS * fs < end - fs and len(out[rhythm]) < WINDOWS_PER_RECORD:
            out[rhythm].append(at)
            at += 5 * WINDOW_SECONDS * fs
    return out


def window_bytes(cache, db, name, offset, length):
    """A byte range of a signal file, cached on its own."""
    folder = os.path.join(cache, db)
    os.makedirs(folder, exist_ok=True)
    path = os.path.join(folder, f"{name}.{offset}-{length}")
    if not os.path.exists(path):
        request = urllib.request.Request(BASE.format(db=db, name=name), headers={
            "User-Agent": "ecg-validate/1", "Range": f"bytes={offset}-{offset + length - 1}"})
        for attempt in range(6):
            try:
                with urllib.request.urlopen(request, timeout=120) as response:
                    if response.status != 206:
                        raise ValueError("range request not honoured")
                    data = response.read()
                if len(data) != length:
                    raise ConnectionError(f"truncated: {len(data)} of {length} bytes")
                break
            except (urllib.error.URLError, http.client.HTTPException, TimeoutError, ConnectionError) as error:
                if attempt == 5:
                    raise
                print(f"retrying {db}/{name}: {error}", file=sys.stderr)
                time.sleep(2 ** attempt)
        with open(path + ".part", "wb") as handle:
            handle.write(data)
        os.replace(path + ".part", path)
    with open(path, "rb") as handle:
        return handle.read()


def auc(positive, negative):
    """Probability that a positive scores above a negative; ties count half."""
    wins = sum(1.0 if p > n else 0.5 if p == n else 0.0 for p in positive for n in negative)
    return wins / (len(positive) * len(negative))


def summary(name, values):
    ordered = sorted(values)
    return (f"  {name:22}: n={len(values)} median={statistics.median(values):.2f} "
            f"p10={ordered[len(ordered) // 10]:.2f} p90={ordered[len(ordered) * 9 // 10]:.2f} "
            f">=0.35: {100 * sum(v >= 0.35 for v in values) / len(values):.0f}%")


def pwave(binary, workdir, cache, per_record):
    scores = {"afdb sinus": [], "afdb AF": [], "nsrdb sinus": []}
    refused = dict.fromkeys(scores, 0)
    for record in AFDB_RECORDS:
        fs = 250
        marks = annotations(fetch(cache, "afdb", record + ".atr"))
        header = fetch(cache, "afdb", record + ".hea").decode().split()
        total = int(header[3])
        for rhythm, starts in rhythm_windows(marks, total, fs).items():
            group = "afdb sinus" if rhythm == "(N" else "afdb AF"
            for start in starts:
                data = window_bytes(cache, "afdb", record + ".dat", start * 3, WINDOW_SECONDS * fs * 3)
                found = run(binary, workdir, parse_212(data), fs)
                if found is None:
                    refused[group] += 1
                    continue
                scores[group].append(found[3])
                if per_record:
                    print(f"  {record} {rhythm} {start}: {found[3]:.2f}")
    for record in NSRDB_RECORDS:
        fs = 128
        marks = annotations(fetch(cache, "nsrdb", record + ".atr"))
        first = marks[0][0]
        data = fetch(cache, "nsrdb", record + ".dat", limit=(first + 600 * fs) * 3)
        signal = parse_212(data)
        for k in range(WINDOWS_PER_RECORD):
            start = first + k * 3 * WINDOW_SECONDS * fs
            found = run(binary, workdir, array.array("i", signal[start:start + WINDOW_SECONDS * fs]), fs)
            if found is None:
                refused["nsrdb sinus"] += 1
            else:
                scores["nsrdb sinus"].append(found[3])
    print(f"P-wave score, {WINDOW_SECONDS} s windows @ {RATE} Hz")
    for name, values in scores.items():
        if values:
            print(summary(name, values) + f"  no averaged beat={refused[name]}")
    sinus = scores["afdb sinus"] + scores["nsrdb sinus"]
    if sinus and scores["afdb AF"]:
        print(f"  AUC sinus vs AF: {auc(sinus, scores['afdb AF']):.3f} "
              f"(within afdb {auc(scores['afdb sinus'], scores['afdb AF']):.3f})")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("part", nargs="*", choices=["intervals", "pwave"], default=[])
    parser.add_argument("--cache", default=os.path.expanduser("~/.cache/noop-ecg-validate"))
    parser.add_argument("--per-record", action="store_true")
    args = parser.parse_args(argv)
    root = os.path.realpath(ROOT)
    if os.path.commonpath([root, os.path.realpath(args.cache)]) == root:
        parser.error("the cache must be outside the repository")
    parts = args.part or ["intervals", "pwave"]
    with tempfile.TemporaryDirectory() as workdir:
        binary = build(workdir)
        if "intervals" in parts:
            intervals(binary, workdir, args.cache, args.per_record)
        if "pwave" in parts:
            pwave(binary, workdir, args.cache, args.per_record)
    return 0


if __name__ == "__main__":
    sys.exit(main())
