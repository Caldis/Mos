"""Real macOS + ESP32-S3 closed-loop HIL verification suite.

Requires a flashed Mos HID Bench ESP32-S3 attached to macOS (`hardware.local.json`
or `--harness-port`).

- Non-intrusive tests run safely on an active developer desktop (zero cursor
  movement, zero native mouse clicks, zero scroll wheel injection): they prove
  real physical `kIOHIDTransportKey == "USB"`, Logitech HID++ 2.0 handshake,
  DPI & SmartShift hardware round-trips, diverted-only HID++ button chords,
  `0x41` slot hotplug disconnect/reconnect, and USB Bolt/Unifying/BLE profile
  switching over NVS.
- Native desktop pointer/wheel tests (`test_closed_loop_desktop_mouse_wheel_and_native_button`)
  require `MOS_HIL_ALLOW_DESKTOP=1` to avoid interfering with live desktop input.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import time
from pathlib import Path

import pytest

BENCH_ROOT = Path(__file__).resolve().parents[1]
OBSERVER_SWIFT = BENCH_ROOT / "tests" / "macos_hid_observer.swift"


@pytest.fixture(scope="module")
def observer_bin(tmp_path_factory: pytest.TempPathFactory) -> Path:
    if sys.platform != "darwin":
        pytest.skip("macOS IOHIDManager closed-loop tests require macOS")
    out = tmp_path_factory.mktemp("hid_obs") / "macos_hid_observer"
    res = subprocess.run(
        ["swiftc", "-O", str(OBSERVER_SWIFT), "-framework", "IOKit", "-framework", "Foundation", "-o", str(out)],
        capture_output=True,
        text=True,
    )
    assert res.returncode == 0, res.stderr
    return out


def _send_cmd(session, line: str, timeout: float = 4.0) -> tuple[dict | str, list[str]]:
    session.drain_events()
    session.write_line(line)
    evts: list[str] = []
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        for ev in session.iter_events(timeout=max(0.1, deadline - time.monotonic())):
            if ev.kind == "evt":
                evts.append(ev.text)
            elif ev.kind == "ok":
                try:
                    return json.loads(ev.text), evts
                except Exception:
                    return ev.text, evts
            elif ev.kind == "err":
                raise AssertionError(f"Firmware ERR for `{line}`: {ev.text}")
    raise TimeoutError(f"Timeout waiting OK for `{line}`")


def _wait_device_ready(timeout: float = 10.0):
    """Resolve and open persistent session after a profile-switch reboot."""
    from esp_harness.client import open_persistent_session
    from esp_harness.core.config import load_config
    from esp_harness.core.ports import resolve_port

    cfg = load_config(BENCH_ROOT)
    deadline = time.monotonic() + timeout
    last_err: Exception | None = None
    while time.monotonic() < deadline:
        port, _ = resolve_port(
            None,
            config_port=cfg.port if cfg and cfg.port else None,
            board=cfg.board if cfg and cfg.board else None,
            endpoint="console",
            project_dir=BENCH_ROOT,
            emit_failure=False,
        )
        if port:
            try:
                sess = open_persistent_session(port, baud=115200)
                reply, _ = _send_cmd(sess, "?app", timeout=2.0)
                if isinstance(reply, dict) and reply.get("app") == "mos-hid-bench":
                    return sess, reply
                sess.close()
            except Exception as exc:
                last_err = exc
        time.sleep(0.35)
    raise RuntimeError(f"ESP32 bench did not come back online within {timeout}s (last_err={last_err})")


def test_closed_loop_usb_bolt_hidpp_non_intrusive(
    observer_bin: Path,
    harness_persistent_session,
):
    """Desktop-safe physical USB HID++ 2.0 closed-loop proof (zero pointer/wheel injection)."""
    sess = harness_persistent_session

    # 1. Confirm firmware identity & active USB Bolt profile
    app, _ = _send_cmd(sess, "?app")
    assert isinstance(app, dict) and app["app"] == "mos-hid-bench"
    assert app["profile"] == "usb_bolt", f"Expected usb_bolt profile, got {app}"
    assert app["mounted"] is True

    vid = app["vid"]
    pid = app["pid"]

    # 2. Verify macOS IOHIDManager sees REAL USB transport (NOT "Virtual") + both Mouse & 0xFF43 interfaces
    enum_proc = subprocess.run([str(observer_bin), vid, pid, "enumerate"], capture_output=True, text=True, timeout=10)
    assert enum_proc.returncode == 0, enum_proc.stdout + enum_proc.stderr
    enum_doc = json.loads(enum_proc.stdout)
    assert enum_doc["ok"] is True
    devices = enum_doc["devices"]
    assert all(d["transport"] == "USB" for d in devices), f"Expected physical USB transport: {devices}"
    usage_pages = {d["usagePage"] for d in devices}
    assert "0x0001" in usage_pages and "0xFF43" in usage_pages, f"Missing expected HID interfaces: {devices}"

    # 3. Real USB IOHIDDeviceSetReport HID++ 2.0 handshake (Ping, GetFeature, ControlCount, DPI, Divert)
    sess.drain_events()
    hs_proc = subprocess.run([str(observer_bin), vid, pid, "handshake"], capture_output=True, text=True, timeout=15)
    assert hs_proc.returncode == 0, hs_proc.stdout + hs_proc.stderr
    hs_doc = json.loads(hs_proc.stdout)
    assert hs_doc["ok"] is True and hs_doc["transports"] == ["USB"]

    # Confirm firmware pushed real-time EVT notifications over control console during the USB HID++ handshake
    time.sleep(0.2)
    console_evts = [e.text for e in sess.drain_events() if e.kind == "evt"]
    assert any("logi_dpi" in e and "dpi=1600" in e for e in console_evts), console_evts
    assert any("logi_divert" in e and "0x0053" in e and "diverted=1" in e for e in console_evts), console_evts

    # 4. Diverted Back + SmartShift chord arrives on Vendor HID++ 0x11 ONLY (zero native mouse button leakage!)
    proc_div = subprocess.Popen(
        [str(observer_bin), vid, pid, "watch", "1.4", "divert-on"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    assert proc_div.stderr is not None
    assert "OBSERVER_READY" in proc_div.stderr.readline()
    r1, _ = _send_cmd(sess, "logi btn back down")
    assert isinstance(r1, dict) and r1["route"] == "hidpp"
    r2, _ = _send_cmd(sess, "logi btn smartshift down")
    assert isinstance(r2, dict) and r2["route"] == "hidpp"
    r3, _ = _send_cmd(sess, "logi btn back up")
    r4, _ = _send_cmd(sess, "logi btn smartshift up")
    assert isinstance(r3, dict) and r3["route"] == "hidpp"
    assert isinstance(r4, dict) and r4["route"] == "hidpp"
    out_d, _ = proc_div.communicate(timeout=10)
    doc_d = json.loads(out_d)
    assert doc_d["mouseReports"] == [], f"Diverted keys leaked into native Mouse report: {doc_d}"
    assert len(doc_d["logiReports"]) == 4, f"Expected 4 diverted HID++ chord reports: {doc_d}"
    assert "00 53 00 C4" in doc_d["logiReports"][1], doc_d["logiReports"]

    # 5. Real 0x41 slot disconnect (clears divert) + reconnect over physical USB HID++
    proc_slot = subprocess.Popen(
        [str(observer_bin), vid, pid, "watch", "1.2", ""],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    assert proc_slot.stderr is not None
    assert "OBSERVER_READY" in proc_slot.stderr.readline()
    _send_cmd(sess, "logi slot 1 offline")
    time.sleep(0.05)
    st_off, _ = _send_cmd(sess, "logi status")
    assert isinstance(st_off, dict) and st_off["diverted"]["back"] is False
    _send_cmd(sess, "logi slot 1 online")
    out_s, _ = proc_slot.communicate(timeout=10)
    doc_s = json.loads(out_s)
    assert any(r.startswith("10 01 41 04 42") for r in doc_s["logiReports"]), doc_s["logiReports"]
    assert any(r.startswith("10 01 41 04 02") for r in doc_s["logiReports"]), doc_s["logiReports"]


def test_closed_loop_framebuffer_visual_capture_has_5_non_overlapping_lines(harness_port: str):
    """Framework Rule 8 proof: pull live `?dump` PNG via `display-fb` and assert 5 distinct text bands."""
    from esp_harness.plugins import display_fb

    out_png = BENCH_ROOT / ".harness" / "device_screen.png"
    res = display_fb.capture_framebuffer_png(
        port=harness_port,
        out_path=out_png,
        size=180,
        lock_root=BENCH_ROOT,
    )
    assert res["truncated"] is False
    diag = res["diagnostics"]
    assert diag["non_black_pixels"] > 0
    assert diag["horizontal_band_count"] == 5, f"Expected 5 crisp text bands without overlap, got: {diag}"


@pytest.mark.skipif(
    os.environ.get("MOS_HIL_ALLOW_REENUM") != "1",
    reason="Set MOS_HIL_ALLOW_REENUM=1 (with macOS Allow accessories -> Always) to run multi-VID/PID profile-switch re-enumeration tests",
)
def test_closed_loop_profile_switching_unifying_and_ble_logi(observer_bin: Path):
    """Switch live hardware across usb_unifying (0xFF00), ble_logi (USB-JTAG + NimBLE), and back to usb_bolt."""
    sess, app = _wait_device_ready(timeout=8.0)
    try:
        # Switch to Unifying (Usage Page 0xFF00, PID 0xBEE1)
        _send_cmd(sess, "profile set usb_unifying")
    finally:
        sess.close()

    time.sleep(1.5)
    sess, app = _wait_device_ready(timeout=10.0)
    try:
        assert app["profile"] == "usb_unifying" and app["pid"] == "0xBEE1" and app["mounted"] is True
        enum_u = subprocess.run([str(observer_bin), "0x046D", "0xBEE1", "enumerate"], capture_output=True, text=True, timeout=10)
        assert enum_u.returncode == 0, enum_u.stdout + enum_u.stderr
        doc_u = json.loads(enum_u.stdout)
        assert any(d["usagePage"] == "0xFF00" and d["transport"] == "USB" for d in doc_u["devices"]), doc_u

        # Switch to BLE Logi Direct (USB returns to native USB-Serial-JTAG, NimBLE advertises BLE HOGP 0x046D)
        _send_cmd(sess, "profile set ble_logi")
    finally:
        sess.close()

    time.sleep(1.5)
    sess, app = _wait_device_ready(timeout=10.0)
    try:
        assert app["profile"] == "ble_logi" and app["transport"] == "ble" and app["vid"] == "0x046D"
        # Restore default usb_bolt profile cleanly
        _send_cmd(sess, "profile set usb_bolt")
    finally:
        sess.close()

    time.sleep(1.5)
    sess, app = _wait_device_ready(timeout=10.0)
    try:
        assert app["profile"] == "usb_bolt" and app["pid"] == "0xBEE2" and app["mounted"] is True
    finally:
        sess.close()


@pytest.mark.skipif(
    os.environ.get("MOS_HIL_ALLOW_DESKTOP") != "1",
    reason="Set MOS_HIL_ALLOW_DESKTOP=1 to run physical pointer/wheel/native-button injection tests",
)
def test_closed_loop_desktop_mouse_wheel_and_native_button(
    observer_bin: Path,
    harness_persistent_session,
):
    """Opt-in desktop-active proof: undiverted Back button (0x08) + physical USB scroll wheel burst."""
    sess = harness_persistent_session
    app, _ = _send_cmd(sess, "?app")
    assert isinstance(app, dict) and app["profile"] == "usb_bolt"
    vid, pid = app["vid"], app["pid"]

    # Undiverted Back (0x0053) arrives on standard USB Mouse report (btn bit 0x08), zero HID++ report
    proc_native = subprocess.Popen(
        [str(observer_bin), vid, pid, "watch", "1.4", "divert-off"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    assert proc_native.stderr is not None
    assert "OBSERVER_READY" in proc_native.stderr.readline()
    r_dn, _ = _send_cmd(sess, "logi btn back down")
    assert isinstance(r_dn, dict) and r_dn["route"] == "native"
    time.sleep(0.05)
    r_up, _ = _send_cmd(sess, "logi btn back up")
    assert isinstance(r_up, dict) and r_up["route"] == "native"
    out_n, _ = proc_native.communicate(timeout=10)
    doc_n = json.loads(out_n)
    assert any(rep[0] == 0x08 for rep in doc_n["mouseReports"]), f"Native button 4 missing: {doc_n}"
    assert doc_n["logiReports"] == [], f"Unexpected HID++ report while undiverted: {doc_n}"

    # Physical USB scroll wheel burst (5 ticks * -2 = -10)
    proc_scroll = subprocess.Popen(
        [str(observer_bin), vid, pid, "watch", "1.4", "divert-off"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    assert proc_scroll.stderr is not None
    assert "OBSERVER_READY" in proc_scroll.stderr.readline()
    b_res, _ = _send_cmd(sess, "hid burst 5 -2 16")
    assert isinstance(b_res, dict) and b_res["count"] == 5
    out_s, _ = proc_scroll.communicate(timeout=10)
    doc_s = json.loads(out_s)
    wheel_sum = sum((rep[5] - 256 if rep[5] > 127 else rep[5]) for rep in doc_s["mouseReports"] if len(rep) >= 6)
    assert wheel_sum == -10, f"Expected wheel sum -10 over physical USB, got {wheel_sum}: {doc_s}"

    probe, _ = _send_cmd(sess, "?probe")
    assert isinstance(probe, dict) and probe.get("count", 0) >= 5
