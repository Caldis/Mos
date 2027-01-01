#include "status_led.h"

#include <string.h>

#ifdef ESP_PLATFORM
#include <stdatomic.h>
#include "driver/rmt_encoder.h"
#include "driver/rmt_tx.h"
#include "esp_log.h"
#endif

/* ── Host-Portable Pure Color & Smoothstep Policy ─────────────────────────── */

uint8_t status_led_breathe_level(uint64_t elapsed_ms, uint32_t period_ms, uint8_t peak)
{
    if (period_ms < 2u) {
        return peak;
    }
    uint32_t half = period_ms / 2u;
    uint32_t phase = (uint32_t)(elapsed_ms % period_ms);
    if (phase > half) {
        phase = period_ms - phase;
    }
    uint32_t x = (uint32_t)(((uint64_t)phase * 1024ull) / (uint64_t)half);
    const uint64_t smooth = (uint64_t)x * (uint64_t)x * (3072ull - 2ull * (uint64_t)x);
    return (uint8_t)(((uint64_t)peak * smooth + (1ull << 29)) >> 30);
}

void status_led_compute_rgb(
    bench_test_phase_t phase,
    bool link_up,
    bool quirk_active,
    uint64_t elapsed_ms,
    uint8_t out_rgb[3],
    const char **out_state_name)
{
    uint8_t r = 0, g = 0, b = 0;
    const char *name = "off";

    if (phase == BENCH_PHASE_FAIL) {
        r = 16u; g = 0u; b = 0u; /* Solid red */
        name = "fail";
    } else if (phase == BENCH_PHASE_RUNNING) {
        r = 0u; g = 0u; b = status_led_breathe_level(elapsed_ms, 2000u, 12u); /* 2s smoothstep blue */
        name = "running";
    } else if (phase == BENCH_PHASE_WARN || quirk_active) {
        uint8_t sub = (uint8_t)((elapsed_ms / 250ull) % 4ull);
        if (sub == 0u || sub == 2u) {
            r = 16u; g = 6u; b = 0u; /* Double-flash amber */
        }
        name = "warn";
    } else if (phase == BENCH_PHASE_BOOT) {
        r = 0u; g = 0u; b = 12u; /* Solid blue during initial boot grace */
        name = "boot";
    } else if (!link_up) {
        /* 1 Hz slow-blinking yellow: powered but host link down / USB suspended / unauthorized / BLE disconnected. */
        if (((elapsed_ms / 500ull) % 2ull) == 0u) {
            r = 10u; g = 10u; b = 0u;
        }
        name = "waiting";
    } else if (phase == BENCH_PHASE_PASS) {
        r = 0u; g = 14u; b = 0u; /* Solid green */
        name = "pass";
    } else {
        r = 0u; g = 14u; b = 0u; /* Solid green (mounted & ready) */
        name = "ready";
    }

    if (out_rgb) {
        out_rgb[0] = r;
        out_rgb[1] = g;
        out_rgb[2] = b;
    }
    if (out_state_name) {
        *out_state_name = name;
    }
}

/* ── ESP32-S3 Native RMT TX Driver (Zero Managed Components) ─────────────── */

#ifdef ESP_PLATFORM

static const char *TAG = "status_led";

#define LED_RESOLUTION_HZ 10000000u /* 0.1 us per tick */

static rmt_channel_handle_t s_channel = NULL;
static rmt_encoder_handle_t s_encoder = NULL;
static bool s_ready = false;
static bool s_rgb_order = true;
static uint8_t s_last_rgb[3] = {0xFFu, 0xFFu, 0xFFu};
static uint32_t s_transitions = 0;
static uint32_t s_breathe_level_mask = 0;
static atomic_uint_least32_t s_submitted_rgb = 0;
static const char *s_state_name = "disabled";

