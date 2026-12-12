#!/usr/bin/env python3
"""Run the real Mos scroll sender up to the Quartz delivery boundary via standalone swiftc -O slice builds."""

import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import time
from itertools import product


ROOT = Path(__file__).resolve().parents[2]
SUPPORT = Path(__file__).with_name("scroll-pipeline")
CLOCKS = ("cvdisplaylink", "timer", "nsscreen")
CACHE_ROOT = Path(os.environ.get("MOS_SCROLL_BENCH_CACHE", "/tmp/mos-scroll-bench-cache"))
LOCK_PATH = Path("/tmp/mos-scroll-bench.lock")
HARNESS_SCHEMA = "v3-swiftc-slice"

# Core scroll pipeline files extracted verbatim from each target revision
SLICE_SINGLE_FILES = (
    "Mos/ScrollCore/Interpolator.swift",
    "Mos/ScrollCore/ScrollFilter.swift",
    "Mos/ScrollCore/ScrollPhase.swift",
    "Mos/ScrollCore/ScrollPoster.swift",
    "Mos/ScrollCore/ScrollDispatchContext.swift",
    "Mos/ScrollCore/Adapters/Shared/TrackpadGestureCompanions.swift",
    "Mos/ScrollCore/Adapters/Shared/PhasedTrackpadOutput.swift",
)
SLICE_DIRS = (
    "Mos/ScrollCore/FrameClock",
)


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT)


def replace_once(path, before, after):
    source = path.read_text()
    if source.count(before) != 1:
        raise ValueError(f"Cannot find a unique benchmark hook in {path.name}: {before!r}")
    path.write_text(source.replace(before, after, 1))


def replace_all(path, before, after):
    source = path.read_text()
    if before not in source:
        raise ValueError(f"Cannot find benchmark hook in {path.name}: {before!r}")
    path.write_text(source.replace(before, after))


def append(path, source):
    with path.open("a") as file:
        file.write("\n" + source + "\n")


def probe_fingerprint():
    h = hashlib.sha256()
    h.update(HARNESS_SCHEMA.encode())
    h.update((SUPPORT / "Probe.swift").read_bytes())
    h.update(Path(__file__).read_bytes())
    return h.hexdigest()[:12]


def dirty_mos_files():
    raw = git("status", "--porcelain", "--", "Mos", "Mos.xcodeproj", "PlugIns", "Config").decode()
    return [line[3:].strip() for line in raw.splitlines() if line.strip()]


def read_revision_file(revision, rel_path):
    if not revision or revision == "WORKTREE":
        p = ROOT / rel_path
        return p.read_text() if p.is_file() else None
    try:
        return git("show", f"{revision}:{rel_path}").decode()
    except subprocess.CalledProcessError:
        return None


def parse_scroll_defaults(revision):
    text = read_revision_file(revision, "Mos/Utils/Constants.swift") or ""
    def extract(name, fallback):
        m = re.search(rf"var\s+{name}\s*=\s*([0-9]+(?:\.[0-9]+)?)", text)
        return float(m.group(1)) if m else fallback
    return {
        "step": extract("step", 33.6),
        "speed": extract("speed", 2.70),
        "duration": extract("duration", 4.35),
        "deadZone": extract("deadZone", 1.00),
    }


def extract_slice_sources(destination, revision):
    """Extract only the ScrollCore interpolation slice (~6-14 files) from git or worktree."""
    destination.mkdir(parents=True, exist_ok=True)
    is_worktree = not revision or revision == "WORKTREE"
    commit = (
        git("rev-parse", "HEAD").decode().strip() + " (worktree)"
        if is_worktree
        else git("rev-parse", "--verify", revision + "^{commit}").decode().strip()
    )

    files = []
    if is_worktree:
        for rel in SLICE_SINGLE_FILES:
            src = ROOT / rel
            if src.is_file():
                files.append(rel)
        for rel_dir in SLICE_DIRS:
            d = ROOT / rel_dir
            if d.is_dir():
                for p in sorted(d.glob("*.swift")):
                    files.append(str(p.relative_to(ROOT)))
        for rel in files:
            dst = destination / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / rel, dst)
    else:
        tree_files = set(git("ls-tree", "-r", "--name-only", commit, "Mos/ScrollCore").decode().splitlines())
        for rel in SLICE_SINGLE_FILES:
            if rel in tree_files:
                files.append(rel)
        for rel_dir in SLICE_DIRS:
            prefix = rel_dir + "/"
            for rel in sorted(f for f in tree_files if f.startswith(prefix) and f.endswith(".swift")):
                files.append(rel)
        for rel in files:
            dst = destination / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.write_bytes(git("show", f"{commit}:{rel}"))

    return commit, [destination / rel for rel in files]


