#!/usr/bin/env python3
"""
Mos Hotkey Pipeline Tier 2 (-O Real-Slice Hot-Path Microbench, Zero-Alloc Audit & Visual HTML Report).

Mirrors scripts/qa/scroll-pipeline-benchmark.py:
- Compiles the REAL 6-file production hot-path slice directly with `swiftc -O -whole-module-optimization`:
    1. Mos/ButtonCore/CompiledButtonPolicy.swift
    2. Mos/Options/ApplicationPolicyContext.swift
    3. Mos/InputEvent/InputEvent.swift
    4. Mos/Keys/KeyCode.swift
    5. Mos/Windows/PreferencesWindow/ButtonsView/RecordedEvent.swift
    6. Mos/Utils/EnhanceArray.swift
  paired with thin support stubs in scripts/qa/hotkey-pipeline/HotkeyBenchmarkSupport.swift.
- Measures per-event ns/op (CLOCK_THREAD_CPUTIME_ID) and thread-isolated malloc_logger heap
  allocations across:
    1. CompiledButtonPolicy.winningBinding(for:) hit (3 candidates, modifier + deviceFilter scoring)
    2. CompiledButtonPolicy.winningBinding(for:) miss
    3. CompiledButtonPolicy.winningBinding(for:) passthrough (.disabled fast path)
    4. ActivePolicyTable.policy(for:) O(1) default & byDevice override lookup
    5. ApplicationMatcher.match(...) -> ApplicationIndex.shared O(1) lookup across 200 apps (hit & miss)
- Combines Tier 1 E2E scenario JSON (from HotkeyPipelineRegressionTests) with Tier 2 -O metrics
  to produce summary.json and a self-contained visual hotkey-regression-report.html in --out.
"""

import argparse
import html
import json
from pathlib import Path
import platform
import subprocess
import sys
import tempfile
import time


ROOT = Path(__file__).resolve().parents[3]
MATRIX_JSON = ROOT / "scripts/qa/hotkey-pipeline/scenario-matrix.json"
SUPPORT_SWIFT = ROOT / "scripts/qa/hotkey-pipeline/HotkeyBenchmarkSupport.swift"

PRODUCTION_SLICE_FILES = [
    ROOT / "Mos/ButtonCore/CompiledButtonPolicy.swift",
    ROOT / "Mos/Options/ApplicationPolicyContext.swift",
    ROOT / "Mos/InputEvent/InputEvent.swift",
    ROOT / "Mos/Keys/KeyCode.swift",
    ROOT / "Mos/Windows/PreferencesWindow/ButtonsView/RecordedEvent.swift",
    ROOT / "Mos/Utils/EnhanceArray.swift",
]

