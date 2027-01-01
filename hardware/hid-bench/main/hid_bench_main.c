#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "esp_log.h"
#include "esp_mac.h"
#include "esp_system.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "nvs_flash.h"

#include "harness/console_protocol.h"
#include "harness/fb_dump.h"
#include "harness/hid.h"
#include "harness/probe.h"

#include "bench_config.h"
#include "bench_state.h"
#include "ble_hid_transport.h"
#include "logi_hidpp.h"
#include "status_display.h"
#include "status_led.h"
#include "usb_hid_transport.h"

static const char *TAG = "hid_bench";

static bench_nvs_cfg_t s_cfg;
static logi_hidpp_state_t s_logi;
static bench_test_state_t s_bench_state;
static portMUX_TYPE s_state_lock = portMUX_INITIALIZER_UNLOCKED;
static char s_mac_str[20] = "00:00:00:00:00:00";
static char s_last_detail[28] = "READY";
static volatile bool s_display_dirty = false;
static volatile uint32_t s_state_seq = 0;

static void bench_state_snapshot(bench_test_state_t *out)
{
    portENTER_CRITICAL(&s_state_lock);
    *out = s_bench_state;
    portEXIT_CRITICAL(&s_state_lock);
}

static bool has_active_quirk(void)
{
    return s_logi.quirk_b5_fail || s_logi.quirk_drop_acks > 0u;
}

static void schedule_display_refresh(const char *detail)
{
    if (detail) {
        strncpy(s_last_detail, detail, sizeof(s_last_detail) - 1);
        s_last_detail[sizeof(s_last_detail) - 1] = '\0';
    }
    s_display_dirty = true;
}

static bool active_transport_mounted(void *ctx)
{
    (void)ctx;
    bench_profile_t p = (bench_profile_t)s_cfg.profile;
    return bench_profile_is_usb(p) ? usb_hid_transport_is_mounted() : ble_hid_transport_is_connected();
}

static bool active_transport_suspended(void)
{
    bench_profile_t p = (bench_profile_t)s_cfg.profile;
    return bench_profile_is_usb(p) ? usb_hid_transport_is_suspended() : false;
}

static void maybe_finish_boot_phase(bool up, uint64_t now_ms)
{
    /* Exit BOOT as soon as host link comes up, or after 1.5s grace so an unmounted /
     * USB-suspended / macOS-unauthorized board transitions into visible yellow link-down alert. */
    if (!up && now_ms < 1500ull) {
        return;
    }
    portENTER_CRITICAL(&s_state_lock);
    if (s_bench_state.phase == BENCH_PHASE_BOOT) {
        bench_state_set(&s_bench_state, BENCH_PHASE_IDLE, 0, 0, up ? "READY" : "WAITING");
        s_state_seq++;
    }
    portEXIT_CRITICAL(&s_state_lock);
}

static bool active_transport_send_mouse(
    void *ctx,
    uint8_t buttons,
    int16_t dx,
    int16_t dy,
    int16_t wheel,
    int16_t pan)
{
    (void)ctx;
    bench_profile_t p = (bench_profile_t)s_cfg.profile;
    uint64_t t0 = (uint64_t)esp_timer_get_time();
    bool ok = bench_profile_is_usb(p)
        ? usb_hid_transport_send_mouse(buttons, dx, dy, wheel, pan)
        : ble_hid_transport_send_mouse(buttons, dx, dy, wheel, pan);
    uint64_t t1 = (uint64_t)esp_timer_get_time();
    harness_probe_record(harness_probe_default(), (uint32_t)(t1 - t0));

    if (ok) {
        char buf[28];
        if (wheel != 0 || pan != 0) {
            snprintf(buf, sizeof(buf), "WHL %d PAN %d", (int)wheel, (int)pan);
        } else if (dx != 0 || dy != 0) {
            snprintf(buf, sizeof(buf), "XY %d %d", (int)dx, (int)dy);
        } else {
            snprintf(buf, sizeof(buf), "BTN MASK %02X", (unsigned)buttons);
        }
        schedule_display_refresh(buf);
    }
    return ok;
}

static bool active_transport_send_logi(const uint8_t *report, size_t len)
{
    bench_profile_t p = (bench_profile_t)s_cfg.profile;
    return bench_profile_is_usb(p)
        ? usb_hid_transport_send_logi_report(report, len)
        : ble_hid_transport_send_logi_report(report, len);
}

