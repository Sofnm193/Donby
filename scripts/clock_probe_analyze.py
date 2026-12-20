#!/usr/bin/env python3
"""Analyze a DONBY_CLOCK_PROBE harness log and classify AudioQueue sample-time semantics.

Verdicts:
  CONTENT_SAMPLES  hardware sample time counts content samples (content_ratio ~1.0 at every rate);
                   get_audio_clock is correct and the WASAPI backend must reproduce this contract.
  DEVICE_FRAMES    hardware sample time counts device frames (content_ratio ~1/rate);
                   get_audio_clock drifts whenever rate != 1.0.
  NO_AUDIO_OUTPUT  no probe data and the kernel fell back to the system clock (no usable output device).
  HARNESS_FAILED   the harness could not open or start playback.
  INCONCLUSIVE     not enough steady samples, or values match neither model.

Exit codes: 0 CONTENT_SAMPLES / DEVICE_FRAMES, 2 NO_AUDIO_OUTPUT, 3 INCONCLUSIVE, 4 HARNESS_FAILED, 64 usage.
"""
import argparse
import json
import re
import statistics
import sys

KV_RE = re.compile(r"([a-z_0-9]+)=(\S+)")
TOL = 0.05
MIN_STEADY = 3
SKIP_AFTER_RATE_CHANGE = 2
SKIP_FIRST_TICKS = 2
FALLBACK_MARKERS = (
    "Falling back to system presentation clock",
    "AudioQueueStart returned OSStatus",
)
EXIT_CODES = {
    "CONTENT_SAMPLES": 0,
    "DEVICE_FRAMES": 0,
    "NO_AUDIO_OUTPUT": 2,
    "INCONCLUSIVE": 3,
    "HARNESS_FAILED": 4,
}


def parse_kv(text):
    out = {}
    for key, val in KV_RE.findall(text):
        try:
            out[key] = float(val)
        except ValueError:
            out[key] = val
    return out


def load(path):
    probe, ticks, fallback, events = [], [], [], []
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            if "DKClockProbe" in line:
                body = line.split("DKClockProbe", 1)[1]
                bare = [w for w in body.split() if "=" not in w]
                kv = parse_kv(body)
                transitional = (
                    any(w in ("start", "restart", "gap") for w in bare)
                    or "gap" in kv
                    or "content_ratio" not in kv
                )
                probe.append((kv, transitional))
            elif "DKHarness tick" in line:
                ticks.append(parse_kv(line.split("DKHarness tick", 1)[1]))
            elif "DKHarness" in line:
                events.append(line.strip())
            if any(m in line for m in FALLBACK_MARKERS):
                fallback.append(line.strip())
    return probe, ticks, fallback, events


def steady_probe_by_rate(probe):
    groups = {}
    prev_rate = None
    skip = 0
    for kv, transitional in probe:
        rate = kv.get("rate")
        if not isinstance(rate, float):
            continue
        if prev_rate is not None and abs(rate - prev_rate) > 1e-6:
            skip = SKIP_AFTER_RATE_CHANGE
        prev_rate = rate
        if skip > 0:
            skip -= 1
            continue
        if transitional:
            continue
        ratio = kv.get("content_ratio")
        if isinstance(ratio, float):
            groups.setdefault(round(rate, 2), []).append(ratio)
    return groups


def ticks_by_rate(ticks):
    groups = {}
    seen = {}
    for kv in ticks:
        seg, rate, ratio = kv.get("seg"), kv.get("rate"), kv.get("pos_ratio")
        if not all(isinstance(v, float) for v in (seg, rate, ratio)):
            continue
        seen[seg] = seen.get(seg, 0) + 1
        if seen[seg] <= SKIP_FIRST_TICKS:
            continue
        groups.setdefault(round(rate, 2), []).append(ratio)
    return groups


def summarize(groups):
    return {
        rate: {
            "n": len(vals),
            "median": statistics.median(vals),
            "min": min(vals),
            "max": max(vals),
        }
        for rate, vals in sorted(groups.items())
        if vals
    }


def model_for(rate, median, n):
    if n < MIN_STEADY:
        return "few_samples"
    if abs(median - 1.0) <= TOL:
        return "content"
    if abs(rate - 1.0) > 1e-6 and abs(median * rate - 1.0) <= TOL:
        return "device"
    return "neither"


