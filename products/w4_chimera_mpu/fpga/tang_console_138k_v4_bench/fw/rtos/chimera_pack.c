// SPDX-License-Identifier: Apache-2.0
// R16 CRC-32C Chimera-Nano v4 Multi-ISA Pack Loader (Wasm+v128 & ARM Thumb-2),
// Full Multi-Function W3C `.wasm` Binary Loader (CoreMark/Dhrystone/GBA!),
// Container Canary Guard, & Stage-0 SPI Flash Boot
#include "soc_regs.h"
#include "rtos.h"
#include "../wasm_3d/wasm_payloads.h"
#include "../thumb2/thumb2_payloads.h"

volatile uint64_t chimera_guest_resume_pc = 0;
volatile uint64_t chimera_guest_saved_sp  = 0;
volatile uint64_t sw_wdt_resume_pc        = 0;
volatile uint64_t sw_wdt_saved_sp         = 0;

extern uint64_t chimera_launch_guest_asm(uint64_t guest_pc, uint64_t mode_val,
                                         uint64_t wdt_quota, uint64_t *exit_val_out);

#define WASM_RENDER_WDT 50000000ULL

uint32_t sw_crc32c(const uint8_t *buf, uint32_t len) {
    uint32_t c = 0xFFFFFFFFU;
    for (uint32_t i = 0; i < len; ++i) {
        c ^= (uint32_t)buf[i];
        for (int b = 0; b < 8; ++b) {
            c = (c & 1U) ? ((c >> 1) ^ 0x82F63B78U) : (c >> 1);
        }
    }
    return ~c;
}

const uint8_t *chimera_get_wasm_3d_code(void) { return g_wasm_3d_code; }
const uint8_t *chimera_get_scene_tables(void) { return g_wasm_scene_tables; }

static void mem_copy_bytes(uint64_t dst_addr, const uint8_t *src, uint32_t len) {
    volatile uint8_t *dst = (volatile uint8_t *)(uintptr_t)dst_addr;
    for (uint32_t i = 0; i < len; ++i) dst[i] = src[i];
}

static void mem_zero_bytes(uint64_t dst_addr, uint32_t len) {
    volatile uint64_t *d64 = (volatile uint64_t *)(uintptr_t)dst_addr;
    uint32_t n64 = len >> 3;
    for (uint32_t i = 0; i < n64; ++i) d64[i] = 0ULL;
    volatile uint8_t *d8 = (volatile uint8_t *)(uintptr_t)(dst_addr + ((uint64_t)n64 << 3));
    for (uint32_t i = 0; i < (len & 7U); ++i) d8[i] = 0U;
}

static inline void chim_wait_pulse(void) {
    __asm__ volatile("nop; nop; nop; nop;");
}

// ============================================================================
// 1. Container Guard Canaries (256B Pre-Arena + 256B Post-Arena in DDR3)
// ============================================================================
void container_init_canaries(void) {
    volatile uint64_t *pre  = (volatile uint64_t *)(uintptr_t)DDR_PRE_CANARY;
    volatile uint64_t *post = (volatile uint64_t *)(uintptr_t)DDR_POST_CANARY;
    for (uint32_t i = 0; i < 32; ++i) {
        pre[i]  = 0xA55AC33C00000000ULL | (uint64_t)i;
        post[i] = 0x5AA53CC300000000ULL | (uint64_t)i;
    }
}

uint32_t container_verify_canaries_detail(uint64_t *first_addr_out,
                                          uint64_t *expected_out,
                                          uint64_t *actual_out) {
    volatile uint64_t *pre  = (volatile uint64_t *)(uintptr_t)DDR_PRE_CANARY;
    volatile uint64_t *post = (volatile uint64_t *)(uintptr_t)DDR_POST_CANARY;
    uint32_t corrupted = 0;
    int recorded = 0;
    for (uint32_t i = 0; i < 32; ++i) {
        uint64_t exp_pre = 0xA55AC33C00000000ULL | (uint64_t)i;
        uint64_t got_pre = pre[i];
        if (got_pre != exp_pre) {
            corrupted += 8;
            if (!recorded) {
                if (first_addr_out) *first_addr_out = DDR_PRE_CANARY + ((uint64_t)i * 8ULL);
                if (expected_out)   *expected_out   = exp_pre;
                if (actual_out)     *actual_out     = got_pre;
                recorded = 1;
            }
        }
        uint64_t exp_post = 0x5AA53CC300000000ULL | (uint64_t)i;
        uint64_t got_post = post[i];
        if (got_post != exp_post) {
            corrupted += 8;
            if (!recorded) {
                if (first_addr_out) *first_addr_out = DDR_POST_CANARY + ((uint64_t)i * 8ULL);
                if (expected_out)   *expected_out   = exp_post;
                if (actual_out)     *actual_out     = got_post;
                recorded = 1;
            }
        }
    }
    return corrupted;
}

uint32_t container_verify_canaries(void) {
    return container_verify_canaries_detail(NULL, NULL, NULL);
}

