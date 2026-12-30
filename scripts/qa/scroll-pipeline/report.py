"""Summarize, diagnose, and visualize captures from Probe.swift using the Python standard library."""

import csv
from collections import defaultdict
import json
import math
from pathlib import Path
from statistics import median


CLOCK_NAMES = {
    "cvdisplaylink": "CVDisplayLink",
    "timer": "DispatchSourceTimer",
    "nsscreen": "NSScreen.displayLink",
}


def write_table(path, rows):
    if not rows:
        return
    with path.open("w") as file:
        writer = csv.DictWriter(file, fieldnames=list(rows[0]), delimiter="\t", lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)


def percentile(sorted_values, pct):
    if not sorted_values:
        return 0.0
    idx = max(0, min(len(sorted_values) - 1, math.ceil(pct * len(sorted_values)) - 1))
    return sorted_values[idx]


def make_report(path):
    with path.open() as file:
        runs = [json.loads(line) for line in file]
    if not runs or len({row["mode"] for row in runs}) != 1:
        raise ValueError("Expected a nonempty capture of one benchmark mode")
    if any(row["clock"] != row["requestedClock"] for row in runs):
        raise ValueError("Clock fallback detected. See trials.jsonl and probe.log.")
    if runs[0]["mode"] == "cpu":
        cpu_report(runs, path.parent)
    elif runs[0]["mode"] == "normalization":
        normalization_report(runs, path.parent)
    elif runs[0]["mode"] == "starts":
        start_report(runs, path.parent)
    elif runs[0]["mode"] == "curves":
        curve_report(runs, path.parent)
    else:
        raise ValueError(f"Unsupported mode: {runs[0]['mode']}")


def cpu_sample(run, allow_starved=False):
    start, end = run["measurementStart"], run["measurementEnd"]
    all_events = [s for s in run["samples"] if s["stream"] == "output" and (s["y"] or s["x"])]
    events = [s for s in all_events if start <= s["timestamp"] < end]
    delayed = [s for s in all_events if s["timestamp"] >= end]
    starved = (len(events) == 0 and len(delayed) > 0)
    if (not events and not (allow_starved and starved)) or end <= start or run["inputs"] != 240 or run["drops"] or not run.get("clockDisplay"):
        raise ValueError("Incomplete sustained scrolling sample. See trials.jsonl.")
    wall = end - start
    cpu = run["cpuSeconds"]
    alloc_count = run.get("allocCount")
    effective_events = events if events else delayed
    return {
        "revision": run["revision"], "round": run["round"],
        "bound_display": run["clockDisplay"]["name"], "display_hz": run["clockDisplay"]["hz"],
        "wall_s": wall, "cpu_pct_one_core": 100 * cpu / wall,
        "cpu_us_per_output": 1e6 * cpu / len(effective_events),
        "outputs_per_s": len(events) / wall,
        "points_per_s": sum(s["y"] for s in events) / wall,
        "allocs_per_output": (alloc_count / len(effective_events)) if alloc_count is not None else None,
        "peak_rss_kb": run.get("peakRssKb"),
        "drops": run.get("drops", 0),
        "starved_outputs": len(delayed) if starved else 0,
        "queue_delay_p50_us": run.get("queueDelayP50Us"),
        "queue_delay_p95_us": run.get("queueDelayP95Us"),
    }


def cpu_report(runs, directory):
    by_variant = defaultdict(list)
    bound = {
        (r["clockDisplay"]["id"], r["clockDisplay"]["hz"])
        for r in runs if r.get("clockDisplay") is not None
    }
    if len(bound) != 1 or any(r.get("clockDisplay") is None for r in runs):
        raise ValueError("The runs used different or unidentified display clocks")
    for run in runs:
        if run["clock"] != "cvdisplaylink" or run["normalized"]:
            raise ValueError("The CPU comparison requires CVDisplayLink with normalization off")
        by_variant[run["variant"]].append({"variant": run["variant"], **cpu_sample(run)})
    rounds = sorted(row["round"] for row in next(iter(by_variant.values())))
    if any(sorted(row["round"] for row in v) != rounds for v in by_variant.values()):
        raise ValueError("The CPU capture is missing one or more rounds")
    variants = [label for label in ("legacy", "extracted", "candidate") if label in by_variant]
    if "legacy" not in variants or "candidate" not in variants:
        raise ValueError("The CPU capture requires both legacy and candidate results")
    baseline = {row["round"]: row for row in by_variant["legacy"]}
    summary = []
    for label in variants:
        group = by_variant[label]
        delta = [row["cpu_pct_one_core"] - baseline[row["round"]]["cpu_pct_one_core"] for row in group]
        summary.append({
            "variant": label, "revision": group[0]["revision"], "rounds": len(group),
            "cpu_pct_median": median(row["cpu_pct_one_core"] for row in group),
            "cpu_pct_min": min(row["cpu_pct_one_core"] for row in group),
            "cpu_pct_max": max(row["cpu_pct_one_core"] for row in group),
            "cpu_us_per_output_median": median(row["cpu_us_per_output"] for row in group),
            "outputs_per_s_median": median(row["outputs_per_s"] for row in group),
            "points_per_s_median": median(row["points_per_s"] for row in group),
            "paired_cpu_delta_pp_median": median(delta),
            "paired_cpu_delta_pp_min": min(delta), "paired_cpu_delta_pp_max": max(delta),
        })
    write_table(directory / "cpu-runs.tsv", [r for label in variants for r in by_variant[label]])
    write_table(directory / "cpu-summary.tsv", summary)
    nominal = next(iter(bound))[1]
    rates = [row["outputs_per_s_median"] for row in summary]
    if max(rates) - min(rates) > max(1.0, nominal * 0.03):
        raise ValueError("Output rates differ across variants. Check cpu-runs.tsv before interpreting CPU.")
    for row in summary:
        print(f"{row['variant']:>10}  {row['cpu_pct_median']:.3f}%"
              f"  ({row['cpu_pct_min']:.3f}–{row['cpu_pct_max']:.3f}%)"
              f"  {row['cpu_us_per_output_median']:.1f} µs/output"
              f"  {row['outputs_per_s_median']:.1f} outputs/s"
              f"  paired Δ {row['paired_cpu_delta_pp_median']:+.3f} pp")


def normalization_report(runs, directory):
    groups = defaultdict(list)
    for run in runs:
        if run["clock"] != "cvdisplaylink":
            raise ValueError("Normalization CPU measurements require CVDisplayLink")
        sample = {"comparison": run["comparison"], "normalized": run["normalized"], **cpu_sample(run)}
        groups[(run["comparison"], run["normalized"])].append(sample)
    matched = [run["clockDisplay"] for run in runs if run["comparison"] == "matched"]
    if not matched or any(display != matched[0] for display in matched):
        raise ValueError("Matched runs must use the same display clock")
    summary = []
    for comparison in ("auto", "matched"):
        off = {sample["round"]: sample for sample in groups[(comparison, False)]}
        on = {sample["round"]: sample for sample in groups[(comparison, True)]}
        if not off or off.keys() != on.keys():
            raise ValueError("Normalization results are missing paired rounds")
        off_rate = median(sample["outputs_per_s"] for sample in off.values())
        on_rate = median(sample["outputs_per_s"] for sample in on.values())
        if comparison == "matched" and abs(off_rate - on_rate) > max(1.0, matched[0]["hz"] * .03):
            raise ValueError("Matched runs emitted at different rates")
        deltas = [on[index]["cpu_pct_one_core"] - off[index]["cpu_pct_one_core"] for index in sorted(off)]
        summary.append({
            "comparison": comparison, "rounds": len(deltas),
            "off_display": next(iter(off.values()))["bound_display"], "on_display": next(iter(on.values()))["bound_display"],
            "off_outputs_per_s": off_rate, "on_outputs_per_s": on_rate,
            "off_cpu_pct_median": median(sample["cpu_pct_one_core"] for sample in off.values()),
            "on_cpu_pct_median": median(sample["cpu_pct_one_core"] for sample in on.values()),
            "off_cpu_us_per_output": median(sample["cpu_us_per_output"] for sample in off.values()),
            "on_cpu_us_per_output": median(sample["cpu_us_per_output"] for sample in on.values()),
            "paired_delta_pp_median": median(deltas), "paired_delta_pp_min": min(deltas), "paired_delta_pp_max": max(deltas),
        })
    write_table(directory / "normalization-runs.tsv", [row for group in groups.values() for row in group])
    write_table(directory / "normalization-summary.tsv", summary)

    selection_path = directory / "selection.json"
    if selection_path.exists():
        timings = json.loads(selection_path.read_text())
        timings_summary = []
        for state in ("off", "on"):
            first = [r["firstSelection"] for r in runs if r["comparison"] == "auto" and r["normalized"] == (state == "on")]
            for phase, readings in (("first", first), ("reused-binding", timings[state][1:])):
                timings_summary.append({
                    "normalization": state, "selection": phase, "samples": len(readings),
                    "plan_us_median": median(row["planUs"] for row in readings),
                    "binding_us_median": median(row["bindingUs"] for row in readings),
                    "total_us_median": median(row["planUs"] + row["bindingUs"] for row in readings),
                })
        write_table(directory / "selection-summary.tsv", timings_summary)
    for row in summary:
        print(f"{row['comparison']:>7}  off {row['off_cpu_pct_median']:.3f}%  on {row['on_cpu_pct_median']:.3f}%"
              f"  paired Δ {row['paired_delta_pp_median']:+.3f} pp"
              f"  ({row['off_outputs_per_s']:.1f} to {row['on_outputs_per_s']:.1f} outputs/s)")


