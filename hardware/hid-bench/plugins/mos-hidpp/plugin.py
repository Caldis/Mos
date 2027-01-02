"""Local esp-harness v4 plugin for Mos HID Bench (`mos-hidpp`)."""
from __future__ import annotations

import argparse
import json
from typing import Any

from esp_harness.core import board_lock, device_claim
from esp_harness.core.config import HarnessConfig, load_config
from esp_harness.core.console_session import ConsoleSession
from esp_harness.core.plugins import HarnessPlugin
from esp_harness.core.ports import resolve_port
from esp_harness.exit_codes import CLAIM_BLOCKED, CLI_MISUSE, DEVICE_BUSY, GENERIC_ERROR, OK, VERIFY_FAILED
from esp_harness.output import Output

PROFILES = ["usb_mouse", "usb_bolt", "usb_unifying", "ble_mouse", "ble_logi", "ble_logi_kbd"]


def _register_cli(sub: Any, add_common_flags: Any) -> None:
    p = sub.add_parser(
        "mos-bench",
        help="Control Mos ESP32-S3 HID bench (devices, test state, profile, PID, replug, ROM bootloader, Logitech HID++).",
    )
    p.add_argument("--port", default=None, help="Control serial port (default: hardware.local.json / auto).")
    p.add_argument("--device", default=None, help="Named device from hardware.local.json (e.g. waveshare_360, waveshare_zero).")
    p.add_argument("--baud", type=int, default=115200)
    p.add_argument("--timeout", type=float, default=5.0)
    p.add_argument("--claim-token", default=None)
    msub = p.add_subparsers(dest="bench_sub", metavar="<action>")
    msub.required = True

    dv = msub.add_parser("devices", help="List all connected Mos HID Bench ESP32-S3 boards (screened + headless).")
    add_common_flags(dv)

    st = msub.add_parser("status", help="Query active profile, VID/PID, MAC, display, LED, and test phase.")
    add_common_flags(st)

    bs = msub.add_parser("bench-status", help="Query detailed test progress, display, and RGB LED telemetry.")
    add_common_flags(bs)

    sc = msub.add_parser("state", help="Set live test progress phase/step/total/label (drives optional UI and RGB LED).")
    sc.add_argument("phase", choices=["boot", "idle", "running", "pass", "fail", "warn"])
    sc.add_argument("rest", nargs=argparse.REMAINDER, help="[step total] [label...]")
    add_common_flags(sc)

    zr = msub.add_parser("reset", help="Reset test phase to idle and clear fault-injection quirks.")
    add_common_flags(zr)

    pr = msub.add_parser("profile", help="Switch active HID profile in NVS and reboot.")
    pr.add_argument("name", choices=PROFILES)
    pr.add_argument("--no-reboot", action="store_true")
    add_common_flags(pr)

    pid = msub.add_parser("pid", help="Override USB/BLE Product ID (0 to reset to safe default, e.g. 0xC548 for Bolt).")
    pid.add_argument("value")
    pid.add_argument("--no-reboot", action="store_true")
    add_common_flags(pid)

    rs = msub.add_parser("ble-reseed", help="Rotate BLE static random address salt to bust macOS GATT cache.")
    add_common_flags(rs)

    rp = msub.add_parser("replug", help="Trigger USB soft detach/reattach or BLE disconnect.")
    rp.add_argument("--ms", type=int, default=300)
    add_common_flags(rp)

    bl = msub.add_parser("bootloader", help="Reboot ESP32-S3 directly into ROM USB download mode for flashing.")
    add_common_flags(bl)

    lg = msub.add_parser("logi", help="Forward a Logitech HID++ bench command (status|btn|slot|quirk).")
    lg.add_argument("rest", nargs=argparse.REMAINDER)
    add_common_flags(lg)

    add_common_flags(p)


