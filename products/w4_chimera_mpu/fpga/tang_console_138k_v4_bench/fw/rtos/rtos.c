// SPDX-License-Identifier: Apache-2.0
// Tang Console 138K v4 Unmodified Upstream FreeRTOS-Kernel Integration,
// Chimera-Nano Preemption Hooks, 1 kHz Tick ISR Jitter Sampler, Task 0 (RT),
// & Task 1 (Interactive UART/USB-CDC Shell + Dynamic Loader Bridge)
#include "soc_regs.h"
#include "rtos.h"

#include "FreeRTOS.h"
#include "task.h"
#include "semphr.h"

// 1.5 MiB FreeRTOS heap_4 placed cleanly inside REAL 1 GiB DDR3 (`0x4020_0000`)!
uint8_t ucHeap[configTOTAL_HEAP_SIZE] __attribute__((section(".ddr_heap"), aligned(16)));

rtos_state_t g_rtos;
volatile rtos_telemetry_t *const g_telem = (volatile rtos_telemetry_t *)(uintptr_t)DDR_TELEM_BASE;

// Symbols shared with `freertos_risc_v_chip_specific_extensions.h` & `port.c`
volatile uint64_t g_freertos_isr_entry_cyc = 0ULL;
volatile uint64_t g_freertos_isr_was_guest = 0ULL;
extern void * volatile pxCurrentTCB;
extern uint64_t ullNextTime;
extern const size_t uxTimerIncrementsForOneTick;

extern volatile uint64_t chimera_guest_resume_pc;
extern volatile uint64_t chimera_guest_saved_sp;
extern volatile uint64_t sw_wdt_resume_pc;
extern volatile uint64_t sw_wdt_saved_sp;

static TaskHandle_t      g_task0_handle = NULL;
static TaskHandle_t      g_task1_handle = NULL;
static TaskHandle_t      g_task2_handle = NULL;
static SemaphoreHandle_t g_con_mtx      = NULL;
static SemaphoreHandle_t g_state_mtx    = NULL;

// Jitter capture ring & FromISR wakeup benchmark hooks (for `rtbench`)
static volatile uint32_t *g_jit_cap_buf   = NULL;
static volatile uint32_t  g_jit_cap_max   = 0U;
static volatile uint32_t  g_jit_cap_cnt   = 0U;
static volatile uint64_t  g_jit_cap_gp    = 0ULL;
static volatile SemaphoreHandle_t g_isr_bench_sem = NULL;
static volatile uint64_t *g_isr_bench_ts  = NULL;

void rtos_jitter_reset_capture(uint32_t *buf, uint32_t cap) {
    taskENTER_CRITICAL();
    g_jit_cap_buf = buf;
    g_jit_cap_max = cap;
    g_jit_cap_cnt = 0U;
    g_jit_cap_gp  = 0ULL;
    taskEXIT_CRITICAL();
}

uint32_t rtos_jitter_stop_capture(uint64_t *guest_preempt_out) {
    taskENTER_CRITICAL();
    uint32_t n = g_jit_cap_cnt;
    uint64_t gp = g_jit_cap_gp;
    g_jit_cap_buf = NULL;
    g_jit_cap_max = 0U;
    taskEXIT_CRITICAL();
    if (guest_preempt_out) *guest_preempt_out = gp;
    return n;
}

void rtos_isr_sem_arm(void *sem_handle, uint64_t *isr_ts_out) {
    taskENTER_CRITICAL();
    g_isr_bench_ts  = isr_ts_out;
    g_isr_bench_sem = (SemaphoreHandle_t)sem_handle;
    taskEXIT_CRITICAL();
}

// ============================================================================
// 1. Thread-Safe Unified Console I/O (UART + USB-CDC Tee, RV64A Spinlock)
// ============================================================================
static void con_putc_raw(char c) {
    while (CON_STATUS & 1ULL) {}
    CON_TXDATA = (uint64_t)(uint8_t)c;
}

static inline void rtos_mutex_lock(volatile uint32_t *lock) {
    if (xTaskGetSchedulerState() == taskSCHEDULER_RUNNING) {
        SemaphoreHandle_t m = (lock == &g_rtos.con_lock) ? g_con_mtx : g_state_mtx;
        if (m != NULL) {
            xSemaphoreTake(m, portMAX_DELAY);
            return;
        }
    }
    while (rv64a_amoswap_w(lock, 1U) != 0U) {}
}

static inline void rtos_mutex_unlock(volatile uint32_t *lock) {
    if (xTaskGetSchedulerState() == taskSCHEDULER_RUNNING) {
        SemaphoreHandle_t m = (lock == &g_rtos.con_lock) ? g_con_mtx : g_state_mtx;
        if (m != NULL) {
            xSemaphoreGive(m);
            return;
        }
    }
    rv64a_amoswap_w(lock, 0U);
}

void con_putc(char c) {
    rtos_mutex_lock(&g_rtos.con_lock);
    if (c == '\n') con_putc_raw('\r');
    con_putc_raw(c);
    rtos_mutex_unlock(&g_rtos.con_lock);
}

void con_puts(const char *s) {
    rtos_mutex_lock(&g_rtos.con_lock);
    while (*s) {
        if (*s == '\n') con_putc_raw('\r');
        con_putc_raw(*s++);
    }
    rtos_mutex_unlock(&g_rtos.con_lock);
}

void con_put_u64(uint64_t v) {
    char buf[24];
    int n = 0;
    if (v == 0ULL) { con_putc('0'); return; }
    while (v > 0ULL) {
        buf[n++] = (char)('0' + (v % 10ULL));
        v /= 10ULL;
    }
    rtos_mutex_lock(&g_rtos.con_lock);
    while (n > 0) con_putc_raw(buf[--n]);
    rtos_mutex_unlock(&g_rtos.con_lock);
}

void con_put_hex(uint64_t v, int nibbles) {
    static const char hx[] = "0123456789ABCDEF";
    rtos_mutex_lock(&g_rtos.con_lock);
    for (int i = nibbles - 1; i >= 0; --i) {
        con_putc_raw(hx[(v >> (i * 4)) & 0xFULL]);
    }
    rtos_mutex_unlock(&g_rtos.con_lock);
}

