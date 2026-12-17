// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/wcet_gc_bench/fw_v55_wcet_chimera.c
// Live 200-Tick Cycle-Accurate WCET / BCET / Jitter Benchmark & I16 Watchdog
// Hard-Deadline Proof on Frozen 3c8a630a W1.5 v5.5 RTL (1024-UOC, Bare + Sv39).
//
// Group 1 (Zero-GC Hardware & Native Engines, Bare + Sv39, N_TICKS = 200):
//   1. native_rv64_o3
//   2. chimera_wasm_c_hw          (wasm_core_v1, ctrl_tick_c.wasm)
//   3. chimera_js_assemblyscript_hw (wasm_core_v1, ctrl_tick_as.wasm)
//   4. chimera_js_qjs_pack_hw     (qjs_nano_v1,  ctrl_tick_qjs.qjsn)
//   5. chimera_py_ast_wasm_hw     (wasm_core_v1, ctrl_tick_py.wasm)
//   6. chimera_py_mpy_pack_hw     (mpy_nano_v1,  ctrl_tick_mpy.mpyn)
//
// Group 3 (I16 Hardware Hard-Deadline Watchdog Proof, WDT_QUOTA = 4096 cycles):
//   - qjs_nano_v1 runaway infinite loop
//   - mpy_nano_v1 runaway infinite loop
//   - wasm_core_v1 runaway infinite loop
// ============================================================================

#include <stdint.h>
#include <stddef.h>
#include "soc_regs.h"
#include "bare_include/string.h"
#include "wasm_payloads.h"

#define WCET_INCLUDE_CHIMERA_PACKS
#include "wcet_chimera_payloads.h"
#include "ctrl_tick_kernel.h"

extern uint64_t bench_run_smode_fn_asm(uint64_t fn_va, uint64_t arg,
                                       uint64_t *ret_out, uint64_t *tval_out);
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
static inline void wait4(void) {
    __asm__ volatile("nop; nop; nop; nop;");
}

// ============================================================================
// 1. UART Helpers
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
    for (int i = digits - 1; i >= 0; --i) u_putc(hx[(v >> (i * 4)) & 0xFULL]);
}
static void u_put_u64(uint64_t v) {
    char buf[24];
    int n = 0;
    if (v == 0ULL) { u_putc('0'); return; }
    while (v > 0ULL && n < 23) { buf[n++] = (char)('0' + (v % 10ULL)); v /= 10ULL; }
    while (n > 0) u_putc(buf[--n]);
}

// ============================================================================
// 2. Sv39 Page Tables, PMP, Cache Reset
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