/* Logitech HID++ protocol callbacks -> console EVT + optional display update */
static void on_logi_divert(void *ctx, uint8_t dev_idx, uint16_t cid, bool diverted)
{
    (void)ctx;
    console_send_evt(
        "logi_divert slot=%u cid=0x%04X diverted=%u",
        (unsigned)dev_idx,
        (unsigned)cid,
        diverted ? 1u : 0u);
    char buf[28];
    snprintf(buf, sizeof(buf), "DIV %04X %s", (unsigned)cid, diverted ? "ON" : "OFF");
    schedule_display_refresh(buf);
}

static void on_logi_dpi(void *ctx, uint8_t dev_idx, uint16_t dpi)
{
    (void)ctx;
    console_send_evt("logi_dpi slot=%u dpi=%u", (unsigned)dev_idx, (unsigned)dpi);
    char buf[28];
    snprintf(buf, sizeof(buf), "DPI %u", (unsigned)dpi);
    schedule_display_refresh(buf);
}

static void on_logi_smartshift(void *ctx, uint8_t dev_idx, uint8_t mode)
{
    (void)ctx;
    console_send_evt("logi_smartshift slot=%u mode=%u", (unsigned)dev_idx, (unsigned)mode);
    char buf[28];
    snprintf(buf, sizeof(buf), "SHIFT %s", mode == 1u ? "FREE" : "RATCHET");
    schedule_display_refresh(buf);
}

static void on_host_hidpp_rx(const uint8_t *report, size_t len)
{
    uint8_t reply[24];
    size_t reply_len = 0;
    if (logi_hidpp_handle_rx(&s_logi, report, len, reply, &reply_len) && reply_len > 0) {
        active_transport_send_logi(reply, reply_len);
    }
    schedule_display_refresh(NULL);
}

static void on_link_change(bool up)
{
    if (up) {
        portENTER_CRITICAL(&s_state_lock);
        if (s_bench_state.phase == BENCH_PHASE_BOOT) {
            bench_state_set(&s_bench_state, BENCH_PHASE_IDLE, 0, 0, "READY");
            s_state_seq++;
        }
        portEXIT_CRITICAL(&s_state_lock);
    }
    console_send_evt(
        "link_state profile=%s connected=%s",
        bench_profile_name((bench_profile_t)s_cfg.profile),
        up ? "true" : "false");
    schedule_display_refresh(up ? "LINK UP" : "WAITING");
}

static void build_display_model(
    status_display_model_t *model,
    const bench_test_state_t *st,
    bool up,
    bool suspended,
    uint32_t hid_reports,
    uint32_t hidpp_rx)
{
    bench_profile_t p = (bench_profile_t)s_cfg.profile;
    memset(model, 0, sizeof(*model));
    model->link_up = up;
    model->phase = (st->phase == BENCH_PHASE_IDLE && has_active_quirk()) ? BENCH_PHASE_WARN : st->phase;
    model->progress_pct = bench_state_progress_pct(st);

    snprintf(
        model->header,
        sizeof(model->header),
        "%s %s",
        bench_profile_short_label(p),
        up ? "OK" : (suspended ? "SUSP" : "WAIT"));

    switch (model->phase) {
    case BENCH_PHASE_RUNNING:
        if (st->total > 0u) {
            snprintf(
                model->status,
                sizeof(model->status),
                "RUN %u/%u %u%%",
                (unsigned)st->step,
                (unsigned)st->total,
                (unsigned)model->progress_pct);
        } else {
            snprintf(model->status, sizeof(model->status), "RUNNING");
        }
        break;
    case BENCH_PHASE_PASS:
        if (!up) {
            snprintf(model->status, sizeof(model->status), "%s", suspended ? "USB SUSPENDED" : "WAITING LINK");
        } else if (st->total > 0u) {
            snprintf(model->status, sizeof(model->status), "PASS %u/%u", (unsigned)st->total, (unsigned)st->total);
        } else {
            snprintf(model->status, sizeof(model->status), "PASS 100%%");
        }
        break;
    case BENCH_PHASE_FAIL:
        if (st->total > 0u) {
            snprintf(model->status, sizeof(model->status), "FAIL %u/%u", (unsigned)st->step, (unsigned)st->total);
        } else {
            snprintf(model->status, sizeof(model->status), "FAILED");
        }
        break;
    case BENCH_PHASE_WARN:
        snprintf(model->status, sizeof(model->status), "WARN QUIRK");
        break;
    case BENCH_PHASE_BOOT:
        snprintf(model->status, sizeof(model->status), "BOOTING");
        break;
    case BENCH_PHASE_IDLE:
    default:
        snprintf(model->status, sizeof(model->status), "%s", up ? "IDLE READY" : (suspended ? "USB SUSPENDED" : "WAITING LINK"));
        break;
    }

    const char *detail_src = (st->phase == BENCH_PHASE_IDLE) ? s_last_detail : st->label;
    strncpy(model->detail, detail_src, sizeof(model->detail) - 1);
    snprintf(
        model->stats,
        sizeof(model->stats),
        "HID %lu HPP %lu",
        (unsigned long)hid_reports,
        (unsigned long)hidpp_rx);
}

