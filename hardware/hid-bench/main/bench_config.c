#include "bench_config.h"

#include <stdio.h>
#include <string.h>

#ifdef ESP_PLATFORM
#include "esp_log.h"
#include "harness/nvs_store.h"
#include "sdkconfig.h"
#endif

#define BENCH_NVS_NS      "mos_hid"
#define BENCH_NVS_KEY     "cfg"
#define BENCH_NVS_SCHEMA  1u

static uint32_t s_nvs_gen = 0;
static bool s_nvs_write_protected = false;

const char *bench_profile_name(bench_profile_t p)
{
    switch (p) {
    case BENCH_PROFILE_USB_MOUSE:    return "usb_mouse";
    case BENCH_PROFILE_USB_BOLT:     return "usb_bolt";
    case BENCH_PROFILE_USB_UNIFYING: return "usb_unifying";
    case BENCH_PROFILE_BLE_MOUSE:    return "ble_mouse";
    case BENCH_PROFILE_BLE_LOGI:     return "ble_logi";
    case BENCH_PROFILE_BLE_LOGI_KBD: return "ble_logi_kbd";
    default:                         return "unknown";
    }
}

const char *bench_profile_short_label(bench_profile_t p)
{
    switch (p) {
    case BENCH_PROFILE_USB_MOUSE:    return "USB MOUSE";
    case BENCH_PROFILE_USB_BOLT:     return "USB BOLT";
    case BENCH_PROFILE_USB_UNIFYING: return "USB UNIFY";
    case BENCH_PROFILE_BLE_MOUSE:    return "BLE MOUSE";
    case BENCH_PROFILE_BLE_LOGI:     return "BLE HID++";
    case BENCH_PROFILE_BLE_LOGI_KBD: return "BLE COMBO";
    default:                         return "UNKNOWN";
    }
}

bool bench_profile_parse(const char *name, bench_profile_t *out)
{
    if (!name || !out) {
        return false;
    }
    if (strcmp(name, "usb_mouse") == 0 || strcmp(name, "usb-mouse") == 0) {
        *out = BENCH_PROFILE_USB_MOUSE;
        return true;
    }
    if (strcmp(name, "usb_bolt") == 0 || strcmp(name, "usb-bolt") == 0 || strcmp(name, "bolt") == 0) {
        *out = BENCH_PROFILE_USB_BOLT;
        return true;
    }
    if (strcmp(name, "usb_unifying") == 0 || strcmp(name, "usb-unifying") == 0 || strcmp(name, "unifying") == 0) {
        *out = BENCH_PROFILE_USB_UNIFYING;
        return true;
    }
    if (strcmp(name, "ble_mouse") == 0 || strcmp(name, "ble-mouse") == 0) {
        *out = BENCH_PROFILE_BLE_MOUSE;
        return true;
    }
    if (strcmp(name, "ble_logi") == 0 || strcmp(name, "ble-logi") == 0 || strcmp(name, "ble") == 0) {
        *out = BENCH_PROFILE_BLE_LOGI;
        return true;
    }
    if (strcmp(name, "ble_logi_kbd") == 0 || strcmp(name, "ble-logi-kbd") == 0 ||
        strcmp(name, "ble_m720") == 0 || strcmp(name, "m720") == 0) {
        *out = BENCH_PROFILE_BLE_LOGI_KBD;
        return true;
    }
    return false;
}

bool bench_profile_is_usb(bench_profile_t p)
{
    return p == BENCH_PROFILE_USB_MOUSE ||
           p == BENCH_PROFILE_USB_BOLT ||
           p == BENCH_PROFILE_USB_UNIFYING;
}

bool bench_profile_is_ble(bench_profile_t p)
{
    return p == BENCH_PROFILE_BLE_MOUSE ||
           p == BENCH_PROFILE_BLE_LOGI ||
           p == BENCH_PROFILE_BLE_LOGI_KBD;
}

bool bench_profile_is_logi(bench_profile_t p)
{
    return p == BENCH_PROFILE_USB_BOLT ||
           p == BENCH_PROFILE_USB_UNIFYING ||
           p == BENCH_PROFILE_BLE_LOGI ||
           p == BENCH_PROFILE_BLE_LOGI_KBD;
}

uint16_t bench_profile_vendor_id(bench_profile_t p)
{
    return bench_profile_is_logi(p) ? 0x046Du : 0x303Au;
}

uint16_t bench_profile_default_pid(bench_profile_t p)
{
    /* Safe synthetic PIDs by default to avoid colliding with real mice or Logi Options+;
     * use `profile pid 0xC548` (Bolt) or `0xC52B` (Unifying) when testing exact receiver PIDs. */
    switch (p) {
    case BENCH_PROFILE_USB_MOUSE:    return 0x4004u;
    case BENCH_PROFILE_USB_BOLT:     return 0xBEE2u;
    case BENCH_PROFILE_USB_UNIFYING: return 0xBEE1u;
    case BENCH_PROFILE_BLE_MOUSE:    return 0x4005u;
    case BENCH_PROFILE_BLE_LOGI:     return 0xBEE3u;
    case BENCH_PROFILE_BLE_LOGI_KBD: return 0xBEE4u;
    default:                         return 0x4004u;
    }
}

uint16_t bench_profile_effective_pid(const bench_nvs_cfg_t *cfg)
{
    if (!cfg) {
        return 0xBEE2u;
    }
    if (cfg->pid_override != 0) {
        return cfg->pid_override;
    }
    return bench_profile_default_pid((bench_profile_t)cfg->profile);
}