static uint64_t build_sv39_tables(void) {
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
// 3. R16 Castagnoli CRC-32C Pack Loaders (flush UOC cleanly on every load)
// ============================================================================
static int load_pack_raw(const chimera_pack_entry_t *entries, uint32_t n_entries,
                         uint32_t magic, uint32_t req_caps, uint32_t exp_crc) {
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
    if (((st >> 5) & 1ULL) || ((st & 7ULL) != 2ULL)) return -1;
    csr_write(0x7C1, XCMD_ACTIVATE); wait4();
    st = csr_read(0x7C1);
    return ((st & 7ULL) == 3ULL) ? 0 : -2;
}

static int load_wasm_pack(void) {
    int rc = load_pack_raw(g_chimera_wasm_pack, CHIMERA_PACK_ENTRIES,
                           CHIMERA_PACK_MAGIC, CHIMERA_PACK_REQ_CAPS,
                           CHIMERA_PACK_CRC32C);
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

static int load_qjs_pack(void) {
    int rc = load_pack_raw(g_wcet_qjs_pack, WCET_QJS_PACK_ENTRIES,
                           WCET_QJS_PACK_MAGIC, WCET_QJS_PACK_REQ_CAPS,
                           WCET_QJS_PACK_CRC32C);
    if (rc == 0) csr_write(0x7D2, 0ULL);
    return rc;
}

static int load_mpy_pack(void) {
    int rc = load_pack_raw(g_wcet_mpy_pack, WCET_MPY_PACK_ENTRIES,
                           WCET_MPY_PACK_MAGIC, WCET_MPY_PACK_REQ_CAPS,
                           WCET_MPY_PACK_CRC32C);
    if (rc == 0) csr_write(0x7D2, 0ULL);
    return rc;
}

// ============================================================================
// 4. Module Loaders (W3C `.wasm` and Custom Non-Wasm `QJSN`/`MPYN`)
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
static uint32_t g_mod_entry_nloc = 32U;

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

    g_mod_code_lim   = code_cur;
    g_mod_cf_lim     = (br_tail + 7U) & ~7U;
    g_mod_entry_nloc = func_nloc[entry_fidx];
    *entry_pc_out    = DDR_MOD_CODE_BASE + (uint64_t)func_off[entry_fidx];
    *init_lim_out    = init_lim;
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

    g_mod_code_lim   = code_cur;
    g_mod_cf_lim     = (cf_end_bytes + 7U) & ~7U;
    g_mod_entry_nloc = f_nloc[entry_fidx];
    *entry_pc_out    = DDR_MOD_CODE_BASE + (uint64_t)f_off[entry_fidx];
    *init_lim_out    = init_lim;
    FENCE_RW();
    FENCE_I();
    return 0;
}

// ============================================================================
// 5. Telemetry Output & Runners
// ============================================================================
static int g_pass = 0, g_fail = 0;
static uint64_t g_tick_cyc[WCET_N_TICKS];
static ctrl_state_t g_native_st;

static void emit_wcet_run(const char *engine, const char *mode, const char *regime,
                          const char *pack, uint64_t sig, uint64_t uoc_h_all, uint64_t uoc_m_all,
                          uint64_t uoc_h_warm, uint64_t uoc_m_warm, int ok) {
    if (ok) g_pass++; else g_fail++;
    uint64_t tot = 0ULL;
    for (uint32_t t = 0; t < WCET_N_TICKS; ++t) tot += g_tick_cyc[t];

    u_puts("[WCET_RUN] engine="); u_puts(engine);
    u_puts(" mode="); u_puts(mode);
    u_puts(" regime="); u_puts(regime);
    u_puts(" pack="); u_puts(pack);
    u_puts(" heap_cfg=0 gc_thresh=0 sig=0x"); u_put_hex(sig, 16);
    u_puts(" exp=0x"); u_put_hex(WCET_GOLDEN_DIGEST, 16);
    u_puts(" tick0_cyc="); u_put_u64(g_tick_cyc[0]);
    u_puts(" tot_cyc="); u_put_u64(tot);
    u_puts(" uoc_h="); u_put_u64(uoc_h_all);
    u_puts(" uoc_m="); u_put_u64(uoc_m_all);
    u_puts(" uoc_warm_h="); u_put_u64(uoc_h_warm);
    u_puts(" uoc_warm_m="); u_put_u64(uoc_m_warm);
    u_puts(" gc_count=0 gc_tot_cyc=0 heap_peak=0 heap_end=0");
    u_puts(ok ? " status=PASS\n" : " status=FAIL\n");

    for (uint32_t base = 0; base < WCET_N_TICKS; base += 20U) {
        u_puts("[WCET_TICKS] engine="); u_puts(engine);
        u_puts(" mode="); u_puts(mode);
        u_puts(" regime="); u_puts(regime);
        u_puts(" off="); u_put_u64(base);
        u_puts(" vals=");
        for (uint32_t k = 0; k < 20U && (base + k) < WCET_N_TICKS; ++k) {
            if (k) u_putc(',');
            u_put_u64(g_tick_cyc[base + k]);
        }
        u_putc('\n');
    }
}

static uint64_t native_200_ticks_fn(uint64_t arg) {
    (void)arg;
    uint64_t sig = 0ULL;
    for (int32_t t = 0; t < (int32_t)WCET_N_TICKS; ++t) {
        uint64_t c0 = rd_cycle();
        sig = ctrl_tick_exec(&g_native_st, t);
        uint64_t c1 = rd_cycle();
        g_tick_cyc[t] = c1 - c0;
    }
    return sig;
}

static void run_native_pass(int sv39_mode, uint64_t root_pa) {
    ctrl_state_init(&g_native_st);
    reset_caches_l2_lat5();
    uint64_t sig = 0ULL;
    int ok = 0;
    if (!sv39_mode) {
        csr_write(satp, 0ULL); SFENCE_VMA();
        sig = native_200_ticks_fn(0ULL);
        ok = (sig == WCET_GOLDEN_DIGEST);
    } else {
        csr_write(satp, make_satp(1U, root_pa)); SFENCE_VMA();
        uint64_t tval = 0ULL;
        uint64_t cause = bench_run_smode_fn_asm((uint64_t)(uintptr_t)native_200_ticks_fn, 0ULL, &sig, &tval);
        csr_write(satp, 0ULL); SFENCE_VMA();
        ok = (cause == 9ULL && sig == WCET_GOLDEN_DIGEST);
    }
    emit_wcet_run("native_rv64_o3", sv39_mode ? "sv39" : "bare", "zero_gc_native",
                  "rv64imac_b_zicond", sig, 0ULL, 0ULL, 0ULL, 0ULL, ok);
}

static void run_chimera_200_ticks(const char *engine, const char *pack_name,
                                  uint32_t mode_key, uint32_t cond_pop_op,
                                  uint64_t entry_pc, uint32_t init_lim,
                                  int sv39_mode, uint16_t asid, uint64_t root_pa) {
    uint64_t guest_mstatus = (sv39_mode ? MSTATUS_MPP_S : MSTATUS_MPP_M) | MSTATUS_FS_VS;
    reset_caches_l2_lat5();

    csr_write(0x7C4, DDR_WASM_ARENA);
    csr_write(0x7C5, (uint64_t)init_lim);
    csr_write(0x7DB, DDR_MOD_CODE_BASE);
    csr_write(0x7E2, (uint64_t)g_mod_code_lim);
    csr_write(0x7DC, DDR_MOD_CF_BASE);
    csr_write(0x7E3, (uint64_t)g_mod_cf_lim);
    for (uint32_t g = 0; g < 8U; ++g) {
        csr_write(0x7C8, 0x40ULL | (uint64_t)g);
        csr_write(0x7C9, g_mod_glob_init[g]);
    }
    uint32_t nloc_clr = (g_mod_entry_nloc > 32U) ? 32U : g_mod_entry_nloc;

    uint64_t mode_val = ((uint64_t)mode_key << 8) | ((uint64_t)cond_pop_op << 16) | (1ULL << 24) | (1ULL << 25);
    if (sv39_mode) { csr_write(satp, make_satp(asid, root_pa)); SFENCE_VMA(); }
    else           { csr_write(satp, 0ULL); SFENCE_VMA(); }

    uint64_t uoc_h0 = csr_read(0x7D5), uoc_m0 = csr_read(0x7D6);
    uint64_t uoc_h1 = uoc_h0, uoc_m1 = uoc_m0;
    uint64_t sig = 0ULL;
    int all_ok = 1;

    for (uint32_t t = 0; t < WCET_N_TICKS; ++t) {
        csr_write(0x7D2, 0ULL);
        csr_write(0x7C8, 0ULL);
        csr_write(0x7C9, (uint64_t)t);
        for (uint32_t l = 1U; l < nloc_clr; ++l) {
            csr_write(0x7C8, (uint64_t)l);
            csr_write(0x7C9, 0ULL);
        }

        uint64_t c0 = rd_cycle();
        uint64_t cause = bench_launch_chimera_asm(entry_pc, mode_val, 10000000ULL, guest_mstatus, &sig);
        uint64_t c1 = rd_cycle();
        g_tick_cyc[t] = c1 - c0;

        if (cause != EXC_CHIM_GUEST_RET) {
            all_ok = 0;
            u_puts("[CHIM_ERR] engine="); u_puts(engine);
            u_puts(" t="); u_put_u64(t);
            u_puts(" cause="); u_put_u64(cause);
            u_puts(" sig=0x"); u_put_hex(sig, 16); u_putc('\n');
            break;
        }
        if (t == 0U) {
            uoc_h1 = csr_read(0x7D5);
            uoc_m1 = csr_read(0x7D6);
        }
    }

    uint64_t uoc_h2 = csr_read(0x7D5), uoc_m2 = csr_read(0x7D6);
    csr_write(satp, 0ULL); SFENCE_VMA();

    int ok = (all_ok && sig == WCET_GOLDEN_DIGEST);
    emit_wcet_run(engine, sv39_mode ? "sv39" : "bare", "zero_gc_hw", pack_name, sig,
                  uoc_h2 - uoc_h0, uoc_m2 - uoc_m0,
                  uoc_h2 - uoc_h1, uoc_m2 - uoc_m1, ok);
}

static void run_group1_mode(int sv39_mode, uint64_t root_pa) {
    uint16_t asid_base = sv39_mode ? 20U : 0U;
    uint64_t entry_pc = 0ULL;
    uint32_t init_lim = 0U;
    int rc;

    // 1. native_rv64_o3
    run_native_pass(sv39_mode, root_pa);

    // 2. chimera_wasm_c_hw (wasm_core_v1)
    rc = load_wasm_pack();
    if (rc == 0) rc = load_wasm_module(g_ctrl_c_wasm, CTRL_C_WASM_LEN, DDR_WASM_ARENA, DDR_WASM_LIMIT,
                                       "ctrl_tick", &entry_pc, &init_lim);
    if (rc == 0) run_chimera_200_ticks("chimera_wasm_c_hw", "wasm_core_v1", 0x03U, CHIMERA_COND_POP_OP,
                                       entry_pc, init_lim, sv39_mode, asid_base + 1U, root_pa);
    else g_fail++;

    // 3. chimera_js_assemblyscript_hw (wasm_core_v1)
    rc = load_wasm_pack();
    if (rc == 0) rc = load_wasm_module(g_ctrl_as_wasm, CTRL_AS_WASM_LEN, DDR_WASM_ARENA, DDR_WASM_LIMIT,
                                       "ctrl_tick", &entry_pc, &init_lim);
    if (rc == 0) run_chimera_200_ticks("chimera_js_assemblyscript_hw", "wasm_core_v1", 0x03U, CHIMERA_COND_POP_OP,
                                       entry_pc, init_lim, sv39_mode, asid_base + 2U, root_pa);
    else g_fail++;

    // 4. chimera_js_qjs_pack_hw (qjs_nano_v1, mode_key=0x21)
    rc = load_qjs_pack();
    if (rc == 0) rc = load_custom_pack_module(g_ctrl_qjs_mod, CTRL_QJS_MOD_LEN, 0x4E534A51U, g_wcet_qjs_op_kind,
                                              DDR_WASM_ARENA, DDR_WASM_LIMIT, &entry_pc, &init_lim);
    if (rc == 0) run_chimera_200_ticks("chimera_js_qjs_pack_hw", "qjs_nano_v1", WCET_QJS_MODE_KEY, WCET_QJS_COND_POP_OP,
                                       entry_pc, init_lim, sv39_mode, asid_base + 3U, root_pa);
    else g_fail++;

    // 5. chimera_py_ast_wasm_hw (wasm_core_v1)
    rc = load_wasm_pack();
    if (rc == 0) rc = load_wasm_module(g_ctrl_py_wasm, CTRL_PY_WASM_LEN, DDR_WASM_ARENA, DDR_WASM_LIMIT,
                                       "ctrl_tick", &entry_pc, &init_lim);
    if (rc == 0) run_chimera_200_ticks("chimera_py_ast_wasm_hw", "wasm_core_v1", 0x03U, CHIMERA_COND_POP_OP,
                                       entry_pc, init_lim, sv39_mode, asid_base + 4U, root_pa);
    else g_fail++;

    // 6. chimera_py_mpy_pack_hw (mpy_nano_v1, mode_key=0x22)
    rc = load_mpy_pack();
    if (rc == 0) rc = load_custom_pack_module(g_ctrl_mpy_mod, CTRL_MPY_MOD_LEN, 0x4E59504DU, g_wcet_mpy_op_kind,
                                              DDR_WASM_ARENA, DDR_WASM_LIMIT, &entry_pc, &init_lim);
    if (rc == 0) run_chimera_200_ticks("chimera_py_mpy_pack_hw", "mpy_nano_v1", WCET_MPY_MODE_KEY, WCET_MPY_COND_POP_OP,
                                       entry_pc, init_lim, sv39_mode, asid_base + 5U, root_pa);
    else g_fail++;
}

static void run_wdt_case(const char *pack_name, uint32_t mode_key, uint32_t cond_pop_op,
                         uint64_t entry_pc, uint32_t init_lim) {
    reset_caches_l2_lat5();
    csr_write(0x7C4, DDR_WASM_ARENA);
    csr_write(0x7C5, (uint64_t)init_lim);
    csr_write(0x7DB, DDR_MOD_CODE_BASE);
    csr_write(0x7E2, (uint64_t)g_mod_code_lim);
    csr_write(0x7DC, DDR_MOD_CF_BASE);
    csr_write(0x7E3, (uint64_t)g_mod_cf_lim);
    csr_write(0x7D2, 0ULL);
    for (uint64_t i = 0; i < 8ULL; ++i) { csr_write(0x7C8, i); csr_write(0x7C9, 0ULL); }

    uint64_t mode_val = ((uint64_t)mode_key << 8) | ((uint64_t)cond_pop_op << 16) | (1ULL << 24) | (1ULL << 25);
    uint64_t tval = 0ULL;
    uint64_t c0 = rd_cycle();
    uint64_t cause = bench_launch_chimera_asm(entry_pc, mode_val, WCET_WDT_QUOTA, MSTATUS_MPP_M | MSTATUS_FS_VS, &tval);
    uint64_t c1 = rd_cycle();
    uint64_t measured = c1 - c0;
    int ok = (cause == EXC_CHIM_WDT && measured >= WCET_WDT_QUOTA && measured < (WCET_WDT_QUOTA + 2048ULL));
    if (ok) g_pass++; else g_fail++;

    u_puts("[WCET_WDT] pack="); u_puts(pack_name);
    u_puts(" mode_key=0x"); u_put_hex(mode_key, 2);
    u_puts(" quota="); u_put_u64(WCET_WDT_QUOTA);
    u_puts(" measured_cyc="); u_put_u64(measured);
    u_puts(" cause="); u_put_u64(cause);
    u_puts(" exp_cause="); u_put_u64(EXC_CHIM_WDT);
    u_puts(ok ? " status=PASS\n" : " status=FAIL\n");
}

static void run_group3_wdt_proofs(void) {
    uint64_t entry_pc = 0ULL;
    uint32_t init_lim = 0U;

    if (load_qjs_pack() == 0 &&
        load_custom_pack_module(g_wdt_qjs_mod, WDT_QJS_MOD_LEN, 0x4E534A51U, g_wcet_qjs_op_kind,
                                DDR_WASM_ARENA, DDR_WASM_LIMIT, &entry_pc, &init_lim) == 0) {
        run_wdt_case("qjs_nano_v1", WCET_QJS_MODE_KEY, WCET_QJS_COND_POP_OP, entry_pc, init_lim);
    } else {
        g_fail++;
    }

    if (load_mpy_pack() == 0 &&
        load_custom_pack_module(g_wdt_mpy_mod, WDT_MPY_MOD_LEN, 0x4E59504DU, g_wcet_mpy_op_kind,
                                DDR_WASM_ARENA, DDR_WASM_LIMIT, &entry_pc, &init_lim) == 0) {
        run_wdt_case("mpy_nano_v1", WCET_MPY_MODE_KEY, WCET_MPY_COND_POP_OP, entry_pc, init_lim);
    } else {
        g_fail++;
    }

    if (load_wasm_pack() == 0 &&
        load_wasm_module(g_wdt_wasm_mod, WDT_WASM_MOD_LEN, DDR_WASM_ARENA, DDR_WASM_LIMIT,
                         "runaway", &entry_pc, &init_lim) == 0) {
        run_wdt_case("wasm_core_v1", 0x03U, CHIMERA_COND_POP_OP, entry_pc, init_lim);
    } else {
        g_fail++;
    }
}

void main_v55_wcet_chimera(void) {
    u_puts("\n=== W1.5 v5.5 WCET/GC BENCHMARK: GROUP 1 (ZERO-GC HW/NATIVE) + GROUP 3 (I16 WDT) ===\n");
    set_pmp_allow_all();
    csr_write(0x30A, 1ULL << 62); // menvcfg.PBMTE = 1
    uint64_t root_pa = build_sv39_tables();

    run_group1_mode(0, root_pa);
    run_group1_mode(1, root_pa);
    run_group3_wdt_proofs();

    u_puts("[WCET_DONE] suite=chimera_native_wdt pass="); u_put_u64((uint64_t)g_pass);
    u_puts(" fail="); u_put_u64((uint64_t)g_fail);
    u_putc('\n');
}