// ============================================================================
// 2. Generic R16 Castagnoli CRC-32C Pack Streamer (Supports Runtime Hot-Swap!)
// ============================================================================
static int chimera_load_pack_raw(const chimera_pack_entry_t *entries, uint32_t n_entries,
                                 uint32_t magic, uint32_t req_caps, uint32_t exp_crc,
                                 int inject_tamper, uint32_t *out_fault, uint32_t *out_state) {
    uint64_t cur_st = csr_read(0x7C1);
    if ((cur_st & 7ULL) != 0ULL) {
        csr_write(0x7C1, XCMD_INVALIDATE);
        chim_wait_pulse();
    }

    csr_write(0x7C1, XCMD_STAGE_CTL | (0ULL << 8) | ((uint64_t)req_caps << 12));
    chim_wait_pulse();

    csr_write(0x7C1, XCMD_STAGE_CTL | (1ULL << 8));
    chim_wait_pulse();

    for (uint32_t i = 0; i < n_entries; ++i) {
        uint64_t d = entries[i].data;
        if (inject_tamper && i == 5U) d ^= 1ULL;
        csr_write(0x7C2, ((uint64_t)entries[i].idx << 8) | (uint64_t)entries[i].op);
        csr_write(0x7C3, d);
        chim_wait_pulse();
    }

    csr_write(0x7C2, 2ULL);
    csr_write(0x7C3, (uint64_t)magic | ((uint64_t)req_caps << 32));
    chim_wait_pulse();

    csr_write(0x7C2, 3ULL);
    csr_write(0x7C3, (uint64_t)exp_crc | ((uint64_t)n_entries << 32));
    chim_wait_pulse();

    csr_write(0x7C1, XCMD_VALIDATE);
    chim_wait_pulse();

    uint64_t st = csr_read(0x7C1);
    uint32_t pstate = (uint32_t)(st & 7ULL);
    uint32_t xrej   = (uint32_t)((st >> 5) & 1ULL);
    uint32_t xflt   = (uint32_t)((st >> 6) & 0xFFULL);

    if (xrej || pstate != 2U) {
        if (out_fault) *out_fault = xflt;
        if (out_state) *out_state = pstate;
        return -1;
    }

    csr_write(0x7C1, XCMD_ACTIVATE);
    chim_wait_pulse();
    st = csr_read(0x7C1);
    pstate = (uint32_t)(st & 7ULL);
    xflt   = (uint32_t)((st >> 6) & 0xFFULL);
    if (out_fault) *out_fault = xflt;
    if (out_state) *out_state = pstate;
    return (pstate == 3U) ? 0 : -2;
}

int chimera_load_pack(int inject_tamper, uint32_t *out_fault, uint32_t *out_state) {
    int rc = chimera_load_pack_raw(g_chimera_wasm_pack, CHIMERA_PACK_ENTRIES,
                                   CHIMERA_PACK_MAGIC, CHIMERA_PACK_REQ_CAPS,
                                   CHIMERA_PACK_CRC32C, inject_tamper, out_fault, out_state);
    if (rc == 0) {
        for (uint32_t i = 0; i < 256U; ++i) {
            csr_write(0x7D1, (uint64_t)i << 16);
        }
        for (uint32_t i = 0; i < CHIMERA_VSUB_ENTRIES; ++i) {
            csr_write(0x7D1, ((uint64_t)g_chimera_wasm_vsub_tbl[i].subop << 16) |
                             (uint64_t)g_chimera_wasm_vsub_tbl[i].desc);
        }
        csr_write(0x7D2, 0ULL);
        g_rtos.active_pack = PACK_WASM;
    }
    return rc;
}

int chimera_load_thumb2_pack(int inject_tamper, uint32_t *out_fault, uint32_t *out_state) {
    int rc = chimera_load_pack_raw(g_chimera_thumb2_pack, THUMB2_PACK_ENTRIES,
                                   THUMB2_PACK_MAGIC, THUMB2_PACK_REQ_CAPS,
                                   THUMB2_PACK_CRC32C, inject_tamper, out_fault, out_state);
    if (rc == 0) {
        for (uint32_t i = 0; i < 16U; ++i) {
            csr_write(0x7D0, ((uint64_t)i << 8) | (uint64_t)g_thumb2_gsubop_tbl[i]);
        }
        csr_write(0x7D3, 0xFFFFFFFEULL);
        g_rtos.active_pack = PACK_THUMB2;
    }
    return rc;
}

static uint64_t s_wasm_glob_cache[8];
static uint8_t  s_wasm_glob_valid   = 0U;
static uint32_t s_wasm_mod_code_lim = 32768U;
static uint32_t s_wasm_mod_cf_lim   = 262144U;

int chimera_ensure_pack(uint32_t want_pack) {
    if (want_pack != PACK_WASM) {
        s_wasm_glob_valid = 0U;
    }
    if (g_rtos.active_pack == want_pack) {
        uint64_t st = csr_read(0x7C1);
        if ((st & 7ULL) == 3ULL) return 0;
    }
    uint32_t flt = 0, st = 0;
    if (want_pack == PACK_THUMB2) return chimera_load_thumb2_pack(0, &flt, &st);
    return chimera_load_pack(0, &flt, &st);
}