bool status_led_init(int gpio_num, bool rgb_order)
{
    if (gpio_num < 0) {
        ESP_LOGI(TAG, "Status LED disabled by configuration (gpio=-1)");
        s_state_name = "disabled";
        return false;
    }
    s_rgb_order = rgb_order;

    rmt_tx_channel_config_t chan_cfg = {
        .gpio_num = (gpio_num_t)gpio_num,
        .clk_src = RMT_CLK_SRC_DEFAULT,
        .resolution_hz = LED_RESOLUTION_HZ,
        .mem_block_symbols = 64,
        .trans_queue_depth = 2,
    };
    esp_err_t err = rmt_new_tx_channel(&chan_cfg, &s_channel);
    if (err != ESP_OK) {
        ESP_LOGW(TAG, "RMT TX channel init failed on GPIO%d (%s); LED disabled", gpio_num, esp_err_to_name(err));
        s_channel = NULL;
        s_state_name = "disabled";
        return false;
    }

    /* WS2812 timings @ 10 MHz: 0 = 0.3us H + 0.9us L, 1 = 0.9us H + 0.3us L, MSB first. */
    rmt_bytes_encoder_config_t enc_cfg = {
        .bit0 = { .level0 = 1, .duration0 = 3, .level1 = 0, .duration1 = 9 },
        .bit1 = { .level0 = 1, .duration0 = 9, .level1 = 0, .duration1 = 3 },
        .flags = { .msb_first = 1 },
    };
    err = rmt_new_bytes_encoder(&enc_cfg, &s_encoder);
    if (err != ESP_OK) {
        ESP_LOGW(TAG, "RMT bytes encoder init failed (%s); LED disabled", esp_err_to_name(err));
        rmt_del_channel(s_channel);
        s_channel = NULL;
        s_state_name = "disabled";
        return false;
    }

    err = rmt_enable(s_channel);
    if (err != ESP_OK) {
        ESP_LOGW(TAG, "RMT enable failed (%s); LED disabled", esp_err_to_name(err));
        rmt_del_encoder(s_encoder);
        rmt_del_channel(s_channel);
        s_encoder = NULL;
        s_channel = NULL;
        s_state_name = "disabled";
        return false;
    }

    s_ready = true;
    s_last_rgb[0] = 0xFFu;
    s_last_rgb[1] = 0xFFu;
    s_last_rgb[2] = 0xFFu;
    status_led_update(BENCH_PHASE_BOOT, false, false, 0);
    ESP_LOGI(TAG, "Onboard WS2812 status LED ready on GPIO%d (%s order)", gpio_num, rgb_order ? "RGB" : "GRB");
    return true;
}

bool status_led_is_available(void)
{
    return s_ready;
}

void status_led_update(bench_test_phase_t phase, bool link_up, bool quirk_active, uint64_t elapsed_ms)
{
    uint8_t desired[3] = {0, 0, 0};
    const char *name = "off";
    status_led_compute_rgb(phase, link_up, quirk_active, elapsed_ms, desired, &name);

    if (!s_ready) {
        return;
    }
    if (memcmp(s_last_rgb, desired, sizeof(desired)) == 0 && strcmp(s_state_name, name) == 0) {
        return;
    }
    if (rmt_tx_wait_all_done(s_channel, 20) != ESP_OK) {
        return;
    }

    static uint8_t payload[3];
    if (s_rgb_order) {
        /* Waveshare ESP32-S3-Zero onboard WS2812 expects RGB byte order. */
        payload[0] = desired[0];
        payload[1] = desired[1];
        payload[2] = desired[2];
    } else {
        /* Standard WS2812B expects GRB byte order. */
        payload[0] = desired[1];
        payload[1] = desired[0];
        payload[2] = desired[2];
    }

    rmt_transmit_config_t tx_cfg = { .loop_count = 0 };
    esp_err_t err = rmt_transmit(s_channel, s_encoder, payload, sizeof(payload), &tx_cfg);
    if (err == ESP_OK) {
        err = rmt_tx_wait_all_done(s_channel, 20);
    }
    if (err == ESP_OK) {
        if (memcmp(s_last_rgb, desired, sizeof(desired)) != 0) {
            s_transitions++;
        }
        if (phase == BENCH_PHASE_RUNNING && desired[2] < 32u) {
            s_breathe_level_mask |= (1u << desired[2]);
        }
        memcpy(s_last_rgb, desired, sizeof(desired));
        uint32_t packed = ((uint32_t)desired[0] << 16) | ((uint32_t)desired[1] << 8) | (uint32_t)desired[2];
        atomic_store_explicit(&s_submitted_rgb, packed, memory_order_relaxed);
        s_state_name = name;
    }
}

uint32_t status_led_rgb(void)
{
    return atomic_load_explicit(&s_submitted_rgb, memory_order_relaxed);
}

uint32_t status_led_transitions(void)
{
    return s_transitions;
}

unsigned status_led_breathe_levels_seen(void)
{
    unsigned count = 0;
    uint32_t mask = s_breathe_level_mask;
    while (mask != 0u) {
        count += (mask & 1u);
        mask >>= 1;
    }
    return count;
}

const char *status_led_state_name(void)
{
    return s_state_name;
}

#else /* Host stubs for unit tests */

bool status_led_init(int gpio_num, bool rgb_order) { (void)gpio_num; (void)rgb_order; return false; }
bool status_led_is_available(void) { return false; }
void status_led_update(bench_test_phase_t phase, bool link_up, bool quirk_active, uint64_t elapsed_ms)
{
    (void)phase; (void)link_up; (void)quirk_active; (void)elapsed_ms;
}
uint32_t status_led_rgb(void) { return 0; }
uint32_t status_led_transitions(void) { return 0; }
unsigned status_led_breathe_levels_seen(void) { return 0; }
const char *status_led_state_name(void) { return "host"; }

#endif
