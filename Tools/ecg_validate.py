#!/usr/bin/env python3
"""Validate NOOP's R-peak detector against PhysioNet reference annotations.

Compiles `EcgBeatDetector.swift` on its own with a small driver, resamples each record to the given
rate(s) and reports sensitivity and positive predictive value with a +/-150 ms match window.

Data is downloaded into a local cache outside the repository and is never committed:
  MIT-BIH Arrhythmia Database       https://physionet.org/content/mitdb/1.0.0/
  MIT-BIH Normal Sinus Rhythm DB    https://physionet.org/content/nsrdb/1.0.0/
Both are published under the Open Data Commons Attribution License v1.0; cite PhysioNet
(Goldberger et al., Circulation 101(23):e215, 2000) and Moody & Mark (IEEE EMB 20(3), 2001).

Usage: python3 Tools/ecg_validate.py [--rate 500 --rate 100] [--cache DIR] [--db mitdb --db nsrdb]
"""
import argparse
import array
import http.client
import os
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DETECTOR = os.path.join(ROOT, "Packages/StrandAnalytics/Sources/StrandAnalytics/EcgBeatDetector.swift")
BASE = "https://physionet.org/files/{db}/1.0.0/{name}"

DATABASES = {
    "mitdb": {
        "fs": 360,
        "records": ("100 101 102 103 104 105 106 107 108 109 111 112 113 114 115 116 117 118 119 "
                    "121 122 123 124 200 201 202 203 205 207 208 209 210 212 213 214 215 217 219 "
                    "220 221 222 223 228 230 231 232 233 234").split(),
        "seconds": None,
    },
    "nsrdb": {
        "fs": 128,
        "records": ("16265 16272 16273 16420 16483 16539 16773 16786 16795 17052 17453 18177 18184 "
                    "19088 19090 19093 19140 19830").split(),
        # These are ~24 h each; ten minutes from the first annotated beat is enough here.
        "seconds": 600,
    },
}

# MIT annotation codes that mark a beat (see the WFDB annotation table).
BEAT_CODES = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 25, 30, 34, 35, 38, 41}
SKIP, NUM, SUB, CHN, AUX = 59, 60, 61, 62, 63

DRIVER = """
import Foundation
let args = CommandLine.arguments
let rate = Double(args[1])!
let data = FileManager.default.contents(atPath: args[2])!
let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Int32.self)) }.map { Double($0) }
for p in EcgBeatDetector.detect(samples: samples, rateHz: rate).peaks { print(p) }
"""


def parse_212(data):
    """First channel of a two-channel format-212 signal file."""
    out = array.array("i")
    for i in range(0, len(data) - 2, 3):
        value = data[i] | ((data[i + 1] & 0x0F) << 8)
        out.append(value - 4096 if value > 2047 else value)
    return out


def parse_annotations(data):
    """Sample indices of the beat annotations in an MIT-format `.atr` file."""
    beats = []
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
            i += value + (value & 1)
        elif code in (NUM, SUB, CHN):
            continue
        else:
            sample += value
            if code in BEAT_CODES:
                beats.append(sample)
    return beats


def resample(signal, source, target):
    """Linear interpolation. Enough for beat location; not a filter."""
    if source == target:
        return array.array("i", signal)
    n = int(len(signal) * target / source)
    out = array.array("i", bytes(4 * n))
    last = len(signal) - 1
    for i in range(n):
        at = i * source / target
        k = int(at)
        frac = at - k
        a = signal[k]
        b = signal[k + 1] if k < last else a
        # Scaled by 16 so interpolation survives integer storage.
        out[i] = int(round((a + (b - a) * frac) * 16))
    return out


def match(reference, detected, tolerance):
    """True positives, false negatives, false positives by one-to-one nearest matching."""
    tp = 0
    i = j = 0
    while i < len(reference) and j < len(detected):
        if detected[j] < reference[i] - tolerance:
            j += 1
        elif detected[j] > reference[i] + tolerance:
            i += 1
        else:
            tp += 1
            i += 1
            j += 1
    return tp, len(reference) - tp, len(detected) - tp


