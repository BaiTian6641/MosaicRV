// SPDX-License-Identifier: Apache-2.0
// R16 CRC-32C Chimera-Nano v3 Multi-ISA Pack Loader (Wasm+v128 & ARM Thumb-2),
// Runtime Pack Hot-Swap, Container Canary Guard, & Stage-0 SPI Flash Boot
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
    for (uint32_t i = 0; i < len; ++i) {
        dst[i] = src[i];
    }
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
    // 0. If a pack is already active, invalidate cleanly before hot-swapping!
    uint64_t cur_st = csr_read(0x7C1);
    if ((cur_st & 7ULL) != 0ULL) {
        csr_write(0x7C1, XCMD_INVALIDATE);
        chim_wait_pulse();
    }

    // 1. PREVALIDATE (XCMD_STAGE_CTL=7, arg[1:0]=0, arg[35:4]=req_caps)
    csr_write(0x7C1, XCMD_STAGE_CTL | (0ULL << 8) | ((uint64_t)req_caps << 12));
    chim_wait_pulse();

    // 2. BEGIN_LOAD (XCMD_STAGE_CTL=7, arg[1:0]=1) -> PACK_STAGED (flushes UOC!)
    csr_write(0x7C1, XCMD_STAGE_CTL | (1ULL << 8));
    chim_wait_pulse();

    // 3. Stream all LUT & TPL entries into 2x 256x64 1RW SRAMs (HW computes CRC-32C!)
    for (uint32_t i = 0; i < n_entries; ++i) {
        uint64_t d = entries[i].data;
        if (inject_tamper && i == 5U) {
            d ^= 1ULL;
        }
        csr_write(0x7C2, ((uint64_t)entries[i].idx << 8) | (uint64_t)entries[i].op);
        csr_write(0x7C3, d);
        chim_wait_pulse();
    }

    // 4. Write MANIFEST_LO (op=2) & MANIFEST_HI (op=3)
    csr_write(0x7C2, 2ULL);
    csr_write(0x7C3, (uint64_t)magic | ((uint64_t)req_caps << 32));
    chim_wait_pulse();

    csr_write(0x7C2, 3ULL);
    csr_write(0x7C3, (uint64_t)exp_crc | ((uint64_t)n_entries << 32));
    chim_wait_pulse();

    // 5. VALIDATE (hardware checks magic, caps, write count, AND streaming CRC-32C!)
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

    // 6. ACTIVATE -> PACK_ACTIVE (state == 3)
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
        // Clear then program pack-defined 256x16b vsubop_mem (`R01 == 0`)!
        for (uint32_t i = 0; i < 256U; ++i) {
            csr_write(0x7D1, (uint64_t)i << 16);
        }
        for (uint32_t i = 0; i < CHIMERA_VSUB_ENTRIES; ++i) {
            csr_write(0x7D1, ((uint64_t)g_chimera_wasm_vsub_tbl[i].subop << 16) |
                             (uint64_t)g_chimera_wasm_vsub_tbl[i].desc);
        }
        csr_write(0x7D2, 0ULL); // default: all locals scalar
        g_rtos.active_pack = PACK_WASM;
    }
    return rc;
}

int chimera_load_thumb2_pack(int inject_tamper, uint32_t *out_fault, uint32_t *out_state) {
    int rc = chimera_load_pack_raw(g_chimera_thumb2_pack, THUMB2_PACK_ENTRIES,
                                   THUMB2_PACK_MAGIC, THUMB2_PACK_REQ_CAPS,
                                   THUMB2_PACK_CRC32C, inject_tamper, out_fault, out_state);
    if (rc == 0) {
        // Program pack-defined 16x6b gsubop_tbl (`R01 == 0`) & return sentinel!
        for (uint32_t i = 0; i < 16U; ++i) {
            csr_write(0x7D0, ((uint64_t)i << 8) | (uint64_t)g_thumb2_gsubop_tbl[i]);
        }
        csr_write(0x7D3, 0xFFFFFFFEULL);
        g_rtos.active_pack = PACK_THUMB2;
    }
    return rc;
}

int chimera_ensure_pack(uint32_t want_pack) {
    if (g_rtos.active_pack == want_pack) {
        uint64_t st = csr_read(0x7C1);
        if ((st & 7ULL) == 3ULL) return 0;
    }
    uint32_t flt = 0, st = 0;
    if (want_pack == PACK_THUMB2) {
        return chimera_load_thumb2_pack(0, &flt, &st);
    }
    return chimera_load_pack(0, &flt, &st);
}

