/* SPDX-License-Identifier: Apache-2.0 */
/* MicroPython ports/embed bare-metal port + exact cycle-accurate GC hook
 * (Zero modifications to upstream /tmp/w15_py_src!). */

#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include "soc_regs.h"
#include "py/compile.h"
#include "py/gc.h"
#include "py/mphal.h"
#include "py/runtime.h"
#include "py/stackctrl.h"
#include "shared/runtime/gchelper.h"
#include "port/micropython_embed.h"

volatile uint32_t g_in_mpy_gc        = 0U;
volatile uint32_t g_mpy_gc_count     = 0U;
volatile uint64_t g_mpy_gc_total_cyc = 0ULL;
volatile uint64_t g_mpy_gc_max_cyc   = 0ULL;
volatile uint64_t g_mpy_gc_last_cyc  = 0ULL;

/* Optional ISR cycle subtraction hook (used in Experiment 2 so net GC work is also tracked) */
volatile uint64_t g_mpy_gc_isr_cyc_acc = 0ULL;

static inline uint64_t mpy_rd_cycle(void) {
    uint64_t v;
    __asm__ volatile("csrr %0, mcycle" : "=r"(v));
    return v;
}

static inline void w15_uart_putc(char c) {
    while (CON_STATUS & 1ULL) {}
    CON_TXDATA = (uint64_t)(uint8_t)c;
}

void mp_hal_stdout_tx_strn_cooked(const char *str, size_t len) {
    for (size_t i = 0; i < len; ++i) {
        if (str[i] == '\n') w15_uart_putc('\r');
        w15_uart_putc(str[i]);
    }
}

void mp_embed_init(void *gc_heap, size_t gc_heap_size, void *stack_top) {
    mp_stack_set_top(stack_top);
    gc_init(gc_heap, (uint8_t *)gc_heap + gc_heap_size);
    mp_init();
}

void mp_embed_deinit(void) {
    mp_deinit();
}

#if MICROPY_ENABLE_GC
void gc_collect(void) {
    g_in_mpy_gc = 1U;
    __asm__ volatile("" ::: "memory");
    uint64_t t0 = mpy_rd_cycle();

    gc_collect_start();
    gc_helper_collect_regs_and_stack();
    gc_collect_end();

    uint64_t dt = mpy_rd_cycle() - t0;
    __asm__ volatile("" ::: "memory");
    g_in_mpy_gc = 0U;

    g_mpy_gc_count++;
    g_mpy_gc_total_cyc += dt;
    g_mpy_gc_last_cyc = dt;
    if (dt > g_mpy_gc_max_cyc) {
        g_mpy_gc_max_cyc = dt;
    }
}
#endif

void nlr_jump_fail(void *val) {
    (void)val;
    for (;;) {
        __asm__ volatile("wfi");
    }
}

#ifndef NDEBUG
void __assert_func(const char *file, int line, const char *func, const char *expr) {
    (void)file; (void)line; (void)func; (void)expr;
    for (;;) {
        __asm__ volatile("wfi");
    }
}
#endif