/* Optional background display refresh task (runs only when a display initialized cleanly). */
static void display_task(void *arg)
{
    (void)arg;
    status_display_model_t model;
    bool prev_up = false;
    bool prev_susp = false;
    uint32_t prev_reports = 0;
    uint32_t prev_hidpp = 0;
    uint32_t prev_seq = 0xFFFFFFFFu;
    bool prev_quirk = false;
    s_display_dirty = true;

    while (1) {
        bool up = active_transport_mounted(NULL);
        bool susp = active_transport_suspended();
        uint64_t now_ms = (uint64_t)(esp_timer_get_time() / 1000LL);
        maybe_finish_boot_phase(up, now_ms);
        harness_hid_stats_t hst;
        harness_hid_get_stats(&hst);
        bool quirk = has_active_quirk();
        uint32_t seq = s_state_seq;
        if (s_display_dirty || up != prev_up || susp != prev_susp || hst.reports_sent != prev_reports ||
            s_logi.rx_count != prev_hidpp || seq != prev_seq || quirk != prev_quirk) {
            s_display_dirty = false;
            prev_up = up;
            prev_susp = susp;
            prev_reports = hst.reports_sent;
            prev_hidpp = s_logi.rx_count;
            prev_seq = seq;
            prev_quirk = quirk;

            bench_test_state_t snap;
            bench_state_snapshot(&snap);
            build_display_model(&model, &snap, up, susp, hst.reports_sent, s_logi.rx_count);
            status_display_render(&model);
        }
        vTaskDelay(pdMS_TO_TICKS(100));
    }
}

/* Optional onboard RGB LED animation task (runs only when GPIO >= 0 initialized cleanly, e.g. S3-Zero). */
static void led_task(void *arg)
{
    (void)arg;
    while (1) {
        bool up = active_transport_mounted(NULL);
        uint64_t now_ms = (uint64_t)(esp_timer_get_time() / 1000LL);
        maybe_finish_boot_phase(up, now_ms);
        bench_test_state_t snap;
        bench_state_snapshot(&snap);

        status_led_update(snap.phase, up, has_active_quirk(), now_ms);
        vTaskDelay(pdMS_TO_TICKS(20));
    }
}

/* ── Console Commands ──────────────────────────────────────────────────────── */

static int cmd_app_info(const console_args_t *args)
{
    (void)args;
    bench_profile_t p = (bench_profile_t)s_cfg.profile;
    uint16_t dw = 0, dh = 0;
    status_display_dimensions(&dw, &dh);
    bench_test_state_t st;
    bench_state_snapshot(&st);
    console_reply_ok(
        "{\"app\":\"mos-hid-bench\",\"version\":\"0.2.0\",\"profile\":\"%s\","
        "\"transport\":\"%s\",\"vid\":\"0x%04X\",\"pid\":\"0x%04X\","
        "\"mac\":\"%s\",\"ble_addr\":\"%s\",\"mounted\":%s,\"suspended\":%s,\"display\":\"%ux%u\",\"ble_salt\":%u,"
        "\"phase\":\"%s\",\"step\":%u,\"total\":%u,\"pct\":%u,\"label\":\"%s\","
        "\"led\":%s,\"led_state\":\"%s\",\"led_rgb\":\"0x%06lX\"}",
        bench_profile_name(p),
        bench_profile_is_usb(p) ? "usb" : "ble",
        (unsigned)bench_profile_vendor_id(p),
        (unsigned)bench_profile_effective_pid(&s_cfg),
        s_mac_str,
        bench_profile_is_ble(p) ? ble_hid_transport_get_addr_str() : "",
        active_transport_mounted(NULL) ? "true" : "false",
        active_transport_suspended() ? "true" : "false",
        (unsigned)dw,
        (unsigned)dh,
        (unsigned)s_cfg.ble_addr_salt,
        bench_phase_name(st.phase),
        (unsigned)st.step,
        (unsigned)st.total,
        (unsigned)bench_state_progress_pct(&st),
        st.label,
        status_led_is_available() ? "true" : "false",
        status_led_state_name(),
        (unsigned long)status_led_rgb());
    return 0;
}