def write_benchmark_stubs(destination, defaults):
    """Provide lightweight, UserDefaults-free in-memory stubs for non-ScrollCore symbols."""
    stubs = f"""import Cocoa
import CoreGraphics

final class OPTIONS_SCROLL_DEFAULT {{
    var step: Double = {defaults['step']}
    var speed: Double = {defaults['speed']}
    var duration: Double = {defaults['duration']}
    var deadZone: Double = {defaults['deadZone']}
    var smoothSimTrackpad: Bool = false

    var durationTransition: Double {{
        Self.generateDurationTransition(with: duration)
    }}

    static func generateDurationTransition(with duration: Double) -> Double {{
        let upperLimit = 5.0 + 0.2
        let val = 1.0 - (duration / upperLimit).squareRoot()
        return Double(round(1000.0 * val) / 1000.0)
    }}
}}

final class Application {{
    var inherit: Bool = true
    var scroll = OPTIONS_SCROLL_DEFAULT()
}}

final class Options {{
    static let shared = Options()
    var scroll = OPTIONS_SCROLL_DEFAULT()
    var scrollNormalizeTiming: Bool = false

    func configureBenchmark(normalized: Bool, simTrackpad: Bool = false) {{
        let d = OPTIONS_SCROLL_DEFAULT()
        d.smoothSimTrackpad = simTrackpad
        scroll = d
        scrollNormalizeTiming = normalized
    }}
}}

final class ScrollCore {{
    static let shared = ScrollCore()
    var application: Application? = nil
}}

final class ScrollUtils {{
    static let shared = ScrollUtils()
    private let syntheticSmoothEventMarker: Int64 = 0x4D4F53534D4F4F54

    func isEventTargetingChrome(_ event: CGEvent) -> Bool {{ false }}

    func markSyntheticSmoothEvent(_ event: CGEvent) {{
        event.setIntegerValueField(.eventSourceUserData, value: syntheticSmoothEventMarker)
    }}
}}

protocol ScrollOutputSink: AnyObject {{
    func frame(y: Double, x: Double, at location: CGPoint)
    func end(at location: CGPoint)
}}

final class VirtualTrackpadIdentity {{
    static let shared = VirtualTrackpadIdentity()
    var sender: Int64? = 0x4D4F53545044
}}

final class ScrollMonitorTrace {{
    enum Destination {{
        case process(Int64)
        case tap(CGEventTapLocation)
    }}
    static let shared = ScrollMonitorTrace()
    static let isRecording = false
    func recordFrame(y: Double, x: Double) {{}}
    func recordPosted(_ event: CGEvent, to destination: Destination) {{}}
}}
"""
    path = destination / "BenchmarkStubs.swift"
    path.write_text(stubs)
    return path


def ensure_import_quartz(path):
    text = path.read_text()
    if "import QuartzCore" not in text:
        replace_once(path, "import Cocoa", "import Cocoa\nimport QuartzCore")


