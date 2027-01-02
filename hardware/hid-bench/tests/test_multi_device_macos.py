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


def test_multi_device_led_and_progress_independence(request):
    """Verify two boards track independent progress & LED states concurrently and restore cleanly to READY green."""
    from esp_harness.client import open_persistent_session

    targets = _mounted_logi_targets(request)
    if len(targets) < 2:
        pytest.skip(f"Requires >= 2 mounted Logi ESP32 HIL boards (found {len(targets)})")

    board_a, board_b = targets[0], targets[1]
    with open_persistent_session(board_a.port, baud=115200) as sess_a, \
         open_persistent_session(board_b.port, baud=115200) as sess_b:
        st_a, _ = _send_cmd(sess_a, "bench state warn 4 4 BOARD A WARN")
        st_b, _ = _send_cmd(sess_b, "bench state running 4 4 BOARD B RUN")
        assert isinstance(st_a, dict) and st_a["phase"] == "warn"
        assert isinstance(st_b, dict) and st_b["phase"] == "running"
        if board_a.has_led:
            assert st_a["led_state"] == "warn"
        if board_b.has_led:
            assert st_b["led_state"] == "running"

        # Restore both boards cleanly to IDLE READY green.
        end_a, _ = _send_cmd(sess_a, "bench state idle 0 0 READY")
        end_b, _ = _send_cmd(sess_b, "bench state idle 0 0 READY")
        assert isinstance(end_a, dict) and end_a["phase"] == "idle"
        assert isinstance(end_b, dict) and end_b["phase"] == "idle"
        if board_a.has_led:
            assert end_a["led_state"] == "ready" and end_a["led_rgb"] == "0x000E00"
        if board_b.has_led:
            assert end_b["led_state"] == "ready" and end_b["led_rgb"] == "0x000E00"