const char *bench_profile_product_name(bench_profile_t p)
{
    switch (p) {
    case BENCH_PROFILE_USB_MOUSE:    return "Mos Test Mouse (USB)";
    case BENCH_PROFILE_USB_BOLT:     return "Mos Test Mouse (USB+)";
    case BENCH_PROFILE_USB_UNIFYING: return "Mos Test Mouse (USB-U)";
    case BENCH_PROFILE_BLE_MOUSE:    return "Mos Test Mouse (BLE)";
    case BENCH_PROFILE_BLE_LOGI:     return "Mos Test Mouse (BLE+)";
    case BENCH_PROFILE_BLE_LOGI_KBD: return "Mos Test Mouse (Combo)";
    default:                         return "Mos Test Mouse";
    }
}

void bench_ble_derive_static_addr(
    const uint8_t base_mac[6],
    bench_profile_t profile,
    uint8_t salt,
    uint8_t out_addr_le[6])
{
    if (!base_mac || !out_addr_le) {
        return;
    }
    uint8_t p = (uint8_t)profile;
    /* NimBLE static random address is little-endian; MSB byte[5] top 2 bits MUST be 11 (0xC0). */
    out_addr_le[0] = (uint8_t)(base_mac[5] ^ (uint8_t)(0x12u + p * 0x17u + salt * 0x29u));
    out_addr_le[1] = base_mac[4];
    out_addr_le[2] = base_mac[3];
    out_addr_le[3] = base_mac[2];
    out_addr_le[4] = (uint8_t)(base_mac[1] ^ (uint8_t)(0x05u + p * 0x0Du));
    out_addr_le[5] = (uint8_t)(0xC0u | ((base_mac[0] ^ p ^ salt) & 0x3Fu));
    /* Spec guard: random 46 bits must not be all 0 or all 1. */
    if ((out_addr_le[0] == 0u && out_addr_le[1] == 0u && out_addr_le[2] == 0u &&
         out_addr_le[3] == 0u && out_addr_le[4] == 0u && (out_addr_le[5] & 0x3Fu) == 0u) ||
        (out_addr_le[0] == 0xFFu && out_addr_le[1] == 0xFFu && out_addr_le[2] == 0xFFu &&
         out_addr_le[3] == 0xFFu && out_addr_le[4] == 0xFFu && (out_addr_le[5] & 0x3Fu) == 0x3Fu)) {
        out_addr_le[0] ^= 0x5Au;
    }
}

void bench_ble_format_addr_le(const uint8_t addr_le[6], char *buf, size_t len)
{
    if (!buf || len == 0u) {
        return;
    }
    if (!addr_le) {
        buf[0] = '\0';
        return;
    }
    snprintf(
        buf,
        len,
        "%02X:%02X:%02X:%02X:%02X:%02X",
        (unsigned)addr_le[5],
        (unsigned)addr_le[4],
        (unsigned)addr_le[3],
        (unsigned)addr_le[2],
        (unsigned)addr_le[1],
        (unsigned)addr_le[0]);
}

void bench_config_defaults(bench_nvs_cfg_t *out)
{
    if (!out) {
        return;
    }
    memset(out, 0, sizeof(*out));
#if defined(CONFIG_HID_BENCH_DEFAULT_PROFILE_USB_MOUSE)
    out->profile = (uint8_t)BENCH_PROFILE_USB_MOUSE;
#elif defined(CONFIG_HID_BENCH_DEFAULT_PROFILE_USB_UNIFYING)
    out->profile = (uint8_t)BENCH_PROFILE_USB_UNIFYING;
#elif defined(CONFIG_HID_BENCH_DEFAULT_PROFILE_BLE_MOUSE)
    out->profile = (uint8_t)BENCH_PROFILE_BLE_MOUSE;
#elif defined(CONFIG_HID_BENCH_DEFAULT_PROFILE_BLE_LOGI)
    out->profile = (uint8_t)BENCH_PROFILE_BLE_LOGI;
#elif defined(CONFIG_HID_BENCH_DEFAULT_PROFILE_BLE_LOGI_KBD)
    out->profile = (uint8_t)BENCH_PROFILE_BLE_LOGI_KBD;
#else
    out->profile = (uint8_t)BENCH_PROFILE_USB_BOLT;
#endif
    out->ble_addr_salt = 0;
    out->pid_override = 0;
}

bool bench_config_load(bench_nvs_cfg_t *out)
{
    bench_config_defaults(out);
#ifdef ESP_PLATFORM
    harness_nvs_info_t info;
    memset(&info, 0, sizeof(info));
    bench_nvs_cfg_t loaded;
    esp_err_t err = harness_nvs_load_ex(
        BENCH_NVS_NS,
        BENCH_NVS_KEY,
        BENCH_NVS_SCHEMA,
        &loaded,
        sizeof(loaded),
        &info);
    s_nvs_write_protected = info.write_protected;
    if (err == ESP_OK && loaded.profile < (uint8_t)BENCH_PROFILE_COUNT) {
        *out = loaded;
        s_nvs_gen = info.generation;
        return true;
    }
    s_nvs_gen = 0;
    return false;
#else
    return false;
#endif
}

bool bench_config_save(const bench_nvs_cfg_t *cfg)
{
    if (!cfg || cfg->profile >= (uint8_t)BENCH_PROFILE_COUNT) {
        return false;
    }
#ifdef ESP_PLATFORM
    uint32_t new_gen = 0;
    esp_err_t err = harness_nvs_save_cas_verified(
        BENCH_NVS_NS,
        BENCH_NVS_KEY,
        BENCH_NVS_SCHEMA,
        cfg,
        sizeof(*cfg),
        s_nvs_gen,
        s_nvs_write_protected,
        &new_gen);
    if (err == ESP_OK) {
        s_nvs_gen = new_gen;
        return true;
    }
    ESP_LOGW("bench_cfg", "NVS save failed: 0x%x", err);
    return false;
#else
    return true;
#endif
}
