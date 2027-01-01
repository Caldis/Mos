#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    BENCH_PROFILE_USB_MOUSE    = 0,
    BENCH_PROFILE_USB_BOLT     = 1,
    BENCH_PROFILE_USB_UNIFYING = 2,
    BENCH_PROFILE_BLE_MOUSE    = 3,
    BENCH_PROFILE_BLE_LOGI     = 4,
    BENCH_PROFILE_BLE_LOGI_KBD = 5,
    BENCH_PROFILE_COUNT
} bench_profile_t;

typedef struct {
    uint8_t  profile;         /* bench_profile_t */
    uint8_t  ble_addr_salt;   /* increments on `profile ble-reseed` to bust macOS GATT cache */
    uint16_t pid_override;    /* 0 = use safe default test PID; non-zero = explicit PID (e.g. 0xC548) */
} bench_nvs_cfg_t;

const char *bench_profile_name(bench_profile_t p);
const char *bench_profile_short_label(bench_profile_t p);
bool        bench_profile_parse(const char *name, bench_profile_t *out);
bool        bench_profile_is_usb(bench_profile_t p);
bool        bench_profile_is_ble(bench_profile_t p);
bool        bench_profile_is_logi(bench_profile_t p);
uint16_t    bench_profile_vendor_id(bench_profile_t p);
uint16_t    bench_profile_default_pid(bench_profile_t p);
uint16_t    bench_profile_effective_pid(const bench_nvs_cfg_t *cfg);
const char *bench_profile_product_name(bench_profile_t p);

/* Derive a chip-unique, deterministic per-profile BLE Static Random Address (little-endian).
 * Each BLE profile (ble_mouse / ble_logi / ble_logi_kbd) gets a stable independent address so
 * macOS keeps separate GATT caches and persistent NVS bonds without colliding across boards. */
void bench_ble_derive_static_addr(
    const uint8_t base_mac[6],
    bench_profile_t profile,
    uint8_t salt,
    uint8_t out_addr_le[6]);
void bench_ble_format_addr_le(const uint8_t addr_le[6], char *buf, size_t len);

void bench_config_defaults(bench_nvs_cfg_t *out);
bool bench_config_load(bench_nvs_cfg_t *out);
bool bench_config_save(const bench_nvs_cfg_t *cfg);

#ifdef __cplusplus
}
#endif
