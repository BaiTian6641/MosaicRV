// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/chimera_jspy_bench/fw_v55_chimera_jspy.c
// Live Bare + Sv39 Benchmark & Security Harness for 4 Chimera-Nano Hardware
// JS/TS & Python Execution Engines on Frozen 3c8a630a W1.5 v5.5 RTL
// (1024-entry BSRAM UOC 24 KiB, OPT1..5=1, MMU_EN=1, PMP_EN=1, L1D_CACHE_EN=1):
//   Engine 1: js_ts_assemblyscript_chimera_hw (`wasm_core_v1`, mode_key=0x03)
//   Engine 2: js_qjs_pack_chimera_hw          (`qjs_nano_v1`,  mode_key=0x21)
//   Engine 3: python_ast_to_wasm_chimera_hw   (`wasm_core_v1`, mode_key=0x03)
//   Engine 4: python_mpy_pack_chimera_hw      (`mpy_nano_v1`,  mode_key=0x22)
// Plus live 4-ISA runtime hot-swap proof (`Thumb-2`, `Wasm`, `QJS-Nano`, `MPy-Nano`),
// R16 Castagnoli CRC-32C tamper rejection, cross-ISA opcode rejection, and
// 66-bit I08 linear-memory OOB store containment with 512B canary guards.
// ============================================================================

#include <stdint.h>
#include <stddef.h>
#include "soc_regs.h"
#include "bare_include/string.h"
#include "wasm_payloads.h"
#include "thumb2_payloads.h"
#include "chimera_jspy_payloads.h"

extern uint64_t bench_launch_chimera_asm(uint64_t guest_pc, uint64_t mode_val,
                                         uint64_t wdt_quota, uint64_t mstatus_val,
                                         uint64_t *tval_out);

#define MSTATUS_MPP_S (1ULL << 11)
#define MSTATUS_MPP_M (3ULL << 11)
#define MSTATUS_FS_VS ((1ULL << 13) | (1ULL << 9))

#define PTE_V (1ULL << 0)
#define PTE_R (1ULL << 1)
#define PTE_W (1ULL << 2)
#define PTE_X (1ULL << 3)
#define PTE_A (1ULL << 6)
#define PTE_D (1ULL << 7)
#define PBMT_PMA 0ULL
#define PBMT_IO  2ULL

#define SFENCE_VMA() __asm__ volatile("sfence.vma" ::: "memory")
#define FENCE_RW()   __asm__ volatile("fence rw, rw" ::: "memory")
#define FENCE_I()    __asm__ volatile("fence.i" ::: "memory")

static inline uint64_t rd_cycle(void) {
    uint64_t v;
    __asm__ volatile("csrr %0, cycle" : "=r"(v));
    return v;
}
static inline uint64_t rd_instret(void) {
    uint64_t v;
    __asm__ volatile("csrr %0, instret" : "=r"(v));
    return v;
}
static inline void wait4(void) {
    __asm__ volatile("nop; nop; nop; nop;");
}

// ============================================================================
// 1. Minimal UART Output Helpers
// ============================================================================
static void u_putc(char c) {
    while (CON_STATUS & 1ULL) {}
    CON_TXDATA = (uint64_t)(uint8_t)c;
}
static void u_puts(const char *s) {
    while (*s) u_putc(*s++);
}
static void u_put_hex(uint64_t v, int digits) {
    static const char hx[] = "0123456789ABCDEF";
    for (int i = digits - 1; i >= 0; --i) {
        u_putc(hx[(v >> (i * 4)) & 0xFULL]);
    }
}
static void u_put_u64(uint64_t v) {
    char buf[24];
    int n = 0;
    if (v == 0ULL) { u_putc('0'); return; }
    while (v > 0ULL && n < 23) { buf[n++] = (char)('0' + (v % 10ULL)); v /= 10ULL; }
    while (n > 0) u_putc(buf[--n]);
}

// ============================================================================
// 2. Full PMU Snapshot (Hardware Counters: Cycle/Instret/L0/L1D/L1I/L2/XIP/UOC/TLB)
// ============================================================================
typedef struct {
    uint64_t cyc, instret;
    uint64_t l0_h, l0_m;
    uint64_t l1d_h, l1d_m;
    uint64_t l1i_h, l1i_m;
    uint64_t l2_h, l2_m, l2_wb;
    uint64_t xip_h, xip_m;
    uint64_t uoc_h, uoc_m;
    uint64_t tlb_h, tlb_m, tlb_w;
    uint64_t bpu_p, bpu_mp;
} bench_pmu_t;

static void snap_pmu(bench_pmu_t *s) {
    s->cyc     = rd_cycle();
    s->instret = rd_instret();
    s->l0_h    = L0_HITS;
    s->l0_m    = L0_MISSES;
    s->l1d_h   = L1D_PMU_HITS;
    s->l1d_m   = L1D_PMU_MISSES;
    s->l1i_h   = ICACHE_HITS;
    s->l1i_m   = ICACHE_MISSES;
    s->l2_h    = L2_HITS;
    s->l2_m    = L2_MISSES;
    s->l2_wb   = L2_WB_EVICTS;
    s->xip_h   = XIP_CACHE_HITS;
    s->xip_m   = XIP_CACHE_MISSES;
    s->uoc_h   = csr_read(0x7D5);
    s->uoc_m   = csr_read(0x7D6);
    s->tlb_h   = MMU_PMU_HITS;
    s->tlb_m   = MMU_PMU_MISSES;
    s->tlb_w   = MMU_PMU_WALKS;
    s->bpu_p   = csr_read(0x7D9);
    s->bpu_mp  = csr_read(0x7DA);
}

static void diff_pmu(const bench_pmu_t *a, const bench_pmu_t *b, bench_pmu_t *d) {
    d->cyc     = b->cyc     - a->cyc;
    d->instret = b->instret - a->instret;
    d->l0_h    = b->l0_h    - a->l0_h;
    d->l0_m    = b->l0_m    - a->l0_m;
    d->l1d_h   = b->l1d_h   - a->l1d_h;
    d->l1d_m   = b->l1d_m   - a->l1d_m;
    d->l1i_h   = b->l1i_h   - a->l1i_h;
    d->l1i_m   = b->l1i_m   - a->l1i_m;
    d->l2_h    = b->l2_h    - a->l2_h;
    d->l2_m    = b->l2_m    - a->l2_m;
    d->l2_wb   = b->l2_wb   - a->l2_wb;
    d->xip_h   = b->xip_h   - a->xip_h;
    d->xip_m   = b->xip_m   - a->xip_m;
    d->uoc_h   = b->uoc_h   - a->uoc_h;
    d->uoc_m   = b->uoc_m   - a->uoc_m;
    d->tlb_h   = b->tlb_h   - a->tlb_h;
    d->tlb_m   = b->tlb_m   - a->tlb_m;
    d->tlb_w   = b->tlb_w   - a->tlb_w;
    d->bpu_p   = b->bpu_p   - a->bpu_p;
    d->bpu_mp  = b->bpu_mp  - a->bpu_mp;
}

