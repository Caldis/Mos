"""Real macOS + ESP32-S3 closed-loop HIL verification suite (single & dual device).

Supports simultaneous attachment of both screened (e.g. Waveshare 1.85C 360x360)
and headless+LED (e.g. Waveshare ESP32-S3-Zero GPIO21 WS2812) bench devices.

- Community / zero-hardware safety: if no Mos ESP32-S3 HID bench is connected,
  every hardware test skips cleanly with an explicit fallback message — never
  blocking community contributors or CI runners without ESP32 hardware.
- Non-intrusive tests run safely on an active developer desktop (zero cursor
  movement, zero native mouse clicks, zero scroll wheel injection): they push
  live test progress (`bench state ...`) to the optional screen UI and RGB LED,
  isolate each board by factory MAC (`--serial`), verify real physical
  `kIOHIDTransportKey == "USB"`, Logitech HID++ 2.0 handshake, DPI & SmartShift
  hardware round-trips, diverted-only HID++ button chords, `0x41` slot hotplug,
  screen framebuffer 5-band progress rendering (on screened boards), and RGB LED
  state/breathing transitions (on headless LED boards).
- Multi-PID profile switching (`MOS_HIL_ALLOW_REENUM=1`) and desktop-active
  pointer/wheel/native-button injection (`MOS_HIL_ALLOW_DESKTOP=1`) are opt-in.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path

import pytest

BENCH_ROOT = Path(__file__).resolve().parents[1]
OBSERVER_SWIFT = BENCH_ROOT / "tests" / "macos_hid_observer.swift"
NO_HW_SKIP_MSG = (
    "No Mos ESP32-S3 HID bench connected; skipping physical HIL tests "
    "(optional for community contributors without ESP32 hardware — fall back to MosTests / mouse-input-qa.py)."
)


@dataclass(frozen=True)
class BenchTarget:
    name: str
    board: str
    role: str
    port: str
    mac: str
    ble_addr: str
    profile: str
    transport: str
    mounted: bool
    display: str
    has_display: bool
    has_led: bool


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


def _probe_port(port: str, *, name: str, board: str, role: str) -> BenchTarget | None:
    from esp_harness.core.console_session import ConsoleSession

    try:
        with ConsoleSession(port, baud=115200) as sess:
            resp = sess.send("?app", timeout=1.5)
        if not resp.ok:
            return None
        info = json.loads(resp.text)
        if not isinstance(info, dict) or info.get("app") != "mos-hid-bench":
            return None
        disp = str(info.get("display") or "0x0")
        return BenchTarget(
            name=name,
            board=board,
            role=role,
            port=port,
            mac=str(info.get("mac") or ""),
            ble_addr=str(info.get("ble_addr") or ""),
            profile=str(info.get("profile") or ""),
            transport=str(info.get("transport") or "usb"),
            mounted=bool(info.get("mounted", False)),
            display=disp,
            has_display=(disp != "0x0" and "x" in disp),
            has_led=bool(info.get("led", False)),
        )
    except Exception:
        return None


def _discover_targets(explicit_port: str | None = None) -> list[BenchTarget]:
    if sys.platform != "darwin":
        return []
    from esp_harness.core import hardware_registry, ports as ports_mod

    if explicit_port:
        t = _probe_port(explicit_port, name="explicit", board="explicit", role="explicit")
        return [t] if t else []

    filter_dev = (os.environ.get("MOS_HIL_DEVICE") or "all").strip()
    live_ports = ports_mod.list_all_ports()
    bindings = hardware_registry.list_bindings(BENCH_ROOT)
    seen_ports: set[str] = set()
    targets: list[BenchTarget] = []

    for b in bindings:
        if filter_dev not in ("", "all") and filter_dev not in (b.name, b.board, b.role):
            continue
        p = hardware_registry.match_live_port(b, live_ports, endpoint="console")
        if p and p not in seen_ports:
            seen_ports.add(p)
            t = _probe_port(p, name=b.name, board=b.board, role=b.role)
            if t is not None:
                targets.append(t)

    # Also auto-discover any attached Mos Bench USB device not yet in hardware.local.json.
    if filter_dev in ("", "all"):
        for pi in live_ports:
            if pi.port in seen_ports:
                continue
            is_mos_usb = (
                (pi.vid == 0x046D and pi.pid in (0xBEE0, 0xBEE1, 0xBEE2, 0xBEE3, 0xBEE4))
                or (pi.vid == 0x303A and pi.pid == 0x4004)
                or (bool(pi.product) and ("Mos Test Mouse" in str(pi.product) or "Mos Bench" in str(pi.product)))
            )
            if is_mos_usb:
                seen_ports.add(pi.port)
                t = _probe_port(pi.port, name=pi.serial_number or pi.port, board="auto", role="discovered")
                if t is not None:
                    targets.append(t)

    return targets


def _wait_device_ready(target_mac: str = "", timeout: float = 10.0):
    """Resolve and open persistent session after a profile-switch reboot."""
    from esp_harness.client import open_persistent_session
    from esp_harness.core import hardware_registry, ports as ports_mod

    norm_mac = hardware_registry.normalize_mac(target_mac) if target_mac else ""
    deadline = time.monotonic() + timeout
    last_err: Exception | None = None
    while time.monotonic() < deadline:
        for pi in ports_mod.list_all_ports():
            if norm_mac and hardware_registry.normalize_mac(pi.serial_number) != norm_mac:
                continue
            if not norm_mac and pi.tier not in ("A", "B") and pi.vid != 0x046D:
                continue
            try:
                sess = open_persistent_session(pi.port, baud=115200)
                reply, _ = _send_cmd(sess, "?app", timeout=2.0)
                if isinstance(reply, dict) and reply.get("app") == "mos-hid-bench":
                    if not norm_mac or hardware_registry.normalize_mac(reply.get("mac")) == norm_mac:
                        return sess, reply, pi.port
                sess.close()
            except Exception as exc:
                last_err = exc
        time.sleep(0.35)
    raise RuntimeError(f"ESP32 bench did not come back online within {timeout}s (last_err={last_err})")


def pytest_generate_tests(metafunc):
    if "bench_target" in metafunc.fixturenames:
        explicit = metafunc.config.getoption("--harness-port", default=None)
        targets = _discover_targets(explicit_port=explicit)
        if not targets:
            metafunc.parametrize(
                "bench_target",
                [pytest.param(None, marks=pytest.mark.skip(reason=NO_HW_SKIP_MSG), id="no-hardware")],
            )
        else:
            metafunc.parametrize("bench_target", targets, ids=[t.name for t in targets])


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


def _obs_cmd(observer_bin: Path, vid: str, pid: str, mac: str, *rest: str) -> list[str]:
    cmd = [str(observer_bin)]
    if mac:
        cmd += ["--serial", mac]
    cmd += [vid, pid, *rest]
    return cmd


def test_closed_loop_usb_bolt_hidpp_with_live_progress(
    observer_bin: Path,
    bench_target: BenchTarget,
):
    """Desktop-safe physical USB HID++ 2.0 closed-loop proof with live progress UI & LED feedback."""
    if bench_target.profile != "usb_bolt":
        pytest.skip(f"{bench_target.name} is running profile '{bench_target.profile}' (not usb_bolt)")
    from esp_harness.client import open_persistent_session
    from esp_harness.plugins import display_fb

    total_steps = 5
    step = 0
    running_sha = ""
    passed_sha = ""

    with open_persistent_session(bench_target.port, baud=115200) as sess:
        try:
            # Step 1: Confirm firmware identity & real USB transport via macOS IOHIDManager
            step = 1
            st1, _ = _send_cmd(sess, f"bench state running {step} {total_steps} ENUMERATE")
            assert isinstance(st1, dict) and st1["phase"] == "running" and st1["pct"] == 20

            app, _ = _send_cmd(sess, "?app")
            assert isinstance(app, dict) and app["app"] == "mos-hid-bench"
            assert app["profile"] == "usb_bolt", f"Expected usb_bolt profile on {bench_target.name}, got {app}"
            assert app["mounted"] is True
            vid, pid, mac = app["vid"], app["pid"], app["mac"]

            enum_proc = subprocess.run(
                _obs_cmd(observer_bin, vid, pid, mac, "enumerate"),
                capture_output=True,
                text=True,
                timeout=10,
            )
            assert enum_proc.returncode == 0, enum_proc.stdout + enum_proc.stderr
            enum_doc = json.loads(enum_proc.stdout)
            assert enum_doc["ok"] is True
            devices = enum_doc["devices"]
            assert devices and all(d["transport"] == "USB" for d in devices), devices
            assert all(d["serial"].upper() == mac.upper() for d in devices), devices
            usage_pages = {d["usagePage"] for d in devices}
            assert "0x0001" in usage_pages and "0xFF43" in usage_pages, devices
            mouse_dev = next((d for d in devices if d["usagePage"] == "0x0001" and d["usage"] == "0x0002"), None)
            logi_dev = next((d for d in devices if d["usagePage"] == "0xFF43"), None)
            assert mouse_dev is not None and mouse_dev["hasMouseCollection"] is True, devices
            assert any(p["usagePage"] == "0x0001" and p["usage"] == "0x0002" for p in mouse_dev["deviceUsagePairs"]), mouse_dev
            assert logi_dev is not None and logi_dev["hasMouseCollection"] is False, devices
            assert any(p["usagePage"] == "0xFF43" for p in logi_dev["deviceUsagePairs"]), logi_dev

            # Step 2: Real USB IOHIDDeviceSetReport HID++ 2.0 handshake (Ping, GetFeature, ControlCount, DPI, Divert)
            step = 2
            _send_cmd(sess, f"bench state running {step} {total_steps} HANDSHAKE")
            sess.drain_events()
            hs_proc = subprocess.run(
                _obs_cmd(observer_bin, vid, pid, mac, "handshake"),
                capture_output=True,
                text=True,
                timeout=15,
            )
            assert hs_proc.returncode == 0, hs_proc.stdout + hs_proc.stderr
            hs_doc = json.loads(hs_proc.stdout)
            assert hs_doc["ok"] is True and hs_doc["transports"] == ["USB"]

            time.sleep(0.2)
            console_evts = [e.text for e in sess.drain_events() if e.kind == "evt"]
            assert any("logi_dpi" in e and "dpi=1600" in e for e in console_evts), console_evts
            assert any("logi_divert" in e and "0x0053" in e and "diverted=1" in e for e in console_evts), console_evts

            # Step 3: Diverted Back + SmartShift chord arrives on Vendor HID++ 0x11 ONLY (zero native leakage!)
            step = 3
            _send_cmd(sess, f"bench state running {step} {total_steps} DIVERT CHORD")
            proc_div = subprocess.Popen(
                _obs_cmd(observer_bin, vid, pid, mac, "watch", "1.4", "divert-on"),
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            assert proc_div.stderr is not None
            assert "OBSERVER_READY" in proc_div.stderr.readline()
            r1, _ = _send_cmd(sess, "logi btn back down")
            r2, _ = _send_cmd(sess, "logi btn smartshift down")
            r3, _ = _send_cmd(sess, "logi btn back up")
            r4, _ = _send_cmd(sess, "logi btn smartshift up")
            assert all(isinstance(r, dict) and r["route"] == "hidpp" for r in (r1, r2, r3, r4))
            out_d, _ = proc_div.communicate(timeout=10)
            doc_d = json.loads(out_d)
            assert doc_d["mouseReports"] == [], f"Diverted keys leaked into native Mouse report: {doc_d}"
            assert len(doc_d["logiReports"]) == 4, doc_d
            assert "00 53 00 C4" in doc_d["logiReports"][1], doc_d["logiReports"]

            # Step 4: Real 0x41 slot disconnect (clears divert) + reconnect over physical USB HID++
            step = 4
            _send_cmd(sess, f"bench state running {step} {total_steps} SLOT HOTPLUG")
            proc_slot = subprocess.Popen(
                _obs_cmd(observer_bin, vid, pid, mac, "watch", "1.2", ""),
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

            # Step 5: Verify board-specific UI / LED telemetry before finalizing PASS
            step = 5
            _send_cmd(sess, f"bench state running {step} {total_steps} UI LED CHECK")
            time.sleep(0.35)
            bs_run, _ = _send_cmd(sess, "bench status")
            assert isinstance(bs_run, dict) and bs_run["phase"] == "running" and bs_run["step"] == 5

            if bench_target.has_led:
                # Headless ESP32-S3-Zero: verify smoothstep breathing blue during RUNNING, plus WARN & FAIL transitions
                assert bs_run["led_available"] is True
                assert bs_run["led_state"] == "running"
                assert bs_run["led_breathe_levels"] >= 2, f"Expected breathing blue transitions: {bs_run}"
                t_before = bs_run["led_transitions"]

                st_warn, _ = _send_cmd(sess, "bench state warn 5 5 QUIRK CHECK")
                assert isinstance(st_warn, dict) and st_warn["led_state"] == "warn"
                st_fail, _ = _send_cmd(sess, "bench state fail 5 5 FAIL CHECK")
                assert isinstance(st_fail, dict) and st_fail["led_state"] == "fail" and st_fail["led_rgb"] == "0x100000"

                bs_after, _ = _send_cmd(sess, "bench status")
                assert isinstance(bs_after, dict) and bs_after["led_transitions"] > t_before

            if not bench_target.has_display:
                # Headless board must reject ?dump cleanly without crashing or dropping serial
                sess.drain_events()
                sess.write_line("?dump w=180")
                got_err = False
                deadline = time.monotonic() + 2.0
                while time.monotonic() < deadline and not got_err:
                    for ev in sess.iter_events(timeout=0.3):
                        if ev.kind == "err":
                            got_err = True
                            break
                assert got_err, "Headless board should return ERR for ?dump"

            st_pass, _ = _send_cmd(sess, f"bench state pass {total_steps} {total_steps} ALL PASS")
            assert isinstance(st_pass, dict) and st_pass["phase"] == "pass" and st_pass["pct"] == 100
            if bench_target.has_led:
                assert st_pass["led_state"] == "pass" and st_pass["led_rgb"] == "0x000E00"
        except Exception:
            try:
                _send_cmd(sess, f"bench state fail {step} {total_steps} STEP {step} FAIL")
            except Exception:
                pass
            raise

    # Screened device post-session live framebuffer capture & visual progress verification (Rule 8)
    if bench_target.has_display:
        # 1. Capture PASS 5/5 state
        pass_png = BENCH_ROOT / ".harness" / f"{bench_target.name}_pass.png"
        res_pass = display_fb.capture_framebuffer_png(
            port=bench_target.port,
            out_path=pass_png,
            size=180,
            lock_root=BENCH_ROOT,
        )
        assert res_pass["truncated"] is False
        assert res_pass["diagnostics"]["horizontal_band_count"] == 5, res_pass["diagnostics"]
        passed_sha = res_pass["sha256"]

        # 2. Switch briefly to RUNNING 3/5 60% and capture mid-progress screen, then restore PASS 5/5
        with open_persistent_session(bench_target.port, baud=115200) as sess:
            _send_cmd(sess, "bench state running 3 5 DIVERT CHORD")
        time.sleep(0.25)
        run_png = BENCH_ROOT / ".harness" / f"{bench_target.name}_running.png"
        res_run = display_fb.capture_framebuffer_png(
            port=bench_target.port,
            out_path=run_png,
            size=180,
            lock_root=BENCH_ROOT,
        )
        assert res_run["truncated"] is False
        assert res_run["diagnostics"]["horizontal_band_count"] == 5, res_run["diagnostics"]
        running_sha = res_run["sha256"]
        assert running_sha != passed_sha, "Progress display PNG did not change between RUNNING 3/5 and PASS 5/5"

        with open_persistent_session(bench_target.port, baud=115200) as sess:
            _send_cmd(sess, f"bench state pass {total_steps} {total_steps} ALL PASS")
        time.sleep(0.25)
        display_fb.capture_framebuffer_png(
            port=bench_target.port,
            out_path=BENCH_ROOT / ".harness" / "device_screen.png",
            size=180,
            lock_root=BENCH_ROOT,
        )


def test_closed_loop_usb_mouse_standard_hid_with_live_progress(
    observer_bin: Path,
    bench_target: BenchTarget,
):
    """Desktop-safe physical non-Logitech wired USB mouse proof (`usb_mouse`, VID=0x303A PID=0x4004)."""
    if bench_target.profile != "usb_mouse":
        pytest.skip(f"{bench_target.name} is running profile '{bench_target.profile}' (not usb_mouse)")
    from esp_harness.client import open_persistent_session

    total_steps = 3
    step = 0
    with open_persistent_session(bench_target.port, baud=115200) as sess:
        try:
            # Step 1: Confirm standard non-Logi wired USB mouse identity
            step = 1
            st1, _ = _send_cmd(sess, f"bench state running {step} {total_steps} STD USB ENUM")
            assert isinstance(st1, dict) and st1["phase"] == "running" and st1["pct"] == 33

            app, _ = _send_cmd(sess, "?app")
            assert isinstance(app, dict) and app["app"] == "mos-hid-bench"
            assert app["profile"] == "usb_mouse" and app["transport"] == "usb"
            assert app["vid"] == "0x303A" and app["pid"] == "0x4004"
            assert app["mounted"] is True

            # Step 2: Verify real macOS USB Mouse enumeration with ZERO Logitech Vendor HID++ interfaces
            step = 2
            _send_cmd(sess, f"bench state running {step} {total_steps} STD HID CHECK")
            enum_proc = subprocess.run(
                _obs_cmd(observer_bin, app["vid"], app["pid"], app["mac"], "enumerate"),
                capture_output=True,
                text=True,
                timeout=10,
            )
            assert enum_proc.returncode == 0, enum_proc.stdout + enum_proc.stderr
            enum_doc = json.loads(enum_proc.stdout)
            assert enum_doc.get("enumerated") is True, enum_doc
            devices = enum_doc["devices"]
            assert devices and all(d["transport"] == "USB" for d in devices), devices
            assert all(d["vendorId"] == "0x303A" and d["productId"] == "0x4004" for d in devices), devices
            assert any(
                d["usagePage"] == "0x0001" and d["usage"] == "0x0002" and d["hasMouseCollection"] is True
                for d in devices
            ), devices
            assert not any(d["usagePage"] in ("0xFF43", "0xFF00") for d in devices), (
                f"Standard non-Logi usb_mouse must not expose Logitech Vendor HID++ pages: {devices}"
            )

            # Step 3: Verify LED/telemetry responsiveness and finalize PASS green
            step = 3
            _send_cmd(sess, f"bench state running {step} {total_steps} STD UI CHECK")
            time.sleep(0.3)
            bs_run, _ = _send_cmd(sess, "bench status")
            assert isinstance(bs_run, dict) and bs_run["phase"] == "running" and bs_run["step"] == 3
            if bench_target.has_led:
                assert bs_run["led_available"] is True and bs_run["led_state"] == "running"
                assert bs_run["led_breathe_levels"] >= 2, bs_run

            st_pass, _ = _send_cmd(sess, f"bench state pass {total_steps} {total_steps} STD PASS")
            assert isinstance(st_pass, dict) and st_pass["phase"] == "pass" and st_pass["pct"] == 100
            if bench_target.has_led:
                assert st_pass["led_state"] == "pass" and st_pass["led_rgb"] == "0x000E00"
        except Exception:
            try:
                _send_cmd(sess, f"bench state fail {step} {total_steps} STEP {step} FAIL")
            except Exception:
                pass
            raise


def test_closed_loop_ble_hidpp_with_live_progress(
    observer_bin: Path,
    bench_target: BenchTarget,
):
    """Desktop-safe physical Bluetooth Low Energy HID++ 2.0 closed-loop proof (ble_logi / ble_logi_kbd M720)."""
    if bench_target.transport != "ble":
        pytest.skip(f"{bench_target.name} is running USB profile '{bench_target.profile}' (covered by USB closed-loop test)")
    from esp_harness.client import open_persistent_session

    total_steps = 4
    step = 0
    with open_persistent_session(bench_target.port, baud=115200) as sess:
        app, _ = _send_cmd(sess, "?app")
        assert isinstance(app, dict) and app["app"] == "mos-hid-bench"
        assert app["transport"] == "ble"
        assert app["profile"] in ("ble_logi", "ble_logi_kbd"), app
        ble_addr = str(app.get("ble_addr") or "")
        assert len(ble_addr) == 17 and (int(ble_addr[:2], 16) & 0xC0) == 0xC0, f"Expected valid static random BLE addr: {app}"

        if not app.get("mounted"):
            if bench_target.has_led:
                bs_wait, _ = _send_cmd(sess, "bench status")
                assert isinstance(bs_wait, dict) and bs_wait["led_state"] in ("boot", "waiting"), bs_wait
            pytest.skip(
                f"BLE bench '{bench_target.name}' ({app['profile']}, addr={ble_addr}) is advertising and waiting for "
                f"one-time macOS Bluetooth pairing (System Settings -> Bluetooth -> Connect '{app['profile']}'). "
                "Once bonded once, NVS preserves keys for unattended auto-reconnect."
            )

        vid, pid, mac = app["vid"], app["pid"], app["mac"]
        serial_tokens = ",".join(t for t in (mac, ble_addr) if t)
        try:
            # Step 1: Real macOS Bluetooth Low Energy enumeration & DeviceUsagePairs morphology check
            step = 1
            st1, _ = _send_cmd(sess, f"bench state running {step} {total_steps} BLE ENUM")
            assert isinstance(st1, dict) and st1["phase"] == "running" and st1["pct"] == 25

            enum_proc = subprocess.run(
                _obs_cmd(observer_bin, vid, pid, serial_tokens, "enumerate"),
                capture_output=True,
                text=True,
                timeout=12,
            )
            assert enum_proc.returncode == 0, enum_proc.stdout + enum_proc.stderr
            enum_doc = json.loads(enum_proc.stdout)
            assert enum_doc.get("enumerated") is True, enum_doc
            devices = enum_doc["devices"]
            assert devices and all("bluetooth" in d["transport"].lower() for d in devices), devices

            if app["profile"] == "ble_logi_kbd":
                # M720 / MX Master 3 composite BLE mouse: Keyboard primary + Mouse collection in DeviceUsagePairs
                m720_dev = next((d for d in devices if d["usagePage"] == "0x0001" and d["usage"] == "0x0006"), None)
                assert m720_dev is not None, f"Expected Keyboard primary collection on ble_logi_kbd: {devices}"
                assert m720_dev["hasMouseCollection"] is True, m720_dev
                assert any(p["usagePage"] == "0xFF43" for p in m720_dev["deviceUsagePairs"]), m720_dev
            else:
                mouse_dev = next((d for d in devices if d["usagePage"] == "0x0001" and d["usage"] == "0x0002"), None)
                assert mouse_dev is not None and mouse_dev["hasMouseCollection"] is True, devices

            if not enum_doc.get("openPermitted"):
                _send_cmd(sess, f"bench state warn {step} {total_steps} NEED INPUT MON")
                pytest.skip(
                    f"BLE device '{bench_target.name}' enumerated over real Bluetooth Low Energy with valid "
                    f"DeviceUsagePairs, but IOHIDDeviceOpen returned openRc={enum_doc.get('openRc')} "
                    "(grant Input Monitoring TCC to the invoking terminal / Mos Debug.app to run BLE GATT HID++ writes)."
                )

            # Step 2: Real over-the-air BLE IOHIDDeviceSetReport HID++ 2.0 handshake (devIdx=0xFF)
            step = 2
            _send_cmd(sess, f"bench state running {step} {total_steps} BLE HANDSHAKE")
            sess.drain_events()
            hs_proc = subprocess.run(
                _obs_cmd(observer_bin, vid, pid, serial_tokens, "handshake"),
                capture_output=True,
                text=True,
                timeout=20,
            )
            assert hs_proc.returncode == 0, hs_proc.stdout + hs_proc.stderr
            hs_doc = json.loads(hs_proc.stdout)
            assert hs_doc["ok"] is True and any("bluetooth" in t.lower() for t in hs_doc["transports"]), hs_doc

            time.sleep(0.25)
            console_evts = [e.text for e in sess.drain_events() if e.kind == "evt"]
            assert any("logi_dpi" in e and "dpi=1600" in e for e in console_evts), console_evts
            assert any("logi_divert" in e and "0x0053" in e and "diverted=1" in e for e in console_evts), console_evts

            # Step 3: Diverted Back + SmartShift chord over real BLE HID++ 0x11 ONLY (zero native leakage)
            step = 3
            _send_cmd(sess, f"bench state running {step} {total_steps} BLE DIVERT")
            proc_div = subprocess.Popen(
                _obs_cmd(observer_bin, vid, pid, serial_tokens, "watch", "1.6", "divert-on"),
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            assert proc_div.stderr is not None
            assert "OBSERVER_READY" in proc_div.stderr.readline()
            r1, _ = _send_cmd(sess, "logi btn back down")
            r2, _ = _send_cmd(sess, "logi btn smartshift down")
            r3, _ = _send_cmd(sess, "logi btn back up")
            r4, _ = _send_cmd(sess, "logi btn smartshift up")
            assert all(isinstance(r, dict) and r["route"] == "hidpp" for r in (r1, r2, r3, r4))
            out_d, _ = proc_div.communicate(timeout=12)
            doc_d = json.loads(out_d)
            assert doc_d["mouseReports"] == [], f"Diverted BLE keys leaked into native Mouse report: {doc_d}"
            assert len(doc_d["logiReports"]) == 4, doc_d
            assert "00 53 00 C4" in doc_d["logiReports"][1], doc_d["logiReports"]

            # Step 4: Verify LED/UI telemetry & finalize PASS
            step = 4
            _send_cmd(sess, f"bench state running {step} {total_steps} BLE UI CHECK")
            time.sleep(0.35)
            bs_run, _ = _send_cmd(sess, "bench status")
            assert isinstance(bs_run, dict) and bs_run["phase"] == "running" and bs_run["step"] == 4
            if bench_target.has_led:
                assert bs_run["led_available"] is True and bs_run["led_state"] == "running"
                assert bs_run["led_breathe_levels"] >= 2, bs_run

            st_pass, _ = _send_cmd(sess, f"bench state pass {total_steps} {total_steps} BLE PASS")
            assert isinstance(st_pass, dict) and st_pass["phase"] == "pass" and st_pass["pct"] == 100
            if bench_target.has_led:
                assert st_pass["led_state"] == "pass" and st_pass["led_rgb"] == "0x000E00"
        except Exception:
            try:
                _send_cmd(sess, f"bench state fail {step} {total_steps} STEP {step} FAIL")
            except Exception:
                pass
            raise


def test_multi_device_coexistence(request, observer_bin: Path):
    """When >= 2 ESP32 bench boards are attached (any mix of screened/headless, USB/BLE), prove simultaneous macOS coexistence."""
    explicit = request.config.getoption("--harness-port", default=None)
    targets = _discover_targets(explicit_port=explicit)
    if len(targets) < 2:
        pytest.skip(f"Requires >= 2 simultaneous ESP32 bench devices (detected {len(targets)})")

    # Prove macOS enumerates ALL attached boards simultaneously (dual-USB, dual-BLE, or USB + bonded BLE)
    # with distinct factory MACs and expected physical transports. Screens remain strictly optional.
    pid_by_profile = {
        "usb_mouse": ("0x303A", "0x4004"),
        "usb_bolt": ("0x046D", "0xBEE2"),
        "usb_unifying": ("0x046D", "0xBEE1"),
        "ble_mouse": ("0x303A", "0x4005"),
        "ble_logi": ("0x046D", "0xBEE3"),
        "ble_logi_kbd": ("0x046D", "0xBEE4"),
    }
    macs_seen: set[str] = set()
    for t in targets:
        if t.transport == "ble" and not t.mounted:
            macs_seen.add(t.mac.upper())
            continue
        vid, pid = pid_by_profile.get(t.profile, ("0x046D", "0xBEE2"))
        serial_tokens = ",".join(x for x in (t.mac, t.ble_addr) if x)
        proc = subprocess.run(
            _obs_cmd(observer_bin, vid, pid, serial_tokens, "enumerate"),
            capture_output=True,
            text=True,
            timeout=10,
        )
        assert proc.returncode == 0, proc.stdout + proc.stderr
        doc = json.loads(proc.stdout)
        assert doc.get("enumerated") is True, doc
        expected_transport = "bluetooth" if t.transport == "ble" else "usb"
        assert all(expected_transport in d["transport"].lower() for d in doc["devices"]), doc
        macs_seen.add(t.mac.upper())
    assert len(macs_seen) == len(targets)


@pytest.mark.skipif(
    os.environ.get("MOS_HIL_ALLOW_REENUM") != "1",
    reason="Set MOS_HIL_ALLOW_REENUM=1 (with macOS Allow accessories -> Always) to run multi-VID/PID profile-switch re-enumeration tests",
)
def test_closed_loop_profile_switching_unifying_and_ble_logi(observer_bin: Path, bench_target: BenchTarget):
    """Switch live hardware across usb_unifying (0xFF00), ble_logi (USB-JTAG + NimBLE), and back to usb_bolt."""
    sess, app, _ = _wait_device_ready(target_mac=bench_target.mac, timeout=8.0)
    try:
        _send_cmd(sess, "profile set usb_unifying")
    finally:
        sess.close()

    time.sleep(1.5)
    sess, app, _ = _wait_device_ready(target_mac=bench_target.mac, timeout=10.0)
    try:
        assert app["profile"] == "usb_unifying" and app["pid"] == "0xBEE1" and app["mounted"] is True
        enum_u = subprocess.run(
            _obs_cmd(observer_bin, "0x046D", "0xBEE1", bench_target.mac, "enumerate"),
            capture_output=True,
            text=True,
            timeout=10,
        )
        assert enum_u.returncode == 0, enum_u.stdout + enum_u.stderr
        doc_u = json.loads(enum_u.stdout)
        assert any(d["usagePage"] == "0xFF00" and d["transport"] == "USB" for d in doc_u["devices"]), doc_u
        _send_cmd(sess, "profile set ble_logi")
    finally:
        sess.close()

    time.sleep(1.5)
    sess, app, _ = _wait_device_ready(target_mac=bench_target.mac, timeout=10.0)
    try:
        assert app["profile"] == "ble_logi" and app["transport"] == "ble" and app["vid"] == "0x046D"
        _send_cmd(sess, "profile set ble_logi_kbd")
    finally:
        sess.close()

    time.sleep(1.5)
    sess, app, _ = _wait_device_ready(target_mac=bench_target.mac, timeout=10.0)
    try:
        assert app["profile"] == "ble_logi_kbd" and app["transport"] == "ble" and app["vid"] == "0x046D" and app["pid"] == "0xBEE4"
        _send_cmd(sess, "profile set usb_bolt")
    finally:
        sess.close()

    time.sleep(1.5)
    sess, app, _ = _wait_device_ready(target_mac=bench_target.mac, timeout=10.0)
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
    bench_target: BenchTarget,
):
    """Opt-in desktop-active proof: undiverted Back button (0x08) + physical USB scroll wheel burst."""
    from esp_harness.client import open_persistent_session

    with open_persistent_session(bench_target.port, baud=115200) as sess:
        app, _ = _send_cmd(sess, "?app")
        assert isinstance(app, dict) and app["profile"] == "usb_bolt"
        vid, pid, mac = app["vid"], app["pid"], app["mac"]

        proc_native = subprocess.Popen(
            _obs_cmd(observer_bin, vid, pid, mac, "watch", "1.4", "divert-off"),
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

        proc_scroll = subprocess.Popen(
            _obs_cmd(observer_bin, vid, pid, mac, "watch", "1.4", "divert-off"),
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
