/* SPDX-License-Identifier: Apache-2.0 */
/* Experiment 2: Mixed-Criticality Hard-Real-Time Preemption Proof on Frozen 3c8a630a
 *
 * Background Plane (M-mode, MIE=1, MTIE=1):
 *   Unmodified upstream MicroPython 1.30.0-preview (48 KiB GC heap) executing
 *   dynamic JSON/KV telemetry parsing, dict/list object churn, runtime exec()
 *   cloud rule hot-patch, and live Stop-The-World gc_collect() storms.
 *
 * Foreground Hard-Real-Time Plane (CLINT mtime Hardware Timer ISR, MIE=0):
 *   Hardware IRQ_MTI_CAUSE (0x8000000000000007) periodically preempts MicroPython
 *   (even RIGHT INSIDE live gc_collect()!) to execute a Zero-GC Chimera-Nano HW
 *   PID + 16-tap FIR + IEEE CRC-32 control tick inside the 66-bit I08 sandbox:
 *     - Scenario A: `mpy_nano_v1` (mode_key=0x22, MicroPython MP_BC_* opcodes)
 *     - Scenario B: `qjs_nano_v1` (mode_key=0x21, QuickJS OP_* opcodes, live R16 hot-swap!)
 */

#include <stdint.h>
#include <stddef.h>
#include <string.h>

#include "soc_regs.h"
#include "iot_payloads.h"
#include "rt_ctrl_payloads.h"

#include "port/micropython_embed.h"
#include "py/compile.h"
#include "py/gc.h"
#include "py/misc.h"
#include "py/mpstate.h"
#include "py/nlr.h"
#include "py/obj.h"
#include "py/qstr.h"
#include "py/runtime.h"
#include "genhdr/mpversion.h"

extern uint64_t iot_launch_chimera_asm(uint64_t guest_pc, uint64_t mode_val,
                                       uint64_t wdt_quota, uint64_t mstatus_val,
                                       uint64_t *tval_out);

extern volatile uint32_t g_in_mpy_gc;
extern volatile uint32_t g_mpy_gc_count;
extern volatile uint64_t g_mpy_gc_total_cyc;
extern volatile uint64_t g_mpy_gc_max_cyc;
extern volatile uint64_t g_mpy_gc_last_cyc;
extern volatile uint64_t g_mpy_gc_isr_cyc_acc;

extern uint8_t __text_start[],   __text_end[];
extern uint8_t __rodata_start[], __rodata_end[];
extern uint8_t __data_start[],   __data_end[];
extern uint8_t __bss_start[],    __bss_end[];

#define MSTATUS_MPP_M   (3ULL << 11)
#define MSTATUS_FS_VS   ((1ULL << 13) | (1ULL << 9))
#define MSTATUS_CHIM_RT (MSTATUS_MPP_M | MSTATUS_FS_VS) /* MPIE=0 -> MIE stays 0 in guest! */

#define MPY_BG_HEAP_BYTES (48U * 1024U)
static uint8_t g_mp_bg_heap[MPY_BG_HEAP_BYTES] __attribute__((aligned(16)));

#ifndef PREEMPT_IRQ_PERIOD_CYC
#define PREEMPT_IRQ_PERIOD_CYC 50000ULL
#endif
#define IDLE_BASELINE_TICKS 32U
#define BG_NUM_EVENTS       48U
#define BG_GOLDEN_DIGEST    IOT_GOLDEN_DIGEST_48
#define MAX_PREEMPT_RECS    640U

#define FENCE_RW() __asm__ volatile("fence rw, rw" ::: "memory")
#define FENCE_I()  __asm__ volatile("fence.i" ::: "memory")

static inline uint64_t rd_cycle(void) {
    uint64_t v;
    __asm__ volatile("csrr %0, mcycle" : "=r"(v));
    return v;
}
static inline uint64_t rd_time(void) {
    uint64_t v;
    __asm__ volatile("csrr %0, time" : "=r"(v));
    return v;
}
static inline uint64_t rd_instret(void) {
    uint64_t v;
    __asm__ volatile("csrr %0, minstret" : "=r"(v));
    return v;
}
static inline void wait4(void) {
    __asm__ volatile("nop; nop; nop; nop;");
}

static void u_putc(char c) {
    while (CON_STATUS & 1ULL) {}
    CON_TXDATA = (uint64_t)(uint8_t)c;
}
static void u_puts(const char *s) {
    while (*s) u_putc(*s++);
}
static void u_put_hex(uint64_t v, int digits) {
    static const char hx[] = "0123456789ABCDEF";
    for (int i = digits - 1; i >= 0; --i) u_putc(hx[(v >> (i * 4)) & 0xFULL]);
}
static void u_put_u64(uint64_t v) {
    char buf[24];
    int n = 0;
    if (v == 0ULL) { u_putc('0'); return; }
    while (v > 0ULL && n < 23) { buf[n++] = (char)('0' + (v % 10ULL)); v /= 10ULL; }
    while (n > 0) u_putc(buf[--n]);
}