// ============================================================================
// 3. Stage Single-Function Wasm Payloads & Scene Tables into DDR3
// ============================================================================
void chimera_stage_payloads(void) {
    mem_copy_bytes(DDR_WASM_ARENA + 0xA000ULL, g_wasm_scene_tables, WASM_TABLES_LEN);
    mem_copy_bytes(DDR_WASM_SLOT_3D,   g_wasm_3d_code,         WASM_3D_CODE_LEN);
    mem_copy_bytes(DDR_WASM_SLOT_OOB,  g_wasm_attack_oob,      WASM_ATTACK_OOB_LEN);
    mem_copy_bytes(DDR_WASM_SLOT_WRAP, g_wasm_attack_wrap64,   WASM_ATTACK_WRAP64_LEN);
    mem_copy_bytes(DDR_WASM_SLOT_DOS,  g_wasm_attack_dos,      WASM_ATTACK_DOS_LEN);
    mem_copy_bytes(DDR_WASM_SLOT_CFI,  g_wasm_attack_cfi,      WASM_ATTACK_CFI_LEN);
    mem_copy_bytes(DDR_WASM_SLOT_BAD,  g_wasm_attack_bad,      WASM_ATTACK_BAD_LEN);
    mem_copy_bytes(DDR_WASM_SLOT_V128, g_wasm_vec_v128_code,   WASM_VEC_V128_CODE_LEN);
    mem_copy_bytes(DDR_WASM_SLOT_VSCA, g_wasm_vec_scalar_code, WASM_VEC_SCALAR_LEN);
    mem_copy_bytes(DDR_WASM_SLOT_VOPS, g_wasm_vops_code,       WASM_VOPS_CODE_LEN);
    mem_copy_bytes(DDR_WASM_SLOT_F32,  g_wasm_f32_dot_code,    WASM_F32_DOT_CODE_LEN);
    fence_i();
}

// ============================================================================
// 4. Execute Single-Function Wasm & ARM Thumb-2 Containers on Hardware
// ============================================================================
uint64_t chimera_run_wasm_func(uint64_t code_addr, uint32_t vloc_mask,
                               uint32_t argc, const uint32_t *args,
                               uint64_t wdt_quota, uint64_t *ret_out, uint64_t *cycles_out) {
    chimera_ensure_pack(PACK_WASM);
    csr_write(0x7C4, DDR_WASM_ARENA);
    csr_write(0x7C5, DDR_WASM_LIMIT);
    csr_write(0x7DB, code_addr);
    csr_write(0x7E2, (code_addr == DDR_WASM_SLOT_FLASH) ? 8192ULL : 2048ULL);
    csr_write(0x7DC, DDR_MOD_CF_BASE);
    csr_write(0x7E3, 262144ULL);
    csr_write(0x7D2, (uint64_t)vloc_mask);
    // Clear indirect table length for single-func arena calls
    csr_write(0x7DE, (1ULL << 63) | ((uint64_t)DDR_WASM_LIMIT << 16) | 0ULL);

    for (uint64_t i = 0; i < 32ULL; ++i) {
        csr_write(0x7C8, i);
        csr_write(0x7C9, 0ULL);
    }
    for (uint32_t i = 0; i < argc && i < 8U; ++i) {
        csr_write(0x7C8, (uint64_t)i);
        csr_write(0x7C9, (uint64_t)args[i]);
    }

    uint64_t mode_val = (3ULL << 8) | ((uint64_t)CHIMERA_COND_POP_OP << 16) |
                        (1ULL << 24) | (1ULL << 25);

    bench_exec_pmu_begin();
    uint64_t c0 = csr_read(mcycle);
    uint64_t ret_val = 0;
    uint64_t cause = chimera_launch_guest_asm(code_addr, mode_val, wdt_quota, &ret_val);
    uint64_t c1 = csr_read(mcycle);
    bench_exec_pmu_end();
    csr_write(0x7D2, 0ULL);
    if (ret_out)    *ret_out    = ret_val;
    if (cycles_out) *cycles_out = c1 - c0;
    return cause;
}

uint64_t chimera_run_wasm_3d(uint32_t ay, uint32_t ax, uint32_t scene, uint32_t style,
                             uint64_t *pixels_out, uint64_t *cycles_out) {
    uint32_t args[4] = { ay, ax, scene, style };
    uint64_t pc = g_rtos.flash_wasm_pc ? g_rtos.flash_wasm_pc : DDR_WASM_SLOT_3D;
    return chimera_run_wasm_func(pc, 0U, 4U, args, WASM_RENDER_WDT, pixels_out, cycles_out);
}

uint64_t chimera_run_attack_payload(uint64_t code_addr, uint64_t wdt_quota, uint64_t *tval_out) {
    chimera_ensure_pack(PACK_WASM);
    csr_write(0x7C4, DDR_WASM_ARENA);
    csr_write(0x7C5, DDR_WASM_LIMIT);
    csr_write(0x7DB, code_addr);
    csr_write(0x7E2, 512ULL);
    csr_write(0x7DC, DDR_MOD_CF_BASE);
    csr_write(0x7E3, 262144ULL);
    csr_write(0x7D2, 0ULL);
    csr_write(0x7DE, (1ULL << 63) | ((uint64_t)DDR_WASM_LIMIT << 16) | 0ULL);
    uint64_t mode_val = (3ULL << 8) | ((uint64_t)CHIMERA_COND_POP_OP << 16) |
                        (1ULL << 24) | (1ULL << 25);
    return chimera_launch_guest_asm(code_addr, mode_val, wdt_quota, tval_out);
}