def instrument_slice(source, curves, normalization=False, pacing=False):
    mos = source / "Mos"
    core = mos / "ScrollCore"
    frame_clock = core / "FrameClock"
    poster = core / "ScrollPoster.swift"
    dispatch = core / "ScrollDispatchContext.swift"

    probe_dst = source / "main.swift"
    shutil.copyfile(SUPPORT / "Probe.swift", probe_dst)

    poster_text = poster.read_text()
    # Era 5: native compile-time #if DEBUG && MOS_SCROLL_BENCHMARK hooks (zero text patching!)
    if "MOS_SCROLL_BENCHMARK" in poster_text:
        if "benchmarkProbePostQueueLatency" not in poster_text:
            append(
                poster,
                """#if DEBUG && MOS_SCROLL_BENCHMARK
extension ScrollPoster {
    func benchmarkProbePostQueueLatency(event: CGEvent, targetPID: pid_t, frames: Int) -> (delivered: Int, drops: UInt64) { return (0, 0) }
}
#endif""",
            )
        return True, probe_dst

    # Legacy Eras 1-4 (4.0.0 through 4.4.1)
    ensure_import_quartz(poster)
    has_dispatch = dispatch.is_file()
    dispatch_text = dispatch.read_text() if has_dispatch else ""
    has_keeper = "func startKeeper()" in poster_text
    modern = frame_clock / "ScrollFrameClock.swift"
    selectable = modern.is_file() and "enum ScrollFrameClockKind: String" in modern.read_text()
    adaptive = (frame_clock / "ScrollFrameRate.swift").is_file()
    per_screen = (frame_clock / "ScrollDisplayLayout.swift").is_file()
    cached = "func invalidateFrameRatePlan()" in poster_text
    uses_proxy = "proxy: CGEventTapProxy" in poster_text
    has_target_pid_param = "targetPID: pid_t?" in poster_text
    has_companions = "postGestureCompanions" in dispatch_text
    has_after_pending = "func afterPendingAdapterOutput" in dispatch_text
    has_reset_diag = "func resetDiagnostics()" in dispatch_text

    if curves and not selectable:
        raise ValueError("curves requires a revision with the three selectable frame clocks")
    if normalization and not (adaptive or per_screen):
        raise ValueError("This benchmark requires scroll timing normalization")
    if pacing and not adaptive:
        raise ValueError("--targets requires a revision with a shared pacing target.")

    # 1. Intercept all event delivery exits
    if not has_dispatch:
        replace_all(
            poster,
            "DispatchQueue.main.async { eventClone.tapPostEvent(proxy) }",
            "DispatchQueue.main.async { ScrollPipelineBenchmark.recordOutput(eventClone, targetPID: getpid()) }",
        )
    elif "snapshot.event.tapPostEvent(snapshot.proxy)" in dispatch_text:
        replace_once(
            dispatch,
            "snapshot.event.tapPostEvent(snapshot.proxy)",
            "ScrollPipelineBenchmark.recordOutput(snapshot.event, targetPID: getpid())",
        )
    else:
        replace_once(
            dispatch,
            "snapshot.event.postToPid(snapshot.targetPID)",
            "ScrollPipelineBenchmark.recordOutput(snapshot.event, targetPID: snapshot.targetPID)",
        )
        if has_companions:
            replace_once(
                dispatch,
                "event.postToPid(pid)",
                "ScrollPipelineBenchmark.recordOutput(event, targetPID: pid, isCompanion: true)",
            )
            replace_once(
                dispatch,
                "event.postToPid(destination.pid)",
                "ScrollPipelineBenchmark.recordOutput(event, targetPID: destination.pid, isCompanion: true)",
            )

    # 2. Record stop() thread
    replace_once(
        poster,
        "    func stop(_ requestedPhase: Phase = Phase.MomentumEnd) {",
        "    func stop(_ requestedPhase: Phase = Phase.MomentumEnd) {\n        ScrollPipelineBenchmark.recordStopThread(isMain: Thread.isMainThread)",
    )

    # 3. Record ticks and pre-quantization smoothed values
    if selectable:
        plan_expression = "frameRatePlanForSession()" if cached else "ScrollFrameRatePlan(displays: displayRates())"
        plan_line = f"        let plan = normalizesTiming ? {plan_expression} : nil"
        binding_line = "        (clock as? DisplayLinkFrameClock)?.setPreferredDisplay(plan?.clockDisplay)"
        if per_screen:
            plan_line = "        let display = normalizesTiming && clock.kind == .displayLink ? displayForSession() : nil"
            binding_line = "        (clock as? DisplayLinkFrameClock)?.setPreferredDisplay(display)"

        video = frame_clock / "DisplayLinkFrameClock.swift"
        screen = frame_clock / "ScreenFrameClock.swift"
        append(
            video,
            """extension DisplayLinkFrameClock {
    var benchmarkDisplay: CGDirectDisplayID? { link.map { CVDisplayLinkGetCurrentCGDisplay($0) } }
}""",
        )
        display_expr = "(clock as? DisplayLinkFrameClock)?.benchmarkDisplay"
        if screen.is_file():
            append(
                screen,
                """@available(macOS 14.0, *)
private extension ScreenFrameClock {
    var benchmarkDisplay: CGDirectDisplayID? { screen.frameClockDisplayID }
}

extension FrameClockFactory {
    static func benchmarkDisplay(_ clock: ScrollFrameClock) -> CGDirectDisplayID? {
        guard #available(macOS 14.0, *) else { return nil }
        return (clock as? ScreenFrameClock)?.benchmarkDisplay
    }
}""",
            )
            display_expr += " ?? FrameClockFactory.benchmarkDisplay(clock)"
        running_expr = "clock.isRunning"

        if normalization:
            replace_once(
                video,
                "        if result == kCVReturnSuccess, let valid = created {",
                """        if result == kCVReturnSuccess, let valid = created {
            if let pinned = ScrollPipelineBenchmark.pinnedDisplay {
                precondition(CVDisplayLinkSetCurrentCGDisplay(valid, pinned) == kCVReturnSuccess)
            }""",
            )
            replace_once(
                poster,
                plan_line + "\n" + binding_line,
                f"""        let start = CACurrentMediaTime()
{plan_line}
        let afterPlan = CACurrentMediaTime()
{binding_line}
        ScrollPipelineBenchmark.recordSelection(plan: afterPlan - start, binding: CACurrentMediaTime() - afterPlan)""",
            )
        if pacing:
            replace_once(
                poster,
                plan_line,
                f"""        let plan: ScrollFrameRatePlan?
        if let target = ScrollPipelineBenchmark.testTargetHz, let source = ScrollPipelineBenchmark.inputDisplay {{
            var displays: [ScrollFrameRatePlan.Display] = [.init(id: source.id, hz: source.hz)]
            if target + 15 < source.hz {{ displays.append(.init(id: 0, hz: target + 15)) }}
            plan = ScrollFrameRatePlan(displays: displays)
        }} else {{
            plan = normalizesTiming ? {plan_expression} : nil
        }}""",
            )
        if adaptive:
            replace_once(
                poster,
                "        let timing: FrameTiming",
                "        ScrollPipelineBenchmark.recordTick(timestamp: tick.timestamp, interval: tick.interval)\n        let timing: FrameTiming",
            )
            replace_once(
                poster,
                "            timing = FrameTiming(interval: paced.interval, enabled: true)",
                "            ScrollPipelineBenchmark.recordPacedTick(timestamp: paced.timestamp, interval: paced.interval)\n            timing = FrameTiming(interval: paced.interval, enabled: true)",
            )
            replace_once(
                poster,
                "        (clock as? DisplayLinkFrameClock)?.setPreferredDisplay(plan?.clockDisplay)",
                "        ScrollPipelineBenchmark.targetHz = plan?.targetHz\n        (clock as? DisplayLinkFrameClock)?.setPreferredDisplay(plan?.clockDisplay)",
            )
        else:
            timing_line = (
                "        let timing = config.normalizesTiming ? FrameTiming(interval: tick.interval, enabled: true) : .legacy"
                if per_screen
                else "        let timing = FrameTiming(interval: tick.interval, enabled: config.normalizesTiming)"
            )
            replace_once(
                poster,
                timing_line,
                "        ScrollPipelineBenchmark.recordTick(timestamp: tick.timestamp, interval: tick.interval)\n" + timing_line,
            )
            if per_screen and not normalization:
                replace_once(poster, binding_line, "        ScrollPipelineBenchmark.targetHz = display?.hz\n" + binding_line)
        replace_once(
            poster,
            "            postFrame(shiftedValue)",
            "            ScrollPipelineBenchmark.recordSmoothed(y: shiftedValue.y, x: shiftedValue.x)\n            postFrame(shiftedValue)",
        )
    else:
        replace_once(
            poster,
            "    func processing() {",
            "    func processing() {\n        ScrollPipelineBenchmark.recordTick(timestamp: CACurrentMediaTime(), interval: 0)",
        )
        if "            _ = post(shiftedValue)" in poster.read_text():
            replace_once(
                poster,
                "            _ = post(shiftedValue)",
                "            ScrollPipelineBenchmark.recordSmoothed(y: shiftedValue.y, x: shiftedValue.x)\n            _ = post(shiftedValue)",
            )
        elif "            post(ref, shiftedValue)" in poster.read_text():
            replace_once(
                poster,
                "            post(ref, shiftedValue)",
                "            ScrollPipelineBenchmark.recordSmoothed(y: shiftedValue.y, x: shiftedValue.x)\n            post(ref, shiftedValue)",
            )
        display_expr = "poster.map { CVDisplayLinkGetCurrentCGDisplay($0) }"
        running_expr = "poster.map { CVDisplayLinkIsRunning($0) } ?? false"

    if has_dispatch and not has_after_pending:
        append(
            dispatch,
            """extension ScrollDispatchContext {
    func benchmarkDrainQueue() {
        var drained = false
        postQueue.async { DispatchQueue.main.async { drained = true } }
        let deadline = CACurrentMediaTime() + 1.0
        while !drained && CACurrentMediaTime() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.004))
        }
        precondition(drained)
    }
}""",
        )
        ensure_import_quartz(dispatch)

    name_expr = "clock.kind.rawValue" if selectable else '"cvdisplaylink"'
    selection_body = (
        "captureConfigSnapshotForTests(); configureFrameRateForSession()"
        if (selectable and normalization)
        else ""
    )
    invalidate_body = "return false"
    if per_screen:
        invalidate_body = "invalidateDisplayLayout(); return true"
    elif cached:
        invalidate_body = "invalidateFrameRatePlan(); return true"

    keeper_start = "startKeeper()" if has_keeper else ""
    keeper_stop = "stopKeeper()" if has_keeper else ""
    if uses_proxy:
        update_call = "let fakeProxy = OpaquePointer(bitPattern: 1)!\n        update(event: event, proxy: fakeProxy, duration: duration, y: y, x: x, speed: speed).tryStart()"
    elif has_target_pid_param:
        update_call = "update(event: event, duration: duration, y: y, x: x, speed: speed, targetPID: targetPID).tryStart()"
    else:
        update_call = "update(event: event, duration: duration, y: y, x: x, speed: speed).tryStart()"

    if has_after_pending:
        drain_body = """var drained = false
        ScrollDispatchContext.shared.afterPendingAdapterOutput { drained = true }
        let deadline = CACurrentMediaTime() + 1.0
        while !drained && CACurrentMediaTime() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.004))
        }
        precondition(drained)"""
    elif has_dispatch:
        drain_body = "ScrollDispatchContext.shared.benchmarkDrainQueue()"
    else:
        drain_body = """var drained = false
        DispatchQueue.main.async { drained = true }
        let deadline = CACurrentMediaTime() + 1.0
        while !drained && CACurrentMediaTime() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.004))
        }"""

    reset_diag_body = "ScrollDispatchContext.shared.resetDiagnostics()" if has_reset_diag else ""
    if has_dispatch:
        drops_body = """let h = ScrollDispatchContext.shared.diagnosticsSnapshot()
        return h.droppedFramesByGeneration + h.droppedFramesByTTL + h.updateSnapshotFailures"""
    else:
        drops_body = "return 0"

    if selectable:
        microbench_body = """let timing = FrameTiming(interval: 1.0 / 120.0, enabled: true)
        let trans = timing.fraction(0.115)
        let f = ScrollFilter()
        var acc = ScrollPointAccumulator()
        var cur = 0.0
        var s = 0.0
        var i = 0
        while i < iterations {
            let step = Interpolator.lerp(src: cur, dest: 600.0, trans: trans)
            cur += step
            if cur > 590.0 { cur = 0.0 }
            let sm = f.fill(with: (step, 0.0), timing: timing)
            let q = acc.quantize(sm, for: 1)
            s += q.y
            i += 1
        }
        return (s, true)"""
    else:
        microbench_body = """let f = ScrollFilter()
        var cur = 0.0
        var s = 0.0
        var i = 0
        while i < iterations {
            let step = Interpolator.lerp(src: cur, dest: 600.0, trans: 0.115)
            cur += step
            if cur > 590.0 { cur = 0.0 }
            let sm = f.fill(with: (step, 0.0))
            s += sm.y
            i += 1
        }
        return (s, false)"""

    if not has_dispatch:
        isolation_body = """let fakeProxy = OpaquePointer(bitPattern: 1)!
        let before = ScrollPipelineBenchmark.outputCount()
        post((event: event, proxy: fakeProxy), (y: 12.0, x: 0.0))
        stop()
        benchmarkDrainOutputs()
        let leaked = ScrollPipelineBenchmark.outputCount() - before
        return (leaked, 0)"""
    elif uses_proxy:
        isolation_body = """let ctx = ScrollDispatchContext.shared
        let fakeProxy = OpaquePointer(bitPattern: 1)!
        _ = ctx.capture(event: event, proxy: fakeProxy)
        guard let snap = ctx.preparePostingSnapshot() else { return (0, 0) }
        let beforeGen = ctx.diagnosticsSnapshot().droppedFramesByGeneration
        ctx.advanceGeneration()
        let before = ScrollPipelineBenchmark.outputCount()
        ctx.enqueue(snap)
        benchmarkDrainOutputs()
        let leaked = ScrollPipelineBenchmark.outputCount() - before
        let genDrops = ctx.diagnosticsSnapshot().droppedFramesByGeneration - beforeGen
        ctx.invalidateAll()
        return (leaked, genDrops)"""
    elif has_companions:
        isolation_body = """let ctx = ScrollDispatchContext.shared
        ctx.resetDiagnostics()
        _ = ctx.capture(event: event, route: .process, targetPID: targetPID)
        guard let snap = ctx.preparePostingSnapshot() else { return (0, 0) }
        ctx.advanceGeneration()
        let before = ScrollPipelineBenchmark.outputCount()
        ctx.enqueue(snap, includesGestureCompanions: false)
        benchmarkDrainOutputs()
        let leaked = ScrollPipelineBenchmark.outputCount() - before
        let genDrops = ctx.diagnosticsSnapshot().droppedFramesByGeneration
        ctx.invalidateAll()
        return (leaked, genDrops)"""
    else:
        isolation_body = """let ctx = ScrollDispatchContext.shared
        _ = ctx.capture(event: event)
        guard let snap = ctx.preparePostingSnapshot() else { return (0, 0) }
        let beforeGen = ctx.diagnosticsSnapshot().droppedFramesByGeneration
        ctx.advanceGeneration()
        let before = ScrollPipelineBenchmark.outputCount()
        ctx.enqueue(snap)
        benchmarkDrainOutputs()
        let leaked = ScrollPipelineBenchmark.outputCount() - before
        let genDrops = ctx.diagnosticsSnapshot().droppedFramesByGeneration - beforeGen
        ctx.invalidateAll()
        return (leaked, genDrops)"""

    append(
        poster,
        f"""extension ScrollPoster {{
    var benchmarkDisplayID: CGDirectDisplayID? {{ {display_expr} }}
    var benchmarkRunning: Bool {{ {running_expr} }}
    var benchmarkClockName: String {{ {name_expr} }}
    var benchmarkSupportsNormalization: Bool {{ {"true" if selectable else "false"} }}
    var benchmarkSupportsSimTrackpadCompanions: Bool {{ {"true" if has_companions else "false"} }}
    func measureBenchmarkSelection() {{ {selection_body} }}
    func invalidateBenchmarkFrameRate() -> Bool {{ {invalidate_body} }}
    func benchmarkStartKeeper() {{ {keeper_start} }}
    func benchmarkStopKeeper() {{ {keeper_stop} }}
    func benchmarkUpdateAndStart(event: CGEvent, duration: Double, y: Double, x: Double, speed: Double, targetPID: pid_t) {{
        {update_call}
    }}
    func benchmarkDrainOutputs() {{
        {drain_body}
    }}
    func benchmarkResetDiagnostics() {{ {reset_diag_body} }}
    func benchmarkDrops() -> UInt64 {{
        {drops_body}
    }}
    func benchmarkRunCoreMicrobench(iterations: Int) -> (sum: Double, normalized: Bool) {{
        {microbench_body}
    }}
    func benchmarkProbeStaleFrameIsolation(event: CGEvent, targetPID: pid_t) -> (leaked: Int, droppedByGen: UInt64) {{
        {isolation_body}
    }}
    func benchmarkProbePostQueueLatency(event: CGEvent, targetPID: pid_t, frames: Int) -> (delivered: Int, drops: UInt64) {{
        return (0, 0)
    }}
}}""",
    )
    return False, probe_dst