def classify(per_rate):
    for rate, s in per_rate.items():
        s["model"] = model_for(rate, s["median"], s["n"])
    unit_ok = any(abs(r - 1.0) < 1e-6 and s["model"] == "content" for r, s in per_rate.items())
    non_unit = [r for r, s in per_rate.items() if abs(r - 1.0) > 1e-6 and s["model"] != "few_samples"]
    if not unit_ok or not non_unit:
        return "INCONCLUSIVE"
    models = {per_rate[r]["model"] for r in non_unit}
    if models == {"content"}:
        return "CONTENT_SAMPLES"
    if models == {"device"}:
        return "DEVICE_FRAMES"
    return "INCONCLUSIVE"


def tick_warnings(verdict, tick_stats):
    warnings = []
    for rate, s in tick_stats.items():
        if verdict == "CONTENT_SAMPLES":
            expected = 1.0
        elif verdict == "DEVICE_FRAMES":
            expected = 1.0 / rate
        else:
            continue
        if s["n"] >= MIN_STEADY and abs(s["median"] - expected) > 2 * TOL * expected:
            warnings.append(
                f"harness pos_ratio at rate {rate:.2f} is {s['median']:.3f}, expected ~{expected:.3f} "
                "(underruns or clock fallback?)"
            )
    return warnings


def render_markdown(result):
    lines = ["## Donby clock probe", "", f"**Verdict: `{result['verdict']}`**", ""]
    if result["probe"]:
        lines += ["| rate | steady lines | median content_ratio | min | max | model | harness pos_ratio |",
                  "| ---: | ---: | ---: | ---: | ---: | :--- | ---: |"]
        for rate, s in result["probe"].items():
            tick = result["ticks"].get(rate)
            tick_txt = f"{tick['median']:.3f}" if tick else "-"
            lines.append(
                f"| {rate:.2f} | {s['n']} | {s['median']:.4f} | {s['min']:.4f} | {s['max']:.4f} | {s['model']} | {tick_txt} |"
            )
        lines.append("")
    for note in result["notes"]:
        lines.append(f"- {note}")
    lines.append("")
    return "\n".join(lines)


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("log")
    ap.add_argument("--json", dest="json_path")
    ap.add_argument("--summary", dest="summary_path", help="append a Markdown report (e.g. $GITHUB_STEP_SUMMARY)")
    ap.add_argument("--harness-rc", type=int, default=0)
    args = ap.parse_args(argv)

    probe, ticks, fallback, events = load(args.log)
    per_rate = summarize(steady_probe_by_rate(probe))
    tick_stats = summarize(ticks_by_rate(ticks))
    notes = []

    if args.harness_rc in (3, 4, 70) and not per_rate:
        verdict = "HARNESS_FAILED"
        notes.append(f"harness exit code {args.harness_rc}; see DKHarness lines in the log")
    elif not probe and fallback:
        verdict = "NO_AUDIO_OUTPUT"
        notes.append("no DKClockProbe lines and the kernel fell back to the system clock: no usable audio output device")
    elif not probe:
        verdict = "INCONCLUSIVE"
        notes.append("no DKClockProbe lines at all (was DONBY_CLOCK_PROBE=1 set?)")
    else:
        verdict = classify(per_rate)
        notes += tick_warnings(verdict, tick_stats)
        if args.harness_rc not in (0,):
            notes.append(f"harness exit code {args.harness_rc} (schedule did not finish)")
    if fallback:
        notes.append(f"{len(fallback)} audio-start failure / clock-fallback line(s) in the log")
    if verdict == "CONTENT_SAMPLES":
        notes.append("AudioQueue mSampleTime counts content samples: get_audio_clock is correct; WASAPI must match")
    elif verdict == "DEVICE_FRAMES":
        notes.append("AudioQueue mSampleTime counts device frames: get_audio_clock must scale sample deltas by rate")

    result = {
        "verdict": verdict,
        "probe": per_rate,
        "ticks": tick_stats,
        "notes": notes,
        "probe_lines": len(probe),
        "tick_lines": len(ticks),
        "harness_rc": args.harness_rc,
    }
    report = render_markdown(result)
    print(report)
    if args.json_path:
        with open(args.json_path, "w", encoding="utf-8") as fh:
            json.dump({**result, "probe": {f"{k:.2f}": v for k, v in per_rate.items()},
                       "ticks": {f"{k:.2f}": v for k, v in tick_stats.items()}}, fh, indent=2)
    if args.summary_path:
        with open(args.summary_path, "a", encoding="utf-8") as fh:
            fh.write(report + "\n")
    return EXIT_CODES[verdict]


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