uint64_t chimera_run_thumb2(uint64_t code_addr,
                            uint32_t r0, uint32_t r1, uint32_t r2, uint32_t r3,
                            uint32_t sp_init, uint64_t wdt_quota,
                            uint64_t *r0_out, uint64_t *cycles_out) {
    chimera_ensure_pack(PACK_THUMB2);
    csr_write(0x7C4, DDR_WASM_ARENA);
    csr_write(0x7C5, DDR_WASM_LIMIT);
    csr_write(0x7DB, DDR_WASM_ARENA);
    csr_write(0x7E2, DDR_WASM_LIMIT);
    csr_write(0x7DC, 0ULL);
    csr_write(0x7E3, 0ULL);
    csr_write(0x7D3, 0xFFFFFFFEULL);

    for (uint64_t i = 0; i < 16ULL; ++i) {
        csr_write(0x7C8, i);
        csr_write(0x7C9, 0ULL);
    }
    csr_write(0x7C8, 0ULL);  csr_write(0x7C9, (uint64_t)r0);
    csr_write(0x7C8, 1ULL);  csr_write(0x7C9, (uint64_t)r1);
    csr_write(0x7C8, 2ULL);  csr_write(0x7C9, (uint64_t)r2);
    csr_write(0x7C8, 3ULL);  csr_write(0x7C9, (uint64_t)r3);
    csr_write(0x7C8, 13ULL); csr_write(0x7C9, (uint64_t)sp_init);
    csr_write(0x7C8, 14ULL); csr_write(0x7C9, 0xFFFFFFFFULL);

    uint64_t mode_val = (0x12ULL << 8) | (0xFFULL << 16) |
                        (1ULL << 24) | (1ULL << 25) | (1ULL << 28);

    bench_exec_pmu_begin();
    uint64_t c0 = csr_read(mcycle);
    uint64_t ret_val = 0;
    uint64_t cause = chimera_launch_guest_asm(code_addr, mode_val, wdt_quota, &ret_val);
    uint64_t c1 = csr_read(mcycle);
    bench_exec_pmu_end();
    if (r0_out)     *r0_out     = ret_val;
    if (cycles_out) *cycles_out = c1 - c0;
    return cause;
}

// ============================================================================
// 5. Full Multi-Function W3C `.wasm` Binary Loader -> Chimera-Nano Hardware!
//    Supports CoreMark 1.0 (46 funcs), Dhrystone 2.2 (23 funcs), GBA Emulator,
//    and Security Injection modules (call_indirect HW CFI + malformed bytecode)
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
    uint64_t res = 0;
    uint32_t shift = 0;
    uint8_t b = 0;
    while (*pos < len && shift < 70U) {
        b = p[(*pos)++];
        res |= (uint64_t)(b & 0x7FU) << shift;
        shift += 7U;
        if ((b & 0x80U) == 0U) break;
    }
    if (shift < 64U && (b & 0x40U)) res |= (~0ULL << shift);
    return (int64_t)res;
}

static int mem_eq_str(const uint8_t *buf, uint32_t len, const char *s) {
    for (uint32_t i = 0; i < len; ++i) {
        if (s[i] == '\0' || (uint8_t)s[i] != buf[i]) return 0;
    }
    return (s[len] == '\0');
}

typedef struct {
    uint8_t  kind;     // 0=block, 1=loop, 2=if
    uint8_t  arity;
    uint32_t op_off;
    uint32_t else_off;
} cf_node_t;

