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
    starved_med = int(median(r["starved_outputs"] for r in cpu_parsed)) if cpu_parsed else 0

    # Pick burst_6_legacy as universal headline feel scenario across 4.0.0 - HEAD
    headline = scenarios.get("burst_6_legacy") or next(iter(scenarios.values()))
    sim_sc = scenarios.get("sim_trackpad_burst")
    any_stop_on_cb = any(sc["stopOnCallbackThread"] for sc in scenarios.values())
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
            "rawStarts": starts,
        },
        "integrity": {
            "staleFramesLeaked": suite["isolationAudit"]["staleFramesLeaked"],
            "droppedByGen": suite["isolationAudit"]["droppedByGen"],
            "drops": total_drops,
            "starvedOutputs": starved_med,
            "stopOnCallbackThread": any_stop_on_cb,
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
        add_check("feel", "total_int_y", "总位移守恒 (burst_6)", b_sc["totalIntY"], c_sc["totalIntY"], "pt",
                  0.03, 5.0, "both", "point_accumulator",
                  "累计输出点位移相对基线偏离, 可能由死区截断、步长/速度换算或整点取整结转变化导致",
                  "核对 ScrollPoster.update 的 buffer 累加、frameDeadZone 阈值与 ScrollPointAccumulator 结转时机")
        add_check("feel", "t90_ms", "T90 收敛时间", b_sc["t90Ms"], c_sc["t90Ms"], "ms",
                  0.08, 35.0, "both", "frame_timing",
                  "90% 位移到达时间偏移, 表现为滚动过急或偏慢拖沓",
                  "检查 FrameTiming.fraction 与 Interpolator.lerp 的 transition 系数以及时钟刷新率绑定")
        add_check("feel", "settling_time_ms", "停稳时间 (Settling)", b_sc["settlingTimeMs"], c_sc["settlingTimeMs"], "ms",
                  0.10, 45.0, "both", "scroll_poster",
                  "收尾停帧时机变化, 表现为刹不住车或提前生硬截断",
                  "核对 ScrollPoster.processing 中的 deadZone、momentumEndDelay 与 trackingEndAdvance 逻辑")
        add_check("feel", "rms_jerk_float", "浮点急动度 (Normalized Jerk)", b_sc["rmsJerkFloat"], c_sc["rmsJerkFloat"], "",
                  0.25, 15.0, "both", "scroll_filter",
                  "加速度变化率偏移, 升高代表平滑度下降/台阶感增强, 异常降低代表过度平滑导致跟手发黏",
                  "检查 ScrollFilter.fill 权重 (0.23) 与变帧间隔速度重缩放逻辑")
        add_check("feel", "gap_p95_ms", "帧间隔 P95 (抖动)", b_sc["gapP95Ms"], c_sc["gapP95Ms"], "ms",
                  0.25, 5.0, "upper", "frame_clock",
                  "高分位帧间隔拉长, 易触发肉眼可察的微卡顿或掉帧",
                  "排查 FrameClock 回调调度、stateLock 持锁长度与 postQueue 投递阻塞")

    # CPU (paired by round if available)
    b_runs = {r["round"]: r for r in base["cpu"]["runs"]}
    c_runs = {r["round"]: r for r in cand["cpu"]["runs"]}
    common_rounds = sorted(set(b_runs) & set(c_runs))
    paired_deltas = [c_runs[r]["cpu_pct_one_core"] - b_runs[r]["cpu_pct_one_core"] for r in common_rounds]
    cpu_delta_pp = median(paired_deltas) if paired_deltas else (cand["cpu"]["pctMedian"] - base["cpu"]["pctMedian"])
    cpu_spread = max(base["cpu"]["pctSpread"], cand["cpu"]["pctSpread"])
    base_starved = base["integrity"].get("starvedOutputs", 0) > 0
    cand_starved = cand["integrity"].get("starvedOutputs", 0) > 0
    cpu_status = "PASS"
    cpu_note = ""
    if base_starved and not cand_starved:
        cpu_status = "WARN"
        cpu_note = " (基线版本存在主线程投递饿死, 测量窗口内未执行帧投递, 基线 CPU 偏低不可直接等价比较)"
    elif cpu_delta_pp > max(0.35, base["cpu"]["pctMedian"] * 0.12):
        cpu_status = "INCONCLUSIVE" if cpu_spread > 1.2 else "FAIL"
    elif cpu_delta_pp > max(0.18, base["cpu"]["pctMedian"] * 0.06):
        cpu_status = "WARN"
    checks.append({
        "dimension": "cpu", "key": "cpu_pct_paired", "label": "持续滚动单核 CPU (配对 Δ)",
        "baseline": base["cpu"]["pctMedian"], "candidate": cand["cpu"]["pctMedian"],
        "delta": round(cpu_delta_pp, 3),
        "deltaPct": round((cpu_delta_pp / max(base["cpu"]["pctMedian"], 0.01)) * 100.0, 2),
        "unit": "%", "limit": round(max(0.35, base["cpu"]["pctMedian"] * 0.12), 3), "direction": "upper",
        "status": cpu_status, "node": "scroll_poster",
        "cause": "80Hz 持续滚动窗口单核 CPU 占用上升" + cpu_note + (" (本轮机器负载波动偏大, 建议复测)" if cpu_status == "INCONCLUSIVE" else ""),
        "fix": "排查热路径新增对象分配、锁竞争、高频 NSLog/字典查找或跨线程 Options 读取",
    })
    add_check("cpu", "microbench_ns", "-O 纯核心微基准 (ns/tick)",
              base["microbench"]["nsPerTickP50"], cand["microbench"]["nsPerTickP50"], "ns",
              0.15, 2.5, "upper", "interpolator",
              "无系统噪声的纯数学计算耗时增加",
              "检查 Interpolator / ScrollFilter / FrameTiming / ScrollPointAccumulator 中的浮点运算与分支预测")

    # Memory / Allocations
    if base["cpu"]["allocsPerOutputMedian"] is not None and cand["cpu"]["allocsPerOutputMedian"] is not None:
        add_check("memory", "allocs_per_output", "单帧堆分配次数 (allocs/output)",
                  base["cpu"]["allocsPerOutputMedian"], cand["cpu"]["allocsPerOutputMedian"], "allocs",
                  0.10, 1.5, "upper", "dispatch_context",
                  "滚动热路径每帧堆分配数增加, 易抬高 ARC 与 malloc 开销",
                  "检查 processing 与 ScrollDispatchContext.enqueue 中是否新增闭包捕获、数组/字典构造或 CGEvent 额外拷贝")
    if cand["microbench"]["coreAllocs"] is not None:
        checks.append({
            "dimension": "memory", "key": "core_allocs", "label": "纯插值核心堆分配",
            "baseline": 0, "candidate": cand["microbench"]["coreAllocs"],
            "delta": cand["microbench"]["coreAllocs"], "deltaPct": 0.0,
            "unit": "allocs", "limit": 0, "direction": "upper",
            "status": "PASS" if cand["microbench"]["coreAllocs"] == 0 else "FAIL",
            "node": "scroll_filter",
            "cause": "纯数学插值循环出现非零堆分配",
            "fix": "消除 Interpolator / ScrollFilter / FrameTiming / ScrollPointAccumulator 中的堆对象构造或动态派发装箱",
        })

    # Startup Latency
    add_check("latency", "warm_first_movement_ms", "热启动首帧响应延迟",
              base["latency"]["warmFirstMovementMs"], cand["latency"]["warmFirstMovementMs"], "ms",
              0.25, 10.0, "upper", "frame_clock",
              "滚动会话启动到首个非零位移出帧延迟变长",
              "检查 selectClockForSession / displayForSession 缓存命中与 CVDisplayLink 换绑耗时")

    # Idle Wakeups
    idle_bad = cand["integrity"]["idleOutputs"] > 0 or cand["integrity"]["clockStillRunning"]
    checks.append({
        "dimension": "idle", "key": "idle_wakeups", "label": "停滚静默期残留唤醒",
        "baseline": base["integrity"]["idleOutputs"], "candidate": cand["integrity"]["idleOutputs"],
        "delta": cand["integrity"]["idleOutputs"] - base["integrity"]["idleOutputs"], "deltaPct": 0.0,
        "unit": "outputs", "limit": 0, "direction": "upper",
        "status": "FAIL" if idle_bad else "PASS", "node": "scroll_poster",
        "cause": "滚动自然停止后仍存在回调或时钟未停转, 会造成后台持续耗电",
        "fix": "核对 frameStopScheduled、inputRevision 匹配与 stop() 对时钟的停止调用",
    })

    # Delivery Integrity & Thread Safety
    iso_bad = cand["integrity"]["staleFramesLeaked"] > 0 or cand["integrity"]["drops"] > 0
    checks.append({
        "dimension": "integrity", "key": "stale_frame_leak", "label": "停滚旧帧泄露 (代次隔离)",
        "baseline": base["integrity"]["staleFramesLeaked"], "candidate": cand["integrity"]["staleFramesLeaked"],
        "delta": cand["integrity"]["staleFramesLeaked"] - base["integrity"]["staleFramesLeaked"], "deltaPct": 0.0,
        "unit": "frames", "limit": 0, "direction": "upper",
        "status": "FAIL" if iso_bad else "PASS", "node": "dispatch_context",
        "cause": "会话 stop() 之后仍有旧帧继续投递 (缺少代次/TTL 校验或队列未隔离)",
        "fix": "确保 ScrollDispatchContext.advanceGeneration() 失效旧代次快照, 投递前校验 generation 与 TTL",
    })
    checks.append({
        "dimension": "concurrency", "key": "stop_on_callback_thread", "label": "时钟回调线程直接调用 stop()",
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

    # Pairwise evaluation: in gate mode -> baseline vs candidate; in history mode -> latest vs each previous + consecutive diffs
    default_pair = None
    consecutive = []
    if len(variants) >= 2:
        if bundle["mode"] == "gate":
            default_pair = evaluate_pair(variants[0], variants[1])
        else:
            default_pair = evaluate_pair(variants[0], variants[-1])
            for idx in range(1, len(variants)):
                ev = evaluate_pair(variants[idx - 1], variants[idx])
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
        print(f"  {row['version']:>22}  disp={row['total_int_y']:6.1f}pt  T90={row['t90_ms']:5.1f}ms"
              f"  jerk={row['jerk_float']:5.1f}  CPU={row['cpu_pct_med']:5.2f}% ({row['cpu_us_per_out']:5.1f}µs/out)"
              f"  µbench={row['microbench_ns']:5.1f}ns  alloc/out={str(row['allocs_per_out']):>5}{flag_str}")
    if default_pair:
        non_pass = [c for c in default_pair["checks"] if c["status"] != "PASS"]
        if non_pass:
            print("\nFindings:")
            for c in non_pass:
                print(f"  [{c['status']}] {c['label']}: {c['baseline']} -> {c['candidate']} {c['unit']} (Δ {c['delta']:+g}, {c['deltaPct']:+.1f}%) | Node: {c['node']}")
                print(f"         Cause: {c['cause']}")
                print(f"         Fix:   {c['fix']}")
    print(f"\nInteractive visual report: {directory / 'regression-report.html'}")
    return verdict