def build_bench_command(args: argparse.Namespace) -> str:
    act = getattr(args, "bench_sub", "")
    if act == "status":
        return "?app"
    if act == "bench-status":
        return "bench status"
    if act == "state":
        rest = list(getattr(args, "rest", []) or [])
        tail = (" " + " ".join(rest)) if rest else ""
        return f"bench state {args.phase}{tail}"
    if act == "reset":
        return "bench reset"
    if act == "profile":
        suffix = " no-reboot" if getattr(args, "no_reboot", False) else ""
        return f"profile set {args.name}{suffix}"
    if act == "pid":
        suffix = " no-reboot" if getattr(args, "no_reboot", False) else ""
        return f"profile pid {args.value}{suffix}"
    if act == "ble-reseed":
        return "profile ble-reseed"
    if act == "replug":
        return f"profile replug {int(getattr(args, 'ms', 300))}"
    if act == "bootloader":
        return "?bootloader"
    if act == "logi":
        rest = list(getattr(args, "rest", []) or [])
        return "logi " + " ".join(rest) if rest else "logi status"
    raise ValueError(f"Unknown mos-bench subcommand: {act!r}")


def _list_live_bench_devices(cfg: HarnessConfig | None) -> list[dict[str, Any]]:
    from esp_harness.core import hardware_registry, ports as ports_mod

    live_ports = ports_mod.list_all_ports()
    bindings = hardware_registry.list_bindings(cfg.config_path if cfg else None)
    seen_ports: set[str] = set()
    candidates: list[tuple[str, str, str, str]] = []  # (name, board, role, port)

    for b in bindings:
        p = hardware_registry.match_live_port(b, live_ports, endpoint="console")
        if p and p not in seen_ports:
            seen_ports.add(p)
            candidates.append((b.name, b.board, b.role, p))

    for pi in live_ports:
        if pi.port in seen_ports:
            continue
        is_mos_usb = (pi.vid == 0x046D and pi.pid in (0xBEE0, 0xBEE1, 0xBEE2, 0xBEE3, 0xBEE4)) or (
            pi.product and ("Mos Test Mouse" in pi.product or "Mos Bench" in pi.product)
        )
        if is_mos_usb:
            seen_ports.add(pi.port)
            candidates.append((pi.serial_number or pi.port, "auto", "discovered", pi.port))

    discovered: list[dict[str, Any]] = []
    for name, board, role, port in candidates:
        entry: dict[str, Any] = {"name": name, "board": board, "role": role, "port": port, "online": False}
        try:
            with ConsoleSession(port, baud=115200) as session:
                resp = session.send("?app", timeout=1.5)
            if resp.ok:
                info = json.loads(resp.text)
                if isinstance(info, dict) and info.get("app") == "mos-hid-bench":
                    entry["online"] = True
                    entry["app"] = info
        except Exception as exc:
            entry["error"] = str(exc)
        discovered.append(entry)
    return discovered


