#!/usr/bin/env python3
"""Validate NOOP's pulse arrival time.

Compiles `EcgBeatDetector.swift` and `EcgPulseArrival.swift` with a small driver and reports:
  synthetic  pulses injected at several known delays and heart rates, banked as one-second windows of
             25 samples with an arbitrary sub-second, as the strap banks them;
  pttppg     synchronised ECG and finger PPG from 22 seated subjects (first three minutes each): the
             500 Hz PPG is reduced to those windows and the result is compared with an intersecting-tangent
             delay computed here on the full rate.

Data is downloaded into a local cache outside the repository and is never committed:
  Pulse Transit Time PPG Dataset    https://physionet.org/content/pulse-transit-time-ppg/1.1.0/
published under the Open Data Commons Open Database License v1.0; cite Mehrgardt et al., PhysioNet,
2022, and PhysioNet (Goldberger et al., Circulation 101(23):e215, 2000).

Usage: python3 Tools/ecg_ptt_validate.py [synthetic] [pttppg] [--cache DIR] [--per-record]
"""
import argparse
import array
import math
import os
import random
import statistics
import subprocess
import sys
import tempfile

from ecg_validate import ROOT, fetch

SOURCES = [os.path.join(ROOT, "Packages/StrandAnalytics/Sources/StrandAnalytics", name)
           for name in ("EcgBeatDetector.swift", "EcgPulseArrival.swift")]
WINDOW = 25

DRIVER = """
import Foundation
let args = CommandLine.arguments
func numbers(_ line: Substring) -> [Double] { line.split(separator: " ").map { Double($0)! } }
let lines = try! String(contentsOfFile: args[1], encoding: .utf8).split(separator: "\\n", omittingEmptySubsequences: false)
var rTimes = numbers(lines[0])
var rr: [Double] = []
if args.count > 2 {
    let ecg = numbers(lines[1])
    let rate = Double(args[2])!
    let beats = EcgBeatDetector.detect(samples: ecg, rateHz: rate)
    rTimes = beats.peaks.map { Double($0) / rate }
    rr = beats.rrMs
} else {
    rr = numbers(lines[1])
}
let windows = lines.dropFirst(2).filter { !$0.isEmpty }.map { line -> EcgOpticalWindow in
    let v = numbers(line)
    return EcgOpticalWindow(time: v[0], values: Array(v.dropFirst()), burst: 1)
}
let out = EcgPulseArrival.analyze(rTimes: rTimes, rrMs: rr, windows: windows)
print(out.status.rawValue, out.meanMs ?? -1, out.sdMs ?? -1, out.beatsUsed, out.beatsEligible, out.opticalRateHz ?? -1)
print(rTimes.map { String($0) }.joined(separator: " "))
"""


def build(workdir):
    driver = os.path.join(workdir, "main.swift")
    with open(driver, "w") as handle:
        handle.write(DRIVER)
    binary = os.path.join(workdir, "ecgpat")
    subprocess.run(["swiftc", "-O", *SOURCES, driver, "-o", binary], check=True)
    return binary


def run(binary, workdir, first, second, windows, ecg_rate=None):
    path = os.path.join(workdir, "pat.txt")
    with open(path, "w") as handle:
        handle.write(" ".join(map(repr, first)) + "\n" + " ".join(map(repr, second)) + "\n")
        for time, values in windows:
            handle.write(" ".join(map(repr, [time] + values)) + "\n")
    command = [binary, path] + ([str(ecg_rate)] if ecg_rate else [])
    out = subprocess.run(command, check=True, capture_output=True, text=True).stdout.split("\n")
    status, mean, sd, used, eligible, rate = out[0].split()
    result = {"status": status, "mean": float(mean), "sd": float(sd), "used": int(used),
              "eligible": int(eligible), "rate": float(rate)}
    return result, [float(v) for v in out[1].split()]


RISE, DECAY = 0.16, 0.45


