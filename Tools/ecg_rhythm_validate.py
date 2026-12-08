#!/usr/bin/env python3
"""Fit and validate NOOP's ECG rhythm classifier against PhysioNet rhythm annotations.

Every segment goes through the shipped pipeline: resampled to the strap's ~500 Hz, packed into one-second
records, then `EcgCaptureAnalysis.analyze` (quality, beat detector) and `EcgRhythmClassifier.classify`,
compiled from this checkout. Records, not segments, are split into training and held-out halves.

Data is downloaded into a cache outside the repository and is never committed:
  MIT-BIH Atrial Fibrillation DB    https://physionet.org/content/afdb/1.0.0/
  Long Term AF Database             https://physionet.org/content/ltafdb/1.0.0/
  MIT-BIH Normal Sinus Rhythm DB    https://physionet.org/content/nsrdb/1.0.0/
  MIT-BIH Arrhythmia Database       https://physionet.org/content/mitdb/1.0.0/   (never trained on)
All are published under the Open Data Commons Attribution License v1.0; cite PhysioNet
(Goldberger et al., Circulation 101(23):e215, 2000).

Usage: python3 Tools/ecg_rhythm_validate.py [--cache DIR] [--fit]
`--fit` fits the model on the training records and prints the constants to put in the classifier.
"""
import argparse
import array
import concurrent.futures
import json
import math
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ecg_validate  # noqa: E402

ROOT = ecg_validate.ROOT
RATE = 500
LENGTHS = (60, 35)
PER_CLASS = 20

MITDB = ecg_validate.DATABASES["mitdb"]["records"]
DATABASES = {
    "afdb": {"fs": 250, "format": 212, "records": (
        "04015 04043 04048 04126 04746 04908 04936 05091 05121 05261 06426 06453 06995 07162 07859 07879 "
        "07910 08215 08219 08378 08405 08434 08455").split()},
    "ltafdb": {"fs": 128, "format": 16, "records": (
        "00 01 03 05 06 07 08 10 100 101 102 103 104 105 11 110 111 112 113 114 115 116 117 118 119 12 120 "
        "121 122 13 15 16 17 18 19 20 200 201 202 203 204 205 206 207 208 21 22 23 24 25 26 28 30 32 33 34 "
        "35 37 38 39 42 43 44 45 47 48 49 51 53 54 55 56 58 60 62 64 65 68 69 70 71 72 74 75").split()},
    "nsrdb": {"fs": 128, "format": 212, "records": ecg_validate.DATABASES["nsrdb"]["records"]},
    "mitdb": {"fs": 360, "format": 212, "records": MITDB},
}
# Bytes of one two-channel frame.
FRAME = {212: 3, 16: 4}

DRIVER = """
import Foundation
import StrandAnalytics
import WhoopProtocol

let rate = 500
while let path = readLine() {
    let data = FileManager.default.contents(atPath: path)!
    let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Int32.self)) }
    var records = [EcgRecord]()
    var at = 0
    while at + rate <= samples.count {
        records.append(EcgRecord(kind: .r16, sequence: UInt32(records.count), strapSeconds: UInt32(records.count),
                                 subseconds: 0, samples: Array(samples[at..<at + rate]),
                                 sampleFlags: [UInt8](repeating: 0, count: rate), qualityRaw: 1, contact: true,
                                 unreadableRaw: 0, averageHR: 0, liveHR: 0))
        at += rate
    }
    let calibration = EcgRateCalibration(status: .calibrated, rateHz: Double(rate), confidence: 1,
                                         timingRateHz: Double(rate), waveformHr: nil, strapHr: nil, rrHr: nil)
    let analysis = EcgCaptureAnalysis.analyze(records: records, calibration: calibration)
    let result = EcgRhythmClassifier.classify(stretches: analysis.rrStretches,
                                              usableSeconds: analysis.usableSeconds, calibrated: true)
    // The app's own P-wave score of the same analysis, and the answer when it is an input.
    let wave = EcgBeatMetrics.morphology(analysis)?.pWaveScore
    let withWave = EcgRhythmClassifier.classify(stretches: analysis.rrStretches,
                                                usableSeconds: analysis.usableSeconds, calibrated: true,
                                                pWaveScore: wave)
    var out: [String: Any] = ["class": result.rhythm.rawValue, "confidence": result.confidence,
                              "reason": result.reason.rawValue, "withWaveClass": withWave.rhythm.rawValue,
                              "withWaveConfidence": withWave.confidence]
    if let wave { out["p"] = wave }
    if let f = result.features { out["x"] = f.vector }
    print(String(data: try! JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
}
"""