static void reset_caches_l2_lat5(void) {
    l2_set_cfg(1U, 5U, 1U);
    L0_CTRL = l0_make_ctrl(1U, 1U, 16U, 3U, 1U);
    FENCE_I();
    for (volatile int d = 0; d < 24; ++d) {}
}

/* ============================================================================
 * 1. 66-bit I08 Sandbox Canaries (256B Pre + 256B Post Guard)
 * ============================================================================ */
static void init_canaries(void) {
    volatile uint64_t *pre  = (volatile uint64_t *)(uintptr_t)DDR_PRE_CANARY;
    volatile uint64_t *post = (volatile uint64_t *)(uintptr_t)DDR_POST_CANARY;
    for (uint32_t i = 0; i < 32U; ++i) {
        pre[i]  = 0xA55AC33C00000000ULL | (uint64_t)i;
        post[i] = 0x5AA53CC300000000ULL | (uint64_t)i;
    }
    FENCE_RW();
}

static uint32_t verify_canaries(void) {
    volatile uint64_t *pre  = (volatile uint64_t *)(uintptr_t)DDR_PRE_CANARY;
    volatile uint64_t *post = (volatile uint64_t *)(uintptr_t)DDR_POST_CANARY;
    uint32_t bad = 0;
    for (uint32_t i = 0; i < 32U; ++i) {
        if (pre[i]  != (0xA55AC33C00000000ULL | (uint64_t)i)) bad += 8U;
        if (post[i] != (0x5AA53CC300000000ULL | (uint64_t)i)) bad += 8U;
    }
    return bad;
}

/* ============================================================================
 * 2. R16 Castagnoli CRC-32C Pack Loader & Custom Non-Wasm Module Loader
 * ============================================================================ */
static int load_pack_raw(const iot_pack_entry_t *entries, uint32_t n_entries,
                         uint32_t magic, uint32_t req_caps, uint32_t exp_crc,
                         uint32_t *out_crc_live) {
    uint64_t cur = csr_read(0x7C1);
    if ((cur & 7ULL) != 0ULL) { csr_write(0x7C1, XCMD_INVALIDATE); wait4(); }
    csr_write(0x7C1, XCMD_STAGE_CTL | (0ULL << 8) | ((uint64_t)req_caps << 12)); wait4();
    csr_write(0x7C1, XCMD_STAGE_CTL | (1ULL << 8)); wait4();
    for (uint32_t i = 0; i < n_entries; ++i) {
        csr_write(0x7C2, ((uint64_t)entries[i].idx << 8) | (uint64_t)entries[i].op);
        csr_write(0x7C3, entries[i].data);
        wait4();
    }
    csr_write(0x7C2, 2ULL); csr_write(0x7C3, (uint64_t)magic | ((uint64_t)req_caps << 32)); wait4();
    csr_write(0x7C2, 3ULL); csr_write(0x7C3, (uint64_t)exp_crc | ((uint64_t)n_entries << 32)); wait4();
    csr_write(0x7C1, XCMD_VALIDATE); wait4();

    uint64_t st = csr_read(0x7C1);
    uint32_t pstate = (uint32_t)(st & 7ULL);
    uint32_t xrej   = (uint32_t)((st >> 5) & 1ULL);
    if (out_crc_live) *out_crc_live = (uint32_t)(csr_read(0x7CB) & 0xFFFFFFFFULL);
    if (xrej || pstate != 2U) return -1;

    csr_write(0x7C1, XCMD_ACTIVATE); wait4();
    st = csr_read(0x7C1);
    if ((st & 7ULL) != 3ULL) return -2;
    csr_write(0x7D2, 0ULL);
    return 0;
}

static uint16_t rd_u16le(const uint8_t *p) {
    return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}