int chimera_load_wasm_module(const uint8_t *mod, uint32_t mod_len,
                             uint64_t arena_base, uint64_t arena_max_lim,
                             const char *export_name,
                             uint64_t *entry_pc_out, uint32_t *n_params_out,
                             uint32_t *init_lim_out, uint32_t *load_cyc_out) {
    uint64_t t0 = csr_read(mcycle);
    if (mod_len < 8U || mod[0] != 0x00 || mod[1] != 'a' || mod[2] != 's' || mod[3] != 'm') {
        return -1;
    }
    chimera_ensure_pack(PACK_WASM);

    uint8_t  type_np[64];
    uint8_t  type_nr[64];
    uint32_t n_types = 0;

    uint8_t  func_tid[128];
    uint32_t func_off[128];
    uint32_t func_len[128];
    uint8_t  func_nloc[128];
    uint32_t n_funcs = 0;

    uint64_t init_glob[8];
    uint32_t n_globs = 0;
    for (uint32_t i = 0; i < 8U; ++i) init_glob[i] = 0ULL;

    uint16_t itbl_raw[64];
    uint32_t itbl_len = 0;
    for (uint32_t i = 0; i < 64U; ++i) itbl_raw[i] = 0U;

    uint32_t mem_init_pages = 1U;
    uint32_t mem_max_pages  = (uint32_t)(arena_max_lim >> 16);
    int32_t  entry_fidx     = -1;

    uint32_t sec_code_pos = 0, sec_code_end = 0;
    uint32_t sec_data_pos = 0, sec_data_end = 0;
    uint32_t sec_elem_pos = 0, sec_elem_end = 0;

    uint32_t pos = 8U;
    while (pos < mod_len) {
        uint8_t  sid  = mod[pos++];
        uint32_t slen = read_uleb32(mod, mod_len, &pos);
        uint32_t send = pos + slen;
        if (send > mod_len) return -2;

        uint32_t p = pos;
        if (sid == 1U) { // Type section
            n_types = read_uleb32(mod, send, &p);
            if (n_types > 64U) return -3;
            for (uint32_t i = 0; i < n_types; ++i) {
                if (p >= send || mod[p++] != 0x60U) return -3;
                uint32_t np = read_uleb32(mod, send, &p);
                p += np;
                uint32_t nr = read_uleb32(mod, send, &p);
                p += nr;
                type_np[i] = (uint8_t)np;
                type_nr[i] = (uint8_t)nr;
            }
        } else if (sid == 3U) { // Function section
            n_funcs = read_uleb32(mod, send, &p);
            if (n_funcs > 128U) return -4;
            for (uint32_t i = 0; i < n_funcs; ++i) {
                func_tid[i] = (uint8_t)read_uleb32(mod, send, &p);
            }
        } else if (sid == 5U) { // Memory section
            uint32_t nm = read_uleb32(mod, send, &p);
            if (nm >= 1U && p < send) {
                uint8_t fl = mod[p++];
                mem_init_pages = read_uleb32(mod, send, &p);
                if (fl & 1U) {
                    uint32_t mp = read_uleb32(mod, send, &p);
                    if (mp < mem_max_pages) mem_max_pages = mp;
                }
            }
        } else if (sid == 6U) { // Global section
            n_globs = read_uleb32(mod, send, &p);
            if (n_globs > 8U) n_globs = 8U;
            for (uint32_t i = 0; i < n_globs && p < send; ++i) {
                uint8_t gty = mod[p++];
                uint8_t mut = mod[p++];
                (void)gty; (void)mut;
                uint8_t iop = mod[p++];
                int64_t iv = 0;
                if (iop == 0x41U || iop == 0x42U) iv = read_sleb64(mod, send, &p);
                while (p < send && mod[p++] != 0x0BU) {}
                init_glob[i] = (uint64_t)iv;
            }
        } else if (sid == 7U) { // Export section
            uint32_t ne = read_uleb32(mod, send, &p);
            for (uint32_t i = 0; i < ne && p < send; ++i) {
                uint32_t nlen = read_uleb32(mod, send, &p);
                const uint8_t *nptr = mod + p;
                p += nlen;
                if (p >= send) break;
                uint8_t kind = mod[p++];
                uint32_t idx = read_uleb32(mod, send, &p);
                if (kind == 0x00U && export_name && mem_eq_str(nptr, nlen, export_name)) {
                    entry_fidx = (int32_t)idx;
                }
            }
        } else if (sid == 9U) {
            sec_elem_pos = pos; sec_elem_end = send;
        } else if (sid == 10U) {
            sec_code_pos = pos; sec_code_end = send;
        } else if (sid == 11U) {
            sec_data_pos = pos; sec_data_end = send;
        }
        pos = send;
    }

    if (n_funcs == 0U || sec_code_pos == 0U) return -5;
    if (entry_fidx < 0) entry_fidx = 0;
    if ((uint32_t)entry_fidx >= n_funcs) return -6;

    uint32_t init_lim = mem_init_pages << 16;
    if ((uint64_t)init_lim > arena_max_lim) return -7;

    // 1. Parse Element section (Indirect Call Table, Hardware CFI!)
    if (sec_elem_pos != 0U) {
        uint32_t p = sec_elem_pos;
        uint32_t nseg = read_uleb32(mod, sec_elem_end, &p);
        for (uint32_t s = 0; s < nseg && p < sec_elem_end; ++s) {
            uint32_t tflag = read_uleb32(mod, sec_elem_end, &p);
            (void)tflag;
            uint32_t off = 0;
            if (p < sec_elem_end && mod[p] == 0x41U) {
                p++;
                off = (uint32_t)read_sleb64(mod, sec_elem_end, &p);
            }
            while (p < sec_elem_end && mod[p++] != 0x0BU) {}
            uint32_t nf = read_uleb32(mod, sec_elem_end, &p);
            for (uint32_t k = 0; k < nf && p < sec_elem_end; ++k) {
                uint32_t fidx = read_uleb32(mod, sec_elem_end, &p);
                uint32_t slot = off + k;
                if (slot < 64U && fidx < n_funcs) {
                    uint8_t tid = func_tid[fidx];
                    itbl_raw[slot] = (uint16_t)(0x8000U | (((uint16_t)tid & 0xFFU) << 7) | (fidx & 0x7FU));
                    if (slot + 1U > itbl_len) itbl_len = slot + 1U;
                }
            }
        }
    }

    // 2. Unpack Code section function bodies sequentially into DDR_MOD_CODE_BASE
    uint32_t code_cur = 0;
    {
        uint32_t p = sec_code_pos;
        uint32_t nf = read_uleb32(mod, sec_code_end, &p);
        if (nf != n_funcs) return -8;
        for (uint32_t fi = 0; fi < n_funcs; ++fi) {
            uint32_t bsz  = read_uleb32(mod, sec_code_end, &p);
            uint32_t bend = p + bsz;
            if (bend > sec_code_end) return -8;
            uint32_t nlg  = read_uleb32(mod, bend, &p);
            uint32_t nloc = type_np[func_tid[fi]];
            for (uint32_t g = 0; g < nlg && p < bend; ++g) {
                uint32_t cnt = read_uleb32(mod, bend, &p);
                p++; // valtype
                nloc += cnt;
            }
            if (nloc > 32U) return -9;
            uint32_t blen = bend - p;
            if (code_cur + blen + 8U > 32768U) return -10;
            func_off[fi]  = code_cur;
            func_len[fi]  = blen;
            func_nloc[fi] = (uint8_t)nloc;
            mem_copy_bytes(DDR_MOD_CODE_BASE + (uint64_t)code_cur, mod + p, blen);
            code_cur = (code_cur + blen + 3U) & ~3U;
            p = bend;
        }
    }

    // 3. Build Control-Flow Side Table (`DDR_MOD_CF_BASE`: 8B/code-byte + br_table depths at tail!)
    volatile uint64_t *cf_tbl = (volatile uint64_t *)(uintptr_t)DDR_MOD_CF_BASE;
    volatile uint8_t  *cf_u8  = (volatile uint8_t  *)(uintptr_t)DDR_MOD_CF_BASE;
    uint32_t br_tail = code_cur * 8U;
    cf_node_t cf_stk[64];

    for (uint32_t fi = 0; fi < n_funcs; ++fi) {
        const uint8_t *cb = (const uint8_t *)(uintptr_t)(DDR_MOD_CODE_BASE + (uint64_t)func_off[fi]);
        uint32_t blen = func_len[fi];
        uint32_t fbase = func_off[fi];
        uint32_t sp = 0;
        uint32_t q = 0;
        while (q < blen) {
            uint32_t goff = fbase + q;
            uint8_t  op   = cb[q++];
            if (op == 0x02U || op == 0x03U || op == 0x04U) {
                uint8_t bt = (q < blen) ? cb[q++] : 0x40U;
                if (sp < 64U) {
                    cf_stk[sp].kind     = (op == 0x02U) ? 0U : (op == 0x03U) ? 1U : 2U;
                    cf_stk[sp].arity    = (bt == 0x40U) ? 0U : 1U;
                    cf_stk[sp].op_off   = goff;
                    cf_stk[sp].else_off = 0U;
                    sp++;
                }
            } else if (op == 0x05U) {
                if (sp > 0U) cf_stk[sp - 1U].else_off = goff + 1U;
            } else if (op == 0x0BU) {
                if (sp > 0U) {
                    sp--;
                    if (cf_stk[sp].kind != 1U) {
                        uint64_t entry = ((uint64_t)(goff + 1U) & 0xFFFFFFULL) |
                                         ((uint64_t)cf_stk[sp].arity << 24) |
                                         (((uint64_t)cf_stk[sp].else_off & 0xFFFFFFULL) << 32);
                        cf_tbl[cf_stk[sp].op_off] = entry;
                    }
                }
            } else if (op == 0x0CU || op == 0x0DU || op == 0x10U ||
                       (op >= 0x20U && op <= 0x24U)) {
                (void)read_uleb32(cb, blen, &q);
            } else if (op == 0x0EU) { // br_table!
                uint32_t ntgts = read_uleb32(cb, blen, &q);
                uint32_t tbl_off = br_tail;
                for (uint32_t k = 0; k < ntgts; ++k) {
                    uint32_t d = read_uleb32(cb, blen, &q);
                    cf_u8[br_tail++] = (uint8_t)(d & 0xFFU);
                }
                uint32_t def_d = read_uleb32(cb, blen, &q);
                cf_tbl[goff] = ((uint64_t)tbl_off & 0xFFFFFFULL) |
                               (((uint64_t)ntgts & 0xFFFFULL) << 24) |
                               (((uint64_t)def_d & 0xFFULL) << 40);
            } else if (op == 0x11U || (op >= 0x28U && op <= 0x3EU)) {
                (void)read_uleb32(cb, blen, &q);
                (void)read_uleb32(cb, blen, &q);
            } else if (op == 0x3FU || op == 0x40U) {
                if (q < blen) q++;
            } else if (op == 0x41U || op == 0x42U) {
                (void)read_sleb64(cb, blen, &q);
            } else if (op == 0x43U) {
                q += 4U;
            } else if (op == 0x44U) {
                q += 8U;
            } else if (op == 0xFCU || op == 0xFDU) {
                uint32_t sub = read_uleb32(cb, blen, &q);
                if (op == 0xFDU && (sub == 0x00U || sub == 0x0BU)) {
                    (void)read_uleb32(cb, blen, &q);
                    (void)read_uleb32(cb, blen, &q);
                } else if (op == 0xFDU && sub >= 0x15U && sub <= 0x1EU) {
                    if (q < blen) q++;
                }
            }
        }
    }

    // 4. Zero Linear Memory & Apply Active Data Segments
    mem_zero_bytes(arena_base, init_lim);
    if (sec_data_pos != 0U) {
        uint32_t p = sec_data_pos;
        uint32_t nd = read_uleb32(mod, sec_data_end, &p);
        for (uint32_t d = 0; d < nd && p < sec_data_end; ++d) {
            uint32_t dflag = read_uleb32(mod, sec_data_end, &p);
            uint32_t doff = 0;
            if (dflag == 0U) {
                if (p < sec_data_end && mod[p] == 0x41U) {
                    p++;
                    doff = (uint32_t)read_sleb64(mod, sec_data_end, &p);
                }
                while (p < sec_data_end && mod[p++] != 0x0BU) {}
            }
            uint32_t dlen = read_uleb32(mod, sec_data_end, &p);
            if (dflag == 0U && (uint64_t)doff + (uint64_t)dlen <= (uint64_t)init_lim) {
                mem_copy_bytes(arena_base + (uint64_t)doff, mod + p, dlen);
            }
            p += dlen;
        }
    }

    // 5. Program Hardware Function Descriptor Table (`ftbl_mem`), Indirect Table (`itbl_mem`), Globals
    for (uint32_t fi = 0; fi < 128U; ++fi) {
        if (fi < n_funcs) {
            uint8_t tid = func_tid[fi];
            uint64_t desc = ((uint64_t)fi << 57) | (1ULL << 45) |
                            ((uint64_t)tid << 37) |
                            ((uint64_t)(type_nr[tid] & 3U) << 35) |
                            ((uint64_t)(func_nloc[fi] & 0x3FU) << 29) |
                            ((uint64_t)(type_np[tid] & 0x1FU) << 24) |
                            ((uint64_t)func_off[fi] & 0xFFFFFFULL);
            csr_write(0x7DD, desc);
        } else {
            csr_write(0x7DD, ((uint64_t)fi << 57));
        }
    }
    for (uint32_t i = 0; i < 64U; ++i) {
        csr_write(0x7DE, ((uint64_t)i << 16) | (uint64_t)itbl_raw[i]);
    }
    csr_write(0x7DE, (1ULL << 63) | (((uint64_t)mem_max_pages << 16) << 16) | (uint64_t)itbl_len);

    for (uint32_t g = 0; g < 8U; ++g) {
        s_wasm_glob_cache[g] = init_glob[g];
        csr_write(0x7C8, 0x40ULL | (uint64_t)g);
        csr_write(0x7C9, init_glob[g]);
    }
    s_wasm_glob_valid = 1U;

    s_wasm_mod_code_lim = code_cur;
    s_wasm_mod_cf_lim   = (br_tail + 7U) & ~7U;
    csr_write(0x7DB, DDR_MOD_CODE_BASE);
    csr_write(0x7E2, (uint64_t)s_wasm_mod_code_lim);
    csr_write(0x7DC, DDR_MOD_CF_BASE);
    csr_write(0x7E3, (uint64_t)s_wasm_mod_cf_lim);
    fence_i();

    uint64_t t1 = csr_read(mcycle);
    if (entry_pc_out) *entry_pc_out = DDR_MOD_CODE_BASE + (uint64_t)func_off[entry_fidx];
    if (n_params_out) *n_params_out = (uint32_t)type_np[func_tid[entry_fidx]];
    if (init_lim_out) *init_lim_out = init_lim;
    if (load_cyc_out) *load_cyc_out = (uint32_t)(t1 - t0);
    return 0;
}