def pulse(t):
    """One synthetic pulse starting at 0: a raised-cosine rise, then a raised-cosine decay."""
    if t <= 0 or t >= RISE + DECAY:
        return 0.0
    if t < RISE:
        return 0.5 - 0.5 * math.cos(math.pi * t / RISE)
    return 0.5 + 0.5 * math.cos(math.pi * (t - RISE) / DECAY)


def synthetic_case(delay, bpm, seed, noise=0.01, inverted=True, rate=25.0, seconds=90):
    rng = random.Random(seed)
    times = []
    t = 1.0
    while t < seconds - 1:
        times.append(t)
        t += 60.0 / bpm * (1.0 + 0.05 * math.sin(len(times) / 4.0) + rng.uniform(-0.02, 0.02))
    rr = [(b - a) * 1000.0 for a, b in zip(times, times[1:])]
    # The tangent foot of a raised-cosine rise sits (1/2 - 1/pi) of the rise after its true onset.
    onsets = [r + delay - RISE * (0.5 - 1.0 / math.pi) for r in times]
    phase = rng.random()
    windows = []
    for second in range(seconds):
        values = []
        for i in range(WINDOW):
            at = second + phase + i / rate
            level = sum(pulse(at - onset) for onset in onsets if 0 < at - onset < RISE + DECAY)
            level += rng.gauss(0, noise) + 0.1 * math.sin(2 * math.pi * 0.2 * at)
            values.append(400000.0 - 3000.0 * level if inverted else 3000.0 * level)
        windows.append((second + phase, values))
    return times, rr, windows


def synthetic(binary, workdir):
    print("synthetic: injected delay vs recovered (ms)")
    errors = []
    for delay in (150, 200, 250, 300, 380):
        for bpm in (55, 72, 95):
            times, rr, windows = synthetic_case(delay / 1000.0, bpm, seed=delay * 1000 + bpm)
            result, _ = run(binary, workdir, times, rr, windows)
            if result["status"] != "measured":
                print(f"  {delay} ms @ {bpm} bpm: {result['status']}")
                continue
            errors.append(result["mean"] - delay)
            print(f"  {delay} ms @ {bpm} bpm: {result['mean']:.1f} (SD {result['sd']:.1f}, "
                  f"{result['used']}/{result['eligible']} beats, {result['rate']:.3f} Hz)")
    if errors:
        print(f"  cases={len(errors)} MAE={statistics.mean(map(abs, errors)):.1f} ms "
              f"max={max(map(abs, errors)):.1f} ms")


def reference_delay(r_times, pleth, fs):
    """Median intersecting-tangent delay on the full-rate PPG, independent of the Swift code."""
    radius = int(0.016 * fs)
    running = [0.0]
    for value in pleth:
        running.append(running[-1] + value)
    smooth = [(running[min(len(pleth), i + radius + 1)] - running[max(0, i - radius)])
              / (min(len(pleth), i + radius + 1) - max(0, i - radius)) for i in range(len(pleth))]
    # A pulse rises faster than it falls; flip a signal where it is the other way round.
    if sum((b - a) ** 3 for a, b in zip(smooth, smooth[1:])) < 0:
        smooth = [-v for v in smooth]
    delays = []
    for r in r_times:
        lo = int((r + 0.08) * fs)
        hi = int((r + 0.65) * fs)
        if hi + 2 >= len(smooth):
            break
        at = max(range(lo, hi), key=lambda i: smooth[i + 1] - smooth[i - 1])
        slope = (smooth[at + 1] - smooth[at - 1]) * fs / 2
        if at <= lo or at >= hi - 1 or slope <= 0:
            continue
        low = min(smooth[max(int(r * fs), at - int(0.3 * fs)):at + 1])
        delay = at / fs - (smooth[at] - low) / slope - r
        if 0.10 <= delay <= 0.45:
            delays.append(delay * 1000.0)
    return (statistics.median(delays), len(delays)) if delays else (None, 0)


PTT_DB = "pulse-transit-time-ppg"
PTT_RATE = 500
PTT_CHANNELS = 18