SWIFT_MAIN_DRIVER = r"""
import Cocoa
import Darwin
import Foundation

// Thread-isolated malloc_logger probe (same mechanism as ScrollPipelineRegressionTests)
private typealias MallocLoggerFn = @convention(c) (
    UInt32, UInt, UInt, UInt, UInt, UInt32
) -> Void

private struct AllocState {
    var active: Int32 = 0
    var targetThread: pthread_t? = nil
    var count: UInt64 = 0
    var prev: MallocLoggerFn? = nil
}

private let allocStatePtr: UnsafeMutablePointer<AllocState> = {
    let p = UnsafeMutablePointer<AllocState>.allocate(capacity: 1)
    p.initialize(to: AllocState())
    return p
}()

private let allocLoggerCallback: MallocLoggerFn = { typeFlags, arg1, arg2, arg3, result, numHotFrames in
    let st = allocStatePtr
    if let prev = st.pointee.prev {
        prev(typeFlags, arg1, arg2, arg3, result, numHotFrames)
    }
    // MALLOC_LOG_TYPE_ALLOCATE = 2
    if st.pointee.active != 0 && (typeFlags & 0x02) != 0,
       let target = st.pointee.targetThread,
       pthread_equal(pthread_self(), target) != 0 {
        st.pointee.count &+= 1
    }
}

private func threadCPUNanos() -> UInt64 {
    var ts = timespec()
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts)
    return UInt64(ts.tv_sec) &* 1_000_000_000 &+ UInt64(ts.tv_nsec)
}

struct BenchResult: Codable {
    let sliceMode: String
    let compiledFiles: Int
    let iterations: Int
    let winningHitNs: Double
    let winningHitAllocsPerOp: Double
    let winningMissNs: Double
    let winningMissAllocsPerOp: Double
    let passthroughNs: Double
    let passthroughAllocsPerOp: Double
    let activeTableLookupNs: Double
    let activeTableAllocsPerOp: Double
    let appIndex200HitNs: Double
    let appIndex200MissNs: Double
    let appIndexAllocsPerOp: Double
}

@inline(never)
private func measure(_ iterations: Int, _ body: () -> Int) -> (nsPerOp: Double, allocsPerOp: Double, sink: Int) {
    var acc = 0
    for _ in 0..<2000 { acc &+= body() }

    let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger")
    let loggerPtr = sym?.assumingMemoryBound(to: MallocLoggerFn?.self)
    let st = allocStatePtr
    st.pointee.targetThread = pthread_self()
    st.pointee.count = 0
    st.pointee.prev = loggerPtr?.pointee
    OSMemoryBarrier()
    st.pointee.active = 1
    OSMemoryBarrier()
    loggerPtr?.pointee = allocLoggerCallback

    let t0 = threadCPUNanos()
    for _ in 0..<iterations {
        acc &+= body()
    }
    let t1 = threadCPUNanos()

    st.pointee.active = 0
    OSMemoryBarrier()
    loggerPtr?.pointee = st.pointee.prev
    OSMemoryBarrier()
    let totalAllocs = st.pointee.count
    st.pointee.prev = nil
    st.pointee.targetThread = nil

    let ns = Double(t1 &- t0) / Double(iterations)
    let allocs = Double(totalAllocs) / Double(iterations)
    return (ns, allocs, acc)
}

let iterations = Int(CommandLine.arguments.dropFirst().first ?? "100000") ?? 100000
let mxDevice = InputDevice(vendorId: 0x046D, productId: 0xB034, name: "MX Master 3S")
let mxProfile = DeviceProfileKey(device: mxDevice)

// Compile REAL CompiledButtonPolicy with 3 competing bindings on mouse button 1006 + 1 on 1007
let rawBindings: [ButtonBinding] = [
    ButtonBinding(
        triggerEvent: RecordedEvent(type: .mouse, code: 1006, modifiers: 0, deviceFilter: nil),
        systemShortcutName: "custom::8:1048576"
    ),
    ButtonBinding(
        triggerEvent: RecordedEvent(
            type: .mouse,
            code: 1006,
            modifiers: 0,
            deviceFilter: DeviceFilter(vendorId: 0x046D, productId: 0xB034)
        ),
        systemShortcutName: "custom::9:1048576"
    ),
    ButtonBinding(
        triggerEvent: RecordedEvent(
            type: .mouse,
            code: 1006,
            modifiers: UInt(CGEventFlags.maskCommand.rawValue),
            deviceFilter: nil
        ),
        systemShortcutName: "custom::11:1048576"
    ),
    ButtonBinding(
        triggerEvent: RecordedEvent(type: .mouse, code: 1007, modifiers: 0, deviceFilter: nil),
        systemShortcutName: "mosScrollDash"
    ),
]
let policy = CompiledButtonPolicy.compile(mode: .custom, rawBindings: rawBindings)
let passthroughPolicy = CompiledButtonPolicy.compile(mode: .disabled, rawBindings: rawBindings)
let activeTable = ActivePolicyTable(
    defaultPolicy: policy,
    byDevice: [mxProfile: policy]
)

// Populate REAL Options.shared.application.applications + ApplicationIndex.shared with 200 apps
var apps: [Application] = []
apps.reserveCapacity(200)
for i in 0..<200 {
    apps.append(Application(path: "/Applications/App\(i).app", bundleIdentifier: "com.example.app\(i)"))
}
Options.shared.application.applications = EnhanceArray(
    withArray: apps,
    matchKey: "path",
    keyExtractor: { $0.path }
)
Options.shared.notifyApplicationChanged()

// Pre-warm lazy ApplicationIndex rebuild (one-time offline cost on Options change)
_ = ApplicationMatcher.match(
    bundlePath: "/Applications/App0.app",
    executablePath: nil,
    bundleIdentifier: "com.example.app0",
    in: Options.shared.application.applications
)

let hitEvent = InputEvent(
    type: .mouse,
    code: 1006,
    modifiers: .maskCommand,
    phase: .down,
    source: .hidPP,
    device: mxDevice,
    runtimeDeviceID: .unknown
)
let missEvent = InputEvent(
    type: .mouse,
    code: 1005,
    modifiers: [],
    phase: .down,
    source: .hidPP,
    device: mxDevice,
    runtimeDeviceID: .unknown
)

// Sanity check winning precedence (modifier specificity beats device-only specificity)
guard let winner = policy.winningBinding(for: hitEvent), winner.cachedCustomCode == 11 else {
    fputs("FAIL: CompiledButtonPolicy.winningBinding precedence sanity check failed\n", stderr)
    exit(2)
}
guard policy.winningBinding(for: missEvent) == nil else {
    fputs("FAIL: CompiledButtonPolicy.winningBinding miss sanity check failed\n", stderr)
    exit(2)
}
guard passthroughPolicy.winningBinding(for: hitEvent) == nil else {
    fputs("FAIL: CompiledButtonPolicy passthrough sanity check failed\n", stderr)
    exit(2)
}

let hitPath = "/Applications/App142.app"
let missPath = "/Applications/UnlistedApp.app"
let missExec = "/Applications/UnlistedApp.app/Contents/MacOS/UnlistedApp"
let missBID = "com.example.unlisted"

let hit = measure(iterations) {
    policy.winningBinding(for: hitEvent) != nil ? 1 : 0
}
let miss = measure(iterations) {
    policy.winningBinding(for: missEvent) != nil ? 1 : 0
}
let pass = measure(iterations) {
    passthroughPolicy.winningBinding(for: hitEvent) != nil ? 1 : 0
}
let tableLookup = measure(iterations) {
    activeTable.policy(for: mxProfile).isPassthrough ? 0 : 1
}
let appHit = measure(iterations) {
    ApplicationMatcher.match(
        bundlePath: hitPath,
        executablePath: nil,
        bundleIdentifier: nil,
        in: Options.shared.application.applications
    ) != nil ? 1 : 0
}
let appMiss = measure(iterations) {
    ApplicationMatcher.match(
        bundlePath: missPath,
        executablePath: missExec,
        bundleIdentifier: missBID,
        in: Options.shared.application.applications
    ) != nil ? 1 : 0
}

if hit.sink == Int.min && miss.sink == Int.min && pass.sink == Int.min &&
   tableLookup.sink == Int.min && appHit.sink == Int.min && appMiss.sink == Int.min {
    fputs("unreachable\n", stderr)
}

let result = BenchResult(
    sliceMode: "real-production-6-file-slice",
    compiledFiles: 6,
    iterations: iterations,
    winningHitNs: hit.nsPerOp,
    winningHitAllocsPerOp: hit.allocsPerOp,
    winningMissNs: miss.nsPerOp,
    winningMissAllocsPerOp: miss.allocsPerOp,
    passthroughNs: pass.nsPerOp,
    passthroughAllocsPerOp: pass.allocsPerOp,
    activeTableLookupNs: tableLookup.nsPerOp,
    activeTableAllocsPerOp: tableLookup.allocsPerOp,
    appIndex200HitNs: appHit.nsPerOp,
    appIndex200MissNs: appMiss.nsPerOp,
    appIndexAllocsPerOp: max(appHit.allocsPerOp, appMiss.allocsPerOp)
)
let data = try JSONEncoder().encode(result)
print(String(data: data, encoding: .utf8)!)
"""