uint64_t chimera_exec_loaded_wasm(uint64_t entry_pc, uint64_t arena_base, uint32_t init_lim,
                                  uint32_t argc, const uint32_t *args,
                                  uint64_t wdt_quota, uint64_t *ret_out, uint64_t *cycles_out) {
    csr_write(0x7C4, arena_base);
    csr_write(0x7C5, (uint64_t)init_lim);
    csr_write(0x7DB, DDR_MOD_CODE_BASE);
    csr_write(0x7E2, (uint64_t)s_wasm_mod_code_lim);
    csr_write(0x7DC, DDR_MOD_CF_BASE);
    csr_write(0x7E3, (uint64_t)s_wasm_mod_cf_lim);
    csr_write(0x7D2, 0ULL);

    for (uint64_t i = 0; i < 32ULL; ++i) {
        csr_write(0x7C8, i);
        csr_write(0x7C9, 0ULL);
    }
    for (uint32_t i = 0; i < argc && i < 8U; ++i) {
        csr_write(0x7C8, (uint64_t)i);
        csr_write(0x7C9, (uint64_t)args[i]);
    }
    if (s_wasm_glob_valid) {
        for (uint32_t g = 0; g < 8U; ++g) {
            csr_write(0x7C8, 0x40ULL | (uint64_t)g);
            csr_write(0x7C9, s_wasm_glob_cache[g]);
        }
    }

    uint64_t mode_val = (3ULL << 8) | ((uint64_t)CHIMERA_COND_POP_OP << 16) |
                        (1ULL << 24) | (1ULL << 25);

    bench_exec_pmu_begin();
    uint64_t c0 = csr_read(mcycle);
    uint64_t ret_val = 0;
    uint64_t cause = chimera_launch_guest_asm(entry_pc, mode_val, wdt_quota, &ret_val);
    uint64_t c1 = csr_read(mcycle);
    bench_exec_pmu_end();
    if (s_wasm_glob_valid) {
        for (uint32_t g = 0; g < 8U; ++g) {
            csr_write(0x7C8, 0x40ULL | (uint64_t)g);
            s_wasm_glob_cache[g] = csr_read(0x7C9);
        }
    }
    if (ret_out)    *ret_out    = ret_val;
    if (cycles_out) *cycles_out = c1 - c0;
    return cause;
}

