#!/usr/bin/env python3
"""Build and flash Mos HID Bench firmware for multiple board overlays in isolation.

Supports building and flashing screened (`waveshare_185c`) and headless+LED
(`s3_zero`) boards concurrently connected to the same Mac without overwriting
each other's sdkconfig or conflicting on GPIO21 (LCD CS on 1.85C vs WS2812 on S3-Zero).
"""
from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path

BENCH_ROOT = Path(__file__).resolve().parents[1]

PRESETS: dict[str, dict[str, str]] = {
    "screen": {
        "device": "waveshare_360",
        "board": "waveshare_lcd_1_85c_v2",
        "overlay": "sdkconfig.defaults.waveshare_185c",
        "build_dir": "build-screen",
    },
    "zero": {
        "device": "waveshare_zero",
        "board": "waveshare_s3_zero",
        "overlay": "sdkconfig.defaults.s3_zero",
        "build_dir": "build-zero",
    },
    "headless": {
        "device": "",
        "board": "",
        "overlay": "",
        "build_dir": "build-headless",
    },
    "dual_usb": {
        "device": "devkitc_dual_usb",
        "board": "esp32_s3_devkitc_dual_usb",
        "overlay": "sdkconfig.defaults.dual_usb",
        "build_dir": "build-dual-usb",
    },
}


def _resolve_device_port(device_name: str, board_name: str, explicit_port: str | None) -> str | None:
    from esp_harness.core import hardware_registry
    from esp_harness.core.ports import list_all_ports, resolve_port

    if explicit_port:
        return explicit_port
    # Strict multi-board safety: if device_name is registered in hardware.local.json, ONLY match
    # that exact board by MAC/serial — never fall back to detect_one_esp_port() and risk flashing
    # an unrelated development ESP32 connected to the same Mac.
    if device_name:
        bindings = hardware_registry.list_bindings(BENCH_ROOT)
        registered = next((b for b in bindings if b.name == device_name), None)
        if registered is not None:
            return hardware_registry.match_live_port(registered, list_all_ports(), endpoint="flash")
    port, _ = resolve_port(
        None,
        board=board_name or None,
        device=device_name or None,
        endpoint="flash",
        project_dir=BENCH_ROOT,
        emit_failure=False,
    )
    return port


def build_preset(name: str, *, quiet: bool = False) -> tuple[bool, Path]:
    from esp_harness.core import idf_runner

    spec = PRESETS[name]
    bdir = BENCH_ROOT / spec["build_dir"]
    sdkcfg = bdir / "sdkconfig"
    defaults = f"sdkconfig.defaults;{spec['overlay']}" if spec["overlay"] else "sdkconfig.defaults"
    cmd = [
        "-B", str(bdir),
        f"-DSDKCONFIG={sdkcfg}",
        f"-DSDKCONFIG_DEFAULTS={defaults}",
        "build",
    ]
    print(f"[bench-flash] Building preset '{name}' ({defaults}) -> {bdir.name}...")
    rc, lines = idf_runner.run_idf_streaming(
        cmd,
        project_dir=BENCH_ROOT,
        on_line=(None if quiet else (lambda ln: print(ln))),
    )
    if rc != 0:
        print(f"[bench-flash] Build FAILED for '{name}' (rc={rc}):", file=sys.stderr)
        for ln in lines[-30:]:
            print(ln, file=sys.stderr)
        return False, bdir
    print(f"[bench-flash] Build OK for '{name}' -> {bdir / 'mos_hid_bench.bin'}")
    return True, bdir


def flash_preset(name: str, *, port_override: str | None = None, baud: int = 460800, build_only: bool = False) -> dict:
    from esp_harness.commands.flash import _prepare_tinyusb_bootloader_if_needed
    from esp_harness.core import board_lock, idf_runner
    from esp_harness.output import Output

    spec = PRESETS[name]
    ok, bdir = build_preset(name, quiet=True)
    if not ok:
        return {"preset": name, "ok": False, "stage": "build"}
    if build_only:
        return {"preset": name, "ok": True, "stage": "build", "build_dir": str(bdir)}

    port = _resolve_device_port(spec["device"], spec["board"], port_override)
    if not port:
        return {"preset": name, "ok": False, "stage": "port", "error": f"device '{spec['device']}' not connected"}

    out = Output(json_mode=False)
    rom_port = _prepare_tinyusb_bootloader_if_needed(port, output=out, wait_timeout=7.0)
    sdkcfg = bdir / "sdkconfig"
    defaults = f"sdkconfig.defaults;{spec['overlay']}" if spec["overlay"] else "sdkconfig.defaults"
    cmd = [
        "-B", str(bdir),
        f"-DSDKCONFIG={sdkcfg}",
        f"-DSDKCONFIG_DEFAULTS={defaults}",
        "-p", rom_port,
        "-b", str(baud),
        "flash",
    ]
    print(f"[bench-flash] Flashing '{name}' ({spec['device']}) on {rom_port} @ {baud}...")
    t0 = time.monotonic()
    with board_lock.board_lock(rom_port, purpose=f"flash:{name}", root=BENCH_ROOT):
        rc, lines = idf_runner.run_idf_streaming(cmd, project_dir=BENCH_ROOT)
    elapsed_ms = int((time.monotonic() - t0) * 1000)
    if rc != 0:
        print(f"[bench-flash] Flash FAILED for '{name}' (rc={rc}):", file=sys.stderr)
        for ln in lines[-25:]:
            print(ln, file=sys.stderr)
        return {"preset": name, "ok": False, "stage": "flash", "port": rom_port, "elapsed_ms": elapsed_ms}

    print(f"[bench-flash] Flash OK for '{name}' on {rom_port} in {elapsed_ms / 1000:.1f}s")
    return {"preset": name, "ok": True, "stage": "flash", "port": rom_port, "elapsed_ms": elapsed_ms}


def main() -> int:
    ap = argparse.ArgumentParser(description="Build & flash Mos HID Bench board presets in isolation.")
    ap.add_argument("--target", choices=["screen", "zero", "headless", "dual_usb", "all"], default="all")
    ap.add_argument("--port", default=None, help="Explicit serial port (single target only).")
    ap.add_argument("--baud", type=int, default=460800)
    ap.add_argument("--build-only", action="store_true")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args()

    targets = ["screen", "zero"] if args.target == "all" else [args.target]
    results = []
    for t in targets:
        res = flash_preset(t, port_override=args.port if len(targets) == 1 else None, baud=args.baud, build_only=args.build_only)
        results.append(res)

    all_ok = all(r.get("ok") for r in results)
    if args.json:
        print(json.dumps({"ok": all_ok, "results": results}))
    return 0 if all_ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
