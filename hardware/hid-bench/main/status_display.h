#pragma once

/*
 * status_display — optional, zero-LVGL, resolution-agnostic centered status screen.
 *
 * Firmware core is strictly headless-first: all automation runs over serial console
 * (`OK:` / `ERR:` / `EVT:`). When a screen backend is enabled via Kconfig and
 * detected at boot, this module draws centered uppercase ASCII status text using
 * an embedded 5x7 bitmap font auto-scaled to fit any panel resolution (360x360,
 * 466x466, 240x320, 128x128, etc.) with DMA-synchronized strip flushes and full
 * `esp-harness-fb` (`?dump`) capture parity.
 */

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    char title[24];
    char profile[24];
    char link[24];
    char detail[28];
    char stats[28];
} status_display_model_t;

/* Host-portable pure row renderer (little-endian RGB565, shared by panel DMA & ?dump). */
bool status_display_render_row_le(
    const status_display_model_t *model,
    uint16_t width,
    uint16_t height,
    uint16_t y,
    uint16_t *out_rgb565_le);

bool status_display_init(void);
bool status_display_is_available(void);
void status_display_dimensions(uint16_t *out_w, uint16_t *out_h);
void status_display_render(const status_display_model_t *model);

#ifdef __cplusplus
}
#endif
