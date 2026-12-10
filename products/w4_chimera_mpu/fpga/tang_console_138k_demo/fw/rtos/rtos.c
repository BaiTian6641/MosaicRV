// SPDX-License-Identifier: Apache-2.0
// Preemptive Priority RV64IMA RTOS Scheduler, Trap Handler, Console I/O, & Task 0/1
#include "soc_regs.h"
#include "rtos.h"

#define NUM_TASKS   3
#define STACK_WORDS 256  // 2 KiB per task stack

rtos_state_t g_rtos;
volatile rtos_telemetry_t *const g_telem = (volatile rtos_telemetry_t *)(uintptr_t)DDR_TELEM_BASE;

typedef struct {
    uint64_t sp;
    uint32_t ready;
    uint32_t prio;
} tcb_t;

static tcb_t    g_tcb[NUM_TASKS];
static uint64_t g_task_stacks[NUM_TASKS][STACK_WORDS] __attribute__((aligned(16)));
static int      g_cur_task = 2; // Start in Task 2, preempted into Task 0 & Task 1 on ticks!
static uint64_t g_sched_mtimecmp = 0;

extern void rtos_start_first_task(uint64_t init_sp);
extern volatile uint64_t chimera_guest_resume_pc;
extern volatile uint64_t chimera_guest_saved_sp;
extern volatile uint64_t sw_wdt_resume_pc;
extern volatile uint64_t sw_wdt_saved_sp;

// ============================================================================
// 1. Thread-Safe Unified Console I/O (UART + USB-CDC Tee, RV64A Spinlock)
// ============================================================================
static void con_putc_raw(char c) {
    while (CON_STATUS & 1ULL) {} // Wait only for UART TX FIFO space (USB is non-blocking!)
    CON_TXDATA = (uint64_t)(uint8_t)c;
}

static inline void rtos_mutex_lock(volatile uint32_t *lock) {
    while (rv64a_amoswap_w(lock, 1U) != 0U) {
        rtos_yield();
    }
}

static inline void rtos_mutex_unlock(volatile uint32_t *lock) {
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
    if (v == 0ULL) {
        con_putc('0');
        return;
    }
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
    if (CON_STATUS & (1ULL << 2)) return -1; // rx_empty
    uint64_t r = CON_RXDATA;
    if (r & (1ULL << 31)) return -1;
    return (int)(r & 0xFFULL);
}

// ============================================================================
// 2. Task Stack Initialization & Priority Scheduler
// ============================================================================
static void init_task(int tid, void (*entry)(void), uint32_t prio) {
    uint64_t *top = &g_task_stacks[tid][STACK_WORDS];
    uint64_t *f   = top - 36; // CTX_SIZE = 288 bytes = 36 uint64_t
    for (int i = 0; i < 36; ++i) f[i] = 0;
    f[31] = (uint64_t)(uintptr_t)entry; // offset 248 = mepc
    f[32] = 0x1880ULL;                  // offset 256 = mstatus (MPP=M, MPIE=1)
    f[33] = 0ULL;                       // offset 264 = chim_mode (native)
    g_tcb[tid].sp    = (uint64_t)(uintptr_t)f;
    g_tcb[tid].ready = 1U;
    g_tcb[tid].prio  = prio;
}

void rtos_yield(void) {
    __asm__ volatile("ecall");
}

void rtos_init_scheduler(void) {
    init_task(0, task0_realtime_entry, 0U);
    init_task(1, task1_shell_entry,    1U);
    init_task(2, task2_compute_entry,  2U);
    g_cur_task = 2;

    // Enable GPIO button edge IRQs (AA13 + AB13)
    GPIO_BTN_IRQ = (1ULL << 16) | (1ULL << 9) | (1ULL << 8) | 3ULL;

    // Schedule first MTIME timer tick & enable MTI (bit 7) + MEI (bit 11)
    uint64_t now = CLINT_MTIME;
    g_sched_mtimecmp = now + RTOS_TICK_CYCLES;
    CLINT_MTIMECMP = g_sched_mtimecmp;
    csr_write(mie, (1ULL << 11) | (1ULL << 7));

    rtos_start_first_task(g_tcb[2].sp);
}