int con_getc_nonblock(void) {
    if (CON_STATUS & (1ULL << 2)) return -1;
    uint64_t r = CON_RXDATA;
    if (r & (1ULL << 31)) return -1;
    return (int)(r & 0xFFULL);
}

void rtos_yield(void) {
    taskYIELD();
}

// ============================================================================
// 2. Unmodified FreeRTOS-Kernel Hooks (Tick ISR, Chimera Exception, GPIO MEI)
// ============================================================================
void vApplicationTickHook(void) {
    // At tick entry, portASM.S just ran portUPDATE_MTIMER_COMPARE_REGISTER so:
    //   scheduled_tick_time = ullNextTime - 2 * uxTimerIncrementsForOneTick
    uint64_t sched_t = ullNextTime - (2ULL * (uint64_t)uxTimerIncrementsForOneTick);
    uint64_t entry_t = g_freertos_isr_entry_cyc;
    uint64_t jitter  = (entry_t >= sched_t) ? (entry_t - sched_t) : 0ULL;
    if (jitter > 500000ULL) jitter = 0ULL; // clamp first-tick startup wrap if any

    if (jitter < g_telem->isr_jitter_min_cyc) g_telem->isr_jitter_min_cyc = jitter;
    if (jitter > g_telem->isr_jitter_max_cyc) g_telem->isr_jitter_max_cyc = jitter;
    g_telem->isr_jitter_sum_cyc += jitter;
    g_telem->isr_jitter_samples += 1ULL;
    g_telem->tick_count         += 1ULL;

    uint64_t was_guest = (g_freertos_isr_was_guest >> 8) & 0xFFULL;
    if (was_guest) g_telem->guest_preemptions += 1ULL;

    if (g_jit_cap_buf && g_jit_cap_cnt < g_jit_cap_max) {
        g_jit_cap_buf[g_jit_cap_cnt++] = (uint32_t)jitter;
        if (was_guest) g_jit_cap_gp += 1ULL;
    }

    // Optional FromISR semaphore wakeup benchmark trigger
    if (g_isr_bench_sem != NULL) {
        SemaphoreHandle_t s = g_isr_bench_sem;
        g_isr_bench_sem = NULL;
        BaseType_t woken = pdFALSE;
        if (g_isr_bench_ts) *g_isr_bench_ts = csr_read(mcycle);
        xSemaphoreGiveFromISR(s, &woken);
        portYIELD_FROM_ISR(woken);
    }

    // FreeRTOS Supervisor Watchdog for Hung Software Containers (DoS Kill!)
    if (g_rtos.sw_wdt_armed && g_task2_handle != NULL) {
        uint64_t elapsed = g_telem->tick_count - g_rtos.sw_wdt_start_tick;
        if (elapsed >= g_rtos.sw_wdt_deadline_ticks) {
            g_rtos.sw_wdt_armed = 0U;
            // Rewind Task 2's FreeRTOS TCB stack frame (32 words = 256 bytes, 16B aligned)
            uint64_t *nf = (uint64_t *)(uintptr_t)(sw_wdt_saved_sp - 256ULL);
            for (int i = 0; i < 32; ++i) nf[i] = 0ULL;
            nf[0]  = sw_wdt_resume_pc;  // mepc
            nf[1]  = 0ULL;              // CSR_CHIM_MODE = native
            nf[2]  = 0x3A80ULL;         // mstatus (MPIE=1, MPP=M, FS=Initial, VS=Initial)
            nf[9]  = 0ULL;              // a0 = 0
            nf[10] = elapsed;           // a1 = elapsed ticks
            nf[31] = 0ULL;              // xCriticalNesting = 0
            *(uint64_t **)g_task2_handle = nf;
            g_telem->sw_wdt_kills   += 1ULL;
            g_telem->last_sw_hang_ms = elapsed;
            g_rtos.alarm_ticks       = 12U;
        }
    }
}

// Overrides `.weak freertos_risc_v_application_exception_handler` in unmodified portASM.S!
void freertos_risc_v_application_exception_handler(void) {
    uint64_t mcause = csr_read(mcause);
    uint64_t mtval  = csr_read(mtval);
    uint64_t *frame = *(uint64_t **)pxCurrentTCB;

    if (mcause >= 20ULL && mcause <= 27ULL) {
        // Chimera-Nano Guest Return (27) or Hardware Sandbox Trap (20..26)
        uint64_t *nf = (uint64_t *)(uintptr_t)(chimera_guest_saved_sp - 256ULL);
        for (int i = 0; i < 32; ++i) nf[i] = 0ULL;
        nf[0]  = chimera_guest_resume_pc; // mepc -> .Lguest_exit_resume
        nf[1]  = 0ULL;                    // CSR_CHIM_MODE = native
        nf[2]  = 0x3A80ULL;               // mstatus (MPIE=1, MPP=M, FS=Initial, VS=Initial)
        nf[9]  = mcause;                  // a0 = mcause
        nf[10] = mtval;                   // a1 = mtval / return value
        nf[31] = 0ULL;                    // xCriticalNesting = 0
        *(uint64_t **)pxCurrentTCB = nf;

        if (mcause != EXC_CHIM_GUEST_RET) {
            g_telem->traps_contained += 1ULL;
            g_telem->last_trap_cause  = mcause;
            g_telem->last_trap_tval   = mtval;
            g_rtos.alarm_ticks        = 6U;
            l0_trigger_flash_inv();
        }
    } else if (mcause == EXC_ILLEGAL_INSN) {
        if (g_rtos.expect_illegal_trap) {
            g_rtos.illegal_trap_caught = 1U;
            g_rtos.illegal_trap_tval   = mtval;
            g_rtos.expect_illegal_trap = 0U;
        }
        // portASM.S already set frame[0] = mepc + 4; adjust if RVC (2B) instruction!
        if ((mtval & 3ULL) != 3ULL) {
            frame[0] = csr_read(mepc) + 2ULL;
        }
    }
    g_telem->ctx_switches += 1ULL;
}