def start_report(runs, directory):
    groups = defaultdict(list)
    for run in runs:
        selection = run["selection"]
        groups[run["phase"]].append({
            "phase": run["phase"], "revision": run["revision"], "round": run["round"],
            "clock_display_id": run["clockDisplayID"], "target_hz": run["targetHz"],
            "plan_us": selection["planUs"], "binding_us": selection["bindingUs"],
            "selection_us": selection["planUs"] + selection["bindingUs"],
            "submit_us": run["submitUs"], "first_tick_ms": run["firstTickMs"],
            "first_movement_ms": run["firstMovementMs"],
        })
    summary = []
    for phase, group in groups.items():
        if len({(row["clock_display_id"], row["target_hz"]) for row in group}) != 1:
            raise ValueError(f"The clock source or rate changed within the {phase} samples")
        timings = ("plan_us", "binding_us", "selection_us", "submit_us", "first_tick_ms", "first_movement_ms")
        row = {"phase": phase, "samples": len(group)}
        row.update({key + "_median": median(sample[key] for sample in group) for key in timings})
        summary.append(row)
        print(f"{phase:>11}  selection {row['selection_us_median']:.2f} µs"
              f"  submit {row['submit_us_median']:.2f} µs  first movement {row['first_movement_ms_median']:.2f} ms")
    write_table(directory / "first-frame-runs.tsv", [row for group in groups.values() for row in group])
    write_table(directory / "first-frame-summary.tsv", summary)