def decode_212(data):
    """WFDB format 212: two 12-bit two's-complement samples in three bytes."""
    out = []
    for i in range(0, len(data) - 2, 3):
        for value in (data[i] | (data[i + 1] & 0x0F) << 8, data[i + 2] | (data[i + 1] & 0xF0) << 4):
            out.append(value - 4096 if value > 2047 else value)
    return out


def pttppg(binary, workdir, cache, per_record, seconds=180):
    errors = []
    references = []
    results = []
    refusals = {}
    frame_bytes = PTT_CHANNELS * 3 // 2
    for number in range(1, 23):
        name = f"s{number}_sit"
        header = fetch(cache, PTT_DB, name + ".hea").decode().splitlines()
        channels = [line.split()[-1] for line in header[1:1 + PTT_CHANNELS]]
        values = decode_212(fetch(cache, PTT_DB, name + ".dat", limit=seconds * PTT_RATE * frame_bytes))
        ecg = [float(v) for v in values[channels.index("ecg")::PTT_CHANNELS]]
        # Infrared at the distal phalanx.
        pleth = [float(v) for v in values[channels.index("pleth_2")::PTT_CHANNELS]]
        running = [0.0]
        for value in pleth:
            running.append(running[-1] + value)
        step = PTT_RATE // WINDOW
        phase = (number * 0.37) % 1.0
        windows = []
        second = 0
        while int((second + phase + 1) * PTT_RATE) + step < len(pleth):
            block = []
            for i in range(WINDOW):
                at = int(round((second + phase + i / WINDOW) * PTT_RATE))
                low, high = max(0, at - step // 2), at + step // 2 + 1
                block.append((running[high] - running[low]) / (high - low))
            windows.append((second + phase, block))
            second += 1
        result, r_times = run(binary, workdir, [], ecg, windows, ecg_rate=PTT_RATE)
        truth, beats = reference_delay(r_times, pleth, PTT_RATE)
        if per_record:
            ours = f"{result['mean']:.1f}" if result["status"] == "measured" else result["status"]
            shown = "none" if truth is None else f"{truth:.1f}"
            print(f"  {name}: reference {shown} ms ({beats} beats) ours {ours} "
                  f"({result['used']}/{result['eligible']} beats)")
        if result["status"] != "measured" or truth is None:
            key = result["status"] if truth is not None else "no reference"
            refusals[key] = refusals.get(key, 0) + 1
            continue
        errors.append(result["mean"] - truth)
        references.append(truth)
        results.append(result["mean"])
    print(f"pttppg: records=22 measured={len(errors)} refused={refusals}")
    if len(errors) > 2:
        magnitudes = sorted(map(abs, errors))
        print(f"  vs full-rate reference: MAE={statistics.mean(magnitudes):.1f} ms "
              f"median AE={statistics.median(magnitudes):.1f} ms p90={magnitudes[len(magnitudes) * 9 // 10]:.1f} ms "
              f"bias={statistics.mean(errors):+.1f} ms r={statistics.correlation(references, results):.3f} "
              f"reference range {min(references):.0f}-{max(references):.0f} ms")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("part", nargs="*", choices=["synthetic", "pttppg"], default=[])
    parser.add_argument("--cache", default=os.path.expanduser("~/.cache/noop-ecg-validate"))
    parser.add_argument("--per-record", action="store_true")
    args = parser.parse_args(argv)
    root = os.path.realpath(ROOT)
    if os.path.commonpath([root, os.path.realpath(args.cache)]) == root:
        parser.error("the cache must be outside the repository")
    parts = args.part or ["synthetic", "pttppg"]
    with tempfile.TemporaryDirectory() as workdir:
        binary = build(workdir)
        if "synthetic" in parts:
            synthetic(binary, workdir)
        if "pttppg" in parts:
            pttppg(binary, workdir, args.cache, args.per_record)
    return 0


if __name__ == "__main__":
    sys.exit(main())