MANIFEST = """// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "ecgrhythm", platforms: [.macOS(.v13)],
    dependencies: [.package(path: "{analytics}"), .package(path: "{protocol}")],
    targets: [.executableTarget(name: "ecgrhythm", dependencies: [
        .product(name: "StrandAnalytics", package: "StrandAnalytics"),
        .product(name: "WhoopProtocol", package: "WhoopProtocol")])])
"""


def build(workdir):
    os.makedirs(os.path.join(workdir, "Sources/ecgrhythm"), exist_ok=True)
    with open(os.path.join(workdir, "Package.swift"), "w") as handle:
        handle.write(MANIFEST.format(analytics=os.path.join(ROOT, "Packages/StrandAnalytics"),
                                     protocol=os.path.join(ROOT, "Packages/WhoopProtocol")))
    with open(os.path.join(workdir, "Sources/ecgrhythm/main.swift"), "w") as handle:
        handle.write(DRIVER)
    subprocess.run(["swift", "build", "-c", "release", "--package-path", workdir], check=True,
                   stdout=sys.stderr)
    return os.path.join(workdir, ".build/release/ecgrhythm")


def rhythm_changes(data):
    """(sample, rhythm string) for every rhythm change in an MIT-format annotation file."""
    changes = []
    sample = 0
    i = 0
    while i + 1 < len(data):
        word = data[i] | (data[i + 1] << 8)
        i += 2
        code, value = word >> 10, word & 0x3FF
        if code == 0 and value == 0:
            break
        if code == ecg_validate.SKIP:
            step = ((data[i] | (data[i + 1] << 8)) << 16) | data[i + 2] | (data[i + 3] << 8)
            sample += step - (1 << 32) if step >= (1 << 31) else step
            i += 4
        elif code == ecg_validate.AUX:
            text = data[i:i + value].split(b"\0")[0].decode("ascii", "replace")
            if text.startswith("("):
                changes.append((sample, text))
            i += value + (value & 1)
        elif code not in (ecg_validate.NUM, ecg_validate.SUB, ecg_validate.CHN):
            sample += value
    return changes


def spread(items, count):
    if len(items) <= count:
        return items
    return [items[int((k + 0.5) * len(items) / count)] for k in range(count)]


def segments(cache, db, record):
    """(start sample, label) windows of one record: 'af', 'afl' or 'other'."""
    spec = DATABASES[db]
    fs = spec["fs"]
    atr = ecg_validate.fetch(cache, db, record + ".atr")
    header = ecg_validate.fetch(cache, db, record + ".hea").decode("ascii", "replace").split("\n")[0].split()
    total = int(header[3])
    longest = max(LENGTHS) * fs
    if db == "nsrdb":
        starts = list(range(0, total - longest, longest))
        return [(s, "other") for s in spread(starts, PER_CLASS)]
    changes = rhythm_changes(atr)
    groups = {"af": [], "afl": [], "other": []}
    for k, (start, name) in enumerate(changes):
        end = changes[k + 1][0] if k + 1 < len(changes) else total
        label = "af" if name == "(AFIB" else "afl" if name == "(AFL" else "other"
        groups[label].extend((s, label) for s in range(start, end - longest, longest))
    return [item for label in groups for item in spread(groups[label], PER_CLASS)]


def fetch_range(cache, db, record, offset, size):
    folder = os.path.join(cache, db, "ranges")
    os.makedirs(folder, exist_ok=True)
    path = os.path.join(folder, f"{record}.dat.{offset}.{size}")
    if not os.path.exists(path):
        request = urllib.request.Request(ecg_validate.BASE.format(db=db, name=record + ".dat"),
                                         headers={"User-Agent": "ecg-validate/1",
                                                  "Range": f"bytes={offset}-{offset + size - 1}"})
        for attempt in range(6):
            try:
                with urllib.request.urlopen(request, timeout=120) as response:
                    if response.status != 206:
                        raise ConnectionError(f"no range support: {response.status}")
                    data = response.read()
                if len(data) != size:
                    raise ConnectionError(f"truncated: {len(data)} of {size} bytes")
                break
            except (urllib.error.URLError, ecg_validate.http.client.HTTPException, TimeoutError,
                    ConnectionError) as error:
                if attempt == 5:
                    raise
                print(f"retrying {db}/{record}: {error}", file=sys.stderr)
                time.sleep(2 ** attempt)
        with open(path + ".part", "wb") as handle:
            handle.write(data)
        os.replace(path + ".part", path)
    with open(path, "rb") as handle:
        return handle.read()