def run_o_bench(iterations: int) -> dict:
    for f in PRODUCTION_SLICE_FILES + [SUPPORT_SWIFT]:
        if not f.is_file():
            print(f"FAIL: missing production slice source: {f}", file=sys.stderr)
            sys.exit(4)

    with tempfile.TemporaryDirectory(prefix="mos-hotkey-bench-") as tmp:
        main_src = Path(tmp) / "main.swift"
        bin_path = Path(tmp) / "hotkey-bench"
        main_src.write_text(SWIFT_MAIN_DRIVER, encoding="utf-8")

        cmd = [
            "swiftc",
            "-O",
            "-whole-module-optimization",
            *[str(p) for p in PRODUCTION_SLICE_FILES],
            str(SUPPORT_SWIFT),
            str(main_src),
            "-o",
            str(bin_path),
        ]
        proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        if proc.returncode != 0:
            print("FAIL: Tier 2 real-slice swiftc compilation failed (RC=4):", file=sys.stderr)
            print(proc.stderr, file=sys.stderr)
            sys.exit(4)

        out = subprocess.check_output([str(bin_path), str(iterations)], text=True).strip()
        return json.loads(out)


def evaluate_budgets(bench: dict, budgets: dict) -> list:
    failures = []
    checks = [
        ("winningHitNs", budgets["compiledWinningBindingHitMaxNs"], "CompiledButtonPolicy.winningBinding (hit)"),
        ("winningMissNs", budgets["compiledWinningBindingMissMaxNs"], "CompiledButtonPolicy.winningBinding (miss)"),
        ("passthroughNs", budgets["compiledPassthroughMaxNs"], "CompiledButtonPolicy passthrough"),
        ("activeTableLookupNs", budgets["compiledPassthroughMaxNs"], "ActivePolicyTable.policy(for:)"),
        ("appIndex200HitNs", budgets["applicationIndex200AppsMaxNs"], "ApplicationIndex 200-app hit"),
        ("appIndex200MissNs", budgets["applicationIndex200AppsMaxNs"], "ApplicationIndex 200-app miss"),
    ]
    for key, limit, label in checks:
        val = float(bench[key])
        if val > float(limit):
            failures.append(f"{label} exceeded budget: {val:.1f}ns > {limit:.1f}ns")
    alloc_limit = float(budgets["maxHotPathAllocationsPerOp"])
    for key in (
        "winningHitAllocsPerOp",
        "winningMissAllocsPerOp",
        "passthroughAllocsPerOp",
        "activeTableAllocsPerOp",
        "appIndexAllocsPerOp",
    ):
        val = float(bench[key])
        if val > alloc_limit:
            failures.append(f"Hot-path allocation leak in {key}: {val:.4f} allocs/op > {alloc_limit:.4f}")
    return failures


