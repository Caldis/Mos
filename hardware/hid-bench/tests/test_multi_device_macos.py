"""Real macOS multi-ESP32-S3 HIL concurrency, fault-isolation & hotplug suite.

Automatically activates when >= 2 Mos ESP32-S3 HID Bench boards are connected
simultaneously (e.g. USB Bolt + bonded BLE M720, dual-USB, or 3-board mixed
USB+BLE+standard mouse). Skips cleanly with exit 0 when fewer than 2 boards are
present so single-board and zero-hardware contributors are never blocked.

All tests are desktop-safe (diverted HID++ only; zero cursor movement, zero
native clicks, zero scroll injection) and require zero firmware reflashing.
"""
from __future__ import annotations

import json
import subprocess
import threading
import time
from pathlib import Path

import pytest

from test_closed_loop_macos import (
    BenchTarget,
    _discover_targets,
    _obs_cmd,
    _send_cmd,
    _wait_device_ready,
    observer_bin,  # noqa: F401 (re-exported pytest fixture)
)

PID_BY_PROFILE: dict[str, tuple[str, str]] = {
    "usb_mouse": ("0x303A", "0x4004"),
    "usb_bolt": ("0x046D", "0xBEE2"),
    "usb_unifying": ("0x046D", "0xBEE1"),
    "ble_mouse": ("0x303A", "0x4005"),
    "ble_logi": ("0x046D", "0xBEE3"),
    "ble_logi_kbd": ("0x046D", "0xBEE4"),
}


def _mounted_logi_targets(request) -> list[BenchTarget]:
    explicit = request.config.getoption("--harness-port", default=None)
    targets = _discover_targets(explicit_port=explicit)
    return [
        t for t in targets
        if t.mounted and t.profile in ("usb_bolt", "usb_unifying", "ble_logi", "ble_logi_kbd")
    ]


def _serial_tokens(t: BenchTarget) -> str:
    return ",".join(x for x in (t.mac, t.ble_addr) if x)


def _vid_pid(t: BenchTarget) -> tuple[str, str]:
    return PID_BY_PROFILE.get(t.profile, ("0x046D", "0xBEE2"))


