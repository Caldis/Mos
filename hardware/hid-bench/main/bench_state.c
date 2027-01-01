#include "bench_state.h"

#include <ctype.h>
#include <string.h>

void bench_state_init(bench_test_state_t *st)
{
    if (!st) {
        return;
    }
    memset(st, 0, sizeof(*st));
    st->phase = BENCH_PHASE_BOOT;
    strncpy(st->label, "BOOTING", sizeof(st->label) - 1);
}

const char *bench_phase_name(bench_test_phase_t phase)
{
    switch (phase) {
    case BENCH_PHASE_BOOT:    return "boot";
    case BENCH_PHASE_IDLE:    return "idle";
    case BENCH_PHASE_RUNNING: return "running";
    case BENCH_PHASE_PASS:    return "pass";
    case BENCH_PHASE_FAIL:    return "fail";
    case BENCH_PHASE_WARN:    return "warn";
    default:                  return "idle";
    }
}

static bool streq_ci(const char *a, const char *b)
{
    if (!a || !b) {
        return false;
    }
    while (*a && *b) {
        if (tolower((unsigned char)*a) != tolower((unsigned char)*b)) {
            return false;
        }
        a++;
        b++;
    }
    return *a == '\0' && *b == '\0';
}

bool bench_phase_parse(const char *token, bench_test_phase_t *out_phase)
{
    if (!token || !out_phase) {
        return false;
    }
    if (streq_ci(token, "boot")) {
        *out_phase = BENCH_PHASE_BOOT;
        return true;
    }
    if (streq_ci(token, "idle") || streq_ci(token, "ready")) {
        *out_phase = BENCH_PHASE_IDLE;
        return true;
    }
    if (streq_ci(token, "running") || streq_ci(token, "run")) {
        *out_phase = BENCH_PHASE_RUNNING;
        return true;
    }
    if (streq_ci(token, "pass") || streq_ci(token, "passed") || streq_ci(token, "ok")) {
        *out_phase = BENCH_PHASE_PASS;
        return true;
    }
    if (streq_ci(token, "fail") || streq_ci(token, "failed") || streq_ci(token, "err") || streq_ci(token, "error")) {
        *out_phase = BENCH_PHASE_FAIL;
        return true;
    }
    if (streq_ci(token, "warn") || streq_ci(token, "warning") || streq_ci(token, "quirk")) {
        *out_phase = BENCH_PHASE_WARN;
        return true;
    }
    return false;
}

uint8_t bench_state_progress_pct(const bench_test_state_t *st)
{
    if (!st) {
        return 0u;
    }
    if (st->phase == BENCH_PHASE_PASS) {
        return 100u;
    }
    if (st->total == 0u) {
        return 0u;
    }
    uint32_t step = st->step > st->total ? st->total : st->step;
    uint32_t pct = (step * 100u + (uint32_t)(st->total / 2u)) / (uint32_t)st->total;
    if (pct > 100u) {
        pct = 100u;
    }
    return (uint8_t)pct;
}

void bench_state_set(
    bench_test_state_t *st,
    bench_test_phase_t phase,
    uint16_t step,
    uint16_t total,
    const char *label)
{
    if (!st) {
        return;
    }
    st->phase = phase;
    if (total > 0u && step > total) {
        step = total;
    }
    st->step = step;
    st->total = total;
    if (label && label[0]) {
        size_t i = 0;
        for (; label[i] != '\0' && i + 1u < sizeof(st->label); ++i) {
            unsigned char ch = (unsigned char)label[i];
            if (ch < 32u || ch > 126u) {
                st->label[i] = ' ';
            } else {
                st->label[i] = (char)toupper(ch);
            }
        }
        st->label[i] = '\0';
    } else {
        switch (phase) {
        case BENCH_PHASE_BOOT:    strncpy(st->label, "BOOTING", sizeof(st->label) - 1); break;
        case BENCH_PHASE_IDLE:    strncpy(st->label, "READY", sizeof(st->label) - 1); break;
        case BENCH_PHASE_RUNNING: strncpy(st->label, "TESTING", sizeof(st->label) - 1); break;
        case BENCH_PHASE_PASS:    strncpy(st->label, "ALL PASS", sizeof(st->label) - 1); break;
        case BENCH_PHASE_FAIL:    strncpy(st->label, "FAILED", sizeof(st->label) - 1); break;
        case BENCH_PHASE_WARN:    strncpy(st->label, "QUIRK ON", sizeof(st->label) - 1); break;
        default:                  strncpy(st->label, "READY", sizeof(st->label) - 1); break;
        }
        st->label[sizeof(st->label) - 1] = '\0';
    }
}