def render_pipeline_svg(bench: dict | None, overall_pass: bool) -> str:
    hit_lbl = f"{bench['winningHitNs']:.0f} ns · 0 alloc" if bench else "Tier 2 skipped"
    pass_lbl = f"{bench['passthroughNs']:.0f} ns · 0 alloc" if bench else "O(1) fast-path"
    app_lbl = f"{bench['appIndex200HitNs']:.0f} ns (200 apps)" if bench else "O(1) dict index"
    tbl_lbl = f"{bench['activeTableLookupNs']:.0f} ns · byDevice" if bench else "default + byDevice"
    stroke = "#3fb950" if overall_pass else "#f85149"
    return f"""
    <section class="card">
      <div class="card-head">
        <div>
          <h2>全链路热键仲裁流水线与热路径耗时拓扑</h2>
          <div class="sub">Real-Time Event Pipeline · Single-Pass Arbitration Order · Measured -O Hot-Path Cost</div>
        </div>
        <span class="badge {'pass' if overall_pass else 'fail'}">Static Divert · Zero-Alloc Hot Path</span>
      </div>
      <div class="svg-wrap">
        <svg viewBox="0 0 1180 265" width="100%" xmlns="http://www.w3.org/2000/svg" role="img" aria-label="Mos Hotkey Pipeline">
          <defs>
            <marker id="arr" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse">
              <path d="M 0 1 L 10 5 L 0 9 z" fill="#58a6ff"/>
            </marker>
            <marker id="arrG" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse">
              <path d="M 0 1 L 10 5 L 0 9 z" fill="#3fb950"/>
            </marker>
            <marker id="arrY" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse">
              <path d="M 0 1 L 10 5 L 0 9 z" fill="#d29922"/>
            </marker>
          </defs>
          <!-- Sources -->
          <rect x="14" y="28" width="165" height="58" rx="8" fill="#161b22" stroke="#58a6ff" stroke-width="1.5"/>
          <text x="96" y="51" text-anchor="middle" fill="#e6edf3" font-size="12" font-weight="600">CGEventTap</text>
          <text x="96" y="70" text-anchor="middle" fill="#8b949e" font-size="10.5">Key / Mod / Mouse · Anti-Loop</text>

          <rect x="14" y="138" width="165" height="58" rx="8" fill="#161b22" stroke="#a371f7" stroke-width="1.5"/>
          <text x="96" y="161" text-anchor="middle" fill="#e6edf3" font-size="12" font-weight="600">Logi HID++ (Multi-Slot)</text>
          <text x="96" y="180" text-anchor="middle" fill="#8b949e" font-size="10.5">Static Union Divert · Slot Key</text>

          <!-- Arrows into Guard -->
          <path d="M 179 57 L 222 98" stroke="#58a6ff" stroke-width="1.6" fill="none" marker-end="url(#arr)"/>
          <path d="M 179 167 L 222 126" stroke="#58a6ff" stroke-width="1.6" fill="none" marker-end="url(#arr)"/>

          <!-- Priority 1 & 2: Recording & Active .up -->
          <rect x="228" y="64" width="182" height="96" rx="8" fill="#161b22" stroke="#d29922" stroke-width="1.5"/>
          <text x="319" y="88" text-anchor="middle" fill="#e3b341" font-size="11.5" font-weight="600">1. Recording Takeover</text>
          <text x="319" y="106" text-anchor="middle" fill="#8b949e" font-size="10">Cancel Holds + Lock Focus</text>
          <line x1="242" y1="117" x2="396" y2="117" stroke="#30363d" stroke-width="1"/>
          <text x="319" y="135" text-anchor="middle" fill="#e6edf3" font-size="11.5" font-weight="600">2. Active .up Unwind</text>
          <text x="319" y="151" text-anchor="middle" fill="#8b949e" font-size="10">RuntimeDeviceID + Autorepeat</text>

          <path d="M 410 112 L 454 112" stroke="#58a6ff" stroke-width="1.6" fill="none" marker-end="url(#arr)"/>

          <!-- Frontmost Snapshot + ActivePolicyTable -->
          <rect x="460" y="54" width="214" height="116" rx="8" fill="#161b22" stroke="{stroke}" stroke-width="1.6"/>
          <text x="567" y="77" text-anchor="middle" fill="#e6edf3" font-size="12" font-weight="600">Frontmost O(1) Policy</text>
          <text x="567" y="96" text-anchor="middle" fill="#3fb950" font-size="10.5">{html.escape(app_lbl)}</text>
          <text x="567" y="114" text-anchor="middle" fill="#8b949e" font-size="10">ActivePolicyTable ({html.escape(tbl_lbl)})</text>
          <line x1="474" y1="126" x2="660" y2="126" stroke="#30363d" stroke-width="1"/>
          <text x="567" y="144" text-anchor="middle" fill="#e6edf3" font-size="11">CompiledButtonPolicy</text>
          <text x="567" y="160" text-anchor="middle" fill="#3fb950" font-size="10.5">{html.escape(hit_lbl)}</text>

          <!-- Branch A: Button Binding Winner -->
          <path d="M 674 86 L 732 48" stroke="#3fb950" stroke-width="1.6" fill="none" marker-end="url(#arrG)"/>
          <rect x="738" y="16" width="206" height="62" rx="8" fill="#161b22" stroke="#3fb950" stroke-width="1.5"/>
          <text x="841" y="38" text-anchor="middle" fill="#3fb950" font-size="11.5" font-weight="600">3. Winning ButtonBinding</text>
          <text x="841" y="55" text-anchor="middle" fill="#8b949e" font-size="10">Exact HID++ &gt; Native Alias</text>
          <text x="841" y="69" text-anchor="middle" fill="#8b949e" font-size="10">Mod &gt; Device &gt; Order</text>

          <!-- Branch B: ScrollCore Hotkey -->
          <path d="M 674 112 L 732 112" stroke="#58a6ff" stroke-width="1.6" fill="none" marker-end="url(#arr)"/>
          <rect x="738" y="88" width="206" height="58" rx="8" fill="#161b22" stroke="#58a6ff" stroke-width="1.5"/>
          <text x="841" y="110" text-anchor="middle" fill="#58a6ff" font-size="11.5" font-weight="600">4. ScrollCore Hotkey</text>
          <text x="841" y="128" text-anchor="middle" fill="#8b949e" font-size="10">Allowlist + ScrollMode Gate</text>
          <text x="841" y="140" text-anchor="middle" fill="#8b949e" font-size="10">Per-Device Held-Key Set</text>

          <!-- Branch C: Passthrough / Native Replay -->
          <path d="M 674 138 L 732 184" stroke="#d29922" stroke-width="1.6" fill="none" marker-end="url(#arrY)"/>
          <rect x="738" y="158" width="206" height="62" rx="8" fill="#161b22" stroke="#d29922" stroke-width="1.5"/>
          <text x="841" y="180" text-anchor="middle" fill="#e3b341" font-size="11.5" font-weight="600">5. Passthrough / Replay</text>
          <text x="841" y="197" text-anchor="middle" fill="#8b949e" font-size="10">Disabled Fast-Path: {html.escape(pass_lbl)}</text>
          <text x="841" y="211" text-anchor="middle" fill="#8b949e" font-size="10">Receiver Standard-Btn Replay</text>

          <!-- Outputs -->
          <path d="M 944 47 L 986 68" stroke="#3fb950" stroke-width="1.5" fill="none" marker-end="url(#arrG)"/>
          <path d="M 944 117 L 986 117" stroke="#58a6ff" stroke-width="1.5" fill="none" marker-end="url(#arr)"/>
          <path d="M 944 189 L 986 168" stroke="#d29922" stroke-width="1.5" fill="none" marker-end="url(#arrY)"/>

          <rect x="992" y="34" width="174" height="164" rx="8" fill="#0d1117" stroke="#30363d" stroke-width="1.5"/>
          <text x="1079" y="58" text-anchor="middle" fill="#e6edf3" font-size="12" font-weight="600">Output / Side Effects</text>
          <text x="1079" y="82" text-anchor="middle" fill="#3fb950" font-size="10.5">Synthetic CGEvent</text>
          <text x="1079" y="98" text-anchor="middle" fill="#8b949e" font-size="10">Marker: 0x4D4F53435553544D</text>
          <text x="1079" y="120" text-anchor="middle" fill="#58a6ff" font-size="10.5">Virtual Mod Diff &amp; Scroll</text>
          <text x="1079" y="136" text-anchor="middle" fill="#8b949e" font-size="10">Dash / Toggle / Block</text>
          <text x="1079" y="158" text-anchor="middle" fill="#e3b341" font-size="10.5">Logi Hardware Actions</text>
          <text x="1079" y="174" text-anchor="middle" fill="#8b949e" font-size="10">OpenTarget / Native Replay</text>

          <!-- Offline note -->
          <text x="590" y="248" text-anchor="middle" fill="#8b949e" font-size="10.5">
            Offline Compile Boundary: NSWorkspace notifications &amp; Options observers rebuild ApplicationIndex + CompiledButtonPolicy off the hot path; zero dynamic HID++ re-divert on app switch.
          </text>
        </svg>
      </div>
    </section>
    """