// Overrides `.weak freertos_risc_v_application_interrupt_handler` in unmodified portASM.S!
void freertos_risc_v_application_interrupt_handler(void) {
    uint64_t mcause = csr_read(mcause);
    if (mcause == IRQ_MEI_CAUSE) {
        uint64_t pending = GPIO_BTN_IRQ & 3ULL;
        GPIO_BTN_IRQ = pending;
        if (pending & 1ULL) g_rtos.btn_a_events += 1U;
        if (pending & 2ULL) g_rtos.btn_b_events += 1U;
        uint64_t was_guest = (g_freertos_isr_was_guest >> 8) & 0xFFULL;
        if (was_guest) g_telem->guest_preemptions += 1ULL;
    }
}

extern void freertos_risc_v_trap_handler(void);

// Lightweight pre-scheduler boot trap handler (handles boot FP64 & vill=1 self-test traps!)
uint64_t boot_trap_c(uint64_t mcause, uint64_t mepc, uint64_t mtval) {
    if (mcause == EXC_ILLEGAL_INSN && g_rtos.expect_illegal_trap) {
        g_rtos.illegal_trap_caught = 1U;
        g_rtos.illegal_trap_tval   = mtval;
        g_rtos.expect_illegal_trap = 0U;
        return mepc + (((mtval & 3ULL) == 3ULL) ? 4ULL : 2ULL);
    }
    // Unexpected boot trap: halt safely
    while (1) { __asm__ volatile("nop"); }
}

void rtos_init_scheduler(void) {
    // Enable GPIO button interrupts (Edge IRQ for BTN-A & BTN-B)
    GPIO_BTN_IRQ = (1ULL << 16) | (1ULL << 9) | (1ULL << 8) | 3ULL;

    // Create Priority-Inheritance FreeRTOS mutexes for console & shared state (zero priority inversion!)
    g_con_mtx   = xSemaphoreCreateMutex();
    g_state_mtx = xSemaphoreCreateMutex();

    // Create 3 FreeRTOS tasks with stacks allocated from 1.5 MiB DDR3 FreeRTOS heap!
    // Task 0 (Prio 3): Hard Real-Time Buttons, PMOD LEDs, WS2812 (4 KiB stack)
    // Task 1 (Prio 2): Interactive UART/USB-CDC Shell + Dynamic Loader (8 KiB stack)
    // Task 2 (Prio 1): Compute & Benchmark Engine (64 KiB DDR3 stack -> compiles CoreMark in wasm3!)
    xTaskCreate(task0_realtime_entry, "rt_ctrl",  512U,  NULL, 3U, &g_task0_handle);
    xTaskCreate(task1_shell_entry,    "shell",    1024U, NULL, 2U, &g_task1_handle);
    xTaskCreate(task2_compute_entry,  "compute",  8192U, NULL, 1U, &g_task2_handle);

    // Hand off mtvec to official unmodified FreeRTOS RISC-V trap vector right before scheduler start!
    csr_write(mtvec, (uint64_t)(uintptr_t)&freertos_risc_v_trap_handler);
    vTaskStartScheduler();
}

// ============================================================================
// 3. Task 0 (Priority 3 — Hard Real-Time Buttons, 8-Bit PMOD LEDs, WS2812 RGB)
// ============================================================================
static uint64_t ws_grb(uint8_t r, uint8_t g, uint8_t b) {
    return ((uint64_t)g << 16) | ((uint64_t)r << 8) | (uint64_t)b;
}

void task0_realtime_entry(void *arg) {
    (void)arg;
    uint32_t hb_phase = 0;
    while (1) {
        if (g_rtos.btn_a_events > 0U) {
            rtos_mutex_lock(&g_rtos.state_lock);
            g_rtos.btn_a_events = 0U;
            if (g_rtos.crash_screen != CRASH_NONE) {
                g_rtos.req_recover = 1U;
                rtos_mutex_unlock(&g_rtos.state_lock);
                con_puts("[BTN-A AA13] Recovery requested\n");
            } else {
                uint32_t idx = (g_rtos.attack_cycle_idx % 6U) + 1U;
                g_rtos.attack_cycle_idx += 1U;
                g_rtos.pending_attack = idx;
                uint32_t m = g_rtos.mode;
                rtos_mutex_unlock(&g_rtos.state_lock);
                con_puts("[BTN-A AA13] Triggered attack #"); con_put_u64(idx);
                con_puts(" mode="); con_put_u64(m); con_puts("\n");
            }
        }

        if (g_rtos.btn_b_events > 0U) {
            rtos_mutex_lock(&g_rtos.state_lock);
            g_rtos.btn_b_events = 0U;
            if (g_rtos.crash_screen != CRASH_NONE) {
                g_rtos.req_recover = 1U;
                rtos_mutex_unlock(&g_rtos.state_lock);
                con_puts("[BTN-B AB13] Recovery requested\n");
            } else {
                g_rtos.mode = (g_rtos.mode + 1U) % 4U;
                uint32_t m = g_rtos.mode;
                l0_trigger_flash_inv();
                rtos_mutex_unlock(&g_rtos.state_lock);
                con_puts("[BTN-B AB13] Mode="); con_put_u64(m); con_puts("\n");
            }
        }

        hb_phase += 1U;
        uint8_t led_out;
        if (g_rtos.crash_screen != CRASH_NONE) {
            led_out = (hb_phase & 1U) ? 0xFFU : 0xAAU;
        } else {
            uint32_t fps = g_rtos.cur_fps;
            uint8_t bar = (fps >= 40U) ? 0x0FU : (fps >= 20U) ? 0x07U : (fps >= 8U) ? 0x03U : 0x01U;
            uint8_t alarm_bit = (g_rtos.alarm_ticks > 0U) ? 0x10U : 0x00U;
            led_out = (uint8_t)(((hb_phase & 1U) << 7) | ((g_rtos.mode & 3U) << 5) | alarm_bit | bar);
        }
        GPIO_LED_OUT = (0xFFULL << 8) | (uint64_t)led_out;

        if ((WS2812_CTRL & 1ULL) == 0ULL) {
            uint64_t led0;
            if (g_rtos.crash_screen != CRASH_NONE)      led0 = ws_grb(0x80U, 0x00U, 0x00U);
            else if (g_rtos.alarm_ticks > 0U) { g_rtos.alarm_ticks -= 1U; led0 = ws_grb(0x60U, 0x04U, 0x00U); }
            else if (g_rtos.active_pack == PACK_THUMB2) led0 = ws_grb(0x38U, 0x08U, 0x60U);
            else if (g_rtos.mode == MODE_WASM_HW)       led0 = ws_grb(0x00U, 0x40U, 0x10U);
            else if (g_rtos.mode == MODE_NATIVE)        led0 = ws_grb(0x00U, 0x30U, 0x48U);
            else if (g_rtos.mode == MODE_WASM3)         led0 = ws_grb(0x48U, 0x14U, 0x38U);
            else                                        led0 = ws_grb(0x40U, 0x24U, 0x00U);
            uint8_t br = (uint8_t)(8U + ((hb_phase & 7U) * 6U));
            WS2812_CTRL     = 0ULL;
            WS2812_LED0_GRB = led0;
            WS2812_LED1_GRB = ws_grb(0x00U, (uint8_t)(br >> 1), br);
            WS2812_CTRL     = 1ULL;
        }

        vTaskDelay(pdMS_TO_TICKS(5U));
    }
}