def check_disk_headroom(min_free_gb):
    if min_free_gb <= 0:
        return
    CACHE_ROOT.parent.mkdir(parents=True, exist_ok=True)
    free_gb = shutil.disk_usage(CACHE_ROOT.parent).free / (1024 ** 3)
    if free_gb < min_free_gb:
        raise ValueError(
            f"Insufficient free disk space ({free_gb:.1f} GiB free < {min_free_gb:.1f} GiB required). "
            f"Free space or pass --min-free-gb to override."
        )


_SDK_PATH_CACHE = None


def macos_sdk_path():
    global _SDK_PATH_CACHE
    if _SDK_PATH_CACHE is None:
        _SDK_PATH_CACHE = subprocess.check_output(["/usr/bin/xcrun", "--show-sdk-path"], text=True).strip()
    return _SDK_PATH_CACHE


def build(label, revision, directory, _user_packages, options, curves=False, allow_cache=True):
    is_worktree = not revision or revision == "WORKTREE"
    commit = (
        git("rev-parse", "HEAD").decode().strip() + " (worktree)"
        if is_worktree
        else git("rev-parse", "--verify", revision + "^{commit}").decode().strip()
    )

    mode_key = f"{'c' if curves else 'n'}-{'N' if options.command in ('normalization', 'starts') else 's'}-{'P' if getattr(options, 'targets', None) else '0'}"
    cache_dir = None
    if allow_cache and not is_worktree and not getattr(options, "no_cache", False):
        key = f"{commit[:12]}-{mode_key}-{probe_fingerprint()}"
        cache_dir = CACHE_ROOT / "bins" / key
        meta_path = cache_dir / "meta.json"
        if meta_path.is_file():
            meta = json.loads(meta_path.read_text())
            cached_bin = Path(meta["binary"])
            if cached_bin.is_file():
                print(f"Reusing cached {label} at {commit[:12]}", file=sys.stderr, flush=True)
                return {"label": label, "revision": commit, "binary": cached_bin, "directory": cache_dir}

    check_disk_headroom(getattr(options, "min_free_gb", 5.0))

    target_dir = cache_dir if cache_dir else directory
    if target_dir.exists():
        shutil.rmtree(target_dir)
    target_dir.mkdir(parents=True, exist_ok=True)
    binary = target_dir / "mos-scroll-probe"

    t0 = time.monotonic()
    with tempfile.TemporaryDirectory(prefix="mos-scroll-slice-") as build_tmp:
        build_root = Path(build_tmp)
        commit, slice_files = extract_slice_sources(build_root, revision)
        defaults = parse_scroll_defaults(revision)
        stubs_file = write_benchmark_stubs(build_root, defaults)
        native_hooks, probe_file = instrument_slice(
            build_root,
            curves,
            normalization=options.command in ("normalization", "starts"),
            pacing=bool(getattr(options, "targets", None)),
        )

        arch = platform.machine()
        defines = ["-DDEBUG", "-DMOS_SCROLL_BENCHMARK"] if native_hooks else ["-DDEBUG"]
        command = [
            "/usr/bin/nice", "-n", "10",
            "/usr/bin/xcrun", "swiftc",
            "-O", "-whole-module-optimization",
            "-suppress-warnings",
            "-swift-version", "5",
            "-target", f"{arch}-apple-macos13.0",
            "-sdk", macos_sdk_path(),
            *defines,
            "-framework", "Cocoa",
            "-framework", "CoreGraphics",
            "-framework", "CoreVideo",
            "-framework", "QuartzCore",
            "-o", str(binary),
            *map(str, slice_files),
            str(stubs_file),
            str(probe_file),
        ]
        log_path = options.out / f"build-{label.replace('/', '_')}.log"
        with log_path.open("w") as log:
            try:
                subprocess.run(command, cwd=build_root, stdout=log, stderr=subprocess.STDOUT, check=True)
            except subprocess.CalledProcessError:
                raise ValueError(f"swiftc slice build failed for {label} ({commit}). See {log_path}") from None

    elapsed = time.monotonic() - t0
    sections = subprocess.check_output(["/usr/bin/xcrun", "otool", "-l", str(binary)], text=True)
    if "__llvm_prf_cnts" in sections:
        raise ValueError(f"The benchmark executable contains profiling counters: {binary}")
    print(
        f"Built {label} at {commit[:12]} in {elapsed:.1f}s ({len(slice_files)} ScrollCore files, {'native' if native_hooks else 'legacy'} hooks)",
        file=sys.stderr,
        flush=True,
    )

    if cache_dir:
        (cache_dir / "meta.json").write_text(json.dumps({"revision": commit, "binary": str(binary)}))
    return {"label": label, "revision": commit, "binary": binary, "directory": target_dir}