def _run(args: argparse.Namespace, output: Output) -> int:
    cfg = load_config()
    if getattr(args, "bench_sub", "") == "devices":
        devs = _list_live_bench_devices(cfg)
        online = [d for d in devs if d.get("online")]
        output.success(
            {"count": len(online), "devices": devs},
            human=f"{len(online)} Mos HID Bench device(s) online",
        )
        return OK

    device_name = getattr(args, "device", None)
    port, pcode = resolve_port(
        getattr(args, "port", None),
        config_port=None if device_name else (cfg.port if cfg and cfg.port else None),
        board=None if device_name else (cfg.board if cfg and cfg.board else None),
        device=device_name,
        endpoint="console",
        project_dir=cfg.config_path if cfg else None,
        output=output,
    )
    if port is None:
        return pcode
    try:
        line = build_bench_command(args)
    except ValueError as exc:
        output.failure(exit_code=CLI_MISUSE, error=str(exc))
        return CLI_MISUSE

    claim_ids = [x for x in (cfg.board if cfg else None, port) if x]
    try:
        device_claim.enforce_if_claimed(
            claim_ids,
            token=getattr(args, "claim_token", None),
            what=f"run `{line}`",
        )
    except device_claim.DeviceClaimConflict as exc:
        output.failure(exit_code=CLAIM_BLOCKED, error=str(exc), details={"active_claim": exc.active_claim})
        return CLAIM_BLOCKED

    try:
        with board_lock.board_lock(port, purpose=f"mos-bench:{args.bench_sub}", root=cfg.config_path if cfg else None):
            with ConsoleSession(port, baud=int(getattr(args, "baud", 115200))) as session:
                resp = session.send(line, timeout=float(getattr(args, "timeout", 5.0)))
    except (board_lock.BoardBusy, board_lock.BoardReserved) as exc:
        output.failure(exit_code=DEVICE_BUSY, error=str(exc))
        return DEVICE_BUSY
    except Exception as exc:
        output.failure(exit_code=GENERIC_ERROR, error=f"mos-bench serial error: {exc}")
        return GENERIC_ERROR

    if not resp.ok:
        output.failure(exit_code=GENERIC_ERROR, error=f"Device rejected `{line}`: {resp.text}")
        return GENERIC_ERROR

    parsed: Any = resp.text
    try:
        parsed = json.loads(resp.text)
    except Exception:
        pass
    output.success(
        {"port": port, "command": line, "reply": parsed, "events": resp.events},
        human=f"mos-bench OK ({line}): {resp.text}",
    )
    return OK


def _verify_bench_ready(args: argparse.Namespace, cfg: HarnessConfig | None, output: Output) -> int:
    port, pcode = resolve_port(
        getattr(args, "port", None),
        config_port=cfg.port if cfg and cfg.port else None,
        board=cfg.board if cfg and cfg.board else None,
        endpoint="console",
        project_dir=cfg.config_path if cfg else None,
        output=output,
    )
    if port is None:
        return pcode
    try:
        with board_lock.board_lock(port, purpose="verify:mos-bench", root=cfg.config_path if cfg else None):
            with ConsoleSession(port, baud=115200) as session:
                resp = session.send("?app", timeout=3.0)
        if not resp.ok:
            output.failure(exit_code=VERIFY_FAILED, error=f"?app failed: {resp.text}")
            return VERIFY_FAILED
        data = json.loads(resp.text)
        if data.get("app") != "mos-hid-bench":
            output.failure(exit_code=VERIFY_FAILED, error=f"Unexpected firmware identity: {data}")
            return VERIFY_FAILED
        output.success({"status": "pass", "verifier": "mos-bench-ready", "app": data}, human="mos-bench ready")
        return OK
    except Exception as exc:
        output.failure(exit_code=VERIFY_FAILED, error=f"mos-bench verifier error: {exc}")
        return VERIFY_FAILED


def _dispatch(cmd_name: str, args: argparse.Namespace, output: Output) -> int | None:
    if cmd_name == "mos-bench":
        return _run(args, output)
    return None


PLUGIN = HarnessPlugin(
    plugin_id="mos-hidpp",
    version="0.1.0",
    description="Mos ESP32-S3 HIL bench controller (profile switching, Logitech HID++ buttons/slots/quirks, ROM bootloader).",
    capabilities=("mos-hidpp",),
    manifest_commands=(
        {
            "name": "mos-bench",
            "summary": "Control Mos HID Bench profiles, Logitech HID++ state, slot hotplug, and ROM bootloader entry.",
            "args": ["status | profile <name> | pid <hex|0> | ble-reseed | replug | bootloader | logi ..."],
            "exit_codes": [0, 1, 2, 10, 11, 14],
            "layer": "plugin",
            "plugin": "mos-hidpp",
        },
    ),
    register_cli=_register_cli,
    dispatch=_dispatch,
    verifiers={"mos-bench-ready": _verify_bench_ready},
)