static int cmd_bench(const console_args_t *args)
{
    if (!args || args->argc < 2 || strcmp(args->argv[1], "status") == 0 || strcmp(args->argv[1], "?status") == 0) {
        uint16_t dw = 0, dh = 0;
        status_display_dimensions(&dw, &dh);
        bench_test_state_t st;
        bench_state_snapshot(&st);
        console_reply_ok(
            "{\"phase\":\"%s\",\"step\":%u,\"total\":%u,\"pct\":%u,\"label\":\"%s\","
            "\"mounted\":%s,\"suspended\":%s,\"display_available\":%s,\"display\":\"%ux%u\","
            "\"led_available\":%s,\"led_state\":\"%s\",\"led_rgb\":\"0x%06lX\","
            "\"led_transitions\":%lu,\"led_breathe_levels\":%u}",
            bench_phase_name(st.phase),
            (unsigned)st.step,
            (unsigned)st.total,
            (unsigned)bench_state_progress_pct(&st),
            st.label,
            active_transport_mounted(NULL) ? "true" : "false",
            active_transport_suspended() ? "true" : "false",
            status_display_is_available() ? "true" : "false",
            (unsigned)dw,
            (unsigned)dh,
            status_led_is_available() ? "true" : "false",
            status_led_state_name(),
            (unsigned long)status_led_rgb(),
            (unsigned long)status_led_transitions(),
            status_led_breathe_levels_seen());
        return 0;
    }

    const char *sub = args->argv[1];
    if (strcmp(sub, "reset") == 0) {
        s_logi.quirk_b5_fail = false;
        s_logi.quirk_drop_acks = 0;
        portENTER_CRITICAL(&s_state_lock);
        bench_state_set(&s_bench_state, BENCH_PHASE_IDLE, 0, 0, "READY");
        s_state_seq++;
        portEXIT_CRITICAL(&s_state_lock);
        schedule_display_refresh("READY");
        if (status_led_is_available()) {
            uint64_t now_ms = (uint64_t)(esp_timer_get_time() / 1000LL);
            status_led_update(BENCH_PHASE_IDLE, active_transport_mounted(NULL), false, now_ms);
        }
        console_send_evt("bench_state phase=idle step=0 total=0 pct=0");
        console_reply_ok(
            "{\"phase\":\"idle\",\"step\":0,\"total\":0,\"pct\":0,\"label\":\"READY\","
            "\"led_state\":\"%s\",\"led_rgb\":\"0x%06lX\"}",
            status_led_state_name(),
            (unsigned long)status_led_rgb());
        return 0;
    }

    if (strcmp(sub, "state") == 0 && args->argc >= 3) {
        bench_test_phase_t next_phase;
        if (!bench_phase_parse(args->argv[2], &next_phase)) {
            console_reply_err("unknown phase: %s (expected boot|idle|running|pass|fail|warn)", args->argv[2]);
            return -1;
        }
        uint16_t step = 0;
        uint16_t total = 0;
        int label_idx = 3;
        if (args->argc >= 5) {
            char *e1 = NULL;
            char *e2 = NULL;
            long v1 = strtol(args->argv[3], &e1, 10);
            long v2 = strtol(args->argv[4], &e2, 10);
            if (e1 != args->argv[3] && *e1 == '\0' && e2 != args->argv[4] && *e2 == '\0' &&
                v1 >= 0 && v1 <= 65535 && v2 >= 0 && v2 <= 65535) {
                step = (uint16_t)v1;
                total = (uint16_t)v2;
                label_idx = 5;
            }
        }
        char label_buf[28] = {0};
        size_t pos = 0;
        for (int i = label_idx; i < args->argc && pos + 1u < sizeof(label_buf); ++i) {
            if (pos > 0u) {
                label_buf[pos++] = ' ';
            }
            for (const char *p = args->argv[i]; *p && pos + 1u < sizeof(label_buf); ++p) {
                label_buf[pos++] = *p;
            }
        }
        label_buf[pos] = '\0';

        bench_test_state_t snap;
        portENTER_CRITICAL(&s_state_lock);
        bench_state_set(&s_bench_state, next_phase, step, total, pos > 0u ? label_buf : NULL);
        s_state_seq++;
        snap = s_bench_state;
        portEXIT_CRITICAL(&s_state_lock);

        schedule_display_refresh(NULL);
        if (status_led_is_available()) {
            uint64_t now_ms = (uint64_t)(esp_timer_get_time() / 1000LL);
            status_led_update(snap.phase, active_transport_mounted(NULL), has_active_quirk(), now_ms);
        }
        uint8_t pct = bench_state_progress_pct(&snap);
        console_send_evt(
            "bench_state phase=%s step=%u total=%u pct=%u",
            bench_phase_name(snap.phase),
            (unsigned)snap.step,
            (unsigned)snap.total,
            (unsigned)pct);
        console_reply_ok(
            "{\"phase\":\"%s\",\"step\":%u,\"total\":%u,\"pct\":%u,\"label\":\"%s\","
            "\"led_state\":\"%s\",\"led_rgb\":\"0x%06lX\"}",
            bench_phase_name(snap.phase),
            (unsigned)snap.step,
            (unsigned)snap.total,
            (unsigned)pct,
            snap.label,
            status_led_state_name(),
            (unsigned long)status_led_rgb());
        return 0;
    }

    console_reply_err("usage: bench status | state <boot|idle|running|pass|fail|warn> [step total] [label...] | reset");
    return -1;
}