def is_whole_file(response, received):
    """True when a response shorter than the requested range still holds the entire file."""
    if response.status == 200:
        expected = response.headers.get("Content-Length")
        return expected is None or received == int(expected)
    total = response.headers.get("Content-Range", "").rpartition("/")[2]
    return total.isdigit() and received == int(total)


def fetch(cache, db, name, limit=None):
    folder = os.path.join(cache, db)
    os.makedirs(folder, exist_ok=True)
    path = os.path.join(folder, name if limit is None else f"{name}.{limit}")
    if not os.path.exists(path):
        request = urllib.request.Request(BASE.format(db=db, name=name),
                                         headers={"User-Agent": "ecg-validate/1"})
        if limit is not None:
            request.add_header("Range", f"bytes=0-{limit - 1}")
        for attempt in range(6):
            try:
                with urllib.request.urlopen(request, timeout=120) as response:
                    data = response.read() if limit is None else response.read(limit)
                    if limit is not None and len(data) < limit and not is_whole_file(response, len(data)):
                        raise ConnectionError(f"truncated: {len(data)} of {limit} bytes")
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


def build(workdir):
    driver = os.path.join(workdir, "main.swift")
    with open(driver, "w") as handle:
        handle.write(DRIVER)
    binary = os.path.join(workdir, "ecgdetect")
    subprocess.run(["swiftc", "-O", DETECTOR, driver, "-o", binary], check=True)
    return binary


def evaluate(binary, workdir, cache, db, rate):
    spec = DATABASES[db]
    fs = spec["fs"]
    totals = [0, 0, 0]
    rows = []
    for record in spec["records"]:
        reference = parse_annotations(fetch(cache, db, record + ".atr"))
        start = 0
        if spec["seconds"] is None:
            signal = parse_212(fetch(cache, db, record + ".dat"))
        else:
            start = reference[0] if reference else 0
            end = start + spec["seconds"] * fs
            signal = parse_212(fetch(cache, db, record + ".dat", limit=end * 3))[start:end]
        reference = [r - start for r in reference if 0 <= r - start < len(signal)]
        path = os.path.join(workdir, "signal.i32")
        with open(path, "wb") as handle:
            resample(signal, fs, rate).tofile(handle)
        out = subprocess.run([binary, str(rate), path], check=True, capture_output=True, text=True).stdout
        detected = [int(line) for line in out.split()]
        reference = [int(round(r * rate / fs)) for r in reference]
        # The first two seconds are the detector's settling window in the usual evaluation.
        skip = int(2 * rate)
        tp, fn, fp = match([r for r in reference if r >= skip], [d for d in detected if d >= skip],
                           int(0.150 * rate))
        totals = [totals[0] + tp, totals[1] + fn, totals[2] + fp]
        rows.append((record, tp, fn, fp))
    return totals, rows


def percent(part, whole):
    return 100.0 * part / whole if whole else 0.0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--rate", type=int, action="append", help="resample rate in Hz (repeatable)")
    parser.add_argument("--db", action="append", choices=sorted(DATABASES))
    parser.add_argument("--cache", default=os.path.expanduser("~/.cache/noop-ecg-validate"))
    parser.add_argument("--per-record", action="store_true")
    args = parser.parse_args(argv)
    root = os.path.realpath(ROOT)
    if os.path.commonpath([root, os.path.realpath(args.cache)]) == root:
        parser.error("the cache must be outside the repository")
    with tempfile.TemporaryDirectory() as workdir:
        binary = build(workdir)
        for db in args.db or ["mitdb", "nsrdb"]:
            for rate in args.rate or [500, 100]:
                (tp, fn, fp), rows = evaluate(binary, workdir, args.cache, db, rate)
                if args.per_record:
                    for record, a, b, c in rows:
                        print(f"  {record}: Se {percent(a, a + b):6.2f}  PPV {percent(a, a + c):6.2f}")
                print(f"{db} @ {rate} Hz: records={len(rows)} beats={tp + fn} "
                      f"Se={percent(tp, tp + fn):.2f}% PPV={percent(tp, tp + fp):.2f}%")
    return 0


if __name__ == "__main__":
    sys.exit(main())