// ============================================================================
// 3. Preemptive Trap / IRQ / Chimera-Nano Container Handler
// ============================================================================
uint64_t rtos_trap_handler(uint64_t cur_sp, uint64_t mcause,
                           uint64_t mepc, uint64_t mtval, uint64_t entry_cyc) {
    g_tcb[g_cur_task].sp = cur_sp;
    uint64_t *frame = (uint64_t *)(uintptr_t)cur_sp;
    uint64_t was_guest = (frame[33] >> 8) & 0xFFULL;

    if (mcause == IRQ_MTI_CAUSE) {
        // ---- Hardware MTIME Preemptive Tick ----
        uint64_t now_t  = CLINT_MTIME;
        uint64_t jitter = (entry_cyc >= g_sched_mtimecmp) ? (entry_cyc - g_sched_mtimecmp) : 0ULL;
        if (jitter < g_telem->isr_jitter_min_cyc) g_telem->isr_jitter_min_cyc = jitter;
        if (jitter > g_telem->isr_jitter_max_cyc) g_telem->isr_jitter_max_cyc = jitter;
        g_telem->isr_jitter_sum_cyc += jitter;
        g_telem->isr_jitter_samples += 1ULL;
        g_telem->tick_count += 1ULL;
        if (was_guest) g_telem->guest_preemptions += 1ULL;

        // Re-arm next deterministic tick (avoid drift; jump ahead if missed)
        g_sched_mtimecmp += RTOS_TICK_CYCLES;
        if (g_sched_mtimecmp <= now_t) {
            g_sched_mtimecmp = now_t + RTOS_TICK_CYCLES;
        }
        CLINT_MTIMECMP = g_sched_mtimecmp;

        // Wake Task 0 (highest priority real-time) & Task 1 (shell) on tick!
        g_tcb[0].ready = 1U;
        if ((g_telem->tick_count & 1ULL) == 0ULL) {
            g_tcb[1].ready = 1U;
        }

        // Genuine RTOS Supervisor Frame-Deadline Watchdog for SW Wasm / Native runaway loops:
        // If a hung software container misses its frame deadline, hard-kill & unwind Task 2!
        if (g_rtos.sw_wdt_armed) {
            uint64_t elapsed = g_telem->tick_count - g_rtos.sw_wdt_start_tick;
            if (elapsed >= g_rtos.sw_wdt_deadline_ticks) {
                g_rtos.sw_wdt_armed = 0U;
                uint64_t *t2_old = (uint64_t *)(uintptr_t)g_tcb[2].sp;
                uint64_t *new_f  = (uint64_t *)(uintptr_t)(sw_wdt_saved_sp - 288ULL);
                for (int i = 0; i < 36; ++i) new_f[i] = 0;
                new_f[2]  = t2_old[2];        // preserve gp
                new_f[9]  = 0ULL;             // a0 = 0 (aborted)
                new_f[10] = elapsed;          // a1 = elapsed_ticks (>0 signals WDT kill!)
                new_f[31] = sw_wdt_resume_pc; // mepc = .Lsw_wdt_abort_resume
                new_f[32] = 0x1880ULL;        // mstatus: MPIE=1, MPP=M
                new_f[33] = 0ULL;             // saved_mode_key = 0 (native!)
                g_tcb[2].sp = (uint64_t)(uintptr_t)new_f;
                g_telem->sw_wdt_kills    += 1ULL;
                g_telem->last_sw_hang_ms  = elapsed;
                g_rtos.alarm_ticks        = 12U;
            }
        }
    } else if (mcause == IRQ_MEI_CAUSE) {
        // ---- Hardware Debounced Pushbutton IRQ (AA13 / AB13) ----
        uint64_t pending = GPIO_BTN_IRQ & 3ULL;
        GPIO_BTN_IRQ = pending; // W1C
        if (pending & 1ULL) g_rtos.btn_a_events += 1U;
        if (pending & 2ULL) g_rtos.btn_b_events += 1U;
        if (was_guest) g_telem->guest_preemptions += 1ULL;
        g_tcb[0].ready = 1U; // Immediately wake hard-RT Task 0!
    } else if (mcause == 11ULL) {
        // ---- ECALL (Cooperative Yield from Task 0 / Task 1 -> sleep until next tick) ----
        frame[31] = mepc + 4ULL; // Advance past ecall
        if (g_cur_task == 0 || g_cur_task == 1) {
            g_tcb[g_cur_task].ready = 0U;
        }
    } else if (mcause >= 20ULL && mcause <= 27ULL) {
        // ---- Chimera-Nano Container Exit (mcause=27) or Hardware Trap (I08=20, I16 WDT=26) ----
        // Redirect Task 2 back to native C caller `chimera_launch_guest_asm` cleanly!
        uint64_t *new_f = (uint64_t *)(uintptr_t)(chimera_guest_saved_sp - 288ULL);
        for (int i = 0; i < 36; ++i) new_f[i] = 0;
        new_f[2]  = frame[2];                // preserve gp
        new_f[9]  = mcause;                  // a0 = exit cause
        new_f[10] = mtval;                   // a1 = return value or faulting address
        new_f[31] = chimera_guest_resume_pc; // mepc = .Lguest_exit_resume
        new_f[32] = 0x1880ULL;               // mstatus: MPIE=1, MPP=M
        new_f[33] = 0ULL;                    // saved_mode_key = 0 (native!)
        g_tcb[g_cur_task].sp = (uint64_t)(uintptr_t)new_f;

        if (mcause != EXC_CHIM_GUEST_RET) {
            g_telem->traps_contained += 1ULL;
            g_telem->last_trap_cause  = mcause;
            g_telem->last_trap_tval   = mtval;
            g_rtos.alarm_ticks        = 6U;
            // 1-cycle Tile-L0 Context Flash-Invalidate on hardware container trap!
            l0_trigger_flash_inv();
            // Immediately alert Task 0 to flash WS2812 Red!
            g_tcb[0].ready            = 1U;
        }
    } else {
        // Unexpected native exception: advance mepc cleanly so system never wedges
        frame[31] = mepc + 4ULL;
    }

    // Strict Priority Preemptive Scheduler: Task 0 > Task 1 > Task 2
    int next = 2;
    if (g_tcb[0].ready)      next = 0;
    else if (g_tcb[1].ready) next = 1;

    if (next != g_cur_task) {
        g_telem->ctx_switches += 1ULL;
        g_cur_task = next;
    }
    return g_tcb[g_cur_task].sp;
}