static void reboot_soon_task(void *arg)
{
    bool to_rom = (arg != NULL);
    vTaskDelay(pdMS_TO_TICKS(150));
    if (to_rom) {
        usb_hid_enter_rom_bootloader();
    } else {
        usb_hid_transport_prepare_for_restart();
        esp_restart();
    }
    vTaskDelete(NULL);
}

static int cmd_bootloader(const console_args_t *args)
{
    (void)args;
    console_reply_ok("entering ROM USB download bootloader");
    xTaskCreate(reboot_soon_task, "rom_reboot", 3072, (void *)1, 5, NULL);
    return 0;
}

static int cmd_profile(const console_args_t *args)
{
    if (!args || args->argc < 2 || strcmp(args->argv[1], "status") == 0 || strcmp(args->argv[1], "?status") == 0) {
        return cmd_app_info(args);
    }
    const char *sub = args->argv[1];
    if (strcmp(sub, "set") == 0 && args->argc >= 3) {
        bench_profile_t next;
        if (!bench_profile_parse(args->argv[2], &next)) {
            console_reply_err("unknown profile: %s (expected usb_mouse|usb_bolt|usb_unifying|ble_mouse|ble_logi|ble_logi_kbd)", args->argv[2]);
            return -1;
        }
        s_cfg.profile = (uint8_t)next;
        s_cfg.pid_override = 0;
        if (!bench_config_save(&s_cfg)) {
            console_reply_err("failed to persist profile in NVS");
            return -1;
        }
        bool no_reboot = (args->argc >= 4 && strcmp(args->argv[3], "no-reboot") == 0);
        console_reply_ok(
            "{\"profile\":\"%s\",\"pid\":\"0x%04X\",\"rebooting\":%s}",
            bench_profile_name(next),
            (unsigned)bench_profile_effective_pid(&s_cfg),
            no_reboot ? "false" : "true");
        if (!no_reboot) {
            xTaskCreate(reboot_soon_task, "prof_reboot", 3072, NULL, 5, NULL);
        }
        return 0;
    }
    if (strcmp(sub, "pid") == 0 && args->argc >= 3) {
        char *endp = NULL;
        long val = strtol(args->argv[2], &endp, 0);
        if (endp == args->argv[2] || *endp != '\0' || val < 0 || val > 0xFFFF) {
            console_reply_err("invalid pid (0 for default, or 0x0001..0xFFFF)");
            return -1;
        }
        s_cfg.pid_override = (uint16_t)val;
        if (!bench_config_save(&s_cfg)) {
            console_reply_err("failed to persist pid in NVS");
            return -1;
        }
        bool no_reboot = (args->argc >= 4 && strcmp(args->argv[3], "no-reboot") == 0);
        console_reply_ok(
            "{\"profile\":\"%s\",\"pid\":\"0x%04X\",\"rebooting\":%s}",
            bench_profile_name((bench_profile_t)s_cfg.profile),
            (unsigned)bench_profile_effective_pid(&s_cfg),
            no_reboot ? "false" : "true");
        if (!no_reboot) {
            xTaskCreate(reboot_soon_task, "pid_reboot", 3072, NULL, 5, NULL);
        }
        return 0;
    }
    if (strcmp(sub, "ble-reseed") == 0) {
        s_cfg.ble_addr_salt = (uint8_t)(s_cfg.ble_addr_salt + 1u);
        if (s_cfg.ble_addr_salt == 0) {
            s_cfg.ble_addr_salt = 1;
        }
        if (!bench_config_save(&s_cfg)) {
            console_reply_err("failed to persist ble_addr_salt");
            return -1;
        }
        console_reply_ok("{\"ble_salt\":%u,\"rebooting\":true}", (unsigned)s_cfg.ble_addr_salt);
        xTaskCreate(reboot_soon_task, "salt_reboot", 3072, NULL, 5, NULL);
        return 0;
    }
    if (strcmp(sub, "replug") == 0) {
        uint32_t ms = (args->argc >= 3) ? (uint32_t)strtoul(args->argv[2], NULL, 10) : 300u;
        if (bench_profile_is_usb((bench_profile_t)s_cfg.profile)) {
            console_reply_ok("{\"action\":\"usb_replug\",\"detach_ms\":%lu}", (unsigned long)ms);
            vTaskDelay(pdMS_TO_TICKS(30));
            usb_hid_transport_soft_replug(ms);
            return 0;
        }
        bool ok = ble_hid_transport_disconnect();
        console_reply_ok("{\"action\":\"ble_disconnect\",\"disconnected\":%s}", ok ? "true" : "false");
        return 0;
    }
    console_reply_err("usage: profile status | set <name> [no-reboot] | pid <hex|0> [no-reboot] | ble-reseed | replug [ms]");
    return -1;
}