// ============================================================================
// 3. Stage Wasm Binaries & Linear-Memory Scene Tables into DDR3
// ============================================================================
void chimera_stage_payloads(void) {
    mem_copy_bytes(DDR_WASM_ARENA + 0xA000ULL, g_wasm_scene_tables, WASM_TABLES_LEN);
    mem_copy_bytes(DDR_WASM_SLOT_3D,   g_wasm_3d_code,         WASM_3D_CODE_LEN);
    mem_copy_bytes(DDR_WASM_SLOT_OOB,  g_wasm_attack_oob,      WASM_ATTACK_OOB_LEN);
    mem_copy_bytes(DDR_WASM_SLOT_WRAP, g_wasm_attack_wrap64,   WASM_ATTACK_WRAP64_LEN);
    mem_copy_bytes(DDR_WASM_SLOT_DOS,  g_wasm_attack_dos,      WASM_ATTACK_DOS_LEN);
    mem_copy_bytes(DDR_WASM_SLOT_V128, g_wasm_vec_v128_code,   WASM_VEC_V128_CODE_LEN);
    mem_copy_bytes(DDR_WASM_SLOT_VSCA, g_wasm_vec_scalar_code, WASM_VEC_SCALAR_LEN);
    mem_copy_bytes(DDR_WASM_SLOT_VOPS, g_wasm_vops_code,       WASM_VOPS_CODE_LEN);
    fence_i();
}

// ============================================================================
// 4. Execute Sandboxed Wasm (Scalar & v128) & ARM Thumb-2 Containers on HW
// ============================================================================
uint64_t chimera_run_wasm_func(uint64_t code_addr, uint32_t vloc_mask,
                               uint32_t argc, const uint32_t *args,
                               uint64_t wdt_quota, uint64_t *ret_out, uint64_t *cycles_out) {
    chimera_ensure_pack(PACK_WASM);
    csr_write(0x7C4, DDR_WASM_ARENA);
    csr_write(0x7C5, DDR_WASM_LIMIT);
    csr_write(0x7D2, (uint64_t)vloc_mask);

    for (uint64_t i = 0; i < 32ULL; ++i) {
        csr_write(0x7C8, i);
        csr_write(0x7C9, 0ULL);
    }
    for (uint32_t i = 0; i < argc && i < 8U; ++i) {
        csr_write(0x7C8, (uint64_t)i);
        csr_write(0x7C9, (uint64_t)args[i]);
    }

    // op_byte_sel=0 (bit 28=0), saved_mode_key=3, cond_pop_op=0x0D, flush cstack+ostack+vstack
    uint64_t mode_val = (3ULL << 8) | ((uint64_t)CHIMERA_COND_POP_OP << 16) |
                        (1ULL << 24) | (1ULL << 25);

    uint64_t c0 = csr_read(mcycle);
    uint64_t ret_val = 0;
    uint64_t cause = chimera_launch_guest_asm(code_addr, mode_val, wdt_quota, &ret_val);
    uint64_t c1 = csr_read(mcycle);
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
    csr_write(0x7D2, 0ULL);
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
    csr_write(0x7D3, 0xFFFFFFFEULL); // Return sentinel (matches LR=0xFFFFFFFF!)

    // Initialize guest architectural register bank R0..R15 in wlocals BSRAM
    for (uint64_t i = 0; i < 16ULL; ++i) {
        csr_write(0x7C8, i);
        csr_write(0x7C9, 0ULL);
    }
    csr_write(0x7C8, 0ULL);  csr_write(0x7C9, (uint64_t)r0);
    csr_write(0x7C8, 1ULL);  csr_write(0x7C9, (uint64_t)r1);
    csr_write(0x7C8, 2ULL);  csr_write(0x7C9, (uint64_t)r2);
    csr_write(0x7C8, 3ULL);  csr_write(0x7C9, (uint64_t)r3);
    csr_write(0x7C8, 13ULL); csr_write(0x7C9, (uint64_t)sp_init);
    csr_write(0x7C8, 14ULL); csr_write(0x7C9, 0xFFFFFFFFULL); // LR = sentinel | 1

    // bit 28 = 1 (chim_op_byte_sel=1: feed guest_bytes[15:8] as LUT index for 16-bit LE Thumb-2!),
    // saved_mode_key = 0x12 (Thumb-2 guest mode), bit 24/25 = flush cstack/ostack/flags!
    uint64_t mode_val = (0x12ULL << 8) | (0xFFULL << 16) |
                        (1ULL << 24) | (1ULL << 25) | (1ULL << 28);

    uint64_t c0 = csr_read(mcycle);
    uint64_t ret_val = 0;
    uint64_t cause = chimera_launch_guest_asm(code_addr, mode_val, wdt_quota, &ret_val);
    uint64_t c1 = csr_read(mcycle);
    if (r0_out)     *r0_out     = ret_val;
    if (cycles_out) *cycles_out = c1 - c0;
    return cause;
}