// ============================================================================
// 4. Task 0 (Priority 0 — Hard Real-Time Buttons, 8-Bit PMOD LEDs, WS2812 RGB)
// ============================================================================
void task0_realtime_entry(void) {
    uint32_t hb_phase = 0;
    while (1) {
        // 1. Process AA13 Button (Inject Attack into Active Mode, or Recover from Crash Screen!)
        if (g_rtos.btn_a_events > 0U) {
            rtos_mutex_lock(&g_rtos.state_lock);
            g_rtos.btn_a_events = 0U;
            if (g_rtos.crash_screen != CRASH_NONE) {
                g_rtos.req_recover = 1U;
                rtos_mutex_unlock(&g_rtos.state_lock);
                con_puts("[BTN-A AA13] Recovery requested by user\n");
            } else {
                uint32_t idx = (g_rtos.attack_cycle_idx % 4U) + 1U;
                g_rtos.attack_cycle_idx += 1U;
                g_rtos.pending_attack = idx;
                uint32_t m = g_rtos.mode;
                rtos_mutex_unlock(&g_rtos.state_lock);
                con_puts("[BTN-A AA13] Triggered container attack #");
                con_put_u64(idx);
                con_puts(" mode=");
                con_put_u64(m);
                con_puts("\n");
            }
        }

        // 2. Process AB13 Button (Cycle Mode HW -> Native -> SW -> HW, or Recover from Crash Screen!)
        if (g_rtos.btn_b_events > 0U) {
            rtos_mutex_lock(&g_rtos.state_lock);
            g_rtos.btn_b_events = 0U;
            if (g_rtos.crash_screen != CRASH_NONE) {
                g_rtos.req_recover = 1U;
                rtos_mutex_unlock(&g_rtos.state_lock);
                con_puts("[BTN-B AB13] Recovery requested by user\n");
            } else {
                g_rtos.mode = (g_rtos.mode + 1U) % 3U;
                uint32_t m = g_rtos.mode;
                uint32_t s = g_rtos.scene;
                l0_trigger_flash_inv();
                rtos_mutex_unlock(&g_rtos.state_lock);
                con_puts("[BTN-B AB13] Mode=");
                con_put_u64(m);
                con_puts(" Scene=");
                con_put_u64(s);
                con_puts("\n");
            }
        }

        // 3. Drive 8-bit LED PMOD1 (W19..D21):
        //    Normal: bit7=RTOS heartbeat, bits[6:5]=mode, bit4=alarm, bits[3:0]=FPS bar
        //    Crash : dramatic strobe 0xFF <-> 0xAA proving RTOS heartbeat is still 100% alive!
        hb_phase += 1U;
        uint8_t led_out;
        if (g_rtos.crash_screen != CRASH_NONE) {
            led_out = (hb_phase & 1U) ? 0xFFU : 0xAAU;
        } else {
            uint32_t fps = g_rtos.cur_fps;
            uint8_t bar = (fps >= 40U) ? 0x0FU : (fps >= 20U) ? 0x07U : (fps >= 8U) ? 0x03U : 0x01U;
            uint8_t alarm_bit = (g_rtos.alarm_ticks > 0U) ? 0x10U : 0x00U;
            led_out = (uint8_t)(((hb_phase & 1U) << 7) |
                                ((g_rtos.mode & 3U) << 5) |
                                alarm_bit | bar);
        }
        GPIO_LED_OUT = (0xFFULL << 8) | (uint64_t)led_out;

        // 4. Drive 2x Chained WS2812 RGB LEDs (J16) when idle
        if ((WS2812_CTRL & 1ULL) == 0ULL) {
            uint64_t led0;
            if (g_rtos.crash_screen != CRASH_NONE) {
                led0 = ws_grb(0x80U, 0x00U, 0x00U); // SOLID BRIGHT RED: Native Breach or SW Container Crash/Hang!
            } else if (g_rtos.alarm_ticks > 0U) {
                g_rtos.alarm_ticks -= 1U;
                led0 = ws_grb(0x60U, 0x04U, 0x00U); // Brief Red/Amber pulse: Chimera-Nano HW Isolated!
            } else if (g_rtos.mode == MODE_WASM_HW) {
                led0 = ws_grb(0x00U, 0x40U, 0x10U); // Emerald Green: Clean Chimera-Nano HW Wasm
            } else if (g_rtos.mode == MODE_NATIVE) {
                led0 = ws_grb(0x00U, 0x30U, 0x48U); // Cyan: Native RV64IMA
            } else {
                led0 = ws_grb(0x40U, 0x24U, 0x00U); // Amber: Honest SW Wasm Interpreter
            }
            // LED1: RTOS heartbeat breathing (Blue/Teal pulse — NEVER dies even on crash!)
            uint8_t br = (uint8_t)(8U + ((hb_phase & 7U) * 6U));
            uint64_t led1 = ws_grb(0x00U, (uint8_t)(br >> 1), br);

            WS2812_CTRL     = 0ULL; // disable auto-tx so both LEDs update atomically
            WS2812_LED0_GRB = led0;
            WS2812_LED1_GRB = led1;
            WS2812_CTRL     = 1ULL; // trigger single 48-bit NZR frame
        }

        rtos_yield();
    }
}

