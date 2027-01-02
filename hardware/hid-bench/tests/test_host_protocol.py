"""Zero-hardware host protocol tests for Mos HID Bench (`logi_hidpp.c`, `bench_config.c`, local plugin)."""
from __future__ import annotations

import argparse
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

BENCH_ROOT = Path(__file__).resolve().parents[1]
MAIN_DIR = BENCH_ROOT / "main"


def test_harness_config_is_headless_with_mos_plugin():
    from esp_harness.core.config import load_config
    from esp_harness.core.plugins import discover_plugins

    cfg = load_config(BENCH_ROOT)
    assert cfg is not None
    assert cfg.name == "mos-hid-bench"
    assert cfg.is_headless() is True
    assert cfg.has_capability("usb-hid")
    assert cfg.has_capability("mos-hidpp")
    assert not cfg.has_capability("display-lvgl")

    plugins = {p.plugin_id: p for p in discover_plugins(cfg)}
    assert "mos-hidpp" in plugins
    assert "usb-hid" in plugins


def test_local_mos_hidpp_plugin_command_formatting():
    sys.path.insert(0, str(BENCH_ROOT / "plugins" / "mos-hidpp"))
    import plugin as mos_plugin

    assert mos_plugin.build_bench_command(argparse.Namespace(bench_sub="status")) == "?app"
    assert mos_plugin.build_bench_command(argparse.Namespace(bench_sub="bench-status")) == "bench status"
    assert (
        mos_plugin.build_bench_command(argparse.Namespace(bench_sub="state", phase="running", rest=["3", "5", "DIVERT"]))
        == "bench state running 3 5 DIVERT"
    )
    assert mos_plugin.build_bench_command(argparse.Namespace(bench_sub="reset")) == "bench reset"
    assert (
        mos_plugin.build_bench_command(argparse.Namespace(bench_sub="profile", name="ble_logi", no_reboot=False))
        == "profile set ble_logi"
    )
    assert (
        mos_plugin.build_bench_command(argparse.Namespace(bench_sub="profile", name="ble_logi_kbd", no_reboot=False))
        == "profile set ble_logi_kbd"
    )
    assert "ble_logi_kbd" in mos_plugin.PROFILES
    assert (
        mos_plugin.build_bench_command(argparse.Namespace(bench_sub="pid", value="0xC548", no_reboot=True))
        == "profile pid 0xC548 no-reboot"
    )
    assert mos_plugin.build_bench_command(argparse.Namespace(bench_sub="bootloader")) == "?bootloader"
    assert (
        mos_plugin.build_bench_command(argparse.Namespace(bench_sub="logi", rest=["btn", "back", "down"]))
        == "logi btn back down"
    )


