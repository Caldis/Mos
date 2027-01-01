#pragma once

/*
 * status_led — optional onboard WS2812 RGB status LED driven via ESP-IDF native
 * RMT TX bytes encoder (zero managed components; Waveshare ESP32-S3-Zero uses
 * GPIO21 with RGB byte order per https://docs.waveshare.com/ESP32-S3-Zero/FAQ).
 *
 * Color & brightness palette follows the local esp32-vehicle-dashboard bridge_led
 * convention (desk-safe brightness <= 16/255):
 *   - boot:    solid blue   (0, 0, 12)
 *   - waiting: solid yellow (10, 10, 0)   [unmounted / waiting for USB or BLE]
 *   - ready:   solid green  (0, 14, 0)    [mounted idle or PASS]
 *   - running: 2s smoothstep breathing blue (0, 0, 0..12)
 *   - warn:    double-flash amber (16, 6, 0) [quirk / fault-injection active]
 *   - fail:    solid red    (16, 0, 0)
 *
 * LED state and transition counters record successful RMT submissions for
 * observability; they never replace host-side HID / protocol verification.
 */

#include <stdbool.h>
#include <stdint.h>

#include "bench_state.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Pure integer smoothstep envelope: dark -> peak -> dark over period_ms. */
uint8_t status_led_breathe_level(uint64_t elapsed_ms, uint32_t period_ms, uint8_t peak);

/* Host-portable color & state policy mapping bench state to RGB (0..255). */
void status_led_compute_rgb(
    bench_test_phase_t phase,
    bool link_up,
    bool quirk_active,
    uint64_t elapsed_ms,
    uint8_t out_rgb[3],
    const char **out_state_name);

bool status_led_init(int gpio_num, bool rgb_order);
bool status_led_is_available(void);
void status_led_update(bench_test_phase_t phase, bool link_up, bool quirk_active, uint64_t elapsed_ms);

/* Last successfully submitted RGB snapshot (0xRRGGBB), transition count, and state label. */
uint32_t status_led_rgb(void);
uint32_t status_led_transitions(void);
unsigned status_led_breathe_levels_seen(void);
const char *status_led_state_name(void);

#ifdef __cplusplus
}
#endif