// ============================================================================
// 5. Task 1 (Priority 1 — Interactive USB-CDC + UART Command Shell)
// ============================================================================
static int str_eq(const char *a, const char *b) {
    while (*a && *b) {
        if (*a != *b) return 0;
        ++a; ++b;
    }
    return (*a == '\0' && *b == '\0');
}

static int str_starts(const char *s, const char *p) {
    while (*p) {
        if (*s != *p) return 0;
        ++s; ++p;
    }
    return 1;
}

static uint32_t parse_u32(const char *s) {
    uint32_t v = 0;
    while (*s >= '0' && *s <= '9') {
        v = v * 10U + (uint32_t)(*s - '0');
        ++s;
    }
    return v;
}

static void shell_print_stats(void) {
    uint64_t avg_j = g_telem->isr_jitter_samples
                   ? (g_telem->isr_jitter_sum_cyc / g_telem->isr_jitter_samples) : 0ULL;
    uint64_t uoc   = csr_read(0x7CD);
    uint64_t sec   = csr_read(0x7CE);
    uint64_t usb   = CON_USB_STATUS;

    con_puts("=== TANG CONSOLE 138K CHIMERA-NANO STATS ===\n");
    con_puts("MODE="); con_put_u64(g_rtos.mode);
    con_puts(" SCENE="); con_put_u64(g_rtos.scene);
    con_puts(" FRAMES="); con_put_u64(g_telem->frames_rendered);
    con_puts(" FPS="); con_put_u64(g_rtos.cur_fps);
    con_puts(" CRC=0x"); con_put_hex(g_telem->last_frame_crc, 8);
    con_puts("\nCYC_HW="); con_put_u64(g_telem->hw_wasm_cycles);
    con_puts(" CYC_NAT="); con_put_u64(g_telem->native_cycles);
    con_puts(" CYC_SW="); con_put_u64(g_telem->sw_wasm_cycles);
    con_puts("\nRTOS_TICKS="); con_put_u64(g_telem->tick_count);
    con_puts(" CTX_SW="); con_put_u64(g_telem->ctx_switches);
    con_puts(" GUEST_PREEMPT="); con_put_u64(g_telem->guest_preemptions);
    con_puts("\nISR_JITTER_CYC min="); con_put_u64(g_telem->isr_jitter_min_cyc);
    con_puts(" avg="); con_put_u64(avg_j);
    con_puts(" max="); con_put_u64(g_telem->isr_jitter_max_cyc);
    con_puts("\nTRAPS="); con_put_u64(g_telem->traps_contained);
    con_puts(" CANARY_CORRUPT="); con_put_u64(g_telem->canary_corrupt_bytes);
    con_puts(" CSTACK_OPS="); con_put_u64(sec & 0xFFFFFFFFULL);
    con_puts(" OOB_TRAPS="); con_put_u64(sec >> 32);
    uint64_t uoc_h = uoc & 0xFFFFFFFFULL;
    uint64_t uoc_m = uoc >> 32;
    uint64_t uoc_pct = (uoc_h + uoc_m) ? ((uoc_h * 100ULL) / (uoc_h + uoc_m)) : 0ULL;
    con_puts("\nUOC_HITS="); con_put_u64(uoc_h);
    con_puts(" UOC_MISS="); con_put_u64(uoc_m);
    con_puts(" UOC_PCT="); con_put_u64(uoc_pct);
    con_puts("% USB_CFG="); con_put_u64(usb & 1ULL);
    con_puts(" USB_ADDR="); con_put_u64((usb >> 1) & 0x7FULL);
    uint64_t l0_c  = L0_CTRL;
    uint64_t l0_h  = L0_HITS;
    uint64_t l0_m  = L0_MISSES;
    uint64_t l0_fi = L0_FLASH_INVS;
    uint64_t l0_sc = L0_SCRUBS;
    uint64_t l0_pct = (l0_h + l0_m) ? ((l0_h * 100ULL) / (l0_h + l0_m)) : 0ULL;
    con_puts("\nL0="); con_puts((l0_c & 1ULL) ? "ON" : "OFF");
    con_puts(" DDRLAT="); con_put_u64((l0_c >> 8) & 0x3FULL);
    con_puts(" L0_HITS="); con_put_u64(l0_h);
    con_puts(" L0_MISS="); con_put_u64(l0_m);
    con_puts(" L0_HIT_PCT="); con_put_u64(l0_pct);
    con_puts("% L0_INVS="); con_put_u64(l0_fi);
    con_puts(" L0_SCRUBS="); con_put_u64(l0_sc);
    con_puts("\nNATIVE_BREACH="); con_put_u64(g_telem->native_breach_count);
    con_puts(" SW_CRASH="); con_put_u64(g_telem->sw_container_crashes);
    con_puts(" SW_WDT_KILL="); con_put_u64(g_telem->sw_wdt_kills);
    con_puts("\n");
}