// ============================================================================
// 5. Minimal W3C `.wasm` Code-Section Extractor (for Dynamic UART Upload -> HW!)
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

        if (sec_id == 1U) { // Type section: read param count of type 0
            uint32_t tp = pos;
            uint32_t ntypes = read_uleb32(mod, sec_end, &tp);
            if (ntypes >= 1U && tp < sec_end && mod[tp] == 0x60U) {
                tp++;
                n_params = read_uleb32(mod, sec_end, &tp);
            }
        } else if (sec_id == 10U) { // Code section: extract function 0 body + v128 local mask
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
                if (ty == 0x7BU) { // v128 local group!
                    for (uint32_t k = 0; k < cnt && (loc_idx + k) < 32U; ++k) {
                        vmask |= (1U << (loc_idx + k));
                    }
                }
                loc_idx += cnt;
            }
            if (code_ptr_out)  *code_ptr_out  = mod + cp;
            if (code_len_out)  *code_len_out  = body_end - cp;
            if (vloc_mask_out) *vloc_mask_out = vmask;
            return (nfuncs == 1U) ? 0 : 1; // 0 = single-func (HW-ready), 1 = multi-func (use wasm3!)
        }
        pos = sec_end;
    }
    return -6;
}

// ============================================================================
// 6. Stage-0 SPI Flash Bootloader & Persistent Manifest Verification
// ============================================================================
static uint8_t spi_flash_xfer(uint8_t tx) {
    while (FLASH_STATUS & 1ULL) {}
    FLASH_TXRX = (uint64_t)tx;
    while (FLASH_STATUS & 1ULL) {}
    return (uint8_t)(FLASH_TXRX & 0xFFULL);
}

static void spi_flash_read(uint32_t addr24, uint8_t *dst, uint32_t len) {
    FLASH_CTRL = 1ULL | (2ULL << 8);
    spi_flash_xfer(0x03U);
    spi_flash_xfer((uint8_t)((addr24 >> 16) & 0xFFU));
    spi_flash_xfer((uint8_t)((addr24 >> 8)  & 0xFFU));
    spi_flash_xfer((uint8_t)(addr24 & 0xFFU));
    for (uint32_t i = 0; i < len; ++i) {
        dst[i] = spi_flash_xfer(0xFFU);
    }
    FLASH_CTRL = 0ULL | (2ULL << 8);
}

uint32_t spi_flash_read_jedec(void) {
    FLASH_CTRL = 1ULL | (2ULL << 8);
    spi_flash_xfer(0x9FU);
    uint32_t b0 = spi_flash_xfer(0xFFU);
    uint32_t b1 = spi_flash_xfer(0xFFU);
    uint32_t b2 = spi_flash_xfer(0xFFU);
    FLASH_CTRL = 0ULL | (2ULL << 8);
    return (b0 << 16) | (b1 << 8) | b2;
}

int spi_flash_check_and_load(uint32_t *jedec_out, uint32_t *len_out, uint32_t *crc_out) {
    uint32_t jedec = spi_flash_read_jedec();
    if (jedec_out) *jedec_out = jedec;

    uint8_t hdr[16];
    spi_flash_read(0x00400000U, hdr, 16U);

    uint32_t magic = (uint32_t)hdr[0] | ((uint32_t)hdr[1] << 8) |
                     ((uint32_t)hdr[2] << 16) | ((uint32_t)hdr[3] << 24);
    uint32_t plen  = (uint32_t)hdr[4] | ((uint32_t)hdr[5] << 8) |
                     ((uint32_t)hdr[6] << 16) | ((uint32_t)hdr[7] << 24);
    uint32_t pcrc  = (uint32_t)hdr[8] | ((uint32_t)hdr[9] << 8) |
                     ((uint32_t)hdr[10] << 16) | ((uint32_t)hdr[11] << 24);

    if (magic != 0x354D4843U || plen == 0U || plen > 4096U) {
        return 0;
    }

    uint8_t *dst = (uint8_t *)(uintptr_t)DDR_WASM_SLOT_FLASH;
    spi_flash_read(0x00400010U, dst, plen);
    uint32_t calc = sw_crc32c(dst, plen);
    if (len_out) *len_out = plen;
    if (crc_out) *crc_out = calc;

    if (calc != pcrc) {
        return -1;
    }
    fence_i();
    g_rtos.flash_wasm_pc = DDR_WASM_SLOT_FLASH;
    return 1;
}