def first_channel(data, fmt):
    if fmt == 212:
        return ecg_validate.parse_212(data)
    values = array.array("h", data)
    if sys.byteorder == "big":
        values.byteswap()
    return array.array("i", values[::2])


def prepare(cache, workdir, db, record):
    """Write the resampled segments of one record; returns (path, length, label) rows."""
    spec = DATABASES[db]
    fs, frame = spec["fs"], FRAME[spec["format"]]
    rows = []
    for start, label in segments(cache, db, record):
        signal = None
        for length in LENGTHS:
            path = os.path.join(workdir, "segments", f"{db}-{record}-{start}-{length}.i32")
            if not os.path.exists(path):
                if signal is None:
                    data = fetch_range(cache, db, record, start * frame, max(LENGTHS) * fs * frame)
                    signal = first_channel(data, spec["format"])
                with open(path + ".part", "wb") as handle:
                    ecg_validate.resample(signal[:length * fs], fs, RATE).tofile(handle)
                os.replace(path + ".part", path)
            rows.append((path, length, label))
    return rows


def collect(cache, workdir, binary):
    os.makedirs(os.path.join(workdir, "segments"), exist_ok=True)
    jobs = []
    for db, spec in DATABASES.items():
        # Training and held-out halves alternate down each database's record list.
        for index, record in enumerate(spec["records"]):
            split = "external" if db == "mitdb" else "train" if index % 2 == 0 else "test"
            jobs.append((db, record, split))
    with concurrent.futures.ThreadPoolExecutor(8) as pool:
        prepared = list(pool.map(lambda j: prepare(cache, workdir, j[0], j[1]), jobs))
    rows = [{"db": db, "record": record, "split": split, "path": path, "length": length, "label": label}
            for (db, record, split), items in zip(jobs, prepared) for path, length, label in items]
    out = subprocess.run([binary], check=True, capture_output=True, text=True,
                         input="".join(r["path"] + "\n" for r in rows)).stdout.splitlines()
    for row, line in zip(rows, out, strict=True):
        row.update(json.loads(line))
    return rows


def solve(matrix, vector):
    n = len(vector)
    a = [row[:] + [v] for row, v in zip(matrix, vector)]
    for c in range(n):
        pivot = max(range(c, n), key=lambda r: abs(a[r][c]))
        a[c], a[pivot] = a[pivot], a[c]
        for r in range(n):
            if r != c:
                factor = a[r][c] / a[c][c]
                a[r] = [x - factor * y for x, y in zip(a[r], a[c])]
    return [a[i][n] / a[i][i] for i in range(n)]


def sigmoid(z):
    return 1.0 / (1.0 + math.exp(-max(-40.0, min(40.0, z))))


def fit(rows):
    """L2-regularised logistic regression by Newton's method, the two classes weighted equally."""
    data = [([1.0] + r["x"], 1.0 if r["label"] == "af" else 0.0) for r in rows]
    positives = sum(y for _, y in data)
    weight = {1.0: len(data) / (2 * positives), 0.0: len(data) / (2 * (len(data) - positives))}
    size = len(data[0][0])
    w = [0.0] * size
    for _ in range(40):
        gradient = [-0.01 * v for v in w]
        hessian = [[0.01 if i == j else 0.0 for j in range(size)] for i in range(size)]
        for x, y in data:
            p = sigmoid(sum(a * b for a, b in zip(w, x)))
            c = weight[y]
            for i in range(size):
                gradient[i] += c * (y - p) * x[i]
                for j in range(size):
                    hessian[i][j] += c * p * (1 - p) * x[i] * x[j]
        step = solve(hessian, gradient)
        w = [a + b for a, b in zip(w, step)]
        if max(abs(s) for s in step) < 1e-8:
            break
    return w


def print_fit(rows):
    train = [r for r in rows if r["split"] == "train" and "x" in r and r["label"] != "afl"]
    w = [round(v, 4) for v in fit(train)]
    scores = {label: sorted(sigmoid(w[0] + sum(a * b for a, b in zip(w[1:], r["x"])))
                            for r in train if r["label"] == label) for label in ("af", "other")}
    other, af = scores["other"], scores["af"]

    def at(values, q):
        return values[min(len(values) - 1, int(q * len(values)))]

    # Thresholds from the training records only.
    print(f"public static let bias = {w[0]}")
    print(f"public static let weights: [Double] = {w[1:]}")
    print(f"afibThreshold (97% of training non-AF below) = {max(0.7, at(other, 0.97)):.2f}")
    print(f"sinusThreshold (3% of training AF below)    = {min(0.3, at(af, 0.03)):.2f}")
    print(f"alertThreshold (98.5% of training non-AF below) = {max(0.8, at(other, 0.985)):.2f}")