static int cmd_logi(const console_args_t *args)
{
    if (!bench_profile_is_logi((bench_profile_t)s_cfg.profile)) {
        console_reply_err("active profile '%s' is not a Logitech HID++ profile", bench_profile_name((bench_profile_t)s_cfg.profile));
        return -1;
    }
    if (!args || args->argc < 2 || strcmp(args->argv[1], "status") == 0 || strcmp(args->argv[1], "?status") == 0) {
        uint8_t slot_idx = (s_logi.mode == LOGI_MODE_BLE_DIRECT) ? 0xFFu : 1u;
        console_reply_ok(
            "{\"mode\":\"%s\",\"rx\":%lu,\"tx\":%lu,\"dpi\":%u,\"smartshift\":%u,"
            "\"diverted\":{\"middle\":%s,\"back\":%s,\"forward\":%s,\"smartshift\":%s,\"gesture\":%s},"
            "\"quirk_b5_fail\":%s}",
            s_logi.mode == LOGI_MODE_BLE_DIRECT ? "ble_direct" : "receiver",
            (unsigned long)s_logi.rx_count,
            (unsigned long)s_logi.tx_count,
            (unsigned)s_logi.slots[0].dpi,
            (unsigned)s_logi.slots[0].smartshift_mode,
            logi_hidpp_is_diverted(&s_logi, slot_idx, 0x0052u) ? "true" : "false",
            logi_hidpp_is_diverted(&s_logi, slot_idx, 0x0053u) ? "true" : "false",
            logi_hidpp_is_diverted(&s_logi, slot_idx, 0x0056u) ? "true" : "false",
            logi_hidpp_is_diverted(&s_logi, slot_idx, 0x00C4u) ? "true" : "false",
            logi_hidpp_is_diverted(&s_logi, slot_idx, 0x00D7u) ? "true" : "false",
            s_logi.quirk_b5_fail ? "true" : "false");
        return 0;
    }

    const char *sub = args->argv[1];
    if (strcmp(sub, "btn") == 0 && args->argc >= 4) {
        uint16_t cid = 0;
        if (!logi_hidpp_parse_cid(args->argv[2], &cid)) {
            console_reply_err("unknown cid: %s", args->argv[2]);
            return -1;
        }
        const char *phase = args->argv[3];
        uint8_t slot_num = (s_logi.mode == LOGI_MODE_BLE_DIRECT) ? 0xFFu : 1u;
        if (args->argc >= 5 && s_logi.mode == LOGI_MODE_RECEIVER) {
            slot_num = (uint8_t)strtoul(args->argv[4], NULL, 10);
        }

        if (strcmp(phase, "click") == 0) {
            logi_btn_action_t act_dn, act_up;
            if (!logi_hidpp_set_button(&s_logi, slot_num, cid, true, &act_dn)) {
                console_reply_err("invalid slot or cid");
                return -1;
            }
            if (act_dn.route == LOGI_BTN_ROUTE_HIDPP) {
                active_transport_send_logi(act_dn.hidpp_report, act_dn.hidpp_len);
            } else if (act_dn.route == LOGI_BTN_ROUTE_NATIVE) {
                active_transport_send_mouse(NULL, act_dn.native_buttons_mask, 0, 0, 0, 0);
            }
            vTaskDelay(pdMS_TO_TICKS(30));
            logi_hidpp_set_button(&s_logi, slot_num, cid, false, &act_up);
            if (act_up.route == LOGI_BTN_ROUTE_HIDPP) {
                active_transport_send_logi(act_up.hidpp_report, act_up.hidpp_len);
            } else if (act_up.route == LOGI_BTN_ROUTE_NATIVE) {
                active_transport_send_mouse(NULL, act_up.native_buttons_mask, 0, 0, 0, 0);
            }
            const char *rname = act_dn.route == LOGI_BTN_ROUTE_HIDPP ? "hidpp"
                                : (act_dn.route == LOGI_BTN_ROUTE_NATIVE ? "native" : "none");
            char dbuf[28];
            snprintf(dbuf, sizeof(dbuf), "CID %04X %s", (unsigned)cid, rname);
            schedule_display_refresh(dbuf);
            console_reply_ok("{\"cid\":\"0x%04X\",\"phase\":\"click\",\"route\":\"%s\"}", (unsigned)cid, rname);
            return 0;
        }

        bool pressed = (strcmp(phase, "down") == 0);
        if (!pressed && strcmp(phase, "up") != 0) {
            console_reply_err("invalid phase: %s (expected down|up|click)", phase);
            return -1;
        }
        logi_btn_action_t act;
        if (!logi_hidpp_set_button(&s_logi, slot_num, cid, pressed, &act)) {
            console_reply_err("invalid slot or cid");
            return -1;
        }
        if (act.route == LOGI_BTN_ROUTE_HIDPP) {
            active_transport_send_logi(act.hidpp_report, act.hidpp_len);
        } else if (act.route == LOGI_BTN_ROUTE_NATIVE) {
            active_transport_send_mouse(NULL, act.native_buttons_mask, 0, 0, 0, 0);
        }
        const char *rname = act.route == LOGI_BTN_ROUTE_HIDPP ? "hidpp"
                            : (act.route == LOGI_BTN_ROUTE_NATIVE ? "native" : "none");
        char dbuf[28];
        snprintf(dbuf, sizeof(dbuf), "CID %04X %s", (unsigned)cid, pressed ? "DN" : "UP");
        schedule_display_refresh(dbuf);
        console_reply_ok("{\"cid\":\"0x%04X\",\"phase\":\"%s\",\"route\":\"%s\"}", (unsigned)cid, phase, rname);
        return 0;
    }

    if (strcmp(sub, "slot") == 0 && args->argc >= 4) {
        if (s_logi.mode != LOGI_MODE_RECEIVER) {
            console_reply_err("slot hotplug is receiver-only");
            return -1;
        }
        uint8_t slot_num = (uint8_t)strtoul(args->argv[2], NULL, 10);
        bool online = (strcmp(args->argv[3], "online") == 0 || strcmp(args->argv[3], "1") == 0);
        uint8_t notif[7];
        size_t nlen = 0;
        if (!logi_hidpp_set_slot_online(&s_logi, slot_num, online, notif, &nlen)) {
            console_reply_err("invalid slot (1..6)");
            return -1;
        }
        active_transport_send_logi(notif, nlen);
        char dbuf[28];
        snprintf(dbuf, sizeof(dbuf), "SLOT %u %s", (unsigned)slot_num, online ? "ON" : "OFF");
        schedule_display_refresh(dbuf);
        console_reply_ok("{\"slot\":%u,\"online\":%s}", (unsigned)slot_num, online ? "true" : "false");
        return 0;
    }

    if (strcmp(sub, "quirk") == 0 && args->argc >= 4) {
        const char *q = args->argv[2];
        if (strcmp(q, "b5_fail") == 0) {
            s_logi.quirk_b5_fail = (strcmp(args->argv[3], "on") == 0 || strcmp(args->argv[3], "1") == 0);
            console_reply_ok("{\"quirk\":\"b5_fail\",\"enabled\":%s}", s_logi.quirk_b5_fail ? "true" : "false");
            return 0;
        }
        if (strcmp(q, "drop_acks") == 0) {
            s_logi.quirk_drop_acks = (uint8_t)strtoul(args->argv[3], NULL, 10);
            console_reply_ok("{\"quirk\":\"drop_acks\",\"count\":%u}", (unsigned)s_logi.quirk_drop_acks);
            return 0;
        }
        console_reply_err("unknown quirk: %s (expected b5_fail|drop_acks)", q);
        return -1;
    }

    console_reply_err("usage: logi status | btn <cid|name> <down|up|click> [slot] | slot <1..6> <online|offline> | quirk <b5_fail|drop_acks> <val>");
    return -1;
}