def probe(build_info, *args, log_path, timeout=30, keep_awake=True):
    env = dict(
        os.environ,
        XCTestMosScrollBenchmark="1",
        LLVM_PROFILE_FILE=str(build_info["directory"] / "fixture-%p.profraw"),
    )
    prefix = ["/usr/bin/caffeinate", "-d"] if keep_awake else []
    command = [*prefix, str(build_info["binary"]), "--mos-scroll-benchmark", *map(str, args)]
    with log_path.open("a") as log:
        try:
            result = subprocess.run(
                command, cwd=build_info["directory"], env=env,
                stdout=subprocess.PIPE, stderr=log, text=True, timeout=timeout, check=True,
            )
            return json.loads(result.stdout)
        except (subprocess.SubprocessError, json.JSONDecodeError) as exc:
            raise ValueError(
                f"Probe failed ({build_info['label']}, {' '.join(map(str, args))}): {exc}. See {log_path}"
            ) from None


def collect_normalization(options, build_info, screen, log_path):
    pinned = None
    with (options.out / "trials.jsonl").open("w") as output:
        for index in range(options.rounds):
            print(f"Sampling normalization round {index + 1}/{options.rounds}", file=sys.stderr, flush=True)
            comparisons = ("auto", "matched") if index % 2 == 0 else ("matched", "auto")
            states = ("off", "on") if index % 2 == 0 else ("on", "off")
            for comparison in comparisons:
                for state in states:
                    flags = ["--pin-display", pinned] if comparison == "matched" else []
                    result = probe(build_info, "cpu", screen["id"], state, "--mos-scroll-clock", "cvdisplaylink",
                                   *flags, log_path=log_path)
                    if comparison == "auto" and state == "on":
                        actual = result.get("clockDisplay", {}).get("id")
                        if actual is None or (pinned is not None and actual != pinned):
                            raise ValueError("The selected normalization display changed during sampling")
                        pinned = actual
                    result.update(mode="normalization", comparison=comparison, round=index + 1,
                                  revision=build_info["revision"], requestedClock="cvdisplaylink")
                    output.write(json.dumps(result, ensure_ascii=False) + "\n")
                    output.flush()
    timings = {state: probe(build_info, "selection", screen["id"], state, "--mos-scroll-clock", "cvdisplaylink",
                            log_path=log_path) for state in ("off", "on")}
    (options.out / "selection.json").write_text(json.dumps(timings) + "\n")