// ============================================================================
// 4. Task 1 (Priority 2 — Interactive Shell + CRC-32C Dynamic UART Loader)
// ============================================================================
static int str_eq(const char *a, const char *b) {
    while (*a && *b) { if (*a != *b) return 0; ++a; ++b; }
    return (*a == '\0' && *b == '\0');
}

static int str_starts(const char *s, const char *p) {
    while (*p) { if (*s != *p) return 0; ++s; ++p; }
    return 1;
}

static const char *skip_ws(const char *s) {
    while (*s == ' ' || *s == '\t') ++s;
    return s;
}

static uint32_t parse_u32_adv(const char **ps) {
    const char *s = skip_ws(*ps);
    uint32_t v = 0;
    if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) {
        s += 2;
        while (1) {
            uint32_t d;
            if (*s >= '0' && *s <= '9')      d = (uint32_t)(*s - '0');
            else if (*s >= 'a' && *s <= 'f') d = (uint32_t)(*s - 'a' + 10);
            else if (*s >= 'A' && *s <= 'F') d = (uint32_t)(*s - 'A' + 10);
            else break;
            v = (v << 4) | d;
            ++s;
        }
    } else {
        while (*s >= '0' && *s <= '9') { v = v * 10U + (uint32_t)(*s - '0'); ++s; }
    }
    *ps = s;
    return v;
}

static uint32_t parse_hex32_adv(const char **ps) {
    const char *s = skip_ws(*ps);
    if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) s += 2;
    uint32_t v = 0;
    while (1) {
        uint32_t d;
        if (*s >= '0' && *s <= '9')      d = (uint32_t)(*s - '0');
        else if (*s >= 'a' && *s <= 'f') d = (uint32_t)(*s - 'a' + 10);
        else if (*s >= 'A' && *s <= 'F') d = (uint32_t)(*s - 'A' + 10);
        else break;
        v = (v << 4) | d;
        ++s;
    }
    *ps = s;
    return v;
}