void app_main(void)
{
    esp_err_t nvs_err = nvs_flash_init();
    if (nvs_err == ESP_ERR_NVS_NO_FREE_PAGES || nvs_err == ESP_ERR_NVS_NEW_VERSION_FOUND) {
        ESP_ERROR_CHECK(nvs_flash_erase());
        nvs_err = nvs_flash_init();
    }
    ESP_ERROR_CHECK(nvs_err);

    uint8_t mac[6] = {0};
    esp_read_mac(mac, ESP_MAC_EFUSE_FACTORY);
    snprintf(
        s_mac_str,
        sizeof(s_mac_str),
        "%02X:%02X:%02X:%02X:%02X:%02X",
        mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]);

    bench_state_init(&s_bench_state);

    /* Optional onboard RGB LED (GPIO21 on Waveshare ESP32-S3-Zero; -1 disabled on 1.85C). */
#if defined(CONFIG_HID_BENCH_STATUS_LED_ORDER_RGB)
    const bool led_rgb_order = true;
#else
    const bool led_rgb_order = false;
#endif
    bool led_ok = status_led_init(CONFIG_HID_BENCH_STATUS_LED_GPIO, led_rgb_order);

    bench_config_load(&s_cfg);
    bench_profile_t p = (bench_profile_t)s_cfg.profile;

    logi_hidpp_init(&s_logi, bench_profile_is_ble(p) ? LOGI_MODE_BLE_DIRECT : LOGI_MODE_RECEIVER);
    static const logi_hidpp_hooks_t logi_hooks = {
        .on_divert = on_logi_divert,
        .on_dpi = on_logi_dpi,
        .on_smartshift = on_logi_smartshift,
        .ctx = NULL,
    };
    logi_hidpp_set_hooks(&s_logi, &logi_hooks);

    /* Start active HID transport BEFORE console_protocol_init() so single-USB TinyUSB
     * profiles can install their CDC-ACM console transport cleanly. */
    if (bench_profile_is_usb(p)) {
        usb_hid_transport_init(&s_cfg, s_mac_str, on_host_hidpp_rx, on_link_change);
    } else {
        ble_hid_transport_init(&s_cfg, s_mac_str, on_host_hidpp_rx, on_link_change);
    }

    static harness_hid_backend_t hid_backend = {
        .is_mounted = active_transport_mounted,
        .send_mouse = NULL,
        .send_mouse_ext = active_transport_send_mouse,
        .delay_ms = NULL,
        .ctx = NULL,
        .transport_name = "usb",
    };
    hid_backend.transport_name = bench_profile_name(p);
    harness_hid_set_backend(&hid_backend);

    static const console_cmd_t c_app   = { "?app",        cmd_app_info,   "Report active profile, VID/PID, MAC, display, LED, and test phase" };
    static const console_cmd_t c_bench = { "bench",       cmd_bench,      "Inspect or update test progress phase/step/label (drives UI and LED)" };
    static const console_cmd_t c_boot  = { "?bootloader", cmd_bootloader, "Reboot ESP32-S3 directly into ROM USB download mode" };
    static const console_cmd_t c_prof  = { "profile",     cmd_profile,    "Inspect or switch HID profile / PID / BLE salt / replug" };
    static const console_cmd_t c_logi  = { "logi",        cmd_logi,       "Logitech HID++ status, dual-channel btn, slot hotplug, quirks" };

    console_protocol_register(&c_app);
    console_protocol_register(&c_bench);
    console_protocol_register(&c_boot);
    console_protocol_register(&c_prof);
    console_protocol_register(&c_logi);
    harness_hid_register_console();
    harness_fb_register_console();
    harness_probe_register_console();
    console_protocol_init();

    if (led_ok) {
        xTaskCreate(led_task, "status_led", 2560, NULL, 3, NULL);
    }

    if (status_display_init()) {
        xTaskCreate(display_task, "status_disp", 3072, NULL, 2, NULL);
    }

    ESP_LOGI(
        TAG,
        "Mos HID Bench booted: profile=%s vid=0x%04X pid=0x%04X mac=%s display=%s led=%s",
        bench_profile_name(p),
        (unsigned)bench_profile_vendor_id(p),
        (unsigned)bench_profile_effective_pid(&s_cfg),
        s_mac_str,
        status_display_is_available() ? "on" : "headless",
        status_led_is_available() ? "on" : "off");
}