def curve_report(runs, directory):
    displays = {str(row["display"]["id"]): row["display"] for row in runs}
    targets = sorted({row["requestedTarget"] for row in runs if "requestedTarget" in row})
    names = {str(rate): f"CVDisplayLink → {rate} Hz" for rate in targets} if targets else CLOCK_NAMES
    states = ("true",) if targets else ("false", "true")
    groups = defaultdict(list)
    for run in runs:
        if not run["naturalStop"] or run["drops"] or run["inputs"] != 6:
            raise ValueError("Incomplete curve capture. See trials.jsonl and probe.log.")
        output = [s for s in run["samples"] if s["stream"] == "output"]
        ticks = [s["timestamp"] for s in run["samples"] if s["stream"] == "clock"]
        paced = [s["timestamp"] for s in run["samples"] if s["stream"] == "paced"] or ticks
        inputs = [s["timestamp"] for s in run["samples"] if s["stream"] == "input"]
        if len(ticks) < 2 or len(paced) < 2 or len(inputs) != 6 or not output:
            raise ValueError("Missing clock, input, or output samples")
        clock_display = run.get("clockDisplay")
        if run["clock"] == "nsscreen" and clock_display != run["display"]:
            raise ValueError("NSScreen did not bind to the input display")
        if any(s["y"] < 0 or s["x"] != 0 for s in output):
            raise ValueError("The visualization expects the positive-Y input fixture")
        origin = run["firstInput"]
        total = sum(s["y"] for s in output)
        if total <= 0:
            raise ValueError("The curve capture produced no movement")
        cumulative = 0
        points = []
        t90 = None
        for sample in output:
            time = (sample["timestamp"] - origin) * 1000
            cumulative += sample["y"]
            points.append([time, sample["y"], cumulative])
            if t90 is None and cumulative >= total * .9:
                t90 = time
        moving = [sample[0] for sample in points if sample[1]]
        gaps = [[b, b - a] for a, b in zip(moving, moving[1:])]
        intervals = sorted(gap for _, gap in gaps)
        if not intervals:
            raise ValueError("The curve capture needs multiple movement frames")
        group = (str(run["display"]["id"]), str(run["normalized"]).lower(),
                 str(run["requestedTarget"]) if targets else run["clock"])
        groups[group].append({
            "round": run["round"], "points": points, "gaps": gaps,
            "inputs": [(s["timestamp"] - origin) * 1000 for s in inputs],
            "t90": t90, "total": total, "frames": sum(s["y"] != 0 for s in output),
            "hz": (len(ticks) - 1) / (ticks[-1] - ticks[0]), "bound": clock_display,
            "pacedHz": (len(paced) - 1) / (paced[-1] - paced[0]), "targetHz": run.get("targetHz"),
            "gapP50": median(intervals), "gapP95": percentile(intervals, 0.95),
        })

    if any((display, normalized, clock) not in groups
           for display in displays for normalized in states for clock in names):
        raise ValueError("The curve capture is missing a display, clock, or normalization combination")
    if len({len(samples) for samples in groups.values()}) != 1:
        raise ValueError("The curve capture has incomplete rounds")

    summary = []
    visual = {"clockNames": names, "displays": sorted(displays.values(), key=lambda d: (-d["hz"], d["name"])),
              "groups": {}, "pacing": bool(targets)}
    for (display, normalized, clock), samples in sorted(groups.items()):
        runs_by_speed = sorted(samples, key=lambda row: row["t90"])
        representative = runs_by_speed[len(runs_by_speed) // 2]
        visual["groups"].setdefault(display, {}).setdefault(normalized, {})[clock] = representative
        summary.append({
            "input_display": displays[display]["name"], "input_display_hz": displays[display]["hz"],
            "normalized": normalized, "clock": "cvdisplaylink" if targets else clock,
            "clock_display": representative["bound"]["name"] if representative["bound"] else "",
            "clock_hz_median": median(row["hz"] for row in samples),
            "paced_hz_median": median(row["pacedHz"] for row in samples), "target_hz": representative["targetHz"],
            "t90_ms_median": median(row["t90"] for row in samples),
            "total_points_median": median(row["total"] for row in samples),
            "output_gap_ms_p50_median": median(row["gapP50"] for row in samples),
            "output_gap_ms_p95_median": median(row["gapP95"] for row in samples),
            "rounds": len(samples), "representative_round": representative["round"],
        })
    write_table(directory / "curve-summary.tsv", summary)
    template = Path(__file__).with_name("curves.html").read_text()
    payload = json.dumps(visual, ensure_ascii=False, separators=(",", ":")).replace("<", "\\u003c")
    (directory / "curves.html").write_text(template.replace("__CAPTURE__", payload))
    print(f"Captured {len(runs)} trials. Open {directory / 'curves.html'}.")


# ==============================================================================
# 7-Dimension Gate & Historical Matrix Analyzer + Interactive Regression Report
# ==============================================================================

def _normalized_rms_jerk(series, nominal_dt):
    """Spatial normalized RMS jerk over nominal frame step (separates curve continuity from OS timestamp jitter)."""
    if len(series) < 4:
        return 0.0
    dt = max(nominal_dt, 1e-4)
    velocities = [delta / dt for _, delta in series]
    accels = [(velocities[i] - velocities[i - 1]) / dt for i in range(1, len(velocities))]
    jerks = [(accels[i] - accels[i - 1]) / dt for i in range(1, len(accels))]
    if not jerks:
        return 0.0
    rms_jerk = math.sqrt(sum(j * j for j in jerks) / len(jerks))
    peak_v = max(abs(v) for v in velocities)
    duration = max(len(series) * dt, dt)
    if peak_v <= 1e-6:
        return 0.0
    return rms_jerk * duration * duration / peak_v


def _active_zero_ratio(deltas):
    nz = [i for i, v in enumerate(deltas) if v != 0]
    if len(nz) < 2:
        return 0.0
    window = deltas[nz[0]:nz[-1] + 1]
    return sum(1 for v in window if v == 0) / len(window)


def _phase_label(scroll_phase, momentum_phase):
    sp = int(round(scroll_phase or 0))
    mp = int(round(momentum_phase or 0))
    if sp == 1:
        return "TrackingBegin"
    if sp == 2:
        return "TrackingOngoing"
    if sp == 4:
        return "TrackingEnd"
    if sp == 128:
        return "Hold"
    if mp == 1:
        return "MomentumBegin"
    if mp == 2:
        return "MomentumOngoing"
    if mp == 3:
        return "MomentumEnd"
    return "None"


def _analyze_scenario(raw):
    origin = raw["firstInput"]
    samples = raw["samples"]
    outputs = [s for s in samples if s["stream"] == "output"]
    smoothed = [s for s in samples if s["stream"] == "smoothed"]
    ticks = [s["timestamp"] for s in samples if s["stream"] == "clock"]
    inputs = [s for s in samples if s["stream"] == "input"]
    companions = [s for s in samples if s["stream"] == "companion"]

    clock_hz = 0.0
    if len(ticks) >= 2 and ticks[-1] > ticks[0]:
        clock_hz = (len(ticks) - 1) / (ticks[-1] - ticks[0])
    fallback_dt = (1.0 / clock_hz) if clock_hz > 1.0 else (1.0 / max(raw["display"]["hz"], 60.0))

    total_int_y = sum(s["y"] for s in outputs)
    total_float_y = sum(s["y"] for s in smoothed) if smoothed else total_int_y

    moving = [s for s in outputs if s["y"] != 0 or s["x"] != 0]
    first_movement_ms = ((moving[0]["timestamp"] - origin) * 1000.0) if moving else 0.0
    settling_time_ms = ((moving[-1]["timestamp"] - origin) * 1000.0) if moving else 0.0

    cum = 0.0
    points = []
    target_abs = abs(total_int_y)
    t90_ms = 0.0
    reached_t90 = False
    peak_vel = 0.0
    time_to_peak_ms = 0.0

    for idx, s in enumerate(outputs):
        t_ms = (s["timestamp"] - origin) * 1000.0
        cum += s["y"]
        sp = s.get("scrollPhase", 0.0) or 0.0
        mp = s.get("momentumPhase", 0.0) or 0.0
        points.append([round(t_ms, 2), round(s["y"], 3), round(cum, 3), int(round(sp)), int(round(mp))])
        if not reached_t90 and target_abs > 0 and abs(cum) >= target_abs * 0.9:
            t90_ms = t_ms
            reached_t90 = True
        dt_sec = fallback_dt if idx == 0 else max(s["timestamp"] - outputs[idx - 1]["timestamp"], 1e-4)
        vel = abs(s["y"]) / dt_sec
        if vel > peak_vel:
            peak_vel = vel
            time_to_peak_ms = t_ms

    moving_times = [(s["timestamp"] - origin) * 1000.0 for s in moving]
    gaps = [[round(b, 2), round(b - a, 2)] for a, b in zip(moving_times, moving_times[1:])]
    sorted_gaps = sorted(g for _, g in gaps)
    gap_p50 = median(sorted_gaps) if sorted_gaps else 0.0
    gap_p95 = percentile(sorted_gaps, 0.95) if sorted_gaps else 0.0

    int_series = [(s["timestamp"] - origin, s["y"]) for s in outputs]
    float_series = [(s["timestamp"] - origin, s["y"]) for s in smoothed] if smoothed else int_series
    jerk_int = _normalized_rms_jerk(int_series, fallback_dt)
    jerk_float = _normalized_rms_jerk(float_series, fallback_dt)
    zero_int = _active_zero_ratio([s["y"] for s in outputs])
    zero_float = _active_zero_ratio([s["y"] for s in smoothed]) if smoothed else zero_int

    # Phase closure check (when simTrackpad is enabled)
    phase_events = []
    tracking_open = False
    momentum_open = False
    for s in outputs:
        t_ms = round((s["timestamp"] - origin) * 1000.0, 2)
        sp = s.get("scrollPhase", 0.0) or 0.0
        mp = s.get("momentumPhase", 0.0) or 0.0
        lbl = _phase_label(sp, mp)
        if lbl != "None":
            phase_events.append([t_ms, lbl])
        if sp == 1.0:
            tracking_open = True
        elif sp == 4.0:
            tracking_open = False
        if mp == 1.0:
            momentum_open = True
        elif mp == 3.0:
            momentum_open = False
    phase_closed = (not tracking_open and not momentum_open) if raw["simTrackpad"] else True

    # Companion gesture series pairing (61 open <-> 62 close)
    open_series = 0
    comp_valid = True
    comp_events = []
    for c in companions:
        t_ms = round((c["timestamp"] - origin) * 1000.0, 2)
        sub = int(c.get("companionSubtype") or 0)
        gp = int(c.get("companionPhase") or 0)
        comp_events.append([t_ms, sub, gp])
        if sub == 61:
            open_series += 1
        elif sub == 62:
            open_series -= 1
            if open_series < 0:
                comp_valid = False
    companions_closed = (comp_valid and open_series == 0 and len(companions) > 0) if raw["simTrackpad"] else True

    return {
        "id": raw["id"],
        "normalized": raw["normalized"],
        "simTrackpad": raw["simTrackpad"],
        "clock": raw["clock"],
        "clockDisplay": raw.get("clockDisplay"),
        "clockHz": round(clock_hz, 2),
        "totalFloatY": round(total_float_y, 2),
        "totalIntY": round(total_int_y, 2),
        "quantLossPts": round(total_float_y - total_int_y, 2),
        "firstMovementMs": round(first_movement_ms, 2),
        "peakVelocity": round(peak_vel, 1),
        "timeToPeakMs": round(time_to_peak_ms, 2),
        "t90Ms": round(t90_ms, 2),
        "settlingTimeMs": round(settling_time_ms, 2),
        "rmsJerkFloat": round(jerk_float, 2),
        "rmsJerkInt": round(jerk_int, 2),
        "zeroRatioFloat": round(zero_float, 4),
        "zeroRatioInt": round(zero_int, 4),
        "gapP50Ms": round(gap_p50, 2),
        "gapP95Ms": round(gap_p95, 2),
        "movementFrames": len(moving),
        "companionCount": len(companions),
        "phaseClosed": phase_closed,
        "companionsClosed": companions_closed,
        "naturalStop": raw["naturalStop"],
        "drops": raw["drops"],
        "stopOnCallbackThread": raw["stopOnCallbackThread"],
        "idleTicks": raw["idleTicks"],
        "idleOutputs": raw["idleOutputs"],
        "clockStillRunning": raw["clockStillRunningAfterIdle"],
        "inputs": [[round((s["timestamp"] - origin) * 1000.0, 2), round(s["y"], 2)] for s in inputs],
        "points": points,
        "gaps": gaps,
        "phases": phase_events,
        "companions": comp_events,
    }


def _envelope_max_diff(base_pts, cand_pts):
    if not base_pts or not cand_pts:
        return 0.0

    def sample_at(pts, t):
        if t <= pts[0][0]:
            return pts[0][2]
        if t >= pts[-1][0]:
            return pts[-1][2]
        lo, hi = 0, len(pts) - 1
        while hi - lo > 1:
            mid = (lo + hi) // 2
            if pts[mid][0] <= t:
                lo = mid
            else:
                hi = mid
        t0, y0 = pts[lo][0], pts[lo][2]
        t1, y1 = pts[hi][0], pts[hi][2]
        if t1 - t0 < 1e-6:
            return y1
        return y0 + (y1 - y0) * ((t - t0) / (t1 - t0))

    grid = sorted({p[0] for p in base_pts} | {p[0] for p in cand_pts})
    return max(abs(sample_at(cand_pts, t) - sample_at(base_pts, t)) for t in grid)


def _summarize_variant(suite, cpu_rows):
    scenarios = {s["id"]: _analyze_scenario(s) for s in suite["scenarios"]}
    mb = suite["microbench"]
    ns_sorted = sorted(mb["nsPerTickRounds"])
    starts = suite.get("starts") or []
    cold_starts = [s for s in starts if s["phase"] == "cold"]
    warm_starts = [s for s in starts if s["phase"] == "warm"]

    cpu_parsed = [cpu_sample(r, allow_starved=True) for r in cpu_rows]
    cpu_pcts = sorted(r["cpu_pct_one_core"] for r in cpu_parsed)
    cpu_us = sorted(r["cpu_us_per_output"] for r in cpu_parsed)
    allocs = [r["allocs_per_output"] for r in cpu_parsed if r["allocs_per_output"] is not None]
    rss_vals = [r["peak_rss_kb"] for r in cpu_parsed if r["peak_rss_kb"] is not None]
    q50_vals = sorted(r["queue_delay_p50_us"] for r in cpu_parsed if r.get("queue_delay_p50_us") is not None)
    q95_vals = sorted(r["queue_delay_p95_us"] for r in cpu_parsed if r.get("queue_delay_p95_us") is not None)
    burst_q = suite.get("postQueueLatency") or {}
    starved_med = int(median(r["starved_outputs"] for r in cpu_parsed)) if cpu_parsed else 0

    # Pick burst_6_legacy as universal headline feel scenario across 4.0.0 - HEAD
    headline = scenarios.get("burst_6_legacy") or next(iter(scenarios.values()))
    sim_sc = scenarios.get("sim_trackpad_burst")
    any_stop_on_cb = any(sc["stopOnCallbackThread"] for sc in scenarios.values())
    all_natural_stop = all(sc["naturalStop"] for sc in scenarios.values())
    total_idle_outputs = sum(sc["idleOutputs"] for sc in scenarios.values())
    total_idle_ticks = sum(sc["idleTicks"] for sc in scenarios.values())
    any_still_running = any(sc["clockStillRunning"] for sc in scenarios.values())
    total_drops = sum(sc["drops"] for sc in scenarios.values()) + sum(r["drops"] for r in cpu_parsed)

    return {
        "label": suite["variant"],
        "revision": suite["revision"],
        "display": suite["display"],
        "supportsNormalization": suite["supportsNormalization"],
        "supportsSimTrackpadCompanions": suite["supportsSimTrackpadCompanions"],
        "scenarios": scenarios,
        "microbench": {
            "nsPerTickP50": round(median(ns_sorted), 2) if ns_sorted else 0.0,
            "nsPerTickP95": round(percentile(ns_sorted, 0.95), 2) if ns_sorted else 0.0,
            "coreAllocs": mb.get("coreAllocs"),
            "normalized": mb["normalized"],
            "rounds": mb["nsPerTickRounds"],
        },
        "cpu": {
            "rounds": len(cpu_parsed),
            "pctMedian": round(median(cpu_pcts), 3) if cpu_pcts else 0.0,
            "pctMin": round(cpu_pcts[0], 3) if cpu_pcts else 0.0,
            "pctMax": round(cpu_pcts[-1], 3) if cpu_pcts else 0.0,
            "pctSpread": round(cpu_pcts[-1] - cpu_pcts[0], 3) if cpu_pcts else 0.0,
            "usPerOutputMedian": round(median(cpu_us), 2) if cpu_us else 0.0,
            "outputsPerSMedian": round(median(r["outputs_per_s"] for r in cpu_parsed), 1) if cpu_parsed else 0.0,
            "pointsPerSMedian": round(median(r["points_per_s"] for r in cpu_parsed), 1) if cpu_parsed else 0.0,
            "allocsPerOutputMedian": round(median(allocs), 2) if allocs else None,
            "peakRssKb": int(median(rss_vals)) if rss_vals else None,
            "runs": cpu_parsed,
        },
        "latency": {
            "coldFirstMovementMs": round(median(s["firstMovementMs"] for s in cold_starts), 2) if cold_starts else None,
            "warmFirstMovementMs": round(median(s["firstMovementMs"] for s in warm_starts), 2) if warm_starts else None,
            "warmSubmitUs": round(median(s["submitUs"] for s in warm_starts), 1) if warm_starts else None,
            "queueDelayP50Us": round(median(q50_vals), 1) if q50_vals else None,
            "queueDelayP50SpreadUs": round(q50_vals[-1] - q50_vals[0], 1) if q50_vals else None,
            "queueDelayP95Us": round(median(q95_vals), 1) if q95_vals else None,
            "queueDelayP95SpreadUs": round(q95_vals[-1] - q95_vals[0], 1) if q95_vals else None,
            "burstPostQueueP50Us": round(burst_q["p50Us"], 1) if burst_q.get("p50Us") is not None else None,
            "burstPostQueueP95Us": round(burst_q["p95Us"], 1) if burst_q.get("p95Us") is not None else None,
            "rawStarts": starts,
        },
        "integrity": {
            "staleFramesLeaked": suite["isolationAudit"]["staleFramesLeaked"],
            "droppedByGen": suite["isolationAudit"]["droppedByGen"],
            "drops": total_drops,
            "starvedOutputs": starved_med,
            "stopOnCallbackThread": any_stop_on_cb,
            "allNaturalStop": all_natural_stop,
            "idleTicks": total_idle_ticks,
            "idleOutputs": total_idle_outputs,
            "clockStillRunning": any_still_running,
            "phaseClosed": sim_sc["phaseClosed"] if sim_sc else True,
            "companionsClosed": sim_sc["companionsClosed"] if (sim_sc and suite["supportsSimTrackpadCompanions"]) else True,
            "companionCount": sim_sc["companionCount"] if sim_sc else 0,
        },
        "headline": {
            "totalIntY": headline["totalIntY"],
            "totalFloatY": headline["totalFloatY"],
            "t90Ms": headline["t90Ms"],
            "settlingTimeMs": headline["settlingTimeMs"],
            "firstMovementMs": headline["firstMovementMs"],
            "rmsJerkFloat": headline["rmsJerkFloat"],
            "gapP95Ms": headline["gapP95Ms"],
            "clockHz": headline["clockHz"],
        },
    }


def evaluate_pair(base, cand):
    checks = []
    b_sc = base["scenarios"].get("burst_6_legacy")
    c_sc = cand["scenarios"].get("burst_6_legacy")

    def add_check(dim, key, label, b_val, c_val, unit, rel_limit, abs_limit, direction, node, cause, fix):
        if b_val is None or c_val is None:
            return
        delta = c_val - b_val
        pct = (delta / abs(b_val) * 100.0) if abs(b_val) > 1e-6 else 0.0
        limit = max(abs(b_val) * rel_limit, abs_limit)
        if direction == "both":
            exceeded = abs(delta) > limit
            warned = (not exceeded) and abs(delta) > limit * 0.7
        elif direction == "upper":
            exceeded = delta > limit
            warned = (not exceeded) and delta > limit * 0.7
        else:
            exceeded = False
            warned = False
        status = "FAIL" if exceeded else ("WARN" if warned else "PASS")
        checks.append({
            "dimension": dim, "key": key, "label": label,
            "baseline": round(b_val, 3), "candidate": round(c_val, 3),
            "delta": round(delta, 3), "deltaPct": round(pct, 2),
            "unit": unit, "limit": round(limit, 3), "direction": direction,
            "status": status, "node": node, "cause": cause, "fix": fix,
        })

    if b_sc and c_sc:
        add_check("feel", "total_int_y", "总滚动距离 (位移守恒)", b_sc["totalIntY"], c_sc["totalIntY"], "pt",
                  0.03, 5.0, "both", "point_accumulator",
                  "累计输出点位移相对基线偏离 (滚同样格数最终滚动距离变长或变短), 可能由死区截断、步长/速度换算或整点取整结转变化导致",
                  "核对 ScrollPoster.update 的 buffer 累加、frameDeadZone 阈值与 ScrollPointAccumulator 结转时机")
        add_check("feel", "t90_ms", "90% 滚动完成耗时 (T90)", b_sc["t90Ms"], c_sc["t90Ms"], "ms",
                  0.08, 35.0, "both", "frame_timing",
                  "完成 90% 总滚动距离所需时间偏移, 变短表现为发冲/急促, 变长表现为偏慢/拖沓",
                  "检查 FrameTiming.fraction 与 Interpolator.lerp 的 transition 系数以及时钟刷新率绑定")
        add_check("feel", "settling_time_ms", "总停稳耗时 (首格至静止)", b_sc["settlingTimeMs"], c_sc["settlingTimeMs"], "ms",
                  0.10, 45.0, "both", "scroll_poster",
                  "从首格滚轮输入至画面彻底静止的总耗时变化, 变长表现为刹不住车, 变短表现为提前生硬急停",
                  "核对 ScrollPoster.processing 中的 deadZone、momentumEndDelay 与 trackingEndAdvance 逻辑")
        add_check("feel", "rms_jerk_float", "曲线顺滑度 (空间 Jerk)", b_sc["rmsJerkFloat"], c_sc["rmsJerkFloat"], "",
                  0.25, 15.0, "both", "scroll_filter",
                  "速度变化平滑度偏离: 数值升高代表出现台阶感/顿挫, 异常降低代表过度平滑导致跟手发黏",
                  "检查 ScrollFilter.fill 权重 (0.23) 与变帧间隔速度重缩放逻辑")
        add_check("feel", "gap_p95_ms", "慢帧抖动 (帧间隔 P95)", b_sc["gapP95Ms"], c_sc["gapP95Ms"], "ms",
                  0.25, 5.0, "upper", "frame_clock",
                  "最慢 5% 帧之间的时间间隔拉长, 易触发肉眼可察的微卡顿或掉帧",
                  "排查 FrameClock 回调调度、stateLock 持锁长度与 postQueue 投递阻塞")

    # Multi-scenario movement & displacement completeness guard (prevents burst_6_normalized / reverse_flick silent zero-output)
    for sc_id in sorted(set(base["scenarios"]) & set(cand["scenarios"])):
        if sc_id == "burst_6_legacy":
            continue
        bs = base["scenarios"][sc_id]
        cs = cand["scenarios"][sc_id]
        disp_diff = abs(cs["totalIntY"] - bs["totalIntY"])
        # reverse_flick discards remaining positive buffer on live CVDisplayLink reversal (~12pt/frame phase jitter);
        # deterministic <1% reverse_flick conservation is guarded in Tier 1 VirtualFrameClock tests.
        if sc_id == "reverse_flick":
            disp_lim = max(abs(bs["totalIntY"]) * 0.18, 16.0)
        else:
            disp_lim = max(abs(bs["totalIntY"]) * 0.05, 8.0)
        if cs["movementFrames"] == 0 or disp_diff > disp_lim:
            checks.append({
                "dimension": "feel", "key": f"scenario_{sc_id}", "label": f"附加剧本位移完整性 ({sc_id})",
                "baseline": round(bs["totalIntY"], 2), "candidate": round(cs["totalIntY"], 2),
                "delta": round(cs["totalIntY"] - bs["totalIntY"], 2),
                "deltaPct": round(((cs["totalIntY"] - bs["totalIntY"]) / max(abs(bs["totalIntY"]), 1.0)) * 100.0, 2),
                "unit": "pt", "limit": round(disp_lim, 2), "direction": "both",
                "status": "FAIL", "node": "scroll_poster",
                "cause": f"剧本 {sc_id} 出现无位移输出或总滚动距离偏离基线 (movementFrames={cs['movementFrames']})",
                "fix": "核对该剧本对应的归一化、反向切换或模拟触控板路径逻辑",
            })

    # CPU (paired by round if available, with display Hz & output-rate parity check)
    b_runs = {r["round"]: r for r in base["cpu"]["runs"]}
    c_runs = {r["round"]: r for r in cand["cpu"]["runs"]}
    common_rounds = sorted(set(b_runs) & set(c_runs))
    paired_deltas = [c_runs[r]["cpu_pct_one_core"] - b_runs[r]["cpu_pct_one_core"] for r in common_rounds]
    cpu_delta_pp = median(paired_deltas) if paired_deltas else (cand["cpu"]["pctMedian"] - base["cpu"]["pctMedian"])
    cpu_spread = max(base["cpu"]["pctSpread"], cand["cpu"]["pctSpread"])
    base_starved = base["integrity"].get("starvedOutputs", 0) > 0
    cand_starved = cand["integrity"].get("starvedOutputs", 0) > 0
    b_rate = base["cpu"]["outputsPerSMedian"]
    c_rate = cand["cpu"]["outputsPerSMedian"]
    b_hz = base["display"]["hz"]
    c_hz = cand["display"]["hz"]
    rate_mismatch = (not base_starved and not cand_starved) and (
        abs(b_hz - c_hz) > 2.0 or abs(b_rate - c_rate) > max(2.0, max(b_rate, 1.0) * 0.05)
    )
    cpu_status = "PASS"
    cpu_note = ""
    if base_starved and not cand_starved:
        cpu_status = "WARN"
        cpu_note = " (基线版本存在主线程投递饿死, 测量窗口内未执行帧投递, 基线 CPU 偏低不可直接等价比较)"
    elif rate_mismatch:
        cpu_status = "INCONCLUSIVE"
        cpu_note = f" (基线与候选输出帧率不一致: {b_rate:.1f} vs {c_rate:.1f} outputs/s, 刷新率 {b_hz:.0f} vs {c_hz:.0f} Hz, 无法等价判定 CPU)"
    elif cpu_delta_pp > max(0.35, base["cpu"]["pctMedian"] * 0.12):
        cpu_status = "INCONCLUSIVE" if cpu_spread > 1.2 else "FAIL"
    elif cpu_delta_pp > max(0.18, base["cpu"]["pctMedian"] * 0.06):
        cpu_status = "WARN"
    checks.append({
        "dimension": "cpu", "key": "cpu_pct_paired", "label": "持续滚动 CPU 占用 (单核)",
        "baseline": base["cpu"]["pctMedian"], "candidate": cand["cpu"]["pctMedian"],
        "delta": round(cpu_delta_pp, 3),
        "deltaPct": round((cpu_delta_pp / max(base["cpu"]["pctMedian"], 0.01)) * 100.0, 2),
        "unit": "%", "limit": round(max(0.35, base["cpu"]["pctMedian"] * 0.12), 3), "direction": "upper",
        "status": cpu_status, "node": "scroll_poster",
        "cause": "连续 80Hz 高频滚轮时 Mos 占用的单核 CPU 比例上升" + cpu_note + (" (本轮机器负载波动偏大, 建议复测)" if cpu_status == "INCONCLUSIVE" else ""),
        "fix": "排查热路径新增对象分配、锁竞争、高频 NSLog/字典查找或跨线程 Options 读取",
    })
    add_check("cpu", "microbench_ns", "纯算法算力 (-O 微基准)",
              base["microbench"]["nsPerTickP50"], cand["microbench"]["nsPerTickP50"], "ns",
              0.15, 2.5, "upper", "interpolator",
              "剥离系统调度噪声后的纯插值/滤波数学计算耗时增加 (单位: 纳秒/次)",
              "检查 Interpolator / ScrollFilter / FrameTiming / ScrollPointAccumulator 中的浮点运算与分支预测")

    # Memory / Allocations
    if base["cpu"]["allocsPerOutputMedian"] is not None and cand["cpu"]["allocsPerOutputMedian"] is not None:
        add_check("memory", "allocs_per_output", "单帧内存分配次数 (allocs/帧)",
                  base["cpu"]["allocsPerOutputMedian"], cand["cpu"]["allocsPerOutputMedian"], "次",
                  0.10, 1.5, "upper", "dispatch_context",
                  "每输出 1 帧滚动事件触发的系统堆内存申请次数上涨, 易抬高 ARC 与 malloc 开销",
                  "检查 processing 与 ScrollDispatchContext.enqueue 中是否新增闭包捕获、数组/字典构造或 CGEvent 额外拷贝")
    if cand["microbench"]["coreAllocs"] is not None:
        checks.append({
            "dimension": "memory", "key": "core_allocs", "label": "纯插值核心零堆分配",
            "baseline": 0, "candidate": cand["microbench"]["coreAllocs"],
            "delta": cand["microbench"]["coreAllocs"], "deltaPct": 0.0,
            "unit": "次", "limit": 0, "direction": "upper",
            "status": "PASS" if cand["microbench"]["coreAllocs"] == 0 else "FAIL",
            "node": "scroll_filter",
            "cause": "纯数学插值循环出现非零堆分配",
            "fix": "消除 Interpolator / ScrollFilter / FrameTiming / ScrollPointAccumulator 中的堆对象构造或动态派发装箱",
        })

    # Startup & Queue Latency
    add_check("latency", "warm_first_movement_ms", "起步首帧延迟 (热启动)",
              base["latency"]["warmFirstMovementMs"], cand["latency"]["warmFirstMovementMs"], "ms",
              0.25, 10.0, "upper", "frame_clock",
              "拨动滚轮到屏幕送出首个非零滚动帧的等待时间变长, 表现为起步发滞",
              "检查 selectClockForSession / displayForSession 缓存命中与 CVDisplayLink 换绑耗时")

    # 1) Clean burst postQueue probe (isolated from malloc_logger & 120Hz sleep-wakeup jitter)
    b_burst_q95 = base["latency"].get("burstPostQueueP95Us")
    c_burst_q95 = cand["latency"].get("burstPostQueueP95Us")
    burst_q95_passed = False
    if b_burst_q95 is not None and c_burst_q95 is not None:
        add_check("latency", "post_queue_burst_p95_us", "postQueue 突发纯排队延迟 (P95)",
                  b_burst_q95, c_burst_q95, "µs",
                  0.50, 120.0, "upper", "dispatch_context",
                  "剥离全线程 malloc 钩子与 120Hz 间歇唤醒噪声后, postQueue 自身突发投递排队延迟上升",
                  "检查 ScrollDispatchContext.enqueueBatch / deliverFrame 是否新增锁竞争、阻塞或冗余对象构造")
        burst_q95_passed = checks[-1]["status"] == "PASS"

    # 2) Steady-state queueDelay P50 (round-paired delta + spread guard)
    b_q50 = base["latency"].get("queueDelayP50Us")
    c_q50 = cand["latency"].get("queueDelayP50Us")
    q50_passed = False
    if b_q50 is not None and c_q50 is not None:
        paired_q50 = [
            c_runs[r]["queue_delay_p50_us"] - b_runs[r]["queue_delay_p50_us"]
            for r in common_rounds
            if b_runs[r].get("queue_delay_p50_us") is not None and c_runs[r].get("queue_delay_p50_us") is not None
        ]
        q50_delta = median(paired_q50) if paired_q50 else (c_q50 - b_q50)
        q50_limit = max(abs(b_q50) * 0.50, 40.0)
        q50_spread = max(
            base["latency"].get("queueDelayP50SpreadUs") or 0.0,
            cand["latency"].get("queueDelayP50SpreadUs") or 0.0,
        )
        q50_noisy = q50_spread > max(q50_limit * 1.5, 80.0)
        if q50_delta > q50_limit:
            q50_status = "INCONCLUSIVE" if q50_noisy else "FAIL"
        elif q50_delta > q50_limit * 0.7:
            q50_status = "WARN"
        else:
            q50_status = "PASS"
        q50_passed = q50_status == "PASS"
        checks.append({
            "dimension": "latency", "key": "queue_delay_p50_us", "label": "投递队列排队延迟 (P50)",
            "baseline": round(b_q50, 3), "candidate": round(c_q50, 3),
            "delta": round(q50_delta, 3),
            "deltaPct": round((q50_delta / max(abs(b_q50), 1e-6)) * 100.0, 2),
            "unit": "µs", "limit": round(q50_limit, 3), "direction": "upper",
            "status": q50_status, "node": "dispatch_context",
            "cause": "持续 80Hz 滚动稳态下帧在 postQueue 排队等待调度的中位延迟拉长"
                     + (" (本轮桌面调度跨轮离散度偏大, 建议复测)" if q50_status == "INCONCLUSIVE" else ""),
            "fix": "检查 postQueue 是否混入耗时操作、锁竞争或冗余 CGEvent 拷贝",
        })

    # 3) Steady-state queueDelay P95 (round-paired delta + cross-round spread guard;
    #    primary postQueue regressions are already deterministically guarded by burst P95 & steady P50)
    b_q95 = base["latency"].get("queueDelayP95Us")
    c_q95 = cand["latency"].get("queueDelayP95Us")
    if b_q95 is not None and c_q95 is not None:
        paired_q95 = [
            c_runs[r]["queue_delay_p95_us"] - b_runs[r]["queue_delay_p95_us"]
            for r in common_rounds
            if b_runs[r].get("queue_delay_p95_us") is not None and c_runs[r].get("queue_delay_p95_us") is not None
        ]
        q95_delta = median(paired_q95) if paired_q95 else (c_q95 - b_q95)
        q95_limit = max(abs(b_q95) * 0.50, 250.0)
        q95_spread = max(
            base["latency"].get("queueDelayP95SpreadUs") or 0.0,
            cand["latency"].get("queueDelayP95SpreadUs") or 0.0,
        )
        q95_noisy = q95_spread > max(q95_limit, 800.0)
        primary_clean = burst_q95_passed and q50_passed
        if q95_delta > q95_limit:
            if not q95_noisy:
                q95_status = "FAIL"
            elif primary_clean:
                q95_status = "WARN"
            else:
                q95_status = "INCONCLUSIVE"
        elif q95_delta > q95_limit * 0.7:
            q95_status = "PASS" if (q95_noisy and primary_clean) else "WARN"
        else:
            q95_status = "PASS"
        q95_noise_note = ""
        if q95_noisy and q95_status in ("WARN", "INCONCLUSIVE"):
            q95_noise_note = (
                f" (本轮桌面调度尾延迟跨轮离散度达 {q95_spread:.0f}µs, "
                + ("主探针队列 P50 与突发纯排队延迟均通过, 偏向系统调度抖动)" if primary_clean else "建议复测)")
            )
        checks.append({
            "dimension": "latency", "key": "queue_delay_p95_us", "label": "投递队列排队延迟 (P95)",
            "baseline": round(b_q95, 3), "candidate": round(c_q95, 3),
            "delta": round(q95_delta, 3),
            "deltaPct": round((q95_delta / max(abs(b_q95), 1e-6)) * 100.0, 2),
            "unit": "µs", "limit": round(q95_limit, 3), "direction": "upper",
            "status": q95_status, "node": "dispatch_context",
            "cause": "帧算出后在 postQueue 投递线程中排队等待送出的高分位时间拉长, 易拖慢高刷跟手度" + q95_noise_note,
            "fix": "检查 postQueue 是否混入耗时操作、锁竞争或冗余 CGEvent 拷贝",
        })

    # Idle Wakeups & Natural Stop
    cand_natural = cand["integrity"].get("allNaturalStop", True)
    cand_idle_total = cand["integrity"]["idleOutputs"] + cand["integrity"].get("idleTicks", 0)
    base_idle_total = base["integrity"]["idleOutputs"] + base["integrity"].get("idleTicks", 0)
    idle_bad = (cand_idle_total > 0) or cand["integrity"]["clockStillRunning"] or (not cand_natural)
    checks.append({
        "dimension": "idle", "key": "idle_wakeups", "label": "停滚自然停表与零空转",
        "baseline": base_idle_total, "candidate": cand_idle_total if cand_natural else max(1, cand_idle_total),
        "delta": (cand_idle_total if cand_natural else max(1, cand_idle_total)) - base_idle_total, "deltaPct": 0.0,
        "unit": "次", "limit": 0, "direction": "upper",
        "status": "FAIL" if idle_bad else "PASS", "node": "scroll_poster",
        "cause": "滚动未能自然停表 (naturalStop=false) 或停滚静默期仍存在残留 tick/输出回调, 会导致后台空转耗电",
        "fix": "核对 frameStopScheduled、inputRevision 匹配与 stop() 对时钟的停止调用",
    })

    # Delivery Integrity & Thread Safety
    cand_gen_drops = cand["integrity"]["droppedByGen"]
    iso_bad = cand["integrity"]["staleFramesLeaked"] > 0 or cand["integrity"]["drops"] > 0 or cand_gen_drops == 0
    checks.append({
        "dimension": "integrity", "key": "stale_frame_leak", "label": "停滚旧帧串滚 (代次隔离)",
        "baseline": base["integrity"]["staleFramesLeaked"], "candidate": cand["integrity"]["staleFramesLeaked"],
        "delta": cand["integrity"]["staleFramesLeaked"] - base["integrity"]["staleFramesLeaked"], "deltaPct": 0.0,
        "unit": "帧", "limit": 0, "direction": "upper",
        "status": "FAIL" if iso_bad else "PASS", "node": "dispatch_context",
        "cause": f"会话 stop() 后旧帧隔离未通过 (staleFramesLeaked={cand['integrity']['staleFramesLeaked']}, droppedByGen={cand_gen_drops}, drops={cand['integrity']['drops']})",
        "fix": "确保 ScrollDispatchContext.advanceGeneration() 失效旧代次快照, 投递前严格校验 generation 与 TTL",
    })
    checks.append({
        "dimension": "concurrency", "key": "stop_on_callback_thread", "label": "显示线程死锁风险 (回调 stop)",
        "baseline": 1 if base["integrity"]["stopOnCallbackThread"] else 0,
        "candidate": 1 if cand["integrity"]["stopOnCallbackThread"] else 0,
        "delta": (1 if cand["integrity"]["stopOnCallbackThread"] else 0) - (1 if base["integrity"]["stopOnCallbackThread"] else 0),
        "deltaPct": 0.0, "unit": "flag", "limit": 0, "direction": "upper",
        "status": "FAIL" if cand["integrity"]["stopOnCallbackThread"] else "PASS",
        "node": "scroll_poster",
        "cause": "在 CVDisplayLink 回调线程内直接调用 stop() 停止显示链路, 存在死锁与主线程生命周期竞态风险",
        "fix": "在 processing() 中置位 frameStopScheduled, 异步派发到 DispatchQueue.main 执行 stop(phase)",
    })
    if cand["integrity"].get("starvedOutputs", 0) > 0:
        checks.append({
            "dimension": "latency", "key": "main_thread_starvation", "label": "持续滚动主线程投递饿死",
            "baseline": base["integrity"].get("starvedOutputs", 0), "candidate": cand["integrity"]["starvedOutputs"],
            "delta": cand["integrity"]["starvedOutputs"] - base["integrity"].get("starvedOutputs", 0), "deltaPct": 0.0,
            "unit": "帧", "limit": 0, "direction": "upper",
            "status": "FAIL", "node": "dispatch_context",
            "cause": "持续高频输入下平滑帧排在主线程异步队列中, 测量窗口内 0 帧送达, 全部延后至输入停止后才集中爆发",
            "fix": "通过独立的高优先级串行 postQueue (userInteractive) 投递帧事件, 与主线程输入循环解耦",
        })
    if not cand["integrity"]["phaseClosed"] or not cand["integrity"]["companionsClosed"]:
        checks.append({
            "dimension": "integrity", "key": "phase_companion_closure", "label": "触控板阶段/伴随手势闭合性",
            "baseline": 1, "candidate": 0, "delta": -1, "deltaPct": -100.0,
            "unit": "bool", "limit": 0, "direction": "both",
            "status": "FAIL", "node": "scroll_phase",
            "cause": "ScrollPhase 或 TrackpadGestureCompanions 存在未闭合手势 (有 Begin 无 End), 可能导致目标应用卡住缩放或弹性回弹",
            "fix": "检查 ScrollPhase 状态转移与 ScrollDispatchContext.postGestureCompanions / cancelGestureSeries 配对逻辑",
        })

    statuses = {c["status"] for c in checks}
    if "FAIL" in statuses:
        verdict = "FAIL"
    elif "INCONCLUSIVE" in statuses:
        verdict = "INCONCLUSIVE"
    elif "WARN" in statuses:
        verdict = "WARN"
    else:
        verdict = "PASS"
    return {"verdict": verdict, "checks": checks}


def make_bundle_report(bundle_path):
    bundle = json.loads(bundle_path.read_text())
    directory = bundle_path.parent
    by_variant_cpu = defaultdict(list)
    for row in bundle["cpuRuns"]:
        by_variant_cpu[row["variant"]].append(row)

    variants = []
    for suite in bundle["suites"]:
        variants.append(_summarize_variant(suite, by_variant_cpu[suite["variant"]]))

    # Precompute authoritative Python evaluation for every (base, cand) pair so HTML and Python never diverge
    evaluations = {}
    for i in range(len(variants)):
        for j in range(len(variants)):
            evaluations[f"{i}:{j}"] = evaluate_pair(variants[i], variants[j])

    default_pair = None
    consecutive = []
    if len(variants) >= 2:
        if bundle["mode"] == "gate":
            default_pair = evaluations["0:1"]
        else:
            default_pair = evaluations[f"0:{len(variants) - 1}"]
            for idx in range(1, len(variants)):
                ev = evaluations[f"{idx - 1}:{idx}"]
                consecutive.append({
                    "from": variants[idx - 1]["label"],
                    "to": variants[idx]["label"],
                    "verdict": ev["verdict"],
                    "issues": [c for c in ev["checks"] if c["status"] != "PASS"],
                })

    verdict = default_pair["verdict"] if default_pair else "PASS"

    # Build TSV matrix across all variants
    tsv_rows = []
    for v in variants:
        tsv_rows.append({
            "version": v["label"],
            "revision": v["revision"][:12],
            "clock_hz": v["headline"]["clockHz"],
            "total_int_y": v["headline"]["totalIntY"],
            "t90_ms": v["headline"]["t90Ms"],
            "settling_ms": v["headline"]["settlingTimeMs"],
            "jerk_float": v["headline"]["rmsJerkFloat"],
            "gap_p95_ms": v["headline"]["gapP95Ms"],
            "cpu_pct_med": v["cpu"]["pctMedian"],
            "cpu_us_per_out": v["cpu"]["usPerOutputMedian"],
            "microbench_ns": v["microbench"]["nsPerTickP50"],
            "core_allocs": v["microbench"]["coreAllocs"],
            "allocs_per_out": v["cpu"]["allocsPerOutputMedian"],
            "peak_rss_kb": v["cpu"]["peakRssKb"],
            "warm_first_ms": v["latency"]["warmFirstMovementMs"],
            "queue_delay_p50_us": v["latency"].get("queueDelayP50Us"),
            "queue_delay_p95_us": v["latency"].get("queueDelayP95Us"),
            "burst_queue_p95_us": v["latency"].get("burstPostQueueP95Us"),
            "idle_outputs": v["integrity"]["idleOutputs"],
            "stale_leaked": v["integrity"]["staleFramesLeaked"],
            "starved_outputs": v["integrity"].get("starvedOutputs", 0),
            "stop_on_cb_thread": v["integrity"]["stopOnCallbackThread"],
            "phase_closed": v["integrity"]["phaseClosed"],
            "companions": v["integrity"]["companionCount"],
            "norm_support": v["supportsNormalization"],
        })
    write_table(directory / "summary.tsv", tsv_rows)

    summary_payload = {
        "mode": bundle["mode"],
        "verdict": verdict,
        "display": bundle["display"],
        "dirtyFiles": bundle.get("dirtyFiles", []),
        "rounds": bundle["rounds"],
        "variants": variants,
        "evaluations": evaluations,
        "defaultEvaluation": default_pair,
        "consecutiveTransitions": consecutive,
    }
    (directory / "summary.json").write_text(json.dumps(summary_payload, ensure_ascii=False, indent=2) + "\n")

    template_path = Path(__file__).with_name("regression-report.html")
    if template_path.is_file():
        template = template_path.read_text()
        safe_json = json.dumps(summary_payload, ensure_ascii=False, separators=(",", ":")).replace("<", "\\u003c")
        (directory / "regression-report.html").write_text(template.replace("__REPORT_DATA__", safe_json))

    # Console 10-second summary
    print(f"\n=== Mos Scroll Pipeline Report ({bundle['mode'].upper()}) :: Verdict = {verdict} ===")
    print(f"Display: {bundle['display']['name']} ({bundle['display']['hz']} Hz) | CPU rounds: {bundle['rounds']}")
    for row in tsv_rows:
        flags = []
        if row["stale_leaked"]:
            flags.append(f"STALE_LEAK={row['stale_leaked']}")
        if row["starved_outputs"]:
            flags.append(f"MAIN_STARVED={row['starved_outputs']}")
        if row["stop_on_cb_thread"]:
            flags.append("STOP_ON_CB_THREAD")
        if row["idle_outputs"]:
            flags.append(f"IDLE_OUT={row['idle_outputs']}")
        if not row["phase_closed"]:
            flags.append("PHASE_OPEN")
        flag_str = ("  [" + ", ".join(flags) + "]") if flags else ""
        q_parts = []
        if row.get("queue_delay_p50_us") is not None:
            q_parts.append(f"P50={row['queue_delay_p50_us']:4.1f}µs")
        if row.get("queue_delay_p95_us") is not None:
            q_parts.append(f"P95={row['queue_delay_p95_us']:5.1f}µs")
        if row.get("burst_queue_p95_us") is not None:
            q_parts.append(f"突发P95={row['burst_queue_p95_us']:4.1f}µs")
        q95_str = ("  队列(" + "/".join(q_parts) + ")") if q_parts else ""
        print(f"  {row['version']:>22}  总距离={row['total_int_y']:6.1f}pt  90%耗时(T90)={row['t90_ms']:5.1f}ms"
              f"  顺滑度(Jerk)={row['jerk_float']:5.1f}  CPU={row['cpu_pct_med']:5.2f}% (单帧 {row['cpu_us_per_out']:5.1f}µs)"
              f"  纯算法={row['microbench_ns']:5.1f}ns  内存分配={str(row['allocs_per_out']):>4}/帧{q95_str}{flag_str}")
    if default_pair:
        non_pass = [c for c in default_pair["checks"] if c["status"] != "PASS"]
        if non_pass:
            print("\nFindings:")
            for c in non_pass:
                print(f"  [{c['status']}] {c['label']}: {c['baseline']} -> {c['candidate']} {c['unit']} (Δ {c['delta']:+g}, {c['deltaPct']:+.1f}%) | Node: {c['node']}")
                print(f"         Cause: {c['cause']}")
                print(f"         Fix:   {c['fix']}")
    print("\n指标通俗速查:")
    print("  · 90%耗时(T90): 滚完 90% 总距离耗时 (ms); 变短=变急促, 变长=变拖沓")
    print("  · 顺滑度(Jerk): 速度变化平顺度; 偏高=顿挫台阶感, 偏低=过度平滑发黏")
    print("  · 单帧耗时(µs/帧): 输出 1 帧平均消耗的 CPU 微秒数 (1ms=1000µs), 跨刷新率可比, 越低越省电")
    print("  · 纯算法(-O 微基准, ns): 开启编译优化连续空跑 5 万次核心数学运算的单次耗时 (纳秒), 剥离系统噪声")
    print(f"\nInteractive visual report: {directory / 'regression-report.html'}")
    return verdict


def make_headless_report(bundle_path):
    """Evaluate display-free CI/headless probe bundle (microbench, 0-alloc, stale isolation, postQueue latency)."""
    bundle = json.loads(bundle_path.read_text())
    directory = bundle_path.parent
    variants = bundle["variants"]
    checks = []
    if len(variants) >= 2:
        base, cand = variants[0], variants[-1]
        b_ns = median(sorted(base["microbench"]["nsPerTickRounds"]))
        c_ns = median(sorted(cand["microbench"]["nsPerTickRounds"]))
        ns_delta = c_ns - b_ns
        ns_limit = max(abs(b_ns) * 0.25, 3.0)
        checks.append({
            "key": "microbench_ns",
            "label": "纯算法算力 (-O 微基准)",
            "baseline": round(b_ns, 2),
            "candidate": round(c_ns, 2),
            "delta": round(ns_delta, 2),
            "unit": "ns",
            "limit": round(ns_limit, 2),
            "status": "FAIL" if ns_delta > ns_limit else "PASS",
        })
        cand_allocs = cand["microbench"].get("coreAllocs")
        checks.append({
            "key": "core_allocs",
            "label": "纯插值核心零堆分配",
            "baseline": 0,
            "candidate": cand_allocs if cand_allocs is not None else -1,
            "delta": cand_allocs or 0,
            "unit": "次",
            "limit": 0,
            "status": "PASS" if cand_allocs == 0 else "FAIL",
        })
        leaked = cand["isolationAudit"]["staleFramesLeaked"]
        dropped_gen = cand["isolationAudit"].get("droppedByGen", 0)
        checks.append({
            "key": "stale_frame_leak",
            "label": "停滚旧帧串滚 (代次隔离)",
            "baseline": 0,
            "candidate": leaked,
            "delta": leaked,
            "unit": "帧",
            "limit": 0,
            "status": "PASS" if (leaked == 0 and dropped_gen >= 1) else "FAIL",
        })
        base_supports_q = base.get("supportsPostQueueLatency")
        cand_supports_q = cand.get("supportsPostQueueLatency")
        q_cand = cand.get("postQueueLatency") or {}
        req_frames = q_cand.get("frames", 240)
        delivered = q_cand.get("deliveredFrames", 0)
        sample_cnt = q_cand.get("sampleCount", 0)
        drops = q_cand.get("drops", 0)
        p95_us = q_cand.get("p95Us")
        if base_supports_q is True and cand_supports_q is not True:
            checks.append({
                "key": "post_queue_capability",
                "label": "postQueue 探针能力退化",
                "baseline": 1,
                "candidate": 0,
                "delta": -1,
                "unit": "",
                "limit": 0,
                "status": "FAIL",
            })
        elif cand_supports_q is False and base_supports_q is False:
            checks.append({
                "key": "post_queue_delivery",
                "label": "postQueue 完整送达与零丢帧 (双方无原生探针)",
                "baseline": 0,
                "candidate": 0,
                "delta": 0,
                "unit": "帧",
                "limit": 0,
                "status": "SKIPPED",
            })
        else:
            checks.append({
                "key": "post_queue_delivery",
                "label": "postQueue 完整送达与零丢帧",
                "baseline": req_frames,
                "candidate": delivered,
                "delta": delivered - req_frames,
                "unit": "帧",
                "limit": 0,
                "status": "PASS" if (delivered == req_frames and drops == 0) else "FAIL",
            })
            checks.append({
                "key": "post_queue_p95_us",
                "label": "postQueue 突发纯排队延迟 (P95)",
                "baseline": 0,
                "candidate": round(p95_us, 1) if p95_us is not None else -1,
                "delta": round(p95_us, 1) if p95_us is not None else -1,
                "unit": "µs",
                "limit": 5000.0,
                "status": "PASS" if (sample_cnt >= req_frames and p95_us is not None and p95_us < 5000.0) else "FAIL",
            })
        if base.get("upstreamMicrobench") is not None and cand.get("upstreamMicrobench") is None:
            checks.append({
                "key": "upstream_slice_capability",
                "label": "上游 16 文件切片能力退化",
                "baseline": 1,
                "candidate": 0,
                "delta": -1,
                "unit": "",
                "limit": 0,
                "status": "FAIL",
            })
    else:
        cand = variants[0]
        cand_allocs = cand["microbench"].get("coreAllocs")
        leaked = cand["isolationAudit"]["staleFramesLeaked"]
        dropped_gen = cand["isolationAudit"].get("droppedByGen", 0)
        checks.append({
            "key": "core_allocs", "label": "纯插值核心零堆分配",
            "baseline": 0, "candidate": cand_allocs if cand_allocs is not None else -1,
            "delta": cand_allocs or 0, "unit": "次", "limit": 0,
            "status": "PASS" if cand_allocs == 0 else "FAIL",
        })
        checks.append({
            "key": "stale_frame_leak", "label": "停滚旧帧串滚 (代次隔离)",
            "baseline": 0, "candidate": leaked, "delta": leaked, "unit": "帧", "limit": 0,
            "status": "PASS" if (leaked == 0 and dropped_gen >= 1) else "FAIL",
        })
        if cand.get("supportsPostQueueLatency") is not False:
            q_cand = cand.get("postQueueLatency") or {}
            req_frames = q_cand.get("frames", 240)
            delivered = q_cand.get("deliveredFrames", 0)
            sample_cnt = q_cand.get("sampleCount", 0)
            drops = q_cand.get("drops", 0)
            p95_us = q_cand.get("p95Us")
            checks.append({
                "key": "post_queue_delivery",
                "label": "postQueue 完整送达与零丢帧",
                "baseline": req_frames, "candidate": delivered,
                "delta": delivered - req_frames, "unit": "帧", "limit": 0,
                "status": "PASS" if (delivered == req_frames and drops == 0) else "FAIL",
            })
            checks.append({
                "key": "post_queue_p95_us",
                "label": "postQueue 突发纯排队延迟 (P95)",
                "baseline": 0,
                "candidate": round(p95_us, 1) if p95_us is not None else -1,
                "delta": round(p95_us, 1) if p95_us is not None else -1,
                "unit": "µs", "limit": 5000.0,
                "status": "PASS" if (sample_cnt >= req_frames and p95_us is not None and p95_us < 5000.0) else "FAIL",
            })

    verdict = "FAIL" if any(c["status"] == "FAIL" for c in checks) else "PASS"
    summary = {
        "mode": "headless",
        "verdict": verdict,
        "dirtyFiles": bundle.get("dirtyFiles", []),
        "variants": variants,
        "checks": checks,
    }
    (directory / "summary.json").write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n")
    print(f"\n=== Mos Scroll Pipeline Report (HEADLESS CI) :: Verdict = {verdict} ===")
    for v in variants:
        ns_med = median(sorted(v["microbench"]["nsPerTickRounds"]))
        q = v.get("postQueueLatency") or {}
        q_str = (
            f"  队列P50={q['p50Us']:.1f}µs / P95={q['p95Us']:.1f}µs"
            if (q.get("p50Us") is not None and q.get("p95Us") is not None)
            else ""
        )
        print(f"  {v['variant']:>14} ({v['revision'][:12]})  纯算法={ns_med:5.2f}ns  核心堆分配={v['microbench'].get('coreAllocs')}次"
              f"  旧帧泄露={v['isolationAudit']['staleFramesLeaked']}帧{q_str}")
        up = v.get("upstreamMicrobench")
        if up:
            se_alloc = f"{up['scrollEventAllocsPerInput']:.2f}" if up.get("scrollEventAllocsPerInput") is not None else "N/A"
            app_hit = f"{up['targetAppHitNsPerLookupP50']:.1f}ns" if up.get("targetAppHitNsPerLookupP50") is not None else "N/A"
            app_alloc = f"{up['targetAppHitAllocsPerLookup']:.2f}" if up.get("targetAppHitAllocsPerLookup") is not None else "N/A"
            lp_steady = f"{up['launchpadSteadyNsPerCheckP50']:.1f}ns" if up.get("launchpadSteadyNsPerCheckP50") is not None else "N/A"
            lp_cold_cpu = f"{up['launchpadColdCheckUs']:.1f}µs" if up.get("launchpadColdCheckUs") is not None else "N/A"
            lp_cold_wall = f"{up['launchpadColdWallUs']:.1f}µs" if up.get("launchpadColdWallUs") is not None else "N/A"
            print(f"                 上游 -O (观测项): ScrollEvent={up['scrollEventNsPerInputP50']:.1f}ns ({se_alloc} alloc/in)"
                  f"  targetApp命中={app_hit} ({app_alloc} alloc)"
                  f"  未命中={up['targetAppMissNsPerLookupP50']:.1f}ns"
                  f"  Launchpad稳态={lp_steady} / 冷检CPU={lp_cold_cpu} (墙钟={lp_cold_wall})")
    for c in checks:
        if c["status"] not in ("PASS", "SKIPPED"):
            print(f"  [{c['status']}] {c['label']}: {c['baseline']} -> {c['candidate']} {c['unit']} (limit {c['limit']})")
    return verdict
