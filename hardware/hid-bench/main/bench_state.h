#pragma once

/*
 * bench_state — host-portable test progress & status state machine shared by
 * serial telemetry (`?app`, `bench status`), optional status display UI, and
 * optional onboard RGB status LED (e.g. Waveshare ESP32-S3-Zero GPIO21).
 */

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    BENCH_PHASE_BOOT = 0,
    BENCH_PHASE_IDLE = 1,
    BENCH_PHASE_RUNNING = 2,
    BENCH_PHASE_PASS = 3,
    BENCH_PHASE_FAIL = 4,
    BENCH_PHASE_WARN = 5,
} bench_test_phase_t;

typedef struct {
    bench_test_phase_t phase;
    uint16_t step;
    uint16_t total;
    char label[28];
} bench_test_state_t;

void bench_state_init(bench_test_state_t *st);
const char *bench_phase_name(bench_test_phase_t phase);
bool bench_phase_parse(const char *token, bench_test_phase_t *out_phase);
uint8_t bench_state_progress_pct(const bench_test_state_t *st);
void bench_state_set(
    bench_test_state_t *st,
    bench_test_phase_t phase,
    uint16_t step,
    uint16_t total,
    const char *label);

#ifdef __cplusplus
}
#endif