static uint32_t rd_u32le(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static uint32_t read_uleb32(const uint8_t *p, uint32_t len, uint32_t *pos) {
    uint32_t res = 0, shift = 0;
    while (*pos < len && shift < 35U) {
        uint8_t b = p[(*pos)++];
        res |= (uint32_t)(b & 0x7FU) << shift;
        if ((b & 0x80U) == 0U) break;
        shift += 7U;
    }
    return res;
}
static int64_t read_sleb64(const uint8_t *p, uint32_t len, uint32_t *pos) {
    uint64_t res = 0; uint32_t shift = 0; uint8_t b = 0;
    while (*pos < len && shift < 70U) {
        b = p[(*pos)++];
        res |= (uint64_t)(b & 0x7FU) << shift;
        shift += 7U;
        if ((b & 0x80U) == 0U) break;
    }
    if (shift < 64U && (b & 0x40U)) res |= (~0ULL << shift);
    return (int64_t)res;
}

typedef struct { uint8_t kind, arity; uint32_t op_off, else_off; } cf_node_t;
static uint32_t g_mod_code_lim = 32768U;
static uint32_t g_mod_cf_lim   = 262144U;

static int load_custom_pack_module(const uint8_t *mod, uint32_t mod_len,
                                   uint32_t expect_magic, const uint8_t *op_kind,
                                   uint64_t arena_base, uint64_t arena_max_lim,
                                   uint64_t *entry_pc_out, uint32_t *init_lim_out) {
    if (mod_len < 16U || rd_u32le(mod) != expect_magic) return -1;
    uint32_t n_funcs    = rd_u16le(mod + 4);
    uint32_t entry_fidx = rd_u16le(mod + 6);
    uint32_t mem_pages  = rd_u16le(mod + 8);
    uint32_t n_data     = rd_u16le(mod + 10);
    if (n_funcs == 0U || n_funcs > 128U || entry_fidx >= n_funcs) return -2;
    uint32_t init_lim = mem_pages << 16;
    if ((uint64_t)init_lim > arena_max_lim) return -3;

    uint8_t  f_tid[128], f_np[128], f_nr[128], f_nloc[128];
    uint32_t f_off[128], f_len[128];
    uint32_t pos = 16U;
    for (uint32_t fi = 0; fi < n_funcs; ++fi) {
        if (pos + 8U > mod_len) return -4;
        f_tid[fi]  = mod[pos + 0];
        f_np[fi]   = mod[pos + 1];
        f_nr[fi]   = mod[pos + 2];
        f_nloc[fi] = mod[pos + 3];
        f_len[fi]  = rd_u32le(mod + pos + 4);
        pos += 8U;
    }

    uint32_t code_cur = 0;
    for (uint32_t fi = 0; fi < n_funcs; ++fi) {
        uint32_t blen = f_len[fi];
        if (pos + blen > mod_len) return -5;
        f_off[fi] = code_cur;
        memcpy((void *)(uintptr_t)(DDR_MOD_CODE_BASE + (uint64_t)code_cur), mod + pos, blen);
        code_cur = (code_cur + blen + 3U) & ~3U;
        pos += blen;
    }

    volatile uint64_t *cf_tbl = (volatile uint64_t *)(uintptr_t)DDR_MOD_CF_BASE;
    uint32_t cf_end_bytes = code_cur * 8U;
    cf_node_t cf_stk[64];
    for (uint32_t fi = 0; fi < n_funcs; ++fi) {
        const uint8_t *cb = (const uint8_t *)(uintptr_t)(DDR_MOD_CODE_BASE + (uint64_t)f_off[fi]);
        uint32_t blen = f_len[fi], fbase = f_off[fi], sp = 0, q = 0;
        while (q < blen) {
            uint32_t goff = fbase + q;
            uint8_t op = cb[q++];
            uint8_t k = op_kind[op];
            if (k == IOT_OPK_BLOCK || k == IOT_OPK_LOOP || k == IOT_OPK_IF) {
                uint8_t bt = (q < blen) ? cb[q++] : 0x40U;
                if (sp < 64U) {
                    cf_stk[sp].kind = (k == IOT_OPK_BLOCK) ? 0U : (k == IOT_OPK_LOOP) ? 1U : 2U;
                    cf_stk[sp].arity = (bt == 0x40U) ? 0U : 1U;
                    cf_stk[sp].op_off = goff; cf_stk[sp].else_off = 0U; sp++;
                }
            } else if (k == IOT_OPK_ELSE) {
                if (sp > 0U) cf_stk[sp - 1U].else_off = goff + 1U;
            } else if (k == IOT_OPK_END) {
                if (sp > 0U) {
                    sp--;
                    if (cf_stk[sp].kind != 1U) {
                        cf_tbl[cf_stk[sp].op_off] =
                            ((uint64_t)(goff + 1U) & 0xFFFFFFULL) |
                            ((uint64_t)cf_stk[sp].arity << 24) |
                            (((uint64_t)cf_stk[sp].else_off & 0xFFFFFFULL) << 32);
                    }
                }
            } else if (k == IOT_OPK_U8) {
                if (q < blen) q++;
            } else if (k == IOT_OPK_ULEB) {
                (void)read_uleb32(cb, blen, &q);
            } else if (k == IOT_OPK_SLEB) {
                (void)read_sleb64(cb, blen, &q);
            } else if (k == IOT_OPK_MEM) {
                if (q < blen) q++;
                (void)read_uleb32(cb, blen, &q);
            }
        }
    }

    memset((void *)(uintptr_t)arena_base, 0, init_lim);
    for (uint32_t d = 0; d < n_data; ++d) {
        if (pos + 8U > mod_len) return -6;
        uint32_t addr = rd_u32le(mod + pos);
        uint32_t dlen = rd_u32le(mod + pos + 4);
        pos += 8U;
        if (pos + dlen > mod_len) return -7;
        if ((uint64_t)addr + (uint64_t)dlen <= (uint64_t)init_lim) {
            memcpy((void *)(uintptr_t)(arena_base + (uint64_t)addr), mod + pos, dlen);
        }
        pos += dlen;
    }

    for (uint32_t fi = 0; fi < 128U; ++fi) {
        if (fi < n_funcs) {
            uint64_t desc = ((uint64_t)fi << 57) | (1ULL << 45) | ((uint64_t)f_tid[fi] << 37) |
                            ((uint64_t)(f_nr[fi] & 3U) << 35) |
                            ((uint64_t)(f_nloc[fi] & 0x3FU) << 29) |
                            ((uint64_t)(f_np[fi] & 0x1FU) << 24) |
                            ((uint64_t)f_off[fi] & 0xFFFFFFULL);
            csr_write(0x7DD, desc);
        } else {
            csr_write(0x7DD, ((uint64_t)fi << 57));
        }
    }
    for (uint32_t i = 0; i < 64U; ++i) csr_write(0x7DE, ((uint64_t)i << 16));
    csr_write(0x7DE, (1ULL << 63) | (((uint64_t)mem_pages << 16) << 16));

    g_mod_code_lim = code_cur;
    g_mod_cf_lim   = (cf_end_bytes + 7U) & ~7U;
    *entry_pc_out  = DDR_MOD_CODE_BASE + (uint64_t)f_off[entry_fidx];
    *init_lim_out  = init_lim;
    FENCE_RW();
    FENCE_I();
    return 0;
}

/* ============================================================================
 * 3. Preemptive CLINT mtime Timer ISR State & Handler
 * ============================================================================ */
typedef struct {
    uint32_t tick_idx;
    uint32_t phase_tag;    /* 0 = idle_baseline, 1 = bg_mpy_active */
    uint32_t in_mpy_gc;
    uint32_t ok;
    uint64_t irq_entry_cyc;
    uint64_t fg_chimera_cyc;
    uint64_t total_isr_cyc;
    uint64_t uoc_h;
    uint64_t uoc_m;
    uint64_t sig;
    uint64_t cause;
} preempt_rec_t;

static preempt_rec_t g_recs[MAX_PREEMPT_RECS];
static volatile uint32_t g_rec_cnt          = 0U;
static volatile uint32_t g_rt_tick_idx      = 0U;
static volatile uint32_t g_cur_phase_tag    = 0U;
static volatile uint32_t g_irq_stop_at_tick = 0U;
static volatile uint32_t g_missed_deadlines = 0U;
static volatile uint32_t g_mid_gc_preempts  = 0U;
static volatile uint32_t g_fg_pass_cnt      = 0U;
static volatile uint32_t g_fg_fail_cnt      = 0U;
static volatile uint64_t g_cur_deadline     = 0ULL;
static volatile uint64_t g_irq_period       = PREEMPT_IRQ_PERIOD_CYC;
static volatile uint64_t g_rt_entry_pc      = 0ULL;
static volatile uint64_t g_rt_mode_val_warm = 0ULL;

static inline void disable_mti_irq(void) {
    __asm__ volatile("csrrci zero, mstatus, 8" ::: "memory");
    csr_write(mie, 0ULL);
    CLINT_MTIMECMP = 0xFFFFFFFFFFFFFFFFULL;
    FENCE_RW();
}

static inline void arm_mti_irq(uint64_t period_cyc, uint32_t stop_at_tick) {
    g_irq_period       = period_cyc;
    g_irq_stop_at_tick = stop_at_tick;
    g_cur_deadline     = rd_time() + period_cyc;
    CLINT_MTIMECMP     = g_cur_deadline;
    FENCE_RW();
    csr_write(mie, 1ULL << 7); /* MTIE */
    __asm__ volatile("csrsi mstatus, 8" ::: "memory"); /* MIE = 1 */
}

void iot_mti_isr_c(uint64_t mcause, uint64_t t_enter_cyc, uint64_t t_enter_mtime) {
    uint32_t in_gc = g_in_mpy_gc;
    uint64_t deadline_hit = g_cur_deadline;
    uint64_t entry_lat = (t_enter_mtime >= deadline_hit) ? (t_enter_mtime - deadline_hit) : 0ULL;

    /* Advance phase-locked periodic deadline immediately (clears irq_mtip_q next cycle!) */
    uint64_t next_dl = deadline_hit + g_irq_period;
    if (t_enter_mtime >= next_dl) {
        g_missed_deadlines++;
        next_dl = rd_time() + g_irq_period;
    }
    g_cur_deadline = next_dl;

    uint32_t tidx = g_rt_tick_idx;
    if (mcause != IRQ_MTI_CAUSE || tidx >= RT_GOLDEN_TICKS) {
        CLINT_MTIMECMP = 0xFFFFFFFFFFFFFFFFULL;
        csr_write(mie, 0ULL);
        return;
    }

    if (g_irq_stop_at_tick && (tidx + 1U) >= g_irq_stop_at_tick) {
        CLINT_MTIMECMP = 0xFFFFFFFFFFFFFFFFULL;
        csr_write(mie, 0ULL);
    } else if ((tidx + 1U) >= RT_GOLDEN_TICKS) {
        CLINT_MTIMECMP = 0xFFFFFFFFFFFFFFFFULL;
        csr_write(mie, 0ULL);
    } else {
        CLINT_MTIMECMP = next_dl;
    }

    /* Execute Zero-GC Chimera-Nano HW PID+FIR+CRC control tick atomically (MIE=0!) */
    uint64_t uoc_h0 = csr_read(0x7D5);
    uint64_t uoc_m0 = csr_read(0x7D6);
    uint64_t fg0    = rd_cycle();
    uint64_t sig    = 0ULL;
    uint64_t cause  = iot_launch_chimera_asm(g_rt_entry_pc, g_rt_mode_val_warm,
                                             1000000ULL, MSTATUS_CHIM_RT, &sig);
    uint64_t fg1    = rd_cycle();
    uint64_t uoc_h1 = csr_read(0x7D5);
    uint64_t uoc_m1 = csr_read(0x7D6);

    uint32_t ok = (cause == EXC_CHIM_GUEST_RET && sig == g_rt_ctrl_golden[tidx]) ? 1U : 0U;
    if (ok) g_fg_pass_cnt++; else g_fg_fail_cnt++;
    if (in_gc) g_mid_gc_preempts++;

    uint64_t tot_isr = rd_cycle() - t_enter_cyc;
    if (tot_isr >= g_irq_period) {
        g_missed_deadlines++;
    }
    if (in_gc) {
        g_mpy_gc_isr_cyc_acc += tot_isr;
    }

    if (g_rec_cnt < MAX_PREEMPT_RECS) {
        preempt_rec_t *r = &g_recs[g_rec_cnt++];
        r->tick_idx       = tidx;
        r->phase_tag      = g_cur_phase_tag;
        r->in_mpy_gc      = in_gc;
        r->ok             = ok;
        r->irq_entry_cyc  = entry_lat;
        r->fg_chimera_cyc = fg1 - fg0;
        r->total_isr_cyc  = tot_isr;
        r->uoc_h          = uoc_h1 - uoc_h0;
        r->uoc_m          = uoc_m1 - uoc_m0;
        r->sig            = sig;
        r->cause          = cause;
    }
    g_rt_tick_idx = tidx + 1U;
}

/* ============================================================================
 * 4. Background Dynamic MicroPython Runner (runs live under CLINT mtime IRQs!)
 * ============================================================================ */
static void mp_exec_buf(const char *src, size_t len) {
    mp_lexer_t *lex = mp_lexer_new_from_str_len(MP_QSTR__lt_stdin_gt_, src, len, 0);
    qstr source_name = lex->source_name;
    mp_parse_tree_t parse_tree = mp_parse(lex, MP_PARSE_FILE_INPUT);
    mp_obj_t module_fun = mp_compile(&parse_tree, source_name, false);
    mp_call_function_0(module_fun);
}

typedef struct {
    uint32_t final_digest;
    uint32_t events_ok;
    uint32_t hp_ok;
    uint32_t py_exc;
    uint32_t gc_count;
    uint64_t gc_wall_cyc;
    uint64_t gc_max_wall_cyc;
    uint64_t gc_isr_cyc;
    uint64_t total_wall_cyc;
    uint64_t heap_peak;
} bg_mpy_res_t;

static void run_bg_micropython_under_irq(bg_mpy_res_t *out) {
    volatile uint64_t stack_top_anchor = 0;
    memset(out, 0, sizeof(*out));

    g_in_mpy_gc          = 0U;
    g_mpy_gc_count       = 0U;
    g_mpy_gc_total_cyc   = 0ULL;
    g_mpy_gc_max_cyc     = 0ULL;
    g_mpy_gc_last_cyc    = 0ULL;
    g_mpy_gc_isr_cyc_acc = 0ULL;

    uint64_t t0 = rd_cycle();
    mp_embed_init(g_mp_bg_heap, MPY_BG_HEAP_BYTES, (void *)(uintptr_t)&stack_top_anchor);
#if MICROPY_MEM_STATS
    MP_STATE_MEM(total_bytes_allocated)   = 0;
    MP_STATE_MEM(current_bytes_allocated) = 0;
    MP_STATE_MEM(peak_bytes_allocated)    = 0;
#endif

    nlr_buf_t nlr;
    if (nlr_push(&nlr) == 0) {
        mp_exec_buf(g_iot_agent_py_src, IOT_AGENT_PY_LEN);

        mp_obj_t fn_install = mp_load_global(qstr_from_str("install_cloud_rule"));
        mp_obj_t fn_process = mp_load_global(qstr_from_str("process_event"));
        mp_obj_t fn_digest  = mp_load_global(qstr_from_str("get_digest"));
        mp_obj_t rule_str   = mp_obj_new_str(g_iot_rule_v2_py_src, IOT_RULE_V2_PY_LEN);

        mp_obj_t irc = mp_call_function_1(fn_install, rule_str);
        out->hp_ok = (mp_obj_get_int(irc) == 1) ? 1U : 0U;

        for (uint32_t e = 0; e < BG_NUM_EVENTS; ++e) {
            const char *pkt = g_iot_packets[e];
            mp_obj_t pstr = mp_obj_new_str(pkt, strlen(pkt));
            mp_obj_t res  = mp_call_function_1(fn_process, pstr);
            uint32_t sig  = (uint32_t)mp_obj_int_get_uint_checked(res);
            if (sig == g_iot_event_golden[e]) out->events_ok++;
        }

        mp_obj_t dobj = mp_call_function_0(fn_digest);
        out->final_digest = (uint32_t)mp_obj_int_get_uint_checked(dobj);
        out->heap_peak    = m_get_peak_bytes_allocated();
        nlr_pop();
    } else {
        out->py_exc = 1U;
    }

    mp_embed_deinit();
    out->total_wall_cyc  = rd_cycle() - t0;
    out->gc_count        = g_mpy_gc_count;
    out->gc_wall_cyc     = g_mpy_gc_total_cyc;
    out->gc_max_wall_cyc = g_mpy_gc_max_cyc;
    out->gc_isr_cyc      = g_mpy_gc_isr_cyc_acc;
}

/* ============================================================================
 * 5. Scenario Orchestrator (`mpy_nano_v1` + Live R16 Hot-Swap -> `qjs_nano_v1`)
 * ============================================================================ */
static int g_suite_pass = 0, g_suite_fail = 0;

static void run_preempt_scenario(const char *pack_name,
                                 const iot_pack_entry_t *pack_entries, uint32_t n_pack_entries,
                                 uint32_t pack_crc, uint32_t mode_key, uint32_t cond_pop,
                                 const uint8_t *mod_bytes, uint32_t mod_len,
                                 uint32_t mod_magic, const uint8_t *op_kind) {
    disable_mti_irq();
    reset_caches_l2_lat5();
    init_canaries();

    uint32_t crc_live = 0;
    int rc_pack = load_pack_raw(pack_entries, n_pack_entries, RT_PACK_MAGIC, RT_PACK_REQ_CAPS, pack_crc, &crc_live);
    uint64_t entry_pc = 0;
    uint32_t init_lim = 0;
    int rc_mod = (rc_pack == 0) ? load_custom_pack_module(mod_bytes, mod_len, mod_magic, op_kind,
                                                          DDR_WASM_ARENA, DDR_WASM_LIMIT, &entry_pc, &init_lim) : -99;

    /* Program Chimera I08 sandbox + code/CF bounds ONCE at boot (preserves 1024-UOC across ticks!) */
    csr_write(0x7C4, DDR_WASM_ARENA);
    csr_write(0x7C5, (uint64_t)init_lim);
    csr_write(0x7DB, DDR_MOD_CODE_BASE);
    csr_write(0x7E2, (uint64_t)g_mod_code_lim);
    csr_write(0x7DC, DDR_MOD_CF_BASE);
    csr_write(0x7E3, (uint64_t)g_mod_cf_lim);
    csr_write(0x7D2, 0ULL);
    for (uint64_t i = 0; i < 32ULL; ++i) { csr_write(0x7C8, i); csr_write(0x7C9, 0ULL); }
    for (uint64_t g = 0; g < 8ULL;  ++g) { csr_write(0x7C8, 0x40ULL | g); csr_write(0x7C9, 0ULL); }

    uint64_t mode_cold = ((uint64_t)mode_key << 8) | ((uint64_t)cond_pop << 16) | (1ULL << 24) | (1ULL << 25);
    /* Warm-UOC mode: bit 24=1 (cstack flush), bit 25=0 (keep 1024-UOC hot across periodic RT ticks!) */
    uint64_t mode_warm = ((uint64_t)mode_key << 8) | ((uint64_t)cond_pop << 16) | (1ULL << 24);

    g_rt_entry_pc      = entry_pc;
    g_rt_mode_val_warm = mode_warm;
    g_rec_cnt          = 0U;
    g_rt_tick_idx      = 0U;
    g_missed_deadlines = 0U;
    g_mid_gc_preempts  = 0U;
    g_fg_pass_cnt      = 0U;
    g_fg_fail_cnt      = 0U;

    /* Boot Warm-Up Tick 0 (fills 1024-UOC cleanly before periodic interrupts begin) */
    uint64_t uoc_h0 = csr_read(0x7D5), uoc_m0 = csr_read(0x7D6);
    uint64_t w0 = rd_cycle(), warm_sig = 0;
    uint64_t warm_cause = (rc_mod == 0) ? iot_launch_chimera_asm(entry_pc, mode_cold, 1000000ULL, MSTATUS_CHIM_RT, &warm_sig) : 0xFFULL;
    uint64_t warm_cyc = rd_cycle() - w0;
    uint64_t warm_uoc_h = csr_read(0x7D5) - uoc_h0;
    uint64_t warm_uoc_m = csr_read(0x7D6) - uoc_m0;
    int warm_ok = (rc_pack == 0 && rc_mod == 0 && warm_cause == EXC_CHIM_GUEST_RET && warm_sig == g_rt_ctrl_golden[0]);
    if (warm_ok) g_suite_pass++; else g_suite_fail++;
    g_rt_tick_idx = 1U;

    u_puts("[V55_PREEMPT_BOOT] pack="); u_puts(pack_name);
    u_puts(" mode_key=0x"); u_put_hex(mode_key, 2);
    u_puts(" crc=0x"); u_put_hex(crc_live, 8);
    u_puts(" warm_cyc="); u_put_u64(warm_cyc);
    u_puts(" warm_uoc_h="); u_put_u64(warm_uoc_h);
    u_puts(" warm_uoc_m="); u_put_u64(warm_uoc_m);
    u_puts(" warm_sig=0x"); u_put_hex(warm_sig, 16);
    u_puts(" exp=0x"); u_put_hex(g_rt_ctrl_golden[0], 16);
    u_puts(warm_ok ? " status=PASS\n" : " status=FAIL\n");

    if (!warm_ok) return;

    /* Phase A: Idle Baseline (32 real CLINT mtime hardware IRQs while CPU spins idle) */
    g_cur_phase_tag = 0U;
    arm_mti_irq(PREEMPT_IRQ_PERIOD_CYC, 1U + IDLE_BASELINE_TICKS);
    while (g_rt_tick_idx < (1U + IDLE_BASELINE_TICKS)) {
        __asm__ volatile("nop" ::: "memory");
    }
    disable_mti_irq();

    /* Phase B: Active Mixed-Criticality Preemption!
     * Background unmodified MicroPython (48 KiB heap, exec() hot-patch, 64 events, live gc_collect()!)
     * preempted periodically by CLINT mtime hardware IRQs running Zero-GC Chimera-Nano HW! */
    g_cur_phase_tag = 1U;
    bg_mpy_res_t bg_res;
    arm_mti_irq(PREEMPT_IRQ_PERIOD_CYC, 0U); /* Free-running periodic hard-RT ticks across entire MicroPython run! */
    run_bg_micropython_under_irq(&bg_res);
    disable_mti_irq();

    uint32_t bad_can = verify_canaries();

    /* Emit full per-IRQ preemption trace AFTER both phases finish (zero UART interference!) */
    uint32_t n_idle = 0, n_bg = 0, n_bg_gc = 0;
    for (uint32_t i = 0; i < g_rec_cnt; ++i) {
        const preempt_rec_t *r = &g_recs[i];
        if (r->phase_tag == 0U) n_idle++;
        else { n_bg++; if (r->in_mpy_gc) n_bg_gc++; }
        u_puts("[V55_PREEMPT_IRQ] pack="); u_puts(pack_name);
        u_puts(" idx="); u_put_u64(i);
        u_puts(" tick="); u_put_u64(r->tick_idx);
        u_puts(" phase="); u_puts(r->phase_tag ? "bg_mpy" : "idle");
        u_puts(" in_gc="); u_put_u64(r->in_mpy_gc);
        u_puts(" entry_cyc="); u_put_u64(r->irq_entry_cyc);
        u_puts(" fg_cyc="); u_put_u64(r->fg_chimera_cyc);
        u_puts(" isr_cyc="); u_put_u64(r->total_isr_cyc);
        u_puts(" uoc_h="); u_put_u64(r->uoc_h);
        u_puts(" uoc_m="); u_put_u64(r->uoc_m);
        u_puts(" sig=0x"); u_put_hex(r->sig, 16);
        u_puts(" cause="); u_put_u64(r->cause);
        u_puts(r->ok ? " ok=1\n" : " ok=0\n");
    }

    int scen_ok = (bg_res.py_exc == 0U &&
                   bg_res.hp_ok == 1U &&
                   bg_res.events_ok == BG_NUM_EVENTS &&
                   bg_res.final_digest == BG_GOLDEN_DIGEST &&
                   g_fg_fail_cnt == 0U &&
                   n_bg >= 50U &&
                   g_missed_deadlines == 0U &&
                   bad_can == 0U &&
                   n_bg_gc > 0U);
    if (scen_ok) g_suite_pass++; else g_suite_fail++;

    u_puts("[V55_PREEMPT_SUMMARY] pack="); u_puts(pack_name);
    u_puts(" period_cyc="); u_put_u64(PREEMPT_IRQ_PERIOD_CYC);
    u_puts(" idle_ticks="); u_put_u64(n_idle);
    u_puts(" bg_ticks="); u_put_u64(n_bg);
    u_puts(" mid_gc_preempts="); u_put_u64(n_bg_gc);
    u_puts(" fg_pass="); u_put_u64(g_fg_pass_cnt);
    u_puts(" fg_fail="); u_put_u64(g_fg_fail_cnt);
    u_puts(" missed_deadlines="); u_put_u64(g_missed_deadlines);
    u_puts(" canary_bad="); u_put_u64(bad_can);
    u_puts(" bg_mpy_digest=0x"); u_put_hex(bg_res.final_digest, 8);
    u_puts(" bg_mpy_exp=0x"); u_put_hex(BG_GOLDEN_DIGEST, 8);
    u_puts(" bg_events_ok="); u_put_u64(bg_res.events_ok);
    u_puts(" bg_gc_cnt="); u_put_u64(bg_res.gc_count);
    u_puts(" bg_gc_wall_cyc="); u_put_u64(bg_res.gc_wall_cyc);
    u_puts(" bg_gc_max_wall_cyc="); u_put_u64(bg_res.gc_max_wall_cyc);
    u_puts(" bg_gc_isr_cyc="); u_put_u64(bg_res.gc_isr_cyc);
    u_puts(" bg_wall_cyc="); u_put_u64(bg_res.total_wall_cyc);
    u_puts(" bg_heap_peak="); u_put_u64(bg_res.heap_peak);
    u_puts(scen_ok ? " status=PASS\n" : " status=FAIL\n");
}

void main_iot_preempt(void) {
    uint64_t text_sz   = (uint64_t)(__text_end - __text_start);
    uint64_t rodata_sz = (uint64_t)(__rodata_end - __rodata_start);
    uint64_t data_sz   = (uint64_t)(__data_end - __data_start);
    uint64_t bss_sz    = (uint64_t)(__bss_end - __bss_start);

    u_puts("[V55_PREEMPT_META] bg_engine=micropython ver="); u_puts(MICROPY_GIT_TAG);
    u_puts(" bg_heap_bytes="); u_put_u64(MPY_BG_HEAP_BYTES);
    u_puts(" irq_period_cyc="); u_put_u64(PREEMPT_IRQ_PERIOD_CYC);
    u_puts(" text_bytes="); u_put_u64(text_sz);
    u_puts(" rodata_bytes="); u_put_u64(rodata_sz);
    u_puts(" data_bytes="); u_put_u64(data_sz);
    u_puts(" bss_bytes="); u_put_u64(bss_sz);
    u_puts("\n");

    /* Scenario A: Foreground mpy_nano_v1 (mode_key=0x22) preempting Dynamic MicroPython GC Storm */
    run_preempt_scenario("mpy_nano_v1",
                         g_rt_mpy_pack, RT_MPY_PACK_ENTRIES, RT_MPY_PACK_CRC32C,
                         RT_MPY_MODE_KEY, RT_MPY_COND_POP_OP,
                         g_rt_ctrl_mpy_mod, RT_MPY_MOD_LEN, 0x4E59504DU, g_rt_mpy_op_kind);

    /* Scenario B: Live R16 Hot-Swap -> Foreground qjs_nano_v1 (mode_key=0x21) preempting Dynamic MicroPython GC Storm */
    run_preempt_scenario("qjs_nano_v1",
                         g_rt_qjs_pack, RT_QJS_PACK_ENTRIES, RT_QJS_PACK_CRC32C,
                         RT_QJS_MODE_KEY, RT_QJS_COND_POP_OP,
                         g_rt_ctrl_qjs_mod, RT_QJS_MOD_LEN, 0x4E534A51U, g_rt_qjs_op_kind);

    u_puts("[V55_PREEMPT_DONE] pass="); u_put_u64((uint64_t)g_suite_pass);
    u_puts(" fail="); u_put_u64((uint64_t)g_suite_fail);
    u_puts("\n");
}