def test_logi_hidpp_c_state_machine_full_protocol_and_dual_channel(tmp_path: Path):
    """Compile and run `main/logi_hidpp.c` + `main/bench_config.c` natively on host with -Wall -Wextra."""
    cc = shutil.which("clang") or shutil.which("gcc") or shutil.which("cc")
    if cc is None:
        pytest.skip("No host C compiler available")

    driver = tmp_path / "test_logi_hidpp.c"
    driver.write_text(
        r'''
#include <stdio.h>
#include <string.h>
#include "bench_config.h"
#include "logi_hidpp.h"

static int s_divert_events = 0;
static uint16_t s_last_dpi = 0;
static uint8_t s_last_shift = 0;

static void on_divert(void *ctx, uint8_t dev, uint16_t cid, bool div) {
    (void)ctx; (void)dev; (void)cid; (void)div;
    s_divert_events++;
}
static void on_dpi(void *ctx, uint8_t dev, uint16_t dpi) {
    (void)ctx; (void)dev;
    s_last_dpi = dpi;
}
static void on_shift(void *ctx, uint8_t dev, uint8_t mode) {
    (void)ctx; (void)dev;
    s_last_shift = mode;
}

int main(void) {
    /* 1. Verify profile catalog & safe default PIDs */
    bench_profile_t p;
    if (!bench_profile_parse("usb_bolt", &p) || p != BENCH_PROFILE_USB_BOLT) return 1;
    if (bench_profile_vendor_id(p) != 0x046Du) return 2;
    if (bench_profile_default_pid(p) != 0xBEE2u) return 3;
    if (!bench_profile_parse("ble_logi_kbd", &p) || p != BENCH_PROFILE_BLE_LOGI_KBD) return 4;
    if (!bench_profile_is_ble(p) || !bench_profile_is_logi(p)) return 5;
    if (bench_profile_vendor_id(p) != 0x046Du || bench_profile_default_pid(p) != 0xBEE4u) return 6;
    if (!bench_profile_parse("m720", &p) || p != BENCH_PROFILE_BLE_LOGI_KBD) return 7;

    /* 1b. Deterministic chip-unique per-profile BLE Static Random Address derivation */
    const uint8_t mac_a[6] = {0xD4, 0x05, 0x92, 0x40, 0xA5, 0x70};
    const uint8_t mac_b[6] = {0xB8, 0x1F, 0x3F, 0xCF, 0x86, 0xF4};
    uint8_t addr_logi[6], addr_kbd[6], addr_kbd2[6], addr_salt1[6], addr_board_b[6];
    bench_ble_derive_static_addr(mac_a, BENCH_PROFILE_BLE_LOGI, 0, addr_logi);
    bench_ble_derive_static_addr(mac_a, BENCH_PROFILE_BLE_LOGI_KBD, 0, addr_kbd);
    bench_ble_derive_static_addr(mac_a, BENCH_PROFILE_BLE_LOGI_KBD, 0, addr_kbd2);
    bench_ble_derive_static_addr(mac_a, BENCH_PROFILE_BLE_LOGI_KBD, 1, addr_salt1);
    bench_ble_derive_static_addr(mac_b, BENCH_PROFILE_BLE_LOGI_KBD, 0, addr_board_b);
    if ((addr_logi[5] & 0xC0u) != 0xC0u || (addr_kbd[5] & 0xC0u) != 0xC0u) return 41;
    if (memcmp(addr_kbd, addr_kbd2, 6) != 0) return 42;
    if (memcmp(addr_logi, addr_kbd, 6) == 0) return 43;
    if (memcmp(addr_kbd, addr_salt1, 6) == 0) return 44;
    if (memcmp(addr_kbd, addr_board_b, 6) == 0) return 45;
    char addr_str[20];
    bench_ble_format_addr_le(addr_kbd, addr_str, sizeof(addr_str));
    if (strlen(addr_str) != 17 || addr_str[2] != ':' || addr_str[14] != ':') return 46;

    /* 2. Receiver mode handshake + 0xB5 + IRoot + REPROG + DPI + SmartShift */
    logi_hidpp_state_t st;
    logi_hidpp_init(&st, LOGI_MODE_RECEIVER);
    logi_hidpp_hooks_t hooks = { .on_divert = on_divert, .on_dpi = on_dpi, .on_smartshift = on_shift };
    logi_hidpp_set_hooks(&st, &hooks);

    uint8_t reply[24];
    size_t rlen = 0;

    /* Receiver 0xB5 slot 1 pairing info (legacy single-byte + Mos two-byte [entityIdx, 0x20/0x40]) */
    uint8_t req_b5[7] = {0x10, 0xFF, 0x83, 0xB5, 0x20, 0x00, 0x00};
    if (!logi_hidpp_handle_rx(&st, req_b5, sizeof(req_b5), reply, &rlen) || rlen != 20) return 10;
    if (reply[6] != 0xB0 || reply[7] != 0x37 || reply[10] != 0x02) return 11;
    uint8_t req_b5_mos[20] = {0x11, 0xFF, 0x83, 0xB5, 0x00, 0x20};
    if (!logi_hidpp_handle_rx(&st, req_b5_mos, sizeof(req_b5_mos), reply, &rlen) || rlen != 20) return 31;
    if (reply[4] != 0x00 || reply[5] != 0x20 || reply[8] != 0xB0 || reply[9] != 0x37 || reply[10] != 0x02) return 32;
    uint8_t req_b5_name[20] = {0x11, 0xFF, 0x83, 0xB5, 0x00, 0x40};
    if (!logi_hidpp_handle_rx(&st, req_b5_name, sizeof(req_b5_name), reply, &rlen) || rlen != 20) return 33;
    if (reply[4] != 0x00 || reply[5] != 0x40 || reply[6] != 11 || memcmp(&reply[7], "Bench MX 3S", 11) != 0) return 34;

    /* Offline slot 2 ping -> HID++ 1.0 UnknownDevice (0x08) */
    uint8_t req_ping2[7] = {0x10, 0x02, 0x00, 0x1A, 0x00, 0x00, 0x02};
    if (!logi_hidpp_handle_rx(&st, req_ping2, sizeof(req_ping2), reply, &rlen) || reply[2] != 0x8F || reply[5] != 0x08) return 12;

    /* Online slot 1 ping -> HID++ 4.5 */
    uint8_t req_ping1[7] = {0x10, 0x01, 0x00, 0x1A, 0x00, 0x00, 0x42};
    if (!logi_hidpp_handle_rx(&st, req_ping1, sizeof(req_ping1), reply, &rlen) || reply[4] != 4 || reply[5] != 5 || reply[6] != 0x42) return 13;

    /* GetFeature REPROG_V4 (0x1B04) -> 0x0A */
    uint8_t req_gf[20] = {0x11, 0x01, 0x00, 0x01, 0x1B, 0x04};
    if (!logi_hidpp_handle_rx(&st, req_gf, sizeof(req_gf), reply, &rlen) || reply[4] != LOGI_FEAT_IDX_REPROG_V4) return 14;

    /* Undiverted Back (0x0053) routes via NATIVE mouse button bit 0x08 */
    logi_btn_action_t act;
    if (!logi_hidpp_set_button(&st, 1, 0x0053u, true, &act)) return 15;
    if (act.route != LOGI_BTN_ROUTE_NATIVE || act.native_buttons_mask != 0x08u) return 16;
    if (!logi_hidpp_set_button(&st, 1, 0x0053u, false, &act) || act.native_buttons_mask != 0x00u) return 17;

    /* Divert Back (0x0053) + SmartShift (0x00C4) via SetControlReporting */
    uint8_t req_div_back[20] = {0x11, 0x01, LOGI_FEAT_IDX_REPROG_V4, 0x31, 0x00, 0x53, 0x03};
    uint8_t req_div_ss[20]   = {0x11, 0x01, LOGI_FEAT_IDX_REPROG_V4, 0x31, 0x00, 0xC4, 0x03};
    if (!logi_hidpp_handle_rx(&st, req_div_back, sizeof(req_div_back), reply, &rlen)) return 18;
    if (!logi_hidpp_handle_rx(&st, req_div_ss, sizeof(req_div_ss), reply, &rlen)) return 19;
    if (s_divert_events != 2) return 20;

    /* Diverted Back + SmartShift overlapping chord routes via HID++ 0x11 report */
    if (!logi_hidpp_set_button(&st, 1, 0x0053u, true, &act) || act.route != LOGI_BTN_ROUTE_HIDPP) return 21;
    if (act.hidpp_report[4] != 0x00 || act.hidpp_report[5] != 0x53) return 22;
    if (!logi_hidpp_set_button(&st, 1, 0x00C4u, true, &act) || act.route != LOGI_BTN_ROUTE_HIDPP) return 23;
    if (act.hidpp_report[6] != 0x00 || act.hidpp_report[7] != 0xC4) return 24;
    if (!logi_hidpp_set_button(&st, 1, 0x0053u, false, &act) || act.hidpp_report[4] != 0x00 || act.hidpp_report[5] != 0xC4) return 25;

    /* DPI + SmartShift capabilities & set round-trip */
    uint8_t req_dpi[20] = {0x11, 0x01, LOGI_FEAT_IDX_DPI, 0x31, 0x00, 0x06, 0x40}; /* 1600 */
    if (!logi_hidpp_handle_rx(&st, req_dpi, sizeof(req_dpi), reply, &rlen) || s_last_dpi != 1600u) return 26;
    uint8_t req_ss_cap[20] = {0x11, 0x01, LOGI_FEAT_IDX_SMARTSHIFT, 0x01}; /* getCapabilities */
    if (!logi_hidpp_handle_rx(&st, req_ss_cap, sizeof(req_ss_cap), reply, &rlen) || (reply[4] & 0x01) == 0) return 35;
    uint8_t req_ss[20] = {0x11, 0x01, LOGI_FEAT_IDX_SMARTSHIFT, 0x21, 0x01}; /* freewheel */
    if (!logi_hidpp_handle_rx(&st, req_ss, sizeof(req_ss), reply, &rlen) || s_last_shift != 1u) return 27;

    /* Disconnect slot 1 emits 0x41 bit6=1 and clears volatile divert state */
    uint8_t notif[7];
    size_t nlen = 0;
    if (!logi_hidpp_set_slot_online(&st, 1, false, notif, &nlen) || nlen != 7 || notif[2] != 0x41 || (notif[4] & 0x40) == 0) return 28;
    if (logi_hidpp_is_diverted(&st, 1, 0x0053u)) return 29;

    /* Fault injection: quirk_b5_fail */
    st.quirk_b5_fail = true;
    if (!logi_hidpp_handle_rx(&st, req_b5, sizeof(req_b5), reply, &rlen) || reply[2] != 0x8F || reply[5] != 0x02) return 30;

    /* 3. BLE Direct mode (ble_logi / ble_logi_kbd M720) handshake + divert + chord on devIdx=0xFF */
    logi_hidpp_state_t ble;
    logi_hidpp_init(&ble, LOGI_MODE_BLE_DIRECT);
    uint8_t ble_ping[20] = {0x11, 0xFF, 0x00, 0x11, 0x00, 0x00, 0xA5};
    if (!logi_hidpp_handle_rx(&ble, ble_ping, sizeof(ble_ping), reply, &rlen) || reply[1] != 0xFF || reply[4] != 4 || reply[6] != 0xA5) return 36;
    uint8_t ble_div_gest[20] = {0x11, 0xFF, LOGI_FEAT_IDX_REPROG_V4, 0x31, 0x00, 0xD7, 0x03};
    if (!logi_hidpp_handle_rx(&ble, ble_div_gest, sizeof(ble_div_gest), reply, &rlen)) return 37;
    if (!logi_hidpp_is_diverted(&ble, 0xFF, 0x00D7u)) return 38;
    if (!logi_hidpp_set_button(&ble, 0xFF, 0x00D7u, true, &act) || act.route != LOGI_BTN_ROUTE_HIDPP || act.hidpp_report[1] != 0xFF) return 39;
    if (act.hidpp_report[4] != 0x00 || act.hidpp_report[5] != 0xD7) return 40;

    puts("LOGI_HIDPP_HOST_OK");
    return 0;
}
''',
        encoding="utf-8",
    )
    exe = tmp_path / "test_logi_hidpp"
    comp = subprocess.run(
        [
            cc, "-std=c11", "-Wall", "-Wextra",
            f"-I{MAIN_DIR}",
            str(driver),
            str(MAIN_DIR / "logi_hidpp.c"),
            str(MAIN_DIR / "bench_config.c"),
            "-o", str(exe),
        ],
        capture_output=True,
        text=True,
    )
    assert comp.returncode == 0, comp.stderr
    run = subprocess.run([str(exe)], capture_output=True, text=True)
    assert run.returncode == 0 and "LOGI_HIDPP_HOST_OK" in run.stdout, run.stdout + run.stderr