// ============================================================================
// 3. Sv39 4 KiB Page Tables + PMP Setup
// ============================================================================
#define PT_POOL_BASE 0x401E0000ULL
static uint32_t g_pt_next = 0;

static uint64_t pt_alloc(void) {
    uint64_t pa = PT_POOL_BASE + ((uint64_t)g_pt_next << 12);
    g_pt_next++;
    volatile uint64_t *p = (volatile uint64_t *)(uintptr_t)pa;
    for (int i = 0; i < 512; ++i) p[i] = 0ULL;
    return pa;
}

static void pt_map_4k(uint64_t root_pa, uint64_t va, uint64_t pa, uint64_t flags, uint64_t pbmt) {
    uint64_t vpn2 = (va >> 30) & 0x1FFULL;
    uint64_t vpn1 = (va >> 21) & 0x1FFULL;
    uint64_t vpn0 = (va >> 12) & 0x1FFULL;

    volatile uint64_t *l2 = (volatile uint64_t *)(uintptr_t)root_pa;
    uint64_t l1_pa;
    if ((l2[vpn2] & PTE_V) == 0ULL) {
        l1_pa = pt_alloc();
        l2[vpn2] = ((l1_pa >> 12) << 10) | PTE_V;
    } else {
        l1_pa = ((l2[vpn2] >> 10) & 0xFFFFFFFFFFFULL) << 12;
    }
    volatile uint64_t *l1 = (volatile uint64_t *)(uintptr_t)l1_pa;
    uint64_t l0_pa;
    if ((l1[vpn1] & PTE_V) == 0ULL) {
        l0_pa = pt_alloc();
        l1[vpn1] = ((l0_pa >> 12) << 10) | PTE_V;
    } else {
        l0_pa = ((l1[vpn1] >> 10) & 0xFFFFFFFFFFFULL) << 12;
    }
    volatile uint64_t *l0 = (volatile uint64_t *)(uintptr_t)l0_pa;
    l0[vpn0] = ((pa >> 12) << 10) | flags | (pbmt << 61);
}

static uint64_t build_sv39_bench_tables(void) {
    g_pt_next = 0;
    uint64_t root = pt_alloc();
    pt_map_4k(root, 0x10000000ULL, 0x10000000ULL, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_IO);
    pt_map_4k(root, 0x10050000ULL, 0x10050000ULL, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_IO);
    for (uint32_t p = 0; p < 128U; ++p) {
        uint64_t a = 0x20000000ULL + ((uint64_t)p << 12);
        pt_map_4k(root, a, a, PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);
    }
    for (uint32_t p = 0; p < 512U; ++p) {
        uint64_t a = 0x40000000ULL + ((uint64_t)p << 12);
        pt_map_4k(root, a, a, PTE_V|PTE_R|PTE_W|PTE_X|PTE_A|PTE_D, PBMT_PMA);
    }
    FENCE_RW();
    return root;
}

static inline uint64_t make_satp(uint16_t asid, uint64_t root_pa) {
    return (8ULL << 60) | ((uint64_t)asid << 44) | (root_pa >> 12);
}

static void set_pmp_allow_all(void) {
    csr_write(0x3A0, 0ULL);
    csr_write(0x3B0, 0x003FFFFFFFFFFFFFULL);
    csr_write(0x3A0, 0x1FULL);
    SFENCE_VMA();
}

static void reset_caches_l2_lat5(void) {
    l2_set_cfg(1U, 5U, 1U);
    L0_CTRL = l0_make_ctrl(1U, 1U, 16U, 3U, 1U);
    FENCE_I();
    for (volatile int d = 0; d < 24; ++d) {}
}

// ============================================================================
// 4. Container Guard Canaries (256B Pre-Arena + 256B Post-Arena)
// ============================================================================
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

// ============================================================================
// 5. R16 Castagnoli CRC-32C Pack Loader (Hot-Swap Across 4 Hardware ISAs!)
// ============================================================================
static int load_pack_raw(const chimera_pack_entry_t *entries, uint32_t n_entries,
                         uint32_t magic, uint32_t req_caps, uint32_t exp_crc,
                         int inject_tamper, uint32_t *out_fault, uint32_t *out_state,
                         uint32_t *out_crc_live) {
    uint64_t cur = csr_read(0x7C1);
    if ((cur & 7ULL) != 0ULL) { csr_write(0x7C1, XCMD_INVALIDATE); wait4(); }
    csr_write(0x7C1, XCMD_STAGE_CTL | (0ULL << 8) | ((uint64_t)req_caps << 12)); wait4();
    csr_write(0x7C1, XCMD_STAGE_CTL | (1ULL << 8)); wait4();
    for (uint32_t i = 0; i < n_entries; ++i) {
        uint64_t d = entries[i].data;
        if (inject_tamper && i == 5U) d ^= 1ULL;
        csr_write(0x7C2, ((uint64_t)entries[i].idx << 8) | (uint64_t)entries[i].op);
        csr_write(0x7C3, d);
        wait4();
    }
    csr_write(0x7C2, 2ULL); csr_write(0x7C3, (uint64_t)magic | ((uint64_t)req_caps << 32)); wait4();
    csr_write(0x7C2, 3ULL); csr_write(0x7C3, (uint64_t)exp_crc | ((uint64_t)n_entries << 32)); wait4();
    csr_write(0x7C1, XCMD_VALIDATE); wait4();

    uint64_t st = csr_read(0x7C1);
    uint32_t pstate = (uint32_t)(st & 7ULL);
    uint32_t xrej   = (uint32_t)((st >> 5) & 1ULL);
    uint32_t xflt   = (uint32_t)((st >> 6) & 0xFFULL);
    uint32_t clive  = (uint32_t)(csr_read(0x7CB) & 0xFFFFFFFFULL);
    if (out_crc_live) *out_crc_live = clive;

    if (xrej || pstate != 2U) {
        if (out_fault) *out_fault = xflt;
        if (out_state) *out_state = pstate;
        return -1;
    }
    csr_write(0x7C1, XCMD_ACTIVATE); wait4();
    st = csr_read(0x7C1);
    pstate = (uint32_t)(st & 7ULL);
    xflt   = (uint32_t)((st >> 6) & 0xFFULL);
    if (out_fault) *out_fault = xflt;
    if (out_state) *out_state = pstate;
    return (pstate == 3U) ? 0 : -2;
}