static void shell_exec(const char *cmd) {
    if (str_eq(cmd, "help")) {
        con_puts("CMDS: help | stats | showdown [oob|wrap|loop|crc] | l0 <on|off> | ddrlat <0..31> | l0bench | recover | mode <hw|native|sw> | scene <cube|octa|gem|wire> | attack <oob|wrap|loop|crc> | flash | bench\n");
    } else if (str_eq(cmd, "stats")) {
        shell_print_stats();
    } else if (str_eq(cmd, "l0 on")) {
        uint64_t c = L0_CTRL;
        L0_CTRL = l0_make_ctrl(1U, 1U, (uint32_t)((c >> 8) & 0x3FULL), (uint32_t)((c >> 16) & 0xFU), 0U);
        con_puts("[OK] L0=ON ddrlat="); con_put_u64((c >> 8) & 0x3FULL); con_puts("\n");
    } else if (str_eq(cmd, "l0 off")) {
        uint64_t c = L0_CTRL;
        L0_CTRL = l0_make_ctrl(0U, 0U, (uint32_t)((c >> 8) & 0x3FULL), (uint32_t)((c >> 16) & 0xFU), 0U);
        con_puts("[OK] L0=OFF ddrlat="); con_put_u64((c >> 8) & 0x3FULL); con_puts("\n");
    } else if (str_starts(cmd, "ddrlat ")) {
        uint32_t lat = parse_u32(cmd + 7);
        if (lat > 31U) lat = 31U;
        uint64_t c = L0_CTRL;
        L0_CTRL = l0_make_ctrl((uint32_t)(c & 1ULL), 0U, lat, (uint32_t)((c >> 16) & 0xFU), 0U);
        con_puts("[OK] ddrlat="); con_put_u64(lat);
        con_puts(" L0="); con_puts((c & 1ULL) ? "ON\n" : "OFF\n");
    } else if (str_eq(cmd, "l0bench")) {
        g_rtos.req_recover = 1U;
        g_rtos.req_l0bench = 1U;
        con_puts("[OK] l0bench queued (ddrlat=16: L0=OFF vs L0=ON + 1-cyc flash-inv isolation)\n");
    } else if (str_eq(cmd, "showdown") || str_eq(cmd, "showdown all")) {
        g_rtos.req_recover  = 1U;
        g_rtos.req_showdown = 5U;
        con_puts("[OK] showdown queued=all (Native -> SW-Wasm -> Chimera-Nano HW)\n");
    } else if (str_starts(cmd, "showdown ")) {
        const char *a = cmd + 9;
        g_rtos.req_recover = 1U;
        if (str_eq(a, "oob"))       g_rtos.req_showdown = ATK_OOB;
        else if (str_eq(a, "wrap")) g_rtos.req_showdown = ATK_WRAP64;
        else if (str_eq(a, "loop")) g_rtos.req_showdown = ATK_DOS;
        else if (str_eq(a, "crc"))  g_rtos.req_showdown = ATK_CRC;
        else                        g_rtos.req_showdown = 5U;
        con_puts("[OK] showdown queued="); con_put_u64(g_rtos.req_showdown); con_puts("\n");
    } else if (str_eq(cmd, "recover")) {
        g_rtos.req_recover = 1U;
        con_puts("[OK] recovery queued\n");
    } else if (str_starts(cmd, "mode ")) {
        const char *a = cmd + 5;
        g_rtos.req_recover = 1U;
        if (str_eq(a, "hw"))          g_rtos.mode = MODE_WASM_HW;
        else if (str_eq(a, "native")) g_rtos.mode = MODE_NATIVE;
        else if (str_eq(a, "sw"))     g_rtos.mode = MODE_WASM_SW;
        l0_trigger_flash_inv();
        con_puts("[OK] mode="); con_put_u64(g_rtos.mode); con_puts("\n");
    } else if (str_starts(cmd, "scene ")) {
        const char *a = cmd + 6;
        if (str_eq(a, "cube"))      g_rtos.scene = SCENE_CUBE;
        else if (str_eq(a, "octa")) g_rtos.scene = SCENE_OCTA;
        else if (str_eq(a, "gem"))  g_rtos.scene = SCENE_GEM;
        else if (str_eq(a, "wire")) g_rtos.scene = SCENE_WIRE;
        con_puts("[OK] scene="); con_put_u64(g_rtos.scene); con_puts("\n");
    } else if (str_starts(cmd, "attack ")) {
        const char *a = cmd + 7;
        g_rtos.req_recover = 1U;
        if (str_eq(a, "oob"))       g_rtos.pending_attack = ATK_OOB;
        else if (str_eq(a, "wrap")) g_rtos.pending_attack = ATK_WRAP64;
        else if (str_eq(a, "loop")) g_rtos.pending_attack = ATK_DOS;
        else if (str_eq(a, "crc"))  g_rtos.pending_attack = ATK_CRC;
        con_puts("[OK] attack queued="); con_put_u64(g_rtos.pending_attack);
        con_puts(" mode="); con_put_u64(g_rtos.mode); con_puts("\n");
    } else if (str_eq(cmd, "flash")) {
        uint32_t jedec = 0, len = 0, crc = 0;
        int st = spi_flash_check_and_load(&jedec, &len, &crc);
        con_puts("[FLASH] JEDEC=0x"); con_put_hex(jedec, 6);
        con_puts(" status="); con_put_u64((uint64_t)(st >= 0 ? st : 99));
        con_puts(" len="); con_put_u64(len);
        con_puts(" crc=0x"); con_put_hex(crc, 8);
        con_puts("\n");
    } else if (str_eq(cmd, "bench")) {
        g_rtos.req_bench = 1U;
        con_puts("[OK] bench queued\n");
    } else if (cmd[0] != '\0') {
        con_puts("[ERR] unknown cmd\n");
    }
}

void task1_shell_entry(void) {
    char line[64];
    int  pos = 0;
    while (1) {
        int ch;
        while ((ch = con_getc_nonblock()) >= 0) {
            if (ch == '\r' || ch == '\n') {
                if (pos > 0) {
                    line[pos] = '\0';
                    shell_exec(line);
                    pos = 0;
                }
            } else if (pos < 62 && ch >= 32 && ch < 127) {
                line[pos++] = (char)ch;
            }
        }
        rtos_yield();
    }
}