def test_bench_state_and_status_led_policy_on_host(tmp_path: Path):
    """Compile and run `bench_state.c` + `status_led.c` natively on host with -Wall -Wextra."""
    cc = shutil.which("clang") or shutil.which("gcc") or shutil.which("cc")
    if cc is None:
        pytest.skip("No host C compiler available")

    driver = tmp_path / "test_state_led.c"
    driver.write_text(
        r'''
#include <stdio.h>
#include <string.h>
#include "bench_state.h"
#include "status_led.h"

int main(void) {
    bench_test_state_t st;
    bench_state_init(&st);
    if (st.phase != BENCH_PHASE_BOOT || bench_state_progress_pct(&st) != 0) return 1;

    bench_test_phase_t p;
    if (!bench_phase_parse("running", &p) || p != BENCH_PHASE_RUNNING) return 2;
    if (!bench_phase_parse("PASS", &p) || p != BENCH_PHASE_PASS) return 3;
    if (!bench_phase_parse("fail", &p) || p != BENCH_PHASE_FAIL) return 4;
    if (bench_phase_parse("bogus", &p)) return 5;

    bench_state_set(&st, BENCH_PHASE_RUNNING, 3, 5, "divert chord");
    if (bench_state_progress_pct(&st) != 60) return 6;
    if (strcmp(st.label, "DIVERT CHORD") != 0) return 7;

    bench_state_set(&st, BENCH_PHASE_PASS, 5, 5, NULL);
    if (bench_state_progress_pct(&st) != 100 || strcmp(st.label, "ALL PASS") != 0) return 8;

    /* Smoothstep breathing symmetry & 13-level sweep (0..12) */
    if (status_led_breathe_level(0, 2000, 12) != 0) return 10;
    if (status_led_breathe_level(1000, 2000, 12) != 12) return 11;
    if (status_led_breathe_level(2000, 2000, 12) != 0) return 12;
    if (status_led_breathe_level(400, 2000, 12) != status_led_breathe_level(1600, 2000, 12)) return 13;
    unsigned mask = 0;
    for (uint64_t t = 0; t <= 2000; t += 20) {
        mask |= (1u << status_led_breathe_level(t, 2000, 12));
    }
    if (mask != 0x1FFFu) return 14; /* All 13 discrete levels 0..12 hit */

    /* Color palette parity with local esp32-vehicle-dashboard bridge_led convention */
    uint8_t rgb[3];
    const char *name = NULL;
    status_led_compute_rgb(BENCH_PHASE_BOOT, false, false, 0, rgb, &name);
    if (rgb[0] != 0 || rgb[1] != 0 || rgb[2] != 12 || strcmp(name, "boot") != 0) return 20;

    status_led_compute_rgb(BENCH_PHASE_IDLE, false, false, 0, rgb, &name);
    if (rgb[0] != 10 || rgb[1] != 10 || rgb[2] != 0 || strcmp(name, "waiting") != 0) return 21;
    status_led_compute_rgb(BENCH_PHASE_IDLE, false, false, 500, rgb, &name);
    if (rgb[0] != 0 || rgb[1] != 0 || rgb[2] != 0 || strcmp(name, "waiting") != 0) return 28;
    /* Link drop / USB suspend overrides stale PASS so the board visibly blinks yellow instead of staying green. */
    status_led_compute_rgb(BENCH_PHASE_PASS, false, false, 0, rgb, &name);
    if (rgb[0] != 10 || rgb[1] != 10 || rgb[2] != 0 || strcmp(name, "waiting") != 0) return 29;
    status_led_compute_rgb(BENCH_PHASE_PASS, false, false, 500, rgb, &name);
    if (rgb[0] != 0 || rgb[1] != 0 || rgb[2] != 0 || strcmp(name, "waiting") != 0) return 30;

    status_led_compute_rgb(BENCH_PHASE_IDLE, true, false, 0, rgb, &name);
    if (rgb[0] != 0 || rgb[1] != 14 || rgb[2] != 0 || strcmp(name, "ready") != 0) return 22;

    status_led_compute_rgb(BENCH_PHASE_RUNNING, true, false, 1000, rgb, &name);
    if (rgb[0] != 0 || rgb[1] != 0 || rgb[2] != 12 || strcmp(name, "running") != 0) return 23;

    status_led_compute_rgb(BENCH_PHASE_PASS, true, false, 0, rgb, &name);
    if (rgb[0] != 0 || rgb[1] != 14 || rgb[2] != 0 || strcmp(name, "pass") != 0) return 24;

    status_led_compute_rgb(BENCH_PHASE_FAIL, true, false, 0, rgb, &name);
    if (rgb[0] != 16 || rgb[1] != 0 || rgb[2] != 0 || strcmp(name, "fail") != 0) return 25;

    status_led_compute_rgb(BENCH_PHASE_WARN, true, false, 0, rgb, &name);
    if (rgb[0] != 16 || rgb[1] != 6 || rgb[2] != 0 || strcmp(name, "warn") != 0) return 26;
    status_led_compute_rgb(BENCH_PHASE_WARN, true, false, 250, rgb, &name);
    if (rgb[0] != 0 || rgb[1] != 0 || rgb[2] != 0 || strcmp(name, "warn") != 0) return 27;

    puts("STATE_AND_LED_OK");
    return 0;
}
''',
        encoding="utf-8",
    )
    exe = tmp_path / "test_state_led"
    comp = subprocess.run(
        [
            cc, "-std=c11", "-Wall", "-Wextra",
            f"-I{MAIN_DIR}",
            str(driver),
            str(MAIN_DIR / "bench_state.c"),
            str(MAIN_DIR / "status_led.c"),
            "-o", str(exe),
        ],
        capture_output=True,
        text=True,
    )
    assert comp.returncode == 0, comp.stderr
    run = subprocess.run([str(exe)], capture_output=True, text=True)
    assert run.returncode == 0 and "STATE_AND_LED_OK" in run.stdout, run.stdout + run.stderr