static int hex_nibble(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static const char *read_tok(const char *s, char *out, int maxlen) {
    s = skip_ws(s);
    int n = 0;
    while (*s && *s != ' ' && *s != '\t') {
        if (n < maxlen - 1) out[n++] = *s;
        ++s;
    }
    out[n] = '\0';
    return s;
}

static void shell_print_stats(void) {
    uint64_t avg_j = g_telem->isr_jitter_samples
                   ? (g_telem->isr_jitter_sum_cyc / g_telem->isr_jitter_samples) : 0ULL;
    uint64_t uoc_h = csr_read(0x7D5);
    uint64_t uoc_m = csr_read(0x7D6);
    uint64_t cstk  = csr_read(0x7D7);
    uint64_t oob64 = csr_read(0x7D8);
    uint64_t bp_p  = csr_read(0x7D9);
    uint64_t bp_m  = csr_read(0x7DA);
    uint64_t vpu_c = csr_read(0x7D4);
    uint64_t usb   = CON_USB_STATUS;

    uint64_t uoc_pct = (uoc_h + uoc_m) ? ((uoc_h * 100ULL) / (uoc_h + uoc_m)) : 0ULL;
    uint64_t bpu_acc = bp_p ? (((bp_p - bp_m) * 1000ULL) / bp_p) : 0ULL; // tenths of %

    con_puts("=== TANG CONSOLE 138K v4 (W1.5-v5.5 A0) MINI-MOSAIC RV + FREERTOS STATS ===\n");
    con_puts("MODE="); con_put_u64(g_rtos.mode);
    con_puts(" PACK="); con_puts(g_rtos.active_pack == PACK_THUMB2 ? "thumb2" : "wasm");
    con_puts(" SCENE="); con_put_u64(g_rtos.scene);
    con_puts(" FRAMES="); con_put_u64(g_telem->frames_rendered);
    con_puts(" FPS="); con_put_u64(g_rtos.cur_fps);
    con_puts(" CRC=0x"); con_put_hex(g_telem->last_frame_crc, 8);
    con_puts("\nCYC_HW="); con_put_u64(g_telem->hw_wasm_cycles);
    con_puts(" CYC_NAT="); con_put_u64(g_telem->native_cycles);
    con_puts(" CYC_WASM3="); con_put_u64(g_telem->wasm3_cycles);
    con_puts(" CYC_SW="); con_put_u64(g_telem->sw_wasm_cycles);
    con_puts("\nVPU_OPS="); con_put_u64(vpu_c);
    con_puts(" VPU_RVV="); con_put_u64(g_telem->vpu_rvv_cycles);
    con_puts(" VPU_V128="); con_put_u64(g_telem->vpu_v128_cycles);
    con_puts(" VPU_WSCA="); con_put_u64(g_telem->vpu_wsca_cycles);
    con_puts(" VPU_WASM3="); con_put_u64(g_telem->vpu_wasm3_cycles);
    con_puts("\nFREERTOS_TICKS="); con_put_u64(g_telem->tick_count);
    con_puts(" FREE_HEAP="); con_put_u64((uint64_t)xPortGetFreeHeapSize());
    con_puts(" GUEST_PREEMPT="); con_put_u64(g_telem->guest_preemptions);
    con_puts("\nISR_JITTER_CYC min="); con_put_u64(g_telem->isr_jitter_min_cyc);
    con_puts(" avg="); con_put_u64(avg_j);
    con_puts(" max="); con_put_u64(g_telem->isr_jitter_max_cyc);
    con_puts("\nBPU_PREDS="); con_put_u64(bp_p);
    con_puts(" BPU_MISPREDS="); con_put_u64(bp_m);
    con_puts(" BPU_ACC="); con_put_u64(bpu_acc / 10ULL); con_putc('.'); con_put_u64(bpu_acc % 10ULL);
    con_puts("%\nTRAPS="); con_put_u64(g_telem->traps_contained);
    con_puts(" CANARY_CORRUPT="); con_put_u64(g_telem->canary_corrupt_bytes);
    con_puts(" CSTACK_OPS="); con_put_u64(cstk);
    con_puts(" OOB_TRAPS="); con_put_u64(oob64);
    uint64_t cmode = csr_read(0x7C0);
    uint64_t cxcmd = csr_read(0x7C1);
    uint64_t ccrc  = csr_read(0x7CB);
    uint64_t pwr   = csr_read(0x7DF);
    uint64_t fpops = csr_read(0x7E0);
    uint64_t fpdu  = csr_read(0x7E1);
    con_puts("\nNANO_FE ACTIVE="); con_put_u64((cxcmd >> 3) & 1ULL);
    con_puts(" HASH=0x"); con_put_hex((uint32_t)(ccrc >> 32), 8);
    con_puts(" EPOCH="); con_put_u64((cxcmd >> 14) & 0xFFULL);
    con_puts(" COLD_MISS="); con_put_u64(uoc_m);
    con_puts(" HW_CSTACK_OPS="); con_put_u64(cmode >> 32);
    con_puts(" OOB_TRAPS="); con_put_u64(oob64);
    con_puts(" NATIVE_BYPASS="); con_put_u64((cmode >> 29) & 1ULL);
    con_puts(" WARM_CLKEN="); con_put_u64((cmode >> 30) & 1ULL);
    con_puts("\nPWR_STAT WARM_CLKEN="); con_put_u64(pwr & 1ULL);
    con_puts(" VPU_FP_CLKEN="); con_put_u64((pwr >> 1) & 1ULL);
    con_puts(" SRAM_SLEEP="); con_put_u64((pwr >> 2) & 1ULL);
    con_puts(" DTCM_EN="); con_put_u64((pwr >> 3) & 1ULL);
    con_puts(" FS="); con_put_u64((pwr >> 4) & 3ULL);
    con_puts(" VS="); con_put_u64((pwr >> 6) & 3ULL);
    con_puts(" FP_OPS="); con_put_u64(fpops);
    con_puts(" FP_DUAL2="); con_put_u64(fpdu >> 32);
    con_puts(" FP_DUAL_MIX="); con_put_u64(fpdu & 0xFFFFFFFFULL);
    con_puts("\nUOC_HITS="); con_put_u64(uoc_h);
    con_puts(" UOC_MISS="); con_put_u64(uoc_m);
    con_puts(" UOC_PCT="); con_put_u64(uoc_pct);
    con_puts("% USB_CFG="); con_put_u64(usb & 1ULL);
    con_puts(" USB_ADDR="); con_put_u64((usb >> 1) & 0x7FULL);

    uint64_t l0_c = L0_CTRL, l0_h = L0_HITS, l0_m = L0_MISSES;
    uint64_t l0_pct = (l0_h + l0_m) ? ((l0_h * 100ULL) / (l0_h + l0_m)) : 0ULL;
    con_puts("\nL0_2K="); con_puts((l0_c & 1ULL) ? "ON" : "OFF");
    con_puts(" L0_HITS="); con_put_u64(l0_h);
    con_puts(" L0_MISS="); con_put_u64(l0_m);
    con_puts(" L0_HIT_PCT="); con_put_u64(l0_pct);
    con_puts("% L0_INVS="); con_put_u64(L0_FLASH_INVS);
    con_puts(" L0_SCRUBS="); con_put_u64(L0_SCRUBS);

    uint64_t l2_c = L2_CTRL, l2_h = L2_HITS, l2_m = L2_MISSES;
    uint64_t l2_pct = (l2_h + l2_m) ? ((l2_h * 100ULL) / (l2_h + l2_m)) : 0ULL;
    con_puts("\nL2_64K="); con_puts((l2_c & 1ULL) ? "ON" : "OFF");
    con_puts(" L2_LAT="); con_put_u64(l2_get_lat());
    con_puts(" L2_HITS="); con_put_u64(l2_h);
    con_puts(" L2_MISS="); con_put_u64(l2_m);
    con_puts(" L2_PCT="); con_put_u64(l2_pct);
    con_puts("% L2_WB="); con_put_u64(L2_WB_EVICTS);
    con_puts(" L2_WTXNS="); con_put_u64(L2_WORD_TXNS);
    con_puts(" DDR_RD="); con_put_u64(DDR3_RD_BURSTS);
    con_puts(" DDR_WR="); con_put_u64(DDR3_WR_BURSTS);
    con_puts(" DDR3_REAL="); con_put_u64((l2_c >> 29) & 1ULL);
    con_puts(" CALIB="); con_put_u64((l2_c >> 30) & 1ULL);

    uint64_t ic_h = ICACHE_HITS, ic_m = ICACHE_MISSES;
    uint64_t ic_pct = (ic_h + ic_m) ? ((ic_h * 1000ULL) / (ic_h + ic_m)) : 0ULL;
    const volatile stage0_handoff_t *ho =
        (const volatile stage0_handoff_t *)(uintptr_t)STAGE0_HANDOFF_ADDR;
    uint32_t xip_boot = (ho->magic == STAGE0_HANDOFF_MAG) ? 1U : 0U;
    uint32_t xip_base = xip_boot ? ho->xip_base : 0U;
    uint32_t xip_ok   = xip_boot ? ho->xip_crc_ok : 0U;
    con_puts("\nXIP_BOOT="); con_put_u64(xip_boot);
    con_puts(" XIP_BASE=0x"); con_put_hex(xip_base, 8);
    con_puts(" XIP_CRC_OK="); con_put_u64(xip_ok);
    con_puts(" ICACHE_KB=32 ICACHE_HITS="); con_put_u64(ic_h);
    con_puts(" ICACHE_MISSES="); con_put_u64(ic_m);
    con_puts(" ICACHE_PCT="); con_put_u64(ic_pct / 10ULL); con_putc('.'); con_put_u64(ic_pct % 10ULL);
    con_puts("%");

    uint64_t xh = XIP_CACHE_HITS, xm = XIP_CACHE_MISSES;
    uint64_t xpi = XIP_PREF_ISSUED, xph = XIP_PREF_HITS;
    uint64_t xpct = (xh + xm) ? ((xh * 1000ULL) / (xh + xm)) : 0ULL;
    con_puts("\nXIP_CACHE_KB=32 XIP_CACHE_HITS="); con_put_u64(xh);
    con_puts(" XIP_CACHE_MISSES="); con_put_u64(xm);
    con_puts(" XIP_CACHE_PCT="); con_put_u64(xpct / 10ULL); con_putc('.'); con_put_u64(xpct % 10ULL);
    con_puts("% XIP_PREF_ISSUED="); con_put_u64(xpi);
    con_puts(" XIP_PREF_HITS="); con_put_u64(xph);
    con_puts("\nAXI4_SMART_HUB_TXNS="); con_put_u64(HUB_TXN_CNT);
    con_puts(" HUB_ERRS="); con_put_u64(HUB_ERR_CNT);
    con_puts(" HUB_TIMEOUT="); con_put_u64(HUB_STATUS & 1ULL);
    con_puts("\nMMU_L1D_CFG=0x"); con_put_hex(SOC_MEM_CFG, 8);
    con_puts(" L1D_HITS="); con_put_u64(L1D_PMU_HITS);
    con_puts(" L1D_MISS="); con_put_u64(L1D_PMU_MISSES);
    con_puts(" TLB_HITS="); con_put_u64(MMU_PMU_HITS);
    con_puts(" TLB_MISS="); con_put_u64(MMU_PMU_MISSES);
    con_puts(" TLB_WALKS="); con_put_u64(MMU_PMU_WALKS);
    con_puts(" TLB_FAULTS="); con_put_u64(MMU_PMU_FAULTS);
    con_puts(" SRAM_RD="); con_put_u64(SRAM_PMU_RD);
    con_puts(" SRAM_WR="); con_put_u64(SRAM_PMU_WR);
    con_puts(" SRAM_OOB="); con_put_u64(SRAM_PMU_OOB);

    uint16_t lcol = 0, lrow = 0; uint32_t lbgr = 0;
    st7735s_get_offset(&lcol, &lrow, &lbgr);
    con_puts("\nLCD_OFF col="); con_put_u64(lcol); con_puts(" row="); con_put_u64(lrow); con_puts(" bgr="); con_put_u64(lbgr);
    con_puts("\nBOOT_CHECK MISA=0x"); con_put_hex(csr_read(misa), 16);
    con_puts(" JEDEC=0x"); con_put_hex(g_telem->flash_jedec_id, 6);
    con_puts(" RV64A="); con_put_u64(g_telem->rv64a_atomic_ok);
    con_puts(" ZABHA_ZACAS="); con_put_u64(g_telem->zabha_zacas_ok);
    con_puts(" UNAL="); con_put_u64(g_telem->unaligned_ok);
    con_puts(" RVV="); con_put_u64(g_telem->rvv_selftest_ok);
    con_puts(" VPU_AUDIT="); con_put_u64(g_telem->vpu_audit_ok);
    con_puts(" FPU_AUDIT="); con_put_u64(g_telem->fpu_audit_ok);
    con_puts(" DTCM_OK="); con_put_u64(g_telem->dtcm_selftest_ok);
    con_puts(" R16="); con_put_u64(g_telem->r16_tamper_rejected);
    con_puts(" PIPE6="); con_put_u64(g_telem->pipe6_stb_ok);
    con_puts(" DDR3="); con_put_u64(g_telem->ddr3_memtest_ok);
    con_puts(" DDR3_1M="); con_put_u64(g_telem->ddr3_contig_1m_ok);
    con_puts(" L2COH="); con_put_u64(g_telem->l2_coherence_ok);
    con_puts(" THUMB2="); con_put_u64(g_telem->thumb2_ok);
    con_puts(" GBA_THUMB="); con_put_u64(g_telem->gba_thumb_ok);
    con_puts(" CLK_HZ="); con_put_u64(SYS_CLK_HZ);
    con_puts("\n");
}

static void shell_exec(const char *cmd) {
    if (str_eq(cmd, "help")) {
        con_puts("CMDS: help | stats | cmbench | cachebench | rtbench | mmubench | gbabench | vputest | fputest | bench | vpubench | thumb2bench | wasm3bench | l0bench | showdown [all|oob|wrap|loop|cfi|badop|crc] | l0 <on|off> | l2 <on|off|flush> | l2lat <0..15> | lcd_off <col> <row> [bgr] | pack <wasm|thumb2> | mode <hw|native|sw|wasm3> | scene <cube|octa|gem|wire> | recover | flash\n");
    } else if (str_eq(cmd, "stats")) {
        shell_print_stats();
    } else if (str_eq(cmd, "cmbench")) {
        g_rtos.req_cmbench = 1U;
        con_puts("[OK] cmbench queued\n");
    } else if (str_eq(cmd, "cmfast")) {
        g_rtos.req_cmbench = 2U;
        con_puts("[OK] cmfast queued\n");
    } else if (str_eq(cmd, "cachebench")) {
        g_rtos.req_cachebench = 1U;
        con_puts("[OK] cachebench queued\n");
    } else if (str_eq(cmd, "rtbench")) {
        g_rtos.req_rtbench = 1U;
        con_puts("[OK] rtbench queued\n");
    } else if (str_eq(cmd, "mmubench")) {
        g_rtos.req_mmubench = 1U;
        con_puts("[OK] mmubench queued\n");
    } else if (str_eq(cmd, "gbabench")) {
        g_rtos.req_gbabench = 1U;
        con_puts("[OK] gbabench queued\n");
    } else if (str_eq(cmd, "vputest")) {
        g_rtos.req_vputest = 1U;
        con_puts("[OK] vputest queued\n");
    } else if (str_eq(cmd, "fputest")) {
        g_rtos.req_fputest = 1U;
        con_puts("[OK] fputest queued\n");
    } else if (str_starts(cmd, "l2lat ")) {
        const char *p = cmd + 6;
        uint32_t lat = parse_u32_adv(&p);
        if (lat > 15U) lat = 15U;
        l2_set_lat(lat);
        con_puts("[OK] L2_LAT="); con_put_u64(l2_get_lat()); con_puts("\n");
    } else if (str_starts(cmd, "lcd_off ")) {
        const char *p = cmd + 8;
        uint32_t col = parse_u32_adv(&p);
        uint32_t row = parse_u32_adv(&p);
        p = skip_ws(p);
        int bgr = (*p != '\0') ? (int)parse_u32_adv(&p) : -1;
        st7735s_set_offset((uint16_t)col, (uint16_t)row, bgr);
        con_puts("[OK] LCD_OFF col="); con_put_u64(col); con_puts(" row="); con_put_u64(row);
        if (bgr >= 0) { con_puts(" bgr="); con_put_u64((uint64_t)(bgr ? 1 : 0)); }
        con_puts("\n");
    } else if (str_starts(cmd, "ul_begin ")) {
        char kind[16];
        const char *p = read_tok(cmd + 9, kind, 16);
        uint32_t len = parse_u32_adv(&p);
        uint32_t crc = parse_hex32_adv(&p);
        if (len == 0U || len > 32768U) { con_puts("UL_ERR bad_len\n"); return; }
        g_rtos.ul_kind = str_eq(kind, "thumb2") ? 1U : 0U;
        g_rtos.ul_expected_len = len; g_rtos.ul_expected_crc = crc;
        g_rtos.ul_received = 0U; g_rtos.ul_next_seq = 0U;
        g_rtos.ul_ready = 0U; g_rtos.ul_active = 1U;
        con_puts("UL_READY "); con_put_u64(len); con_puts("\n");
    } else if (str_starts(cmd, "ul_chunk ")) {
        if (!g_rtos.ul_active) { con_puts("UL_NAK 0\n"); return; }
        const char *p = cmd + 9;
        uint32_t seq = parse_u32_adv(&p);
        uint32_t want_crc = parse_hex32_adv(&p);
        p = skip_ws(p);
        uint8_t tmp[64]; uint32_t n = 0;
        while (p[0] && p[1] && n < 64U) {
            int hi = hex_nibble(p[0]), lo = hex_nibble(p[1]);
            if (hi < 0 || lo < 0) break;
            tmp[n++] = (uint8_t)((hi << 4) | lo); p += 2;
        }
        uint32_t got_crc = sw_crc32c(tmp, n);
        if (seq != g_rtos.ul_next_seq || n == 0U || got_crc != want_crc ||
            (g_rtos.ul_received + n) > g_rtos.ul_expected_len) {
            con_puts("UL_NAK "); con_put_u64(seq); con_puts("\n"); return;
        }
        volatile uint8_t *dst = (volatile uint8_t *)(uintptr_t)(DDR_UPLOAD_BUF + g_rtos.ul_received);
        for (uint32_t i = 0; i < n; ++i) dst[i] = tmp[i];
        g_rtos.ul_received += n; g_rtos.ul_next_seq += 1U;
        con_puts("UL_ACK "); con_put_u64(seq); con_puts("\n");
    } else if (str_eq(cmd, "ul_end")) {
        g_rtos.ul_active = 0U;
        uint32_t got_crc = sw_crc32c((const uint8_t *)(uintptr_t)DDR_UPLOAD_BUF, g_rtos.ul_received);
        if (g_rtos.ul_received == g_rtos.ul_expected_len && got_crc == g_rtos.ul_expected_crc) {
            fence_i(); g_rtos.ul_ready = 1U;
            con_puts("UL_OK kind="); con_puts(g_rtos.ul_kind ? "thumb2" : "wasm");
            con_puts(" len="); con_put_u64(g_rtos.ul_received);
            con_puts(" crc=0x"); con_put_hex(got_crc, 8); con_puts("\n");
        } else {
            g_rtos.ul_ready = 0U;
            con_puts("UL_ERR len="); con_put_u64(g_rtos.ul_received);
            con_puts(" crc=0x"); con_put_hex(got_crc, 8); con_puts("\n");
        }
    } else if (str_starts(cmd, "pack ")) {
        const char *a = skip_ws(cmd + 5);
        g_rtos.req_pack_swap = str_eq(a, "thumb2") ? 2U : 1U;
        con_puts("[OK] pack swap queued="); con_puts(a); con_puts("\n");
    } else if (str_starts(cmd, "run_wasm ")) {
        char eng[16], exp[32];
        const char *p = read_tok(cmd + 9, eng, 16);
        p = read_tok(p, exp, 32);
        for (int i = 0; i < 32; ++i) g_rtos.dyn_export[i] = exp[i];
        g_rtos.dyn_argc = 0U;
        for (uint32_t i = 0; i < 4U; ++i) {
            p = skip_ws(p); if (*p == '\0') break;
            g_rtos.dyn_args[i] = parse_u32_adv(&p); g_rtos.dyn_argc++;
        }
        uint32_t mask = str_eq(eng, "hw") ? 1U : str_eq(eng, "wasm3") ? 2U : str_eq(eng, "sw") ? 4U : 7U;
        g_rtos.req_run_wasm = mask;
        con_puts("[OK] run_wasm queued mask="); con_put_u64(mask); con_puts("\n");
    } else if (str_eq(cmd, "run_thumb2") || str_starts(cmd, "run_thumb2 ")) {
        const char *p = str_eq(cmd, "run_thumb2") ? "" : (cmd + 11);
        g_rtos.dyn_argc = 0U;
        for (uint32_t i = 0; i < 4U; ++i) g_rtos.dyn_args[i] = 0U;
        for (uint32_t i = 0; i < 4U; ++i) {
            p = skip_ws(p); if (*p == '\0') break;
            g_rtos.dyn_args[i] = parse_u32_adv(&p); g_rtos.dyn_argc++;
        }
        g_rtos.req_run_thumb2 = 1U;
        con_puts("[OK] run_thumb2 queued\n");
    } else if (str_eq(cmd, "vpubench"))    { g_rtos.req_vpubench = 1U;    con_puts("[OK] vpubench queued\n");
    } else if (str_eq(cmd, "thumb2bench")) { g_rtos.req_thumb2bench = 1U; con_puts("[OK] thumb2bench queued\n");
    } else if (str_eq(cmd, "wasm3bench"))  { g_rtos.req_wasm3bench = 1U;  con_puts("[OK] wasm3bench queued\n");
    } else if (str_eq(cmd, "l0 on")) {
        uint64_t c = L0_CTRL;
        L0_CTRL = l0_make_ctrl(1U, 1U, (uint32_t)((c >> 8) & 0x3FULL), (uint32_t)((c >> 16) & 0xFU), 0U);
        con_puts("[OK] L0=ON\n");
    } else if (str_eq(cmd, "l0 off")) {
        uint64_t c = L0_CTRL;
        L0_CTRL = l0_make_ctrl(0U, 0U, (uint32_t)((c >> 8) & 0x3FULL), (uint32_t)((c >> 16) & 0xFU), 0U);
        con_puts("[OK] L0=OFF\n");
    } else if (str_eq(cmd, "l2 on"))    { l2_set_en(1U, 0U); con_puts("[OK] L2=ON\n");
    } else if (str_eq(cmd, "l2 off"))   { l2_set_en(0U, 0U); con_puts("[OK] L2=OFF\n");
    } else if (str_eq(cmd, "l2 flush")) { l2_flush_wb(); con_puts("[OK] L2_FLUSH_WB done\n");
    } else if (str_starts(cmd, "ddrlat ")) {
        const char *p = cmd + 7; uint32_t lat = parse_u32_adv(&p);
        if (lat > 31U) lat = 31U;
        uint64_t c = L0_CTRL;
        L0_CTRL = l0_make_ctrl((uint32_t)(c & 1ULL), 0U, lat, (uint32_t)((c >> 16) & 0xFU), 0U);
        con_puts("[OK] ddrlat="); con_put_u64(lat); con_puts("\n");
    } else if (str_eq(cmd, "l0bench")) {
        g_rtos.req_recover = 1U; g_rtos.req_l0bench = 1U;
        con_puts("[OK] l0bench queued\n");
    } else if (str_eq(cmd, "showdown") || str_eq(cmd, "showdown all")) {
        g_rtos.req_recover = 1U; g_rtos.req_showdown = 99U;
        con_puts("[OK] showdown queued=all\n");
    } else if (str_starts(cmd, "showdown ")) {
        const char *a = cmd + 9;
        g_rtos.req_recover = 1U;
        if (str_eq(a, "oob"))        g_rtos.req_showdown = ATK_OOB;
        else if (str_eq(a, "wrap"))  g_rtos.req_showdown = ATK_WRAP64;
        else if (str_eq(a, "loop"))  g_rtos.req_showdown = ATK_DOS;
        else if (str_eq(a, "cfi"))   g_rtos.req_showdown = ATK_CFI;
        else if (str_eq(a, "badop")) g_rtos.req_showdown = ATK_BADOP;
        else if (str_eq(a, "crc"))   g_rtos.req_showdown = ATK_CRC;
        else                         g_rtos.req_showdown = 99U;
        con_puts("[OK] showdown queued="); con_put_u64(g_rtos.req_showdown); con_puts("\n");
    } else if (str_eq(cmd, "recover")) {
        g_rtos.req_recover = 1U; con_puts("[OK] recovery queued\n");
    } else if (str_starts(cmd, "mode ")) {
        const char *a = cmd + 5;
        g_rtos.req_recover = 1U;
        if (str_eq(a, "hw"))          g_rtos.mode = MODE_WASM_HW;
        else if (str_eq(a, "native")) g_rtos.mode = MODE_NATIVE;
        else if (str_eq(a, "sw"))     g_rtos.mode = MODE_WASM_SW;
        else if (str_eq(a, "wasm3"))  g_rtos.mode = MODE_WASM3;
        l0_trigger_flash_inv();
        con_puts("[OK] mode="); con_put_u64(g_rtos.mode); con_puts("\n");
    } else if (str_starts(cmd, "scene ")) {
        const char *a = cmd + 6;
        if (str_eq(a, "cube"))      g_rtos.scene = SCENE_CUBE;
        else if (str_eq(a, "octa")) g_rtos.scene = SCENE_OCTA;
        else if (str_eq(a, "gem"))  g_rtos.scene = SCENE_GEM;
        else if (str_eq(a, "wire")) g_rtos.scene = SCENE_WIRE;
        con_puts("[OK] scene="); con_put_u64(g_rtos.scene); con_puts("\n");
    } else if (str_eq(cmd, "flash")) {
        uint32_t jedec = 0, len = 0, crc = 0;
        int st = spi_flash_check_and_load(&jedec, &len, &crc);
        con_puts("[FLASH] JEDEC=0x"); con_put_hex(jedec, 6);
        con_puts(" status="); con_put_u64((uint64_t)(st >= 0 ? st : 99));
        con_puts(" len="); con_put_u64(len);
        con_puts(" crc=0x"); con_put_hex(crc, 8); con_puts("\n");
    } else if (str_eq(cmd, "bench")) {
        g_rtos.req_bench = 1U; con_puts("[OK] bench queued\n");
    } else if (cmd[0] != '\0') {
        con_puts("[ERR] unknown cmd\n");
    }
}

void task1_shell_entry(void *arg) {
    (void)arg;
    char line[224];
    int  pos = 0;
    while (1) {
        int ch;
        int got_any = 0;
        while ((ch = con_getc_nonblock()) >= 0) {
            got_any = 1;
            if (ch == '\r' || ch == '\n') {
                if (pos > 0) {
                    line[pos] = '\0';
                    shell_exec(line);
                    pos = 0;
                }
            } else if (pos < 222 && ch >= 32 && ch < 127) {
                line[pos++] = (char)ch;
            }
        }
        if (!got_any) vTaskDelay(pdMS_TO_TICKS(1U));
    }
}