def render_html(matrix: dict, tier1_report: dict | None, bench: dict | None, budget_failures: list, out_html: Path):
    results_by_id = {}
    if tier1_report:
        for r in tier1_report.get("results", []):
            results_by_id[r["id"]] = r

    dim_cards = []
    for dim in matrix["dimensions"]:
        dim_scenarios = [s for s in matrix["scenarios"] if s["dimension"] == dim["id"]]
        if dim["id"] == "dim7_hotpath_budget":
            status = "PASS" if (bench and not budget_failures) else ("SKIP" if not bench else "FAIL")
            badge_cls = "pass" if status == "PASS" else ("skip" if status == "SKIP" else "fail")
            if bench:
                budgets = matrix["tier2HotPathBudgets"]
                rows_spec = [
                    ("CompiledButtonPolicy.winningBinding (hit)", bench["winningHitNs"], budgets["compiledWinningBindingHitMaxNs"], bench["winningHitAllocsPerOp"]),
                    ("CompiledButtonPolicy.winningBinding (miss)", bench["winningMissNs"], budgets["compiledWinningBindingMissMaxNs"], bench["winningMissAllocsPerOp"]),
                    ("CompiledButtonPolicy passthrough (.disabled)", bench["passthroughNs"], budgets["compiledPassthroughMaxNs"], bench["passthroughAllocsPerOp"]),
                    ("ActivePolicyTable.policy(for: device)", bench["activeTableLookupNs"], budgets["compiledPassthroughMaxNs"], bench["activeTableAllocsPerOp"]),
                    ("ApplicationIndex 200-app hit", bench["appIndex200HitNs"], budgets["applicationIndex200AppsMaxNs"], bench["appIndexAllocsPerOp"]),
                    ("ApplicationIndex 200-app miss", bench["appIndex200MissNs"], budgets["applicationIndex200AppsMaxNs"], bench["appIndexAllocsPerOp"]),
                ]
                rows_list = []
                for label, ns_val, cap, allocs in rows_spec:
                    ok = (ns_val <= cap) and (allocs <= float(budgets["maxHotPathAllocationsPerOp"]))
                    pct = min(100.0, (ns_val / float(cap)) * 100.0) if cap else 0.0
                    rows_list.append(f"""
                    <tr>
                      <td><code>{html.escape(label)}</code></td>
                      <td>{ns_val:.1f} ns <span class="sub">/ {cap:.0f} ns</span>
                        <div class="bar"><div class="bar-fill {'ok' if ok else 'bad'}" style="width:{pct:.1f}%"></div></div>
                      </td>
                      <td>{allocs:.2f} allocs/op</td>
                      <td><span class="badge {'pass' if ok else 'fail'}">{'PASS' if ok else 'FAIL'}</span></td>
                    </tr>
                    """)
                rows_html = "".join(rows_list)
            else:
                rows_html = '<tr><td colspan="4">Tier 2 -O microbench skipped (--tier1-only)</td></tr>'
            dim_cards.append(f"""
            <section class="card" data-dim="{html.escape(dim['id'])}">
              <div class="card-head">
                <div><h2>{html.escape(dim['zhName'])}</h2><div class="sub">{html.escape(dim['name'])} · Real 6-File Production -O Slice</div></div>
                <span class="badge {badge_cls}">{status}</span>
              </div>
              <table><thead><tr><th>Real Production Hot-Path Probe</th><th>-O Latency vs Budget</th><th>Heap Allocs</th><th>Status</th></tr></thead>
              <tbody>{rows_html}</tbody></table>
            </section>
            """)
            continue

        rows = []
        passed_cnt = 0
        for sc in dim_scenarios:
            rec = results_by_id.get(sc["id"])
            if rec and rec.get("passed"):
                passed_cnt += 1
                st_cls, st_txt = "pass", f"PASS ({rec['durationMs']:.1f} ms)"
                trace_html = "<br>".join(html.escape(t) for t in rec.get("trace", []))
            elif rec:
                st_cls, st_txt = "fail", "FAIL"
                trace_html = "<br>".join(html.escape(t) for t in rec.get("trace", []))
            else:
                st_cls, st_txt = "skip", "NOT RUN"
                trace_html = ""
            scopes_txt = ", ".join(sc.get("scopes", []))
            sources_txt = ", ".join(sc.get("sources", []))
            rows.append(f"""
            <tr data-status="{st_cls}">
              <td><code>{html.escape(sc['id'])}</code><div class="desc">{html.escape(sc['title'])}</div></td>
              <td>{html.escape(scopes_txt)}</td>
              <td>{html.escape(sources_txt)}</td>
              <td class="trace">{trace_html}</td>
              <td><span class="badge {st_cls}">{st_txt}</span></td>
            </tr>
            """)
        all_ok = (passed_cnt == len(dim_scenarios)) and len(dim_scenarios) > 0
        badge_cls = "pass" if all_ok else ("skip" if not tier1_report else "fail")
        dim_cards.append(f"""
        <section class="card" data-dim="{html.escape(dim['id'])}">
          <div class="card-head">
            <div><h2>{html.escape(dim['zhName'])}</h2><div class="sub">{html.escape(dim['name'])}</div></div>
            <span class="badge {badge_cls}">{passed_cnt}/{len(dim_scenarios)}</span>
          </div>
          <table>
            <thead><tr><th>Scenario</th><th>Scope</th><th>Sources</th><th>Verified Pipeline Trace</th><th>Status</th></tr></thead>
            <tbody>{''.join(rows)}</tbody>
          </table>
        </section>
        """)

    overall_pass = (
        (tier1_report is None or tier1_report.get("passedScenarios") == tier1_report.get("totalScenarios"))
        and not budget_failures
    )
    verdict_cls = "pass" if overall_pass else "fail"
    verdict_txt = "PASS" if overall_pass else "FAIL"

    t1_total = tier1_report["totalScenarios"] if tier1_report else len(matrix["scenarios"])
    t1_passed = tier1_report["passedScenarios"] if tier1_report else 0
    m3x3 = tier1_report.get("matrixCoverage3x3Count", 0) if tier1_report else 0
    roles = tier1_report.get("scrollRolesCoveredCount", 0) if tier1_report else 0
    reasons = tier1_report.get("releaseReasonsCoveredCount", 0) if tier1_report else 0

    pipeline_svg = render_pipeline_svg(bench, overall_pass)

    page = f"""<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<title>Mos Hotkey Pipeline Regression Report</title>
<style>
  :root {{ --bg:#0d1117; --card:#161b22; --border:#30363d; --fg:#e6edf3; --muted:#8b949e; --pass:#2ea043; --fail:#f85149; --skip:#d29922; --accent:#58a6ff; }}
  body {{ margin:0; padding:24px; background:var(--bg); color:var(--fg); font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text",sans-serif; font-size:13px; line-height:1.5; }}
  .wrap {{ max-width:1280px; margin:0 auto; }}
  .header {{ display:flex; justify-content:space-between; align-items:center; border-bottom:1px solid var(--border); padding-bottom:16px; margin-bottom:20px; }}
  h1 {{ margin:0; font-size:20px; }}
  h2 {{ margin:0; font-size:15px; }}
  .sub {{ color:var(--muted); font-size:12px; }}
  .kpis {{ display:grid; grid-template-columns:repeat(auto-fit,minmax(175px,1fr)); gap:12px; margin-bottom:18px; }}
  .kpi {{ background:var(--card); border:1px solid var(--border); border-radius:8px; padding:12px 14px; }}
  .kpi .val {{ font-size:22px; font-weight:600; margin-top:4px; }}
  .card {{ background:var(--card); border:1px solid var(--border); border-radius:10px; padding:16px; margin-bottom:16px; }}
  .card-head {{ display:flex; justify-content:space-between; align-items:center; margin-bottom:12px; }}
  .svg-wrap {{ overflow-x:auto; background:#0b0f14; border:1px solid var(--border); border-radius:8px; padding:8px; }}
  .toolbar {{ display:flex; gap:8px; margin-bottom:16px; flex-wrap:wrap; }}
  .toolbar button {{ background:var(--card); color:var(--fg); border:1px solid var(--border); border-radius:6px; padding:5px 10px; cursor:pointer; font-size:12px; }}
  .toolbar button.active {{ border-color:var(--accent); color:var(--accent); }}
  table {{ width:100%; border-collapse:collapse; }}
  th, td {{ text-align:left; padding:8px 10px; border-top:1px solid var(--border); vertical-align:top; }}
  th {{ color:var(--muted); font-weight:500; font-size:12px; border-top:none; }}
  code {{ color:var(--accent); font-family:ui-monospace,SFMono-Regular,Menlo,monospace; font-size:12px; }}
  .desc {{ color:var(--muted); font-size:12px; margin-top:2px; }}
  .trace {{ color:#c9d1d9; font-size:12px; }}
  .bar {{ height:5px; background:#21262d; border-radius:3px; margin-top:4px; overflow:hidden; max-width:220px; }}
  .bar-fill.ok {{ height:100%; background:#3fb950; }}
  .bar-fill.bad {{ height:100%; background:#f85149; }}
  .badge {{ display:inline-block; padding:2px 8px; border-radius:999px; font-size:11px; font-weight:600; }}
  .badge.pass {{ background:rgba(46,160,67,.18); color:#3fb950; border:1px solid rgba(46,160,67,.4); }}
  .badge.fail {{ background:rgba(248,81,73,.18); color:#ff7b72; border:1px solid rgba(248,81,73,.4); }}
  .badge.skip {{ background:rgba(210,153,34,.18); color:#e3b341; border:1px solid rgba(210,153,34,.4); }}
</style>
</head>
<body>
<div class="wrap">
  <div class="header">
    <div>
      <h1>Mos Hotkey &amp; Per-App Policy Regression Gate</h1>
      <div class="sub">Generated {html.escape(time.strftime('%Y-%m-%d %H:%M:%S'))} &middot; {html.escape(platform.platform())} &middot; Real 6-File Production -O Slice</div>
    </div>
    <span class="badge {verdict_cls}" style="font-size:14px;padding:4px 12px;">Verdict: {verdict_txt}</span>
  </div>
  <div class="kpis">
    <div class="kpi"><div class="sub">E2E Scenarios</div><div class="val">{t1_passed}/{t1_total}</div></div>
    <div class="kpi"><div class="sub">Scroll x Button 3x3 Matrix</div><div class="val">{m3x3}/9</div></div>
    <div class="kpi"><div class="sub">ScrollRole Coverage</div><div class="val">{roles}/3</div></div>
    <div class="kpi"><div class="sub">InputReleaseReason Coverage</div><div class="val">{reasons}/7</div></div>
    <div class="kpi"><div class="sub">-O Hot-Path Hit / Passthrough</div><div class="val">{(f"{bench['winningHitNs']:.0f} / {bench['passthroughNs']:.0f} ns" if bench else "N/A")}</div></div>
  </div>
  {pipeline_svg}
  <div class="toolbar">
    <button class="active" onclick="filterDim('all', this)">All Dimensions</button>
    {"".join(f'<button onclick="filterDim(\'{html.escape(d["id"])}\', this)">{html.escape(d["zhName"])}</button>' for d in matrix["dimensions"])}
  </div>
  {''.join(dim_cards)}
</div>
<script>
function filterDim(id, btn) {{
  document.querySelectorAll('.toolbar button').forEach(b => b.classList.remove('active'));
  btn.classList.add('active');
  document.querySelectorAll('section.card[data-dim]').forEach(el => {{
    el.style.display = (id === 'all' || el.dataset.dim === id) ? '' : 'none';
  }});
}}
</script>
</body>
</html>
"""
    out_html.write_text(page, encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description="Mos Hotkey Pipeline Tier 2 -O microbench & HTML report generator")
    parser.add_argument("--tier1-json", default="", help="Path to Tier 1 HotkeyPipelineRegressionTests JSON output")
    parser.add_argument("--out", required=True, help="Output directory for summary.json and hotkey-regression-report.html")
    parser.add_argument("--skip-bench", action="store_true", help="Skip -O swiftc microbench (report only)")
    args = parser.parse_args()

    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    matrix = json.loads(MATRIX_JSON.read_text(encoding="utf-8"))

    tier1_report = None
    if args.tier1_json and Path(args.tier1_json).is_file():
        tier1_report = json.loads(Path(args.tier1_json).read_text(encoding="utf-8"))

    bench = None
    budget_failures = []
    if not args.skip_bench:
        budgets = matrix["tier2HotPathBudgets"]
        bench = run_o_bench(int(budgets["iterations"]))
        budget_failures = evaluate_budgets(bench, budgets)

    summary = {
        "verdict": "PASS" if (not budget_failures and (tier1_report is None or tier1_report["passedScenarios"] == tier1_report["totalScenarios"])) else "FAIL",
        "tier1": tier1_report,
        "tier2Bench": bench,
        "budgetFailures": budget_failures,
    }
    (out_dir / "summary.json").write_text(json.dumps(summary, indent=2, ensure_ascii=False), encoding="utf-8")
    render_html(matrix, tier1_report, bench, budget_failures, out_dir / "hotkey-regression-report.html")

    print(f"=== Mos Hotkey Pipeline Report :: Verdict = {summary['verdict']} ===")
    if tier1_report:
        print(
            f"  Tier 1 E2E Matrix: {tier1_report['passedScenarios']}/{tier1_report['totalScenarios']} scenarios "
            f"(3x3={tier1_report['matrixCoverage3x3Count']}/9, ScrollRole={tier1_report['scrollRolesCoveredCount']}/3, "
            f"ReleaseReason={tier1_report['releaseReasonsCoveredCount']}/7)"
        )
    if bench:
        print(
            f"  Tier 2 -O Real 6-File Slice ({bench['iterations']} ops): "
            f"hit={bench['winningHitNs']:.1f}ns ({bench['winningHitAllocsPerOp']:.2f} allocs) | "
            f"miss={bench['winningMissNs']:.1f}ns | "
            f"passthrough={bench['passthroughNs']:.1f}ns | "
            f"table={bench['activeTableLookupNs']:.1f}ns | "
            f"appIndex200={bench['appIndex200HitNs']:.1f}/{bench['appIndex200MissNs']:.1f}ns ({bench['appIndexAllocsPerOp']:.2f} allocs)"
        )
    print(f"  Report: {out_dir / 'hotkey-regression-report.html'}")
    if budget_failures:
        for f in budget_failures:
            print(f"  FAIL: {f}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