def collect_gate_or_history(options, builds, log_path):
    available = probe(builds[-1], "displays", log_path=log_path)
    if options.display:
        screens = [s for s in available if options.display in (str(s["id"]), s["name"])]
    else:
        screens = sorted(available, key=lambda d: (-d["hz"], d["name"]))
    if not screens:
        raise ValueError("No matching display in the current macOS session")
    screen = screens[0]

    suites = []
    for variant in builds:
        print(f"Running 7-dimension suite for {variant['label']} ({variant['revision'][:12]})",
              file=sys.stderr, flush=True)
        suite = probe(variant, "suite", screen["id"], "off", "--mos-scroll-clock", "cvdisplaylink",
                      log_path=log_path, timeout=45)
        suite["variant"] = variant["label"]
        suite["revision"] = variant["revision"]
        suites.append(suite)

    cpu_runs = []
    for round_index in range(options.rounds):
        print(f"Sampling paired CPU round {round_index + 1}/{options.rounds}", file=sys.stderr, flush=True)
        order = builds if round_index % 2 == 0 else list(reversed(builds))
        shift = (round_index // 2) % len(order)
        ordered = order[shift:] + order[:shift]
        for variant in ordered:
            result = probe(variant, "cpu", screen["id"], "off", "--mos-scroll-clock", "cvdisplaylink",
                           log_path=log_path)
            result.update(variant=variant["label"], revision=variant["revision"],
                          round=round_index + 1, requestedClock="cvdisplaylink")
            cpu_runs.append(result)

    bundle = {
        "mode": options.command,
        "display": screen,
        "allDisplays": available,
        "dirtyFiles": dirty_mos_files(),
        "rounds": options.rounds,
        "variants": [{"label": b["label"], "revision": b["revision"]} for b in builds],
        "suites": suites,
        "cpuRuns": cpu_runs,
    }
    (options.out / "bundle.json").write_text(json.dumps(bundle, ensure_ascii=False) + "\n")


def collect_headless(options, builds, log_path):
    variants = []
    for variant in builds:
        print(f"Running headless CI probe for {variant['label']} ({variant['revision'][:12]})",
              file=sys.stderr, flush=True)
        res = probe(variant, "headless", "--mos-scroll-clock", "timer",
                    log_path=log_path, timeout=45, keep_awake=False)
        res["variant"] = variant["label"]
        res["revision"] = variant["revision"]
        variants.append(res)
    bundle = {
        "mode": "headless",
        "dirtyFiles": dirty_mos_files(),
        "variants": variants,
    }
    (options.out / "bundle.json").write_text(json.dumps(bundle, ensure_ascii=False) + "\n")


def collect(options, workspace):
    log_path = options.out / "probe.log"
    if options.command == "headless" or (options.command == "gate" and getattr(options, "headless", False)):
        revisions = [("baseline", options.baseline), ("candidate", options.revision or "WORKTREE")]
        builds = [build(label, rev, workspace / label, options.packages, options, curves=False)
                  for label, rev in revisions]
        collect_headless(options, builds, log_path)
        return
    if options.command == "gate":
        revisions = [("baseline", options.baseline), ("candidate", options.revision or "WORKTREE")]
        builds = [build(label, rev, workspace / label, options.packages, options, curves=False)
                  for label, rev in revisions]
        collect_gate_or_history(options, builds, log_path)
        return
    if options.command == "history":
        builds = []
        for rev in options.revisions:
            label = "worktree" if rev == "WORKTREE" else rev
            builds.append(build(label, rev, workspace / label.replace("/", "_"), options.packages, options, curves=False))
        collect_gate_or_history(options, builds, log_path)
        return

    if options.command == "cpu":
        revisions = [("legacy", options.baseline)]
        if options.control:
            revisions.append(("extracted", options.control))
        revisions.append(("candidate", options.revision))
    else:
        revisions = [("candidate", options.revision)]
    builds = [build(label, revision, workspace / label, options.packages, options,
                    options.command in ("curves", "starts"))
              for label, revision in revisions]
    capture(options, builds)


def capture(options, builds):
    log_path = options.out / "probe.log"
    available = probe(builds[-1], "displays", log_path=log_path)

    def matching(query):
        return [screen for screen in available if query in (str(screen["id"]), screen["name"])]

    screens = matching(options.display) if options.display else available
    if not screens:
        raise ValueError("No matching display in the current macOS session")
    if options.command == "normalization":
        collect_normalization(options, builds[0], screens[0], log_path)
        return
    if options.command == "starts":
        alternate = matching(options.alternate_display) if options.alternate_display else []
        if options.alternate_display and (len(alternate) != 1 or alternate[0] == screens[0]):
            raise ValueError("--alternate-display must identify another active display")
        flags = ["--alternate-display", alternate[0]["id"]] if alternate else []
        with (options.out / "trials.jsonl").open("w") as output:
            for index in range(options.rounds):
                print(f"Sampling first-frame round {index + 1}/{options.rounds}", file=sys.stderr, flush=True)
                for sample in probe(builds[0], "starts", screens[0]["id"], "on", "--mos-scroll-clock", "cvdisplaylink",
                                    *flags, log_path=log_path):
                    if alternate:
                        expected = alternate[0] if sample["phase"] == "cross" else screens[0]
                        if sample.get("clockDisplayID") != expected["id"]:
                            raise ValueError("The start probe did not bind to the intended screen")
                    sample.update(mode="starts", revision=builds[0]["revision"], round=index + 1,
                                  requestedClock="cvdisplaylink")
                    output.write(json.dumps(sample, ensure_ascii=False) + "\n")
                output.flush()
        return
    targets = getattr(options, "targets", None)
    if targets:
        if len(screens) != 1 or max(targets) > screens[0]["hz"] * 1.002:
            raise ValueError("Target experiments need one --display with a refresh rate at least as high as every target")

    with (options.out / "trials.jsonl").open("w") as output:
        for round_index in range(options.rounds):
            print(f"Sampling round {round_index + 1}/{options.rounds}", file=sys.stderr, flush=True)
            if options.command == "cpu":
                order = builds if round_index % 2 == 0 else list(reversed(builds))
                shift = (round_index // 2) % len(order)
                jobs = [(variant, screens[0], "cvdisplaylink", "off", None) for variant in order[shift:] + order[:shift]]
            elif targets:
                order = targets if round_index % 2 == 0 else reversed(targets)
                jobs = [(builds[0], screens[0], "cvdisplaylink", "on", target) for target in order]
            else:
                jobs = [(builds[0], screen, clock, normalized, None)
                        for screen, clock, normalized in product(screens, CLOCKS, ("off", "on"))]
                shift = (round_index * 5) % len(jobs)
                jobs = jobs[shift:] + jobs[:shift]
            for variant, screen, clock, normalized, target in jobs:
                flags = ["--test-target-hz", target] if target is not None else []
                result = probe(variant, options.command, screen["id"], normalized,
                               "--mos-scroll-clock", clock, *flags, log_path=log_path)
                if target is not None:
                    if result.get("targetHz") != target or result.get("clockDisplay") != screen:
                        raise ValueError("The requested pacing target or physical clock source was not selected")
                    result["requestedTarget"] = target
                result.update(variant=variant["label"], revision=variant["revision"], round=round_index + 1,
                              requestedClock=clock)
                output.write(json.dumps(result, ensure_ascii=False) + "\n")
                output.flush()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for name, default_rounds in (("cpu", 6), ("normalization", 6), ("curves", 3), ("starts", 6), ("gate", 4), ("history", 3), ("headless", 1)):
        command = commands.add_parser(name)
        command.add_argument("--out", required=True, type=lambda value: Path(value).resolve())
        command.add_argument("--rounds", type=int, default=default_rounds)
        command.add_argument("--packages", type=lambda value: Path(value).resolve(),
                             help="legacy no-op kept for CLI compatibility (swiftc slice needs no SPM)")
        command.add_argument("--display", help="display name or CGDisplay ID")
        command.add_argument("--no-cache", action="store_true", help="disable compiled baseline binary cache")
        command.add_argument("--min-free-gb", type=float, default=5.0,
                             help="minimum required free disk space in GiB before compiling (default: 5)")
        if name != "history":
            command.add_argument("--revision", help="candidate git ref (default: current source worktree)")
        if name == "cpu":
            command.add_argument("--baseline", required=True, help="git ref with the old sender")
            command.add_argument("--control", help="optional git ref with only the clock abstraction")
        if name in ("gate", "headless"):
            command.add_argument("--baseline", default="HEAD", help="git ref for baseline comparison (default: HEAD)")
        if name == "gate":
            command.add_argument("--headless", action="store_true",
                                 help="run display-free headless CI checks (-O microbench, 0-alloc, stale isolation, postQueue latency)")
        if name == "history":
            command.add_argument("--revisions", nargs="+", required=True,
                                 help="ordered list of git refs (use WORKTREE for current working tree)")
        if name == "curves":
            command.add_argument("--targets", type=int, nargs="+",
                                 help="simulate display layouts for selected normalization rates on the real --display clock")
        if name == "starts":
            command.add_argument("--alternate-display", help="also measure switching to this display and back")
    existing = commands.add_parser("report", help="regenerate the report from an existing trials.jsonl or bundle.json")
    existing.add_argument("trials", type=Path)
    options = parser.parse_args()

    sys.dont_write_bytecode = True
    sys.path.insert(0, str(SUPPORT))
    from report import make_report, make_bundle_report, make_headless_report

    if options.command == "report":
        if options.trials.name.endswith(".json"):
            payload = json.loads(options.trials.read_text())
            verdict = make_headless_report(options.trials) if payload.get("mode") == "headless" else make_bundle_report(options.trials)
            if verdict == "FAIL":
                sys.exit(2)
        else:
            make_report(options.trials)
        return

    is_headless_run = options.command == "headless" or (options.command == "gate" and getattr(options, "headless", False))
    if options.rounds < 1:
        parser.error("--rounds must be positive")
    if options.command == "gate" and not is_headless_run and options.rounds < 3:
        parser.error("--rounds must be at least 3 in gate mode to prevent noisy false passes")
    targets = getattr(options, "targets", None)
    if targets and (not options.display or len(set(targets)) != len(targets)
                    or any(rate < 60 or rate % 30 for rate in targets)):
        parser.error("--targets requires --display and distinct multiples of 30 Hz at least 60 Hz")
    if platform.system() != "Darwin":
        parser.error("Capturing the real frame clocks requires macOS")

    options.out.mkdir(parents=True, exist_ok=False)
    LOCK_PATH.parent.mkdir(parents=True, exist_ok=True)
    awake = None if is_headless_run else subprocess.Popen(["/usr/bin/caffeinate", "-di", "-w", str(os.getpid())])
    try:
        with LOCK_PATH.open("w") as lock_file:
            print(f"Acquiring benchmark lock {LOCK_PATH}...", file=sys.stderr, flush=True)
            fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
            try:
                with tempfile.TemporaryDirectory(prefix="mos-scroll-pipeline-") as scratch:
                    collect(options, Path(scratch))
            finally:
                fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)
    finally:
        if awake is not None:
            awake.terminate()

    if is_headless_run:
        verdict = make_headless_report(options.out / "bundle.json")
        if verdict == "FAIL":
            sys.exit(2)
        if verdict == "INCONCLUSIVE":
            sys.exit(3)
    elif options.command in ("gate", "history"):
        verdict = make_bundle_report(options.out / "bundle.json")
        if options.command == "gate":
            if verdict == "FAIL":
                sys.exit(2)
            if verdict == "INCONCLUSIVE":
                sys.exit(3)
    else:
        make_report(options.out / "trials.jsonl")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as failure:
        sys.exit(str(failure))