uint64_t chimera_run_wasm_module(const uint8_t *mod, uint32_t mod_len,
                                 uint64_t arena_base, uint64_t arena_max_lim,
                                 const char *export_name,
                                 uint32_t argc, const uint32_t *args,
                                 uint64_t wdt_quota,
                                 uint64_t *ret_out, uint64_t *load_cyc_out, uint64_t *exec_cyc_out) {
    uint64_t entry_pc = 0;
    uint32_t np = 0, init_lim = 0, lcyc = 0;
    int rc = chimera_load_wasm_module(mod, mod_len, arena_base, arena_max_lim, export_name,
                                      &entry_pc, &np, &init_lim, &lcyc);
    if (load_cyc_out) *load_cyc_out = (uint64_t)lcyc;
    if (rc != 0) {
        if (ret_out)      *ret_out      = (uint64_t)(int64_t)rc;
        if (exec_cyc_out) *exec_cyc_out = 0ULL;
        return 0xFFULL;
    }
    return chimera_exec_loaded_wasm(entry_pc, arena_base, init_lim, argc, args,
                                    wdt_quota, ret_out, exec_cyc_out);
}

int wasm_extract_first_func(const uint8_t *mod, uint32_t mod_len,
                            const uint8_t **code_ptr_out, uint32_t *code_len_out,
                            uint32_t *vloc_mask_out) {
    if (mod_len < 8U || mod[0] != 0x00 || mod[1] != 'a' || mod[2] != 's' || mod[3] != 'm') {
        return -1;
    }
    uint32_t n_params = 0;
    uint32_t pos = 8U;
    while (pos < mod_len) {
        uint8_t sec_id = mod[pos++];
        uint32_t sec_len = read_uleb32(mod, mod_len, &pos);
        uint32_t sec_end = pos + sec_len;
        if (sec_end > mod_len) return -2;

        if (sec_id == 1U) {
            uint32_t tp = pos;
            uint32_t ntypes = read_uleb32(mod, sec_end, &tp);
            if (ntypes >= 1U && tp < sec_end && mod[tp] == 0x60U) {
                tp++;
                n_params = read_uleb32(mod, sec_end, &tp);
            }
        } else if (sec_id == 10U) {
            uint32_t cp = pos;
            uint32_t nfuncs = read_uleb32(mod, sec_end, &cp);
            if (nfuncs < 1U) return -3;
            uint32_t body_len = read_uleb32(mod, sec_end, &cp);
            uint32_t body_end = cp + body_len;
            if (body_end > sec_end) return -4;

            uint32_t n_groups = read_uleb32(mod, body_end, &cp);
            uint32_t loc_idx  = n_params;
            uint32_t vmask    = 0U;
            for (uint32_t g = 0; g < n_groups && cp < body_end; ++g) {
                uint32_t cnt = read_uleb32(mod, body_end, &cp);
                if (cp >= body_end) return -5;
                uint8_t ty = mod[cp++];
                if (ty == 0x7BU) {
                    for (uint32_t k = 0; k < cnt && (loc_idx + k) < 32U; ++k) {
                        vmask |= (1U << (loc_idx + k));
                    }
                }
                loc_idx += cnt;
            }
            if (code_ptr_out)  *code_ptr_out  = mod + cp;
            if (code_len_out)  *code_len_out  = body_end - cp;
            if (vloc_mask_out) *vloc_mask_out = vmask;
            return (nfuncs == 1U) ? 0 : 1;
        }
        pos = sec_end;
    }
    return -6;
}