def test_status_display_renders_5_distinct_non_overlapping_bands_across_resolutions(tmp_path: Path):
    """Host visual proof: compile `status_display.c` and render progress UI across resolutions & phases."""
    from esp_harness.plugins import display_fb

    cc = shutil.which("clang") or shutil.which("gcc") or shutil.which("cc")
    if cc is None:
        pytest.skip("No host C compiler available")

    driver = tmp_path / "render_status.c"
    driver.write_text(
        r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "status_display.h"

int main(int argc, char **argv) {
    int w = argc > 1 ? atoi(argv[1]) : 360;
    int h = argc > 2 ? atoi(argv[2]) : 360;
    const char *out_path = argc > 3 ? argv[3] : "out.rgb565";
    const char *mode = argc > 4 ? argv[4] : "running";

    status_display_model_t m;
    memset(&m, 0, sizeof(m));
    m.link_up = true;
    strncpy(m.header, "USB BOLT OK", sizeof(m.header) - 1);
    strncpy(m.stats,  "HID 42 HPP 18", sizeof(m.stats) - 1);
    if (strcmp(mode, "idle") == 0) {
        m.phase = BENCH_PHASE_IDLE;
        m.progress_pct = 0;
        strncpy(m.status, "IDLE READY", sizeof(m.status) - 1);
        strncpy(m.detail, "READY", sizeof(m.detail) - 1);
    } else if (strcmp(mode, "pass") == 0) {
        m.phase = BENCH_PHASE_PASS;
        m.progress_pct = 100;
        strncpy(m.status, "PASS 5/5", sizeof(m.status) - 1);
        strncpy(m.detail, "ALL TESTS PASS", sizeof(m.detail) - 1);
    } else if (strcmp(mode, "fail") == 0) {
        m.phase = BENCH_PHASE_FAIL;
        m.progress_pct = 40;
        strncpy(m.status, "FAIL 2/5", sizeof(m.status) - 1);
        strncpy(m.detail, "DIVERT LEAK", sizeof(m.detail) - 1);
    } else {
        m.phase = BENCH_PHASE_RUNNING;
        m.progress_pct = 60;
        strncpy(m.status, "RUN 3/5 60%", sizeof(m.status) - 1);
        strncpy(m.detail, "DIVERT CHORD", sizeof(m.detail) - 1);
    }

    uint16_t *row = (uint16_t *)malloc((size_t)w * sizeof(uint16_t));
    FILE *f = fopen(out_path, "wb");
    if (!row || !f) return 1;
    for (int y = 0; y < h; ++y) {
        if (!status_display_render_row_le(&m, (uint16_t)w, (uint16_t)h, (uint16_t)y, row)) return 2;
        fwrite(row, sizeof(uint16_t), (size_t)w, f);
    }
    fclose(f);
    free(row);
    return 0;
}
''',
        encoding="utf-8",
    )
    exe = tmp_path / "render_status"
    comp = subprocess.run(
        [cc, "-std=c11", "-Wall", "-Wextra", f"-I{MAIN_DIR}", str(driver), str(MAIN_DIR / "status_display.c"), "-o", str(exe)],
        capture_output=True,
        text=True,
    )
    assert comp.returncode == 0, comp.stderr

    preview_dir = BENCH_ROOT / ".harness"
    preview_dir.mkdir(exist_ok=True)
    for w, h in ((360, 360), (466, 466), (128, 128)):
        raw_path = tmp_path / f"screen_{w}x{h}.rgb565"
        res = subprocess.run([str(exe), str(w), str(h), str(raw_path), "running"], capture_output=True, text=True)
        assert res.returncode == 0, res.stderr
        rgb = display_fb.rgb565le_to_rgb888(raw_path.read_bytes(), w, h)
        diag = display_fb.analyze_rgb888(rgb, w, h)
        assert diag["horizontal_band_count"] == 5, f"Overlapping or missing bands at {w}x{h}: {diag}"
        assert diag["content_bbox"] is not None
        x0, y0, x1, y1 = diag["content_bbox"]
        assert x0 > 0 and x1 < w - 1 and y0 > 0 and y1 < h - 1, f"Clipped at {w}x{h}: {diag}"
        display_fb.write_png_rgb888(preview_dir / f"host_preview_{w}x{h}.png", w, h, rgb)

    # Also render IDLE, RUNNING, PASS, and FAIL variants at 360x360:
    # - IDLE hides the empty progress bar (4 bands) while keeping exact 0-pixel vertical alignment
    #   for Bands 0, 1, 3, and 4 so surrounding text never jumps when a test starts or ends.
    def _row_band_spans(rgb_bytes: bytes, width: int, height: int) -> list[tuple[int, int]]:
        spans: list[tuple[int, int]] = []
        in_band = False
        start = 0
        stride = width * 3
        for y in range(height):
            row_slice = rgb_bytes[y * stride : (y + 1) * stride]
            non_black = any(row_slice)
            if non_black and not in_band:
                start = y
                in_band = True
            elif not non_black and in_band:
                spans.append((start, y - 1))
                in_band = False
        if in_band:
            spans.append((start, height - 1))
        return spans

    rgb_by_mode: dict[str, bytes] = {}
    spans_by_mode: dict[str, list[tuple[int, int]]] = {}
    for mode in ("idle", "running", "pass", "fail"):
        raw_path = tmp_path / f"screen_360_{mode}.rgb565"
        res = subprocess.run([str(exe), "360", "360", str(raw_path), mode], capture_output=True, text=True)
        assert res.returncode == 0, res.stderr
        rgb = display_fb.rgb565le_to_rgb888(raw_path.read_bytes(), 360, 360)
        diag = display_fb.analyze_rgb888(rgb, 360, 360)
        expected_bands = 4 if mode == "idle" else 5
        assert diag["horizontal_band_count"] == expected_bands, f"Band failure in {mode}: {diag}"
        display_fb.write_png_rgb888(preview_dir / f"host_preview_360_{mode}.png", 360, 360, rgb)
        rgb_by_mode[mode] = rgb
        spans_by_mode[mode] = _row_band_spans(rgb, 360, 360)
    assert rgb_by_mode["idle"] != rgb_by_mode["running"] != rgb_by_mode["pass"] != rgb_by_mode["fail"]
    # Exact 0-pixel vertical jump proof: IDLE bands [0,1,2,3] align to RUNNING/PASS bands [0,1,3,4].
    idle_spans = spans_by_mode["idle"]
    run_spans = spans_by_mode["running"]
    pass_spans = spans_by_mode["pass"]
    assert len(idle_spans) == 4 and len(run_spans) == 5 and len(pass_spans) == 5
    assert idle_spans == [run_spans[0], run_spans[1], run_spans[3], run_spans[4]], (idle_spans, run_spans)
    assert idle_spans == [pass_spans[0], pass_spans[1], pass_spans[3], pass_spans[4]], (idle_spans, pass_spans)


def test_ble_logi_kbd_report_descriptor_top_level_collections():
    """Parse k_ble_logi_kbd_map HID descriptor bytes to prove M720-style collection order."""
    import re

    src = (MAIN_DIR / "ble_hid_transport.c").read_text(encoding="utf-8")
    m = re.search(r"k_ble_logi_kbd_map\[\]\s*=\s*\{(.*?)\};", src, re.S)
    assert m is not None, "k_ble_logi_kbd_map not found in ble_hid_transport.c"
    body = re.sub(r"/\*.*?\*/", "", m.group(1), flags=re.S)
    tokens = [t.strip() for t in body.split(",") if t.strip()]
    macros = {"BLE_REPORT_ID_MOUSE": 0x01, "BLE_REPORT_ID_KBD": 0x02, "BLE_REPORT_ID_HIDPP": 0x11}
    raw = bytes(macros[t] if t in macros else int(t, 0) for t in tokens)

    # Walk USB HID 1.11 short items and collect top-level Application (0x01) collections.
    usage_page = 0
    local_usages: list[int] = []
    depth = 0
    top_apps: list[tuple[int, int]] = []
    i = 0
    while i < len(raw):
        b = raw[i]
        size_code = b & 0x03
        size = 4 if size_code == 3 else size_code
        item_type = (b >> 2) & 0x03
        tag = (b >> 4) & 0x0F
        val = int.from_bytes(raw[i + 1 : i + 1 + size], "little") if size else 0
        i += 1 + size
        if item_type == 1 and tag == 0x00:  # Global: Usage Page
            usage_page = val
        elif item_type == 2 and tag == 0x00:  # Local: Usage
            local_usages.append(val)
        elif item_type == 0 and tag == 0x0A:  # Main: Collection
            if depth == 0 and val == 0x01:
                top_apps.append((usage_page, local_usages[0] if local_usages else 0))
            depth += 1
            local_usages.clear()
        elif item_type == 0 and tag == 0x0C:  # Main: End Collection
            depth -= 1
            local_usages.clear()
        elif item_type == 0:  # Main: Input/Output/Feature
            local_usages.clear()

    assert depth == 0, f"Unbalanced HID Collection/EndCollection in k_ble_logi_kbd_map (depth={depth})"
    assert top_apps == [(0x0001, 0x0006), (0x0001, 0x0002), (0xFF43, 0x0202)], top_apps