static int load_wasm_pack(void) {
    uint32_t flt = 0, st = 0, cl = 0;
    int rc = load_pack_raw(g_chimera_wasm_pack, CHIMERA_PACK_ENTRIES,
                           CHIMERA_PACK_MAGIC, CHIMERA_PACK_REQ_CAPS,
                           CHIMERA_PACK_CRC32C, 0, &flt, &st, &cl);
    if (rc == 0) {
        for (uint32_t i = 0; i < 256U; ++i) csr_write(0x7D1, (uint64_t)i << 16);
        for (uint32_t i = 0; i < CHIMERA_VSUB_ENTRIES; ++i) {
            csr_write(0x7D1, ((uint64_t)g_chimera_wasm_vsub_tbl[i].subop << 16) |
                             (uint64_t)g_chimera_wasm_vsub_tbl[i].desc);
        }
        csr_write(0x7D2, 0ULL);
    }
    return rc;
}

static int load_thumb2_pack(void) {
    uint32_t flt = 0, st = 0, cl = 0;
    int rc = load_pack_raw(g_chimera_thumb2_pack, THUMB2_PACK_ENTRIES,
                           THUMB2_PACK_MAGIC, THUMB2_PACK_REQ_CAPS,
                           THUMB2_PACK_CRC32C, 0, &flt, &st, &cl);
    if (rc == 0) {
        for (uint32_t i = 0; i < 16U; ++i) {
            csr_write(0x7D0, ((uint64_t)i << 8) | (uint64_t)g_thumb2_gsubop_tbl[i]);
        }
        csr_write(0x7D3, 0xFFFFFFFEULL);
    }
    return rc;
}

static int load_qjs_pack(int inject_tamper, uint32_t *flt, uint32_t *st, uint32_t *cl) {
    int rc = load_pack_raw(g_chimera_qjs_pack, QJS_PACK_ENTRIES,
                           QJS_PACK_MAGIC, QJS_PACK_REQ_CAPS,
                           QJS_PACK_CRC32C, inject_tamper, flt, st, cl);
    if (rc == 0) csr_write(0x7D2, 0ULL);
    return rc;
}

static int load_mpy_pack(int inject_tamper, uint32_t *flt, uint32_t *st, uint32_t *cl) {
    int rc = load_pack_raw(g_chimera_mpy_pack, MPY_PACK_ENTRIES,
                           MPY_PACK_MAGIC, MPY_PACK_REQ_CAPS,
                           MPY_PACK_CRC32C, inject_tamper, flt, st, cl);
    if (rc == 0) csr_write(0x7D2, 0ULL);
    return rc;
}

// ============================================================================
// 6. Module Loaders (W3C `.wasm` + Custom Non-Wasm `QJSN`/`MPYN` Pack Modules)
// ============================================================================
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
static uint16_t rd_u16le(const uint8_t *p) {
    return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}