def test_multi_device_concurrent_hidpp_chord_isolation(request, observer_bin: Path):  # noqa: F811
    """Drive interleaved diverted HID++ button chords on 2 physical boards simultaneously; prove zero cross-talk or native leakage."""
    from esp_harness.client import open_persistent_session

    targets = _mounted_logi_targets(request)
    if len(targets) < 2:
        pytest.skip(f"Requires >= 2 mounted Logi ESP32 HIL boards (found {len(targets)})")

    board_a, board_b = targets[0], targets[1]
    vid_a, pid_a = _vid_pid(board_a)
    vid_b, pid_b = _vid_pid(board_b)

    with open_persistent_session(board_a.port, baud=115200) as sess_a, \
         open_persistent_session(board_b.port, baud=115200) as sess_b:
        try:
            _send_cmd(sess_a, "bench state running 1 4 MULTI CHORD")
            _send_cmd(sess_b, "bench state running 1 4 MULTI CHORD")

            proc_a = subprocess.Popen(
                _obs_cmd(observer_bin, vid_a, pid_a, _serial_tokens(board_a), "watch", "2.2", "divert-on"),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            proc_b = subprocess.Popen(
                _obs_cmd(observer_bin, vid_b, pid_b, _serial_tokens(board_b), "watch", "2.2", "divert-on"),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            assert proc_a.stderr is not None and "OBSERVER_READY" in proc_a.stderr.readline()
            assert proc_b.stderr is not None and "OBSERVER_READY" in proc_b.stderr.readline()

            # Interleave press/release across BOTH physical devices simultaneously:
            # A holds Back, B holds SmartShift -> A adds SmartShift -> B releases -> A releases both.
            assert _send_cmd(sess_a, "logi btn back down")[0]["route"] == "hidpp"
            assert _send_cmd(sess_b, "logi btn smartshift down")[0]["route"] == "hidpp"
            assert _send_cmd(sess_a, "logi btn smartshift down")[0]["route"] == "hidpp"
            assert _send_cmd(sess_b, "logi btn smartshift up")[0]["route"] == "hidpp"
            assert _send_cmd(sess_a, "logi btn back up")[0]["route"] == "hidpp"
            assert _send_cmd(sess_a, "logi btn smartshift up")[0]["route"] == "hidpp"

            out_a, _ = proc_a.communicate(timeout=12)
            out_b, _ = proc_b.communicate(timeout=12)
            doc_a = json.loads(out_a)
            doc_b = json.loads(out_b)

            assert doc_a["mouseReports"] == [], f"{board_a.name} leaked diverted keys into native Mouse report: {doc_a}"
            assert doc_b["mouseReports"] == [], f"{board_b.name} leaked diverted keys into native Mouse report: {doc_b}"
            assert len(doc_a["logiReports"]) == 4, f"{board_a.name} expected 4 HID++ reports, got {doc_a}"
            assert len(doc_b["logiReports"]) == 2, f"{board_b.name} expected 2 HID++ reports, got {doc_b}"
            assert "00 53 00 C4" in doc_a["logiReports"][1], doc_a["logiReports"]
            assert "00 C4 00 00" in doc_b["logiReports"][0], doc_b["logiReports"]
            # Board B must NEVER see Back (0x0053) from Board A.
            assert not any("00 53" in r for r in doc_b["logiReports"]), f"Cross-talk on {board_b.name}: {doc_b}"

            _send_cmd(sess_a, "bench state pass 4 4 MULTI PASS")
            _send_cmd(sess_b, "bench state pass 4 4 MULTI PASS")
        except Exception:
            for s in (sess_a, sess_b):
                try:
                    _send_cmd(s, "bench state fail 1 4 MULTI FAIL")
                except Exception:
                    pass
            raise


def test_multi_device_noisy_neighbor_fault_isolation(request, observer_bin: Path):  # noqa: F811
    """Inject drop_acks + b5_fail + 0x41 slot storm on board A while proving board B completes HID++ handshake cleanly."""
    from esp_harness.client import open_persistent_session

    targets = _mounted_logi_targets(request)
    if len(targets) < 2:
        pytest.skip(f"Requires >= 2 mounted Logi ESP32 HIL boards (found {len(targets)})")

    # Prefer USB Bolt as the noisy neighbor (supports slot 0x41 storms) and BLE (or second board) as healthy peer.
    noisy = next((t for t in targets if t.profile == "usb_bolt"), targets[0])
    healthy = next(t for t in targets if t.mac != noisy.mac)
    vid_h, pid_h = _vid_pid(healthy)

    stop_storm = threading.Event()
    storm_errors: list[str] = []

    with open_persistent_session(noisy.port, baud=115200) as sess_n, \
         open_persistent_session(healthy.port, baud=115200) as sess_h:
        try:
            _send_cmd(sess_n, "bench state warn 2 4 NOISY FAULT")
            _send_cmd(sess_h, "bench state running 2 4 PEER ISOLATE")
            _send_cmd(sess_n, "logi quirk drop_acks 1")
            _send_cmd(sess_n, "logi quirk b5_fail 1")

            def _storm():
                try:
                    for _ in range(4):
                        if stop_storm.is_set():
                            break
                        _send_cmd(sess_n, "logi slot 1 offline")
                        time.sleep(0.08)
                        _send_cmd(sess_n, "logi slot 1 online")
                        time.sleep(0.08)
                except Exception as exc:
                    storm_errors.append(str(exc))

            storm_thread = threading.Thread(target=_storm, daemon=True)
            storm_thread.start()

            t0 = time.monotonic()
            hs_proc = subprocess.run(
                _obs_cmd(observer_bin, vid_h, pid_h, _serial_tokens(healthy), "handshake"),
                capture_output=True, text=True, timeout=20,
            )
            elapsed = time.monotonic() - t0
            stop_storm.set()
            storm_thread.join(timeout=5.0)

            assert not storm_errors, f"Noisy neighbor fault storm failed: {storm_errors}"
            assert hs_proc.returncode == 0, hs_proc.stdout + hs_proc.stderr
            hs_doc = json.loads(hs_proc.stdout)
            assert hs_doc["ok"] is True, f"Healthy peer {healthy.name} degraded during noisy neighbor storm: {hs_doc}"
            assert elapsed < 12.0, f"Healthy peer {healthy.name} handshake latency degraded to {elapsed:.2f}s"

            _send_cmd(sess_h, "bench state pass 4 4 PEER PASS")
        finally:
            stop_storm.set()
            for cmd in ("logi quirk drop_acks 0", "logi quirk b5_fail 0", "logi slot 1 online", "bench state idle 0 0 READY"):
                try:
                    _send_cmd(sess_n, cmd)
                except Exception:
                    pass


def test_multi_device_usb_replug_does_not_disrupt_peer(request, observer_bin: Path):  # noqa: F811
    """Physically detach & re-enumerate USB peer via `profile replug` while proving surviving peer delivers HID++ with zero drops."""
    from esp_harness.client import open_persistent_session

    targets = _mounted_logi_targets(request)
    usb_peer = next((t for t in targets if t.transport == "usb"), None)
    if usb_peer is None or len(targets) < 2:
        pytest.skip("Requires >= 2 mounted Logi ESP32 HIL boards including at least one USB board")
    surviving = next(t for t in targets if t.mac != usb_peer.mac)
    vid_s, pid_s = _vid_pid(surviving)

    with open_persistent_session(surviving.port, baud=115200) as sess_s:
        _send_cmd(sess_s, "bench state running 3 4 REPLUG PEER")
        proc_s = subprocess.Popen(
            _obs_cmd(observer_bin, vid_s, pid_s, _serial_tokens(surviving), "watch", "2.5", "divert-on"),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        assert proc_s.stderr is not None and "OBSERVER_READY" in proc_s.stderr.readline()

        # Trigger physical USB disconnect + reconnect on usb_peer mid-stream.
        # Note: on USB composite (CDC+HID), `profile replug` physically detaches the USB bus
        # (including CDC), so the serial port drops immediately rather than returning an OK line.
        with open_persistent_session(usb_peer.port, baud=115200) as sess_u:
            _send_cmd(sess_u, "bench state warn 3 4 REPLUGGING")
            sess_u.write_line("profile replug 250")
            time.sleep(0.08)

        # Immediately stream diverted HID++ events from surviving peer across the detach/re-attach window.
        time.sleep(0.1)
        assert _send_cmd(sess_s, "logi btn smartshift down")[0]["route"] == "hidpp"
        time.sleep(0.25)
        assert _send_cmd(sess_s, "logi btn smartshift up")[0]["route"] == "hidpp"

        out_s, _ = proc_s.communicate(timeout=12)
        doc_s = json.loads(out_s)
        assert doc_s["mouseReports"] == [], doc_s
        assert len(doc_s["logiReports"]) == 2, f"Surviving peer {surviving.name} dropped reports during USB peer replug: {doc_s}"
        _send_cmd(sess_s, "bench state pass 4 4 PEER PASS")

    # Confirm the replugged USB board comes cleanly back online and mounted.
    sess_back, app_back, _ = _wait_device_ready(target_mac=usb_peer.mac, timeout=10.0)
    try:
        assert app_back.get("mounted") is True, app_back
        _send_cmd(sess_back, "bench state pass 4 4 REPLUG OK")
    finally:
        sess_back.close()


def test_three_board_mixed_standard_mouse_and_dual_logi_isolation(request, observer_bin: Path):  # noqa: F811
    """3-board mixed morphology proof: standard non-Logi USB mouse + Logi USB Bolt + Logi BLE M720 concurrently."""
    from esp_harness.client import open_persistent_session

    explicit = request.config.getoption("--harness-port", default=None)
    targets = [t for t in _discover_targets(explicit_port=explicit) if t.mounted]
    std_mouse = next((t for t in targets if t.profile == "usb_mouse"), None)
    usb_logi = next((t for t in targets if t.profile in ("usb_bolt", "usb_unifying")), None)
    ble_logi = next((t for t in targets if t.profile in ("ble_logi", "ble_logi_kbd")), None)
    if not (std_mouse and usb_logi and ble_logi):
        pytest.skip(
            f"Requires 3 mounted boards covering usb_mouse + usb_bolt/unifying + ble_logi/ble_logi_kbd "
            f"(found {[(t.name, t.profile) for t in targets]})"
        )

    vid_std, pid_std = _vid_pid(std_mouse)
    vid_u, pid_u = _vid_pid(usb_logi)
    vid_b, pid_b = _vid_pid(ble_logi)

    with open_persistent_session(std_mouse.port, baud=115200) as sess_std, \
         open_persistent_session(usb_logi.port, baud=115200) as sess_u, \
         open_persistent_session(ble_logi.port, baud=115200) as sess_b:
        try:
            _send_cmd(sess_std, "bench state running 1 3 3-BOARD STD")
            _send_cmd(sess_u, "bench state running 1 3 3-BOARD USB")
            _send_cmd(sess_b, "bench state running 1 3 3-BOARD BLE")

            # Confirm all 3 distinct physical morphologies simultaneously in macOS IOHIDManager.
            enum_std = json.loads(subprocess.check_output(
                _obs_cmd(observer_bin, vid_std, pid_std, _serial_tokens(std_mouse), "enumerate"),
                text=True, timeout=10,
            ))
            assert enum_std.get("enumerated") is True and all(d["transport"] == "USB" for d in enum_std["devices"]), enum_std
            assert not any(d["usagePage"] in ("0xFF43", "0xFF00") for d in enum_std["devices"]), enum_std

            # Watch all 3 physical mice in parallel while firing interleaved Logi HID++ chords on USB Bolt & BLE M720.
            _send_cmd(sess_std, "bench state running 2 3 3-BOARD WATCH")
            _send_cmd(sess_u, "bench state running 2 3 3-BOARD CHORD")
            _send_cmd(sess_b, "bench state running 2 3 3-BOARD CHORD")

            proc_std = subprocess.Popen(
                _obs_cmd(observer_bin, vid_std, pid_std, _serial_tokens(std_mouse), "watch", "2.2", ""),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            proc_u = subprocess.Popen(
                _obs_cmd(observer_bin, vid_u, pid_u, _serial_tokens(usb_logi), "watch", "2.2", "divert-on"),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            proc_b = subprocess.Popen(
                _obs_cmd(observer_bin, vid_b, pid_b, _serial_tokens(ble_logi), "watch", "2.2", "divert-on"),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            assert proc_std.stderr is not None and "OBSERVER_READY" in proc_std.stderr.readline()
            assert proc_u.stderr is not None and "OBSERVER_READY" in proc_u.stderr.readline()
            assert proc_b.stderr is not None and "OBSERVER_READY" in proc_b.stderr.readline()

            assert _send_cmd(sess_u, "logi btn back down")[0]["route"] == "hidpp"
            assert _send_cmd(sess_b, "logi btn smartshift down")[0]["route"] == "hidpp"
            assert _send_cmd(sess_u, "logi btn back up")[0]["route"] == "hidpp"
            assert _send_cmd(sess_b, "logi btn smartshift up")[0]["route"] == "hidpp"

            doc_std = json.loads(proc_std.communicate(timeout=12)[0])
            doc_u = json.loads(proc_u.communicate(timeout=12)[0])
            doc_b = json.loads(proc_b.communicate(timeout=12)[0])

            # Standard non-Logi USB mouse must see ZERO cross-talk reports while both Logi boards stream HID++.
            assert doc_std["mouseReports"] == [] and doc_std["logiReports"] == [], (
                f"Standard non-Logi mouse saw unexpected cross-talk: {doc_std}"
            )
            assert doc_u["mouseReports"] == [] and len(doc_u["logiReports"]) == 2, doc_u
            assert doc_b["mouseReports"] == [] and len(doc_b["logiReports"]) == 2, doc_b
            assert any("00 53" in r for r in doc_u["logiReports"]), doc_u["logiReports"]
            assert any("00 C4" in r for r in doc_b["logiReports"]), doc_b["logiReports"]
            assert not any("00 C4" in r for r in doc_u["logiReports"]), doc_u["logiReports"]
            assert not any("00 53" in r for r in doc_b["logiReports"]), doc_b["logiReports"]

            _send_cmd(sess_std, "bench state pass 3 3 3-BOARD PASS")
            _send_cmd(sess_u, "bench state pass 3 3 3-BOARD PASS")
            _send_cmd(sess_b, "bench state pass 3 3 3-BOARD PASS")
        except Exception:
            for s in (sess_std, sess_u, sess_b):
                try:
                    _send_cmd(s, "bench state fail 2 3 3-BOARD FAIL")
                except Exception:
                    pass
            raise


def test_multi_device_led_and_progress_independence(request):
    """Verify all attached boards track independent progress & LED/screen states concurrently and restore cleanly."""
    from contextlib import ExitStack
    from esp_harness.client import open_persistent_session

    explicit = request.config.getoption("--harness-port", default=None)
    targets = [t for t in _discover_targets(explicit_port=explicit) if t.mounted]
    if len(targets) < 2:
        pytest.skip(f"Requires >= 2 mounted ESP32 HIL boards (found {len(targets)})")

    phases = ("warn", "running", "pass")
    with ExitStack() as stack:
        sessions = [stack.enter_context(open_persistent_session(t.port, baud=115200)) for t in targets]
        for idx, (t, sess) in enumerate(zip(targets, sessions)):
            ph = phases[idx % len(phases)]
            st, _ = _send_cmd(sess, f"bench state {ph} {idx + 1} {len(targets)} BOARD {idx + 1}")
            assert isinstance(st, dict) and st["phase"] == ph
            if t.has_led:
                assert st["led_state"] == ph

        # Restore EVERY attached board cleanly to IDLE READY (green LED on Zero, READY on screened board).
        for t, sess in zip(targets, sessions):
            end_st, _ = _send_cmd(sess, "bench state idle 0 0 READY")
            assert isinstance(end_st, dict) and end_st["phase"] == "idle"
            if t.has_led:
                assert end_st["led_state"] == "ready" and end_st["led_rgb"] == "0x000E00"