def percent(part, whole):
    return f"{100.0 * part / whole:5.1f}% ({part}/{whole})" if whole else "  n/a"


def report(title, rows, alert_threshold):
    af = [r for r in rows if r["label"] == "af"]
    other = [r for r in rows if r["label"] == "other"]

    def count(group, name):
        return sum(1 for r in group if r["class"] == name)

    tp, fn = count(af, "possibleAfib"), count(af, "sinus")
    fp, tn = count(other, "possibleAfib"), count(other, "sinus")
    readable = [r for r in af + other if r["class"] != "unreadable"]
    flutter = [r for r in rows if r["label"] == "afl"]
    print(f"{title}: AF={len(af)} non-AF={len(other)}")
    print(f"  sensitivity (definitive results)  {percent(tp, tp + fn)}")
    print(f"  specificity (definitive results)  {percent(tn, tn + fp)}")
    print(f"  PPV                               {percent(tp, tp + fp)}")
    print(f"  inconclusive rate                 {percent(count(readable, 'inconclusive'), len(readable))}")
    print(f"  unreadable rate                   {percent(len(af) + len(other) - len(readable), len(af) + len(other))}")
    print(f"  AF flagged, of all readable AF    {percent(tp, len(af) - count(af, 'unreadable'))}")
    print(f"  non-AF flagged (false alarm)      {percent(fp, len(other) - count(other, 'unreadable'))}")
    for name, group in (("AF", af), ("non-AF", other)):
        seen = [r for r in group if r["class"] != "unreadable"]
        alerts = sum(1 for r in seen if r["class"] == "possibleAfib" and r["confidence"] >= alert_threshold)
        label = f"would notify, of readable {name}"
        print(f"  {label:34s}{percent(alerts, len(seen))}")
    if flutter:
        print(f"  atrial flutter flagged            {percent(count(flutter, 'possibleAfib'), len(flutter))}")


def with_wave(rows):
    """The same segments as the app scores them, P-wave score included."""
    return [dict(r, **{"class": r["withWaveClass"], "confidence": r["withWaveConfidence"]}) for r in rows]


def print_veto_sweep(rows, alert_threshold):
    """What each veto level would cost and save on the training records."""
    train = [r for r in rows if r["split"] == "train" and r["label"] != "afl"]
    flagged = [r for r in train if r["class"] == "possibleAfib"]
    print(f"P-wave veto on training records (AF flagged / non-AF flagged without it: "
          f"{sum(r['label'] == 'af' for r in flagged)} / {sum(r['label'] == 'other' for r in flagged)})")
    for level in (0.35, 0.5, 0.65, 0.8, 0.9, 1.0):
        gone = [r for r in flagged if r.get("p", 0.0) >= level]
        alerts = [r for r in gone if r["confidence"] >= alert_threshold]
        print(f"  veto at {level:.2f}: removes {sum(r['label'] == 'af' for r in gone):4d} AF and "
              f"{sum(r['label'] == 'other' for r in gone):4d} non-AF flags "
              f"({sum(r['label'] == 'af' for r in alerts)} and {sum(r['label'] == 'other' for r in alerts)} "
              f"of them notifications)")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--cache", default=os.path.expanduser("~/.cache/noop-ecg-validate"))
    parser.add_argument("--fit", action="store_true")
    parser.add_argument("--alert-threshold", type=float, default=0.9,
                        help="EcgRhythmClassifier.alertThreshold")
    args = parser.parse_args(argv)
    root = os.path.realpath(ROOT)
    cache = os.path.realpath(args.cache)
    if os.path.commonpath([root, cache]) == root:
        parser.error("the cache must be outside the repository")
    workdir = os.path.join(cache, "rhythm-work")
    rows = collect(cache, workdir, build(workdir))
    if args.fit:
        print_fit(rows)
        return 0
    print_veto_sweep(rows, args.alert_threshold)
    for inputs, scored in (("R-R only", rows), ("R-R and P wave", with_wave(rows))):
        print(f"== {inputs}")
        for split in ("train", "test", "external"):
            group = [r for r in scored if r["split"] == split]
            report(f"[{split}] all", group, args.alert_threshold)
            if split == "test":
                for length in LENGTHS:
                    report(f"[{split}] {length} s", [r for r in group if r["length"] == length],
                           args.alert_threshold)
                for db in ("afdb", "ltafdb", "nsrdb"):
                    report(f"[{split}] {db}", [r for r in group if r["db"] == db], args.alert_threshold)
    return 0


if __name__ == "__main__":
    sys.exit(main())