static uint32_t rd_u32le(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static int mem_eq_str(const uint8_t *buf, uint32_t len, const char *s) {
    for (uint32_t i = 0; i < len; ++i) {
        if (s[i] == '\0' || (uint8_t)s[i] != buf[i]) return 0;
    }
    return (s[len] == '\0');
}

typedef struct { uint8_t kind, arity; uint32_t op_off, else_off; } cf_node_t;

static uint64_t g_mod_glob_init[8];
static uint32_t g_mod_code_lim = 32768U;
static uint32_t g_mod_cf_lim   = 262144U;

static int load_wasm_module(const uint8_t *mod, uint32_t mod_len,
                            uint64_t arena_base, uint64_t arena_max_lim,
                            const char *export_name,
                            uint64_t *entry_pc_out, uint32_t *init_lim_out) {
    if (mod_len < 8U || mod[0] != 0x00 || mod[1] != 'a' || mod[2] != 's' || mod[3] != 'm') return -1;
    uint8_t type_np[64], type_nr[64], func_tid[128], func_nloc[128];
    uint32_t func_off[128], func_len[128];
    uint32_t n_types = 0, n_funcs = 0, mem_init_pages = 1U;
    uint32_t mem_max_pages = (uint32_t)(arena_max_lim >> 16);
    int32_t entry_fidx = -1;
    for (uint32_t i = 0; i < 8U; ++i) g_mod_glob_init[i] = 0ULL;

    uint32_t sec_code_pos = 0, sec_code_end = 0;
    uint32_t sec_data_pos = 0, sec_data_end = 0;

    uint32_t pos = 8U;
    while (pos < mod_len) {
        uint8_t sid = mod[pos++];
        uint32_t slen = read_uleb32(mod, mod_len, &pos);
        uint32_t send = pos + slen;
        if (send > mod_len) return -2;
        uint32_t p = pos;
        if (sid == 1U) {
            n_types = read_uleb32(mod, send, &p);
            for (uint32_t i = 0; i < n_types; ++i) {
                p++;
                uint32_t np = read_uleb32(mod, send, &p); p += np;
                uint32_t nr = read_uleb32(mod, send, &p); p += nr;
                type_np[i] = (uint8_t)np; type_nr[i] = (uint8_t)nr;
            }
        } else if (sid == 3U) {
            n_funcs = read_uleb32(mod, send, &p);
            for (uint32_t i = 0; i < n_funcs; ++i) func_tid[i] = (uint8_t)read_uleb32(mod, send, &p);
        } else if (sid == 5U) {
            uint32_t nm = read_uleb32(mod, send, &p);
            if (nm >= 1U && p < send) {
                uint8_t fl = mod[p++];
                mem_init_pages = read_uleb32(mod, send, &p);
                if (fl & 1U) {
                    uint32_t mp = read_uleb32(mod, send, &p);
                    if (mp < mem_max_pages) mem_max_pages = mp;
                }
            }
        } else if (sid == 6U) {
            uint32_t ng = read_uleb32(mod, send, &p);
            if (ng > 8U) ng = 8U;
            for (uint32_t i = 0; i < ng && p < send; ++i) {
                p += 2U;
                uint8_t iop = mod[p++];
                int64_t iv = (iop == 0x41U || iop == 0x42U) ? read_sleb64(mod, send, &p) : 0;
                while (p < send && mod[p++] != 0x0BU) {}
                g_mod_glob_init[i] = (uint64_t)iv;
            }
        } else if (sid == 7U) {
            uint32_t ne = read_uleb32(mod, send, &p);
            for (uint32_t i = 0; i < ne && p < send; ++i) {
                uint32_t nlen = read_uleb32(mod, send, &p);
                const uint8_t *nptr = mod + p; p += nlen;
                uint8_t kind = mod[p++];
                uint32_t idx = read_uleb32(mod, send, &p);
                if (kind == 0x00U && mem_eq_str(nptr, nlen, export_name)) entry_fidx = (int32_t)idx;
            }
        } else if (sid == 10U) { sec_code_pos = pos; sec_code_end = send; }
        else if (sid == 11U)   { sec_data_pos = pos; sec_data_end = send; }
        pos = send;
    }
    if (n_funcs == 0U || sec_code_pos == 0U) return -3;
    if (entry_fidx < 0) entry_fidx = 0;
    uint32_t init_lim = mem_init_pages << 16;
    if ((uint64_t)init_lim > arena_max_lim) return -4;

    uint32_t code_cur = 0;
    {
        uint32_t p = sec_code_pos;
        (void)read_uleb32(mod, sec_code_end, &p);
        for (uint32_t fi = 0; fi < n_funcs; ++fi) {
            uint32_t bsz = read_uleb32(mod, sec_code_end, &p);
            uint32_t bend = p + bsz;
            uint32_t nlg = read_uleb32(mod, bend, &p);
            uint32_t nloc = type_np[func_tid[fi]];
            for (uint32_t g = 0; g < nlg && p < bend; ++g) {
                nloc += read_uleb32(mod, bend, &p); p++;
            }
            uint32_t blen = bend - p;
            func_off[fi] = code_cur; func_len[fi] = blen; func_nloc[fi] = (uint8_t)nloc;
            memcpy((void *)(uintptr_t)(DDR_MOD_CODE_BASE + (uint64_t)code_cur), mod + p, blen);
            code_cur = (code_cur + blen + 3U) & ~3U;
            p = bend;
        }
    }

    volatile uint64_t *cf_tbl = (volatile uint64_t *)(uintptr_t)DDR_MOD_CF_BASE;
    volatile uint8_t  *cf_u8  = (volatile uint8_t  *)(uintptr_t)DDR_MOD_CF_BASE;
    uint32_t br_tail = code_cur * 8U;
    cf_node_t cf_stk[64];
    for (uint32_t fi = 0; fi < n_funcs; ++fi) {
        const uint8_t *cb = (const uint8_t *)(uintptr_t)(DDR_MOD_CODE_BASE + (uint64_t)func_off[fi]);
        uint32_t blen = func_len[fi], fbase = func_off[fi], sp = 0, q = 0;
        while (q < blen) {
            uint32_t goff = fbase + q;
            uint8_t op = cb[q++];
            if (op == 0x02U || op == 0x03U || op == 0x04U) {
                uint8_t bt = (q < blen) ? cb[q++] : 0x40U;
                if (sp < 64U) {
                    cf_stk[sp].kind = (op == 0x02U) ? 0U : (op == 0x03U) ? 1U : 2U;
                    cf_stk[sp].arity = (bt == 0x40U) ? 0U : 1U;
                    cf_stk[sp].op_off = goff; cf_stk[sp].else_off = 0U; sp++;
                }
            } else if (op == 0x05U) {
                if (sp > 0U) cf_stk[sp - 1U].else_off = goff + 1U;
            } else if (op == 0x0BU) {
                if (sp > 0U) {
                    sp--;
                    if (cf_stk[sp].kind != 1U) {
                        cf_tbl[cf_stk[sp].op_off] =
                            ((uint64_t)(goff + 1U) & 0xFFFFFFULL) |
                            ((uint64_t)cf_stk[sp].arity << 24) |
                            (((uint64_t)cf_stk[sp].else_off & 0xFFFFFFULL) << 32);
                    }
                }
            } else if (op == 0x0CU || op == 0x0DU || op == 0x10U || (op >= 0x20U && op <= 0x24U)) {
                (void)read_uleb32(cb, blen, &q);
            } else if (op == 0x0EU) {
                uint32_t ntgts = read_uleb32(cb, blen, &q), tbl_off = br_tail;
                for (uint32_t k = 0; k < ntgts; ++k) cf_u8[br_tail++] = (uint8_t)(read_uleb32(cb, blen, &q) & 0xFFU);
                uint32_t def_d = read_uleb32(cb, blen, &q);
                cf_tbl[goff] = ((uint64_t)tbl_off & 0xFFFFFFULL) |
                               (((uint64_t)ntgts & 0xFFFFULL) << 24) |
                               (((uint64_t)def_d & 0xFFULL) << 40);
            } else if (op == 0x11U || (op >= 0x28U && op <= 0x3EU)) {
                (void)read_uleb32(cb, blen, &q); (void)read_uleb32(cb, blen, &q);
            } else if (op == 0x3FU || op == 0x40U) { if (q < blen) q++; }
            else if (op == 0x41U || op == 0x42U)   { (void)read_sleb64(cb, blen, &q); }
            else if (op == 0x43U)                  { q += 4U; }
            else if (op == 0x44U)                  { q += 8U; }
        }
    }

    memset((void *)(uintptr_t)arena_base, 0, init_lim);
    if (sec_data_pos) {
        uint32_t p = sec_data_pos;
        uint32_t nd = read_uleb32(mod, sec_data_end, &p);
        for (uint32_t d = 0; d < nd && p < sec_data_end; ++d) {
            uint32_t dflag = read_uleb32(mod, sec_data_end, &p), doff = 0;
            if (dflag == 0U) {
                if (p < sec_data_end && mod[p] == 0x41U) { p++; doff = (uint32_t)read_sleb64(mod, sec_data_end, &p); }
                while (p < sec_data_end && mod[p++] != 0x0BU) {}
            }
            uint32_t dlen = read_uleb32(mod, sec_data_end, &p);
            if (dflag == 0U && (uint64_t)doff + (uint64_t)dlen <= (uint64_t)init_lim) {
                memcpy((void *)(uintptr_t)(arena_base + (uint64_t)doff), mod + p, dlen);
            }
            p += dlen;
        }
    }

    for (uint32_t fi = 0; fi < 128U; ++fi) {
        if (fi < n_funcs) {
            uint8_t tid = func_tid[fi];
            uint64_t desc = ((uint64_t)fi << 57) | (1ULL << 45) | ((uint64_t)tid << 37) |
                            ((uint64_t)(type_nr[tid] & 3U) << 35) |
                            ((uint64_t)(func_nloc[fi] & 0x3FU) << 29) |
                            ((uint64_t)(type_np[tid] & 0x1FU) << 24) |
                            ((uint64_t)func_off[fi] & 0xFFFFFFULL);
            csr_write(0x7DD, desc);
        } else {
            csr_write(0x7DD, ((uint64_t)fi << 57));
        }
    }
    for (uint32_t i = 0; i < 64U; ++i) csr_write(0x7DE, ((uint64_t)i << 16));
    csr_write(0x7DE, (1ULL << 63) | (((uint64_t)mem_max_pages << 16) << 16));

    g_mod_code_lim = code_cur;
    g_mod_cf_lim   = (br_tail + 7U) & ~7U;
    *entry_pc_out  = DDR_MOD_CODE_BASE + (uint64_t)func_off[entry_fidx];
    *init_lim_out  = init_lim;
    FENCE_RW();
    FENCE_I();
    return 0;
}

static int load_custom_pack_module(const uint8_t *mod, uint32_t mod_len,
                                   uint32_t expect_magic, const uint8_t *op_kind,
                                   uint64_t arena_base, uint64_t arena_max_lim,
                                   uint64_t *entry_pc_out, uint32_t *init_lim_out) {
    if (mod_len < 16U) return -1;
    if (rd_u32le(mod) != expect_magic) return -2;
    uint32_t n_funcs    = rd_u16le(mod + 4);
    uint32_t entry_fidx = rd_u16le(mod + 6);
    uint32_t mem_pages  = rd_u16le(mod + 8);
    uint32_t n_data     = rd_u16le(mod + 10);
    if (n_funcs == 0U || n_funcs > 128U || entry_fidx >= n_funcs) return -3;
    uint32_t init_lim = mem_pages << 16;
    if ((uint64_t)init_lim > arena_max_lim) return -4;

    for (uint32_t i = 0; i < 8U; ++i) g_mod_glob_init[i] = 0ULL;

    uint8_t  f_tid[128], f_np[128], f_nr[128], f_nloc[128];
    uint32_t f_off[128], f_len[128];
    uint32_t pos = 16U;
    for (uint32_t fi = 0; fi < n_funcs; ++fi) {
        if (pos + 8U > mod_len) return -5;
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
        if (pos + blen > mod_len) return -6;
        f_off[fi] = code_cur;
        memcpy((void *)(uintptr_t)(DDR_MOD_CODE_BASE + (uint64_t)code_cur), mod + pos, blen);
        code_cur = (code_cur + blen + 3U) & ~3U;
        pos += blen;
    }

    // Build structured CF side table in DDR_MOD_CF_BASE using pack's op_kind[256]!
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
            if (k == OPK_BLOCK || k == OPK_LOOP || k == OPK_IF) {
                uint8_t bt = (q < blen) ? cb[q++] : 0x40U;
                if (sp < 64U) {
                    cf_stk[sp].kind = (k == OPK_BLOCK) ? 0U : (k == OPK_LOOP) ? 1U : 2U;
                    cf_stk[sp].arity = (bt == 0x40U) ? 0U : 1U;
                    cf_stk[sp].op_off = goff; cf_stk[sp].else_off = 0U; sp++;
                }
            } else if (k == OPK_ELSE) {
                if (sp > 0U) cf_stk[sp - 1U].else_off = goff + 1U;
            } else if (k == OPK_END) {
                if (sp > 0U) {
                    sp--;
                    if (cf_stk[sp].kind != 1U) {
                        cf_tbl[cf_stk[sp].op_off] =
                            ((uint64_t)(goff + 1U) & 0xFFFFFFULL) |
                            ((uint64_t)cf_stk[sp].arity << 24) |
                            (((uint64_t)cf_stk[sp].else_off & 0xFFFFFFULL) << 32);
                    }
                }
            } else if (k == OPK_U8) {
                if (q < blen) q++;
            } else if (k == OPK_ULEB) {
                (void)read_uleb32(cb, blen, &q);
            } else if (k == OPK_SLEB) {
                (void)read_sleb64(cb, blen, &q);
            } else if (k == OPK_MEM) {
                if (q < blen) q++;
                (void)read_uleb32(cb, blen, &q);
            }
        }
    }

    memset((void *)(uintptr_t)arena_base, 0, init_lim);
    for (uint32_t d = 0; d < n_data; ++d) {
        if (pos + 8U > mod_len) return -7;
        uint32_t addr = rd_u32le(mod + pos);
        uint32_t dlen = rd_u32le(mod + pos + 4);
        pos += 8U;
        if (pos + dlen > mod_len) return -8;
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

// ============================================================================
// 7. Telemetry Emitters & Benchmark Execution Helpers
// ============================================================================
static int g_pass = 0, g_fail = 0;

static uint64_t calc_cm_mhz_x1000(uint64_t cyc) {
    return cyc ? (1000000000ULL / cyc) : 0ULL;
}
static uint64_t calc_dmips_mhz_x1000(uint64_t cyc) {
    return cyc ? ((200ULL * 1000000000ULL) / (1757ULL * cyc)) : 0ULL;
}

static void emit_sec(const char *test, uint64_t val0, uint64_t val1, uint64_t val2, int ok) {
    if (ok) g_pass++; else g_fail++;
    u_puts("[V55_JSPY_SEC] test="); u_puts(test);
    u_puts(" v0=0x"); u_put_hex(val0, 16);
    u_puts(" v1="); u_put_u64(val1);
    u_puts(" v2="); u_put_u64(val2);
    u_puts(ok ? " status=PASS\n" : " status=FAIL\n");
}

static void emit_row(const char *mode, const char *bench, const char *engine,
                     const char *pack, uint32_t mode_key,
                     uint64_t sig, uint64_t exp, uint64_t score_x1000,
                     const bench_pmu_t *dm, int ok) {
    if (ok) g_pass++; else g_fail++;
    uint64_t ipc_x1000 = dm->cyc ? ((dm->instret * 1000ULL) / dm->cyc) : 0ULL;
    u_puts("[V55_JSPY_ROW] mode="); u_puts(mode);
    u_puts(" bench="); u_puts(bench);
    u_puts(" engine="); u_puts(engine);
    u_puts(" pack="); u_puts(pack);
    u_puts(" mode_key=0x"); u_put_hex((uint64_t)mode_key, 2);
    u_puts(" sig=0x"); u_put_hex(sig, 16);
    u_puts(" exp=0x"); u_put_hex(exp, 16);
    u_puts(" cyc="); u_put_u64(dm->cyc);
    u_puts(" instret="); u_put_u64(dm->instret);
    u_puts(" ipc_x1000="); u_put_u64(ipc_x1000);
    u_puts(" score_x1000="); u_put_u64(score_x1000);
    u_puts(" l0_h="); u_put_u64(dm->l0_h);   u_puts(" l0_m="); u_put_u64(dm->l0_m);
    u_puts(" l1d_h="); u_put_u64(dm->l1d_h); u_puts(" l1d_m="); u_put_u64(dm->l1d_m);
    u_puts(" l1i_h="); u_put_u64(dm->l1i_h); u_puts(" l1i_m="); u_put_u64(dm->l1i_m);
    u_puts(" l2_h="); u_put_u64(dm->l2_h);   u_puts(" l2_m="); u_put_u64(dm->l2_m);
    u_puts(" xip_h="); u_put_u64(dm->xip_h); u_puts(" xip_m="); u_put_u64(dm->xip_m);
    u_puts(" uoc_h="); u_put_u64(dm->uoc_h); u_puts(" uoc_m="); u_put_u64(dm->uoc_m);
    u_puts(" tlb_h="); u_put_u64(dm->tlb_h); u_puts(" tlb_m="); u_put_u64(dm->tlb_m);
    u_puts(" tlb_w="); u_put_u64(dm->tlb_w);
    u_puts(ok ? " status=PASS\n" : " status=FAIL\n");
}

static uint64_t run_loaded_stack_guest(uint64_t entry_pc, uint32_t init_lim,
                                       uint32_t mode_key, uint32_t cond_pop_op,
                                       int sv39_mode, uint16_t asid, uint64_t root_pa,
                                       uint64_t *sig_out, bench_pmu_t *dm_out) {
    uint64_t guest_mstatus = (sv39_mode ? MSTATUS_MPP_S : MSTATUS_MPP_M) | MSTATUS_FS_VS;
    reset_caches_l2_lat5();

    csr_write(0x7C4, DDR_WASM_ARENA);
    csr_write(0x7C5, (uint64_t)init_lim);
    csr_write(0x7DB, DDR_MOD_CODE_BASE);
    csr_write(0x7E2, (uint64_t)g_mod_code_lim);
    csr_write(0x7DC, DDR_MOD_CF_BASE);
    csr_write(0x7E3, (uint64_t)g_mod_cf_lim);
    csr_write(0x7D2, 0ULL);
    for (uint64_t i = 0; i < 32ULL; ++i) { csr_write(0x7C8, i); csr_write(0x7C9, 0ULL); }
    for (uint32_t g = 0; g < 8U; ++g) { csr_write(0x7C8, 0x40ULL | (uint64_t)g); csr_write(0x7C9, g_mod_glob_init[g]); }

    uint64_t mode_val = ((uint64_t)mode_key << 8) | ((uint64_t)cond_pop_op << 16) | (1ULL << 24) | (1ULL << 25);
    if (sv39_mode) { csr_write(satp, make_satp(asid, root_pa)); SFENCE_VMA(); }
    else           { csr_write(satp, 0ULL); SFENCE_VMA(); }

    bench_pmu_t p0, p1;
    snap_pmu(&p0);
    uint64_t sig = 0;
    uint64_t cause = bench_launch_chimera_asm(entry_pc, mode_val, 100000000ULL, guest_mstatus, &sig);
    snap_pmu(&p1);
    csr_write(satp, 0ULL); SFENCE_VMA();

    diff_pmu(&p0, &p1, dm_out);
    *sig_out = sig;
    return cause;
}

// ============================================================================
// 8. Part A: Live Security, Disjointness & 4-ISA Runtime Hot-Swap Gate
// ============================================================================
static void run_security_and_hotswap_gate(void) {
    uint32_t flt = 0, st = 0, cl = 0;
    uint64_t entry_pc = 0, sig = 0;
    uint32_t init_lim = 0;
    bench_pmu_t dm;

    // 1. qjs_nano_v1 R16 CRC-32C Tamper Injection Reject
    int rc = load_qjs_pack(1, &flt, &st, &cl);
    emit_sec("qjs_r16_tamper_reject", (uint64_t)cl, (uint64_t)flt, (uint64_t)st, (rc == -1 && st != 2U && flt != 0U));

    // 2. qjs_nano_v1 Clean R16 Activation
    rc = load_qjs_pack(0, &flt, &st, &cl);
    emit_sec("qjs_r16_clean_load", (uint64_t)cl, (uint64_t)st, (uint64_t)flt, (rc == 0 && st == 3U && cl == QJS_PACK_CRC32C));

    // 3. qjs_nano_v1 66-bit I08 OOB Store Containment + Canary Guard
    init_canaries();
    rc = load_custom_pack_module(g_qjs_oob_mod, QJS_OOB_MOD_LEN, 0x4E534A51U, g_qjs_op_kind,
                                 DDR_WASM_ARENA, DDR_WASM_LIMIT, &entry_pc, &init_lim);
    uint64_t cause = (rc == 0) ? run_loaded_stack_guest(entry_pc, init_lim, QJS_MODE_KEY, QJS_COND_POP_OP, 0, 0, 0, &sig, &dm) : 0xFFULL;
    uint32_t bad_can = verify_canaries();
    emit_sec("qjs_i08_oob_trap", sig, cause, (uint64_t)bad_can, (rc == 0 && cause == EXC_CHIM_OOB && bad_can == 0U));

    // 4. mpy_nano_v1 R16 CRC-32C Tamper Injection Reject
    rc = load_mpy_pack(1, &flt, &st, &cl);
    emit_sec("mpy_r16_tamper_reject", (uint64_t)cl, (uint64_t)flt, (uint64_t)st, (rc == -1 && st != 2U && flt != 0U));

    // 5. mpy_nano_v1 Clean R16 Activation (Hot-Swap qjs_nano_v1 -> mpy_nano_v1!)
    rc = load_mpy_pack(0, &flt, &st, &cl);
    emit_sec("mpy_r16_clean_load", (uint64_t)cl, (uint64_t)st, (uint64_t)flt, (rc == 0 && st == 3U && cl == MPY_PACK_CRC32C));

    // 6. mpy_nano_v1 66-bit I08 OOB Store Containment + Canary Guard
    init_canaries();
    rc = load_custom_pack_module(g_mpy_oob_mod, MPY_OOB_MOD_LEN, 0x4E59504DU, g_mpy_op_kind,
                                 DDR_WASM_ARENA, DDR_WASM_LIMIT, &entry_pc, &init_lim);
    cause = (rc == 0) ? run_loaded_stack_guest(entry_pc, init_lim, MPY_MODE_KEY, MPY_COND_POP_OP, 0, 0, 0, &sig, &dm) : 0xFFULL;
    bad_can = verify_canaries();
    emit_sec("mpy_i08_oob_trap", sig, cause, (uint64_t)bad_can, (rc == 0 && cause == EXC_CHIM_OOB && bad_can == 0U));

    // 7. Cross-ISA Hardware Proof: Running QJS-Nano bytecode under wasm_core_v1 MUST trap FAULT_UNKNOWN_OP (21)!
    rc = load_wasm_pack();
    int rc2 = load_custom_pack_module(g_qjs_coremark_mod, QJS_CM_MOD_LEN, 0x4E534A51U, g_qjs_op_kind,
                                      DDR_WASM_ARENA, DDR_WASM_LIMIT, &entry_pc, &init_lim);
    cause = (rc == 0 && rc2 == 0) ? run_loaded_stack_guest(entry_pc, init_lim, 0x03U, CHIMERA_COND_POP_OP, 0, 0, 0, &sig, &dm) : 0xFFULL;
    emit_sec("cross_isa_qjs_on_wasm_trap", sig, cause, (uint64_t)EXC_CHIM_UNKNOWN_OP, (cause == EXC_CHIM_UNKNOWN_OP));

    // 8. Cross-ISA Hardware Proof: Running MPy-Nano bytecode under wasm_core_v1 MUST trap FAULT_UNKNOWN_OP (21)!
    rc2 = load_custom_pack_module(g_mpy_coremark_mod, MPY_CM_MOD_LEN, 0x4E59504DU, g_mpy_op_kind,
                                  DDR_WASM_ARENA, DDR_WASM_LIMIT, &entry_pc, &init_lim);
    cause = (rc == 0 && rc2 == 0) ? run_loaded_stack_guest(entry_pc, init_lim, 0x03U, CHIMERA_COND_POP_OP, 0, 0, 0, &sig, &dm) : 0xFFULL;
    emit_sec("cross_isa_mpy_on_wasm_trap", sig, cause, (uint64_t)EXC_CHIM_UNKNOWN_OP, (cause == EXC_CHIM_UNKNOWN_OP));

    // 9. Live 4-ISA Runtime Hot-Swap Proof: Activate Thumb-2 (mode_key=0x12) & verify bit-exact Dhrystone 2.2!
    rc = load_thumb2_pack();
    memset((void *)(uintptr_t)DDR_WASM_ARENA, 0, DDR_WASM_LIMIT);
    memcpy((void *)(uintptr_t)(DDR_WASM_ARENA + DDR_THUMB2_CODE_OFF), g_t2_dhrystone_bin, T2_DHRYSTONE_LEN);
    FENCE_RW();
    reset_caches_l2_lat5();
    csr_write(0x7C4, DDR_WASM_ARENA);
    csr_write(0x7C5, DDR_WASM_LIMIT);
    csr_write(0x7DB, DDR_WASM_ARENA);
    csr_write(0x7E2, DDR_WASM_LIMIT);
    csr_write(0x7DC, 0ULL);
    csr_write(0x7E3, 0ULL);
    csr_write(0x7D3, 0xFFFFFFFEULL);
    for (uint64_t i = 0; i < 16ULL; ++i) { csr_write(0x7C8, i); csr_write(0x7C9, 0ULL); }
    csr_write(0x7C8, 0ULL);  csr_write(0x7C9, 0x0800ULL);
    csr_write(0x7C8, 13ULL); csr_write(0x7C9, 0xF800ULL);
    csr_write(0x7C8, 14ULL); csr_write(0x7C9, 0xFFFFFFFFULL);
    uint64_t t2_mode = (0x12ULL << 8) | (0xFFULL << 16) | (1ULL << 24) | (1ULL << 25) | (1ULL << 28);
    uint64_t tv = 0;
    cause = (rc == 0) ? bench_launch_chimera_asm(DDR_THUMB2_CODE_ADR, t2_mode, 100000000ULL, MSTATUS_MPP_M | MSTATUS_FS_VS, &tv) : 0xFFULL;
    uint64_t t2_sig = *(volatile uint64_t *)(uintptr_t)(DDR_WASM_ARENA + 0x0800ULL);
    emit_sec("hotswap_4isa_thumb2_dhry", t2_sig, cause, 0x12ULL, (rc == 0 && cause == EXC_CHIM_GUEST_RET && t2_sig == T2_GOLDEN_DHRYSTONE));
}

// ============================================================================
// 9. Part B: Full 4-Engine x 2-Benchmark Suite (Bare + Sv39)
// ============================================================================
static void run_4engine_pass(int sv39_mode, uint64_t root_pa) {
    const char *mname = sv39_mode ? "sv39" : "bare";
    uint16_t asid_base = sv39_mode ? 10U : 0U;
    uint64_t entry_pc = 0, sig = 0, cause = 0;
    uint32_t init_lim = 0, flt = 0, st = 0, cl = 0;
    bench_pmu_t dm;
    int rc;

    // ---- Engine 1: js_ts_assemblyscript_chimera_hw (wasm_core_v1, mode_key=0x03) ----
    load_wasm_pack();

    rc = load_wasm_module(g_as_coremark_wasm, AS_CM_WASM_LEN, DDR_WASM_ARENA, DDR_WASM_LIMIT,
                          "run_coremark", &entry_pc, &init_lim);
    cause = (rc == 0) ? run_loaded_stack_guest(entry_pc, init_lim, 0x03U, CHIMERA_COND_POP_OP,
                                               sv39_mode, asid_base + 1U, root_pa, &sig, &dm) : 0xFFULL;
    emit_row(mname, "coremark", "js_ts_assemblyscript_chimera_hw", "wasm_core_v1", 0x03U,
             sig, JSPY_COREMARK_GOLDEN, calc_cm_mhz_x1000(dm.cyc), &dm,
             (rc == 0 && cause == EXC_CHIM_GUEST_RET && sig == JSPY_COREMARK_GOLDEN));

    rc = load_wasm_module(g_as_dhrystone_wasm, AS_DH_WASM_LEN, DDR_WASM_ARENA, DDR_WASM_LIMIT,
                          "run_dhrystone", &entry_pc, &init_lim);
    cause = (rc == 0) ? run_loaded_stack_guest(entry_pc, init_lim, 0x03U, CHIMERA_COND_POP_OP,
                                               sv39_mode, asid_base + 2U, root_pa, &sig, &dm) : 0xFFULL;
    emit_row(mname, "dhrystone", "js_ts_assemblyscript_chimera_hw", "wasm_core_v1", 0x03U,
             sig, JSPY_DHRYSTONE_GOLDEN, calc_dmips_mhz_x1000(dm.cyc), &dm,
             (rc == 0 && cause == EXC_CHIM_GUEST_RET && sig == JSPY_DHRYSTONE_GOLDEN));

    // ---- Engine 2: js_qjs_pack_chimera_hw (qjs_nano_v1, mode_key=0x21) ----
    load_qjs_pack(0, &flt, &st, &cl);

    rc = load_custom_pack_module(g_qjs_coremark_mod, QJS_CM_MOD_LEN, 0x4E534A51U, g_qjs_op_kind,
                                 DDR_WASM_ARENA, DDR_WASM_LIMIT, &entry_pc, &init_lim);
    cause = (rc == 0) ? run_loaded_stack_guest(entry_pc, init_lim, QJS_MODE_KEY, QJS_COND_POP_OP,
                                               sv39_mode, asid_base + 3U, root_pa, &sig, &dm) : 0xFFULL;
    emit_row(mname, "coremark", "js_qjs_pack_chimera_hw", "qjs_nano_v1", QJS_MODE_KEY,
             sig, JSPY_COREMARK_GOLDEN, calc_cm_mhz_x1000(dm.cyc), &dm,
             (rc == 0 && cause == EXC_CHIM_GUEST_RET && sig == JSPY_COREMARK_GOLDEN));

    rc = load_custom_pack_module(g_qjs_dhrystone_mod, QJS_DH_MOD_LEN, 0x4E534A51U, g_qjs_op_kind,
                                 DDR_WASM_ARENA, DDR_WASM_LIMIT, &entry_pc, &init_lim);
    cause = (rc == 0) ? run_loaded_stack_guest(entry_pc, init_lim, QJS_MODE_KEY, QJS_COND_POP_OP,
                                               sv39_mode, asid_base + 4U, root_pa, &sig, &dm) : 0xFFULL;
    emit_row(mname, "dhrystone", "js_qjs_pack_chimera_hw", "qjs_nano_v1", QJS_MODE_KEY,
             sig, JSPY_DHRYSTONE_GOLDEN, calc_dmips_mhz_x1000(dm.cyc), &dm,
             (rc == 0 && cause == EXC_CHIM_GUEST_RET && sig == JSPY_DHRYSTONE_GOLDEN));

    // ---- Engine 3: python_ast_to_wasm_chimera_hw (wasm_core_v1, mode_key=0x03) ----
    load_wasm_pack();

    rc = load_wasm_module(g_py_coremark_wasm, PY_CM_WASM_LEN, DDR_WASM_ARENA, DDR_WASM_LIMIT,
                          "run_coremark", &entry_pc, &init_lim);
    cause = (rc == 0) ? run_loaded_stack_guest(entry_pc, init_lim, 0x03U, CHIMERA_COND_POP_OP,
                                               sv39_mode, asid_base + 5U, root_pa, &sig, &dm) : 0xFFULL;
    emit_row(mname, "coremark", "python_ast_to_wasm_chimera_hw", "wasm_core_v1", 0x03U,
             sig, JSPY_COREMARK_GOLDEN, calc_cm_mhz_x1000(dm.cyc), &dm,
             (rc == 0 && cause == EXC_CHIM_GUEST_RET && sig == JSPY_COREMARK_GOLDEN));

    rc = load_wasm_module(g_py_dhrystone_wasm, PY_DH_WASM_LEN, DDR_WASM_ARENA, DDR_WASM_LIMIT,
                          "run_dhrystone", &entry_pc, &init_lim);
    cause = (rc == 0) ? run_loaded_stack_guest(entry_pc, init_lim, 0x03U, CHIMERA_COND_POP_OP,
                                               sv39_mode, asid_base + 6U, root_pa, &sig, &dm) : 0xFFULL;
    emit_row(mname, "dhrystone", "python_ast_to_wasm_chimera_hw", "wasm_core_v1", 0x03U,
             sig, JSPY_DHRYSTONE_GOLDEN, calc_dmips_mhz_x1000(dm.cyc), &dm,
             (rc == 0 && cause == EXC_CHIM_GUEST_RET && sig == JSPY_DHRYSTONE_GOLDEN));

    // ---- Engine 4: python_mpy_pack_chimera_hw (mpy_nano_v1, mode_key=0x22) ----
    load_mpy_pack(0, &flt, &st, &cl);

    rc = load_custom_pack_module(g_mpy_coremark_mod, MPY_CM_MOD_LEN, 0x4E59504DU, g_mpy_op_kind,
                                 DDR_WASM_ARENA, DDR_WASM_LIMIT, &entry_pc, &init_lim);
    cause = (rc == 0) ? run_loaded_stack_guest(entry_pc, init_lim, MPY_MODE_KEY, MPY_COND_POP_OP,
                                               sv39_mode, asid_base + 7U, root_pa, &sig, &dm) : 0xFFULL;
    emit_row(mname, "coremark", "python_mpy_pack_chimera_hw", "mpy_nano_v1", MPY_MODE_KEY,
             sig, JSPY_COREMARK_GOLDEN, calc_cm_mhz_x1000(dm.cyc), &dm,
             (rc == 0 && cause == EXC_CHIM_GUEST_RET && sig == JSPY_COREMARK_GOLDEN));

    rc = load_custom_pack_module(g_mpy_dhrystone_mod, MPY_DH_MOD_LEN, 0x4E59504DU, g_mpy_op_kind,
                                 DDR_WASM_ARENA, DDR_WASM_LIMIT, &entry_pc, &init_lim);
    cause = (rc == 0) ? run_loaded_stack_guest(entry_pc, init_lim, MPY_MODE_KEY, MPY_COND_POP_OP,
                                               sv39_mode, asid_base + 8U, root_pa, &sig, &dm) : 0xFFULL;
    emit_row(mname, "dhrystone", "python_mpy_pack_chimera_hw", "mpy_nano_v1", MPY_MODE_KEY,
             sig, JSPY_DHRYSTONE_GOLDEN, calc_dmips_mhz_x1000(dm.cyc), &dm,
             (rc == 0 && cause == EXC_CHIM_GUEST_RET && sig == JSPY_DHRYSTONE_GOLDEN));
}

void main_v55_chimera_jspy(void) {
    uint64_t cfg = SOC_MEM_CFG;
    u_puts("\n=== W1.5 v5.5 CHIMERA-NANO HW JS/TS & PYTHON 4-ENGINE BENCHMARK (1024-UOC, BARE + SV39) ===\n");
    u_puts("[BENCH_CFG] mmu="); u_put_u64(cfg & 1ULL);
    u_puts(" pmp="); u_put_u64((cfg >> 1) & 1ULL);
    u_puts(" l1d="); u_put_u64((cfg >> 2) & 1ULL);
    u_puts(" l2_lat=5 uoc_entries=1024 opt1_5=1 rtl_edits=0 r01=0\n");

    set_pmp_allow_all();
    csr_write(0x30A, 1ULL << 62); // menvcfg.PBMTE = 1
    uint64_t root_pa = build_sv39_bench_tables();

    run_security_and_hotswap_gate();
    run_4engine_pass(0, root_pa);
    run_4engine_pass(1, root_pa);

    u_puts("[V55_JSPY_DONE] pass="); u_put_u64((uint64_t)g_pass);
    u_puts(" fail="); u_put_u64((uint64_t)g_fail);
    u_puts("\n");
}