// ============================================================================
// 6. Hardware XIP Persistent Manifest Verification (`0x2040_0000` CHM5)
//    Note: Stage-0 BootROM probed JEDEC via MMIO before jumping to XIP, so
//    executing XIP firmware reads `0x580000` cleanly through XIP `0x2058_0000`
//    with ZERO MMIO CS# contention!
// ============================================================================
uint32_t spi_flash_read_jedec(void) {
    const volatile stage0_handoff_t *ho =
        (const volatile stage0_handoff_t *)(uintptr_t)STAGE0_HANDOFF_ADDR;
    if (ho->magic == STAGE0_HANDOFF_MAG) {
        return ho->jedec;
    }
    return 0U;
}

static void xip_copy_bytes(uint64_t xip_addr, uint8_t *dst, uint32_t len) {
    // 64-bit aligned XIP streaming reads maximize sequential SPI burst throughput!
    uint32_t n64 = len >> 3;
    const volatile uint64_t *src64 = (const volatile uint64_t *)(uintptr_t)xip_addr;
    for (uint32_t i = 0; i < n64; ++i) {
        uint64_t w = src64[i];
        uint32_t base = i << 3;
        dst[base + 0U] = (uint8_t)(w);
        dst[base + 1U] = (uint8_t)(w >> 8);
        dst[base + 2U] = (uint8_t)(w >> 16);
        dst[base + 3U] = (uint8_t)(w >> 24);
        dst[base + 4U] = (uint8_t)(w >> 32);
        dst[base + 5U] = (uint8_t)(w >> 40);
        dst[base + 6U] = (uint8_t)(w >> 48);
        dst[base + 7U] = (uint8_t)(w >> 56);
    }
    uint32_t rem = len & 7U;
    if (rem) {
        uint64_t w = src64[n64];
        uint32_t base = n64 << 3;
        for (uint32_t k = 0; k < rem; ++k) {
            dst[base + k] = (uint8_t)(w >> (k * 8U));
        }
    }
}

int spi_flash_check_and_load(uint32_t *jedec_out, uint32_t *len_out, uint32_t *crc_out) {
    uint32_t jedec = spi_flash_read_jedec();
    if (jedec_out) *jedec_out = jedec;

    uint8_t hdr[16];
    xip_copy_bytes(XIP_CHM5_ADDR, hdr, 16U);

    uint32_t magic = (uint32_t)hdr[0] | ((uint32_t)hdr[1] << 8) |
                     ((uint32_t)hdr[2] << 16) | ((uint32_t)hdr[3] << 24);
    uint32_t plen  = (uint32_t)hdr[4] | ((uint32_t)hdr[5] << 8) |
                     ((uint32_t)hdr[6] << 16) | ((uint32_t)hdr[7] << 24);
    uint32_t pcrc  = (uint32_t)hdr[8] | ((uint32_t)hdr[9] << 8) |
                     ((uint32_t)hdr[10] << 16) | ((uint32_t)hdr[11] << 24);

    if (magic != 0x354D4843U || plen == 0U || plen > 4096U) return 0;

    uint8_t *dst = (uint8_t *)(uintptr_t)DDR_WASM_SLOT_FLASH;
    xip_copy_bytes(XIP_CHM5_ADDR + 16ULL, dst, plen);
    uint32_t calc = sw_crc32c(dst, plen);
    if (len_out) *len_out = plen;
    if (crc_out) *crc_out = calc;

    if (calc != pcrc) return -1;
    fence_i();
    g_rtos.flash_wasm_pc = DDR_WASM_SLOT_FLASH;
    return 1;
}
