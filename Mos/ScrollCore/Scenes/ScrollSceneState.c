#include "ScrollSceneState.h"
#include <stdatomic.h>

_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "Scroll decisions require lock-free 64-bit reads");

static atomic_ullong decision;

// The Dock worker owns bit zero. The main run loop owns the regional revision.
uint64_t MosScrollSceneRead(void) {
    return atomic_load_explicit(&decision, memory_order_acquire);
}

void MosScrollSceneSetGlobal(bool active) {
    if (active) {
        atomic_fetch_or_explicit(&decision, 1ull, memory_order_release);
    } else {
        atomic_fetch_and_explicit(&decision, ~1ull, memory_order_release);
    }
}

void MosScrollSceneSetRegion(uint64_t revision) {
    unsigned long long old = atomic_load_explicit(&decision, memory_order_relaxed);
    while (!atomic_compare_exchange_weak_explicit(&decision, &old, (revision << 1) | (old & 1),
                                                   memory_order_release, memory_order_relaxed)) {}
}
