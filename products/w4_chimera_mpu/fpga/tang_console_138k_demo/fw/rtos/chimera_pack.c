// SPDX-License-Identifier: Apache-2.0
// R16 CRC-32C Chimera-Nano Pack Loader, Container Canary Guard, & Stage-0 SPI Flash Boot
#include "soc_regs.h"
#include "rtos.h"
#include "../wasm_3d/wasm_payloads.h"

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
// 2. R16 Phase-1 Castagnoli CRC-32C Pack Loader (with Tamper Negative Control)
// ============================================================================
int chimera_load_pack(int inject_tamper, uint32_t *out_fault, uint32_t *out_state) {
    // 1. PREVALIDATE (XCMD_STAGE_CTL=7, arg[1:0]=0, arg[35:4]=req_caps)
    csr_write(0x7C1, XCMD_STAGE_CTL | (0ULL << 8) | ((uint64_t)CHIMERA_PACK_REQ_CAPS << 12));
    chim_wait_pulse();

    // 2. BEGIN_LOAD (XCMD_STAGE_CTL=7, arg[1:0]=1) -> PACK_STAGED
    csr_write(0x7C1, XCMD_STAGE_CTL | (1ULL << 8));
    chim_wait_pulse();

    // 3. Stream all LUT & TPL entries into 2x 256x64 1RW SRAMs (hardware computes CRC-32C!)
    for (uint32_t i = 0; i < CHIMERA_PACK_ENTRIES; ++i) {
        uint64_t d = g_chimera_wasm_pack[i].data;
        if (inject_tamper && i == 5U) {
            d ^= 1ULL; // Flip 1 bit to test R16 tamper detection!
        }
        csr_write(0x7C2, ((uint64_t)g_chimera_wasm_pack[i].idx << 8) |
                         (uint64_t)g_chimera_wasm_pack[i].op);
        csr_write(0x7C3, d);
        chim_wait_pulse();
    }

    // 4. Write MANIFEST_LO (op=2: magic | req_caps<<32) & MANIFEST_HI (op=3: crc | wrcnt<<32)
    csr_write(0x7C2, 2ULL);
    csr_write(0x7C3, (uint64_t)CHIMERA_PACK_MAGIC | ((uint64_t)CHIMERA_PACK_REQ_CAPS << 32));
    chim_wait_pulse();

    csr_write(0x7C2, 3ULL);
    csr_write(0x7C3, (uint64_t)CHIMERA_PACK_CRC32C | ((uint64_t)CHIMERA_PACK_ENTRIES << 32));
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

// ============================================================================
// 3. Stage Wasm Binaries & Linear-Memory Scene Tables into DDR3
// ============================================================================
void chimera_stage_payloads(void) {
    // Load sine LUT + 3D meshes into Wasm Arena @ 0x4004_A000 (offset 0xA000)
    mem_copy_bytes(DDR_WASM_ARENA + 0xA000ULL, g_wasm_scene_tables, WASM_TABLES_LEN);

    // Stage Wasm functions at distinct 2 KiB-aligned DDR3 code slots
    mem_copy_bytes(DDR_WASM_SLOT_3D,   g_wasm_3d_code,       WASM_3D_CODE_LEN);
    mem_copy_bytes(DDR_WASM_SLOT_OOB,  g_wasm_attack_oob,    WASM_ATTACK_OOB_LEN);
    mem_copy_bytes(DDR_WASM_SLOT_WRAP, g_wasm_attack_wrap64, WASM_ATTACK_WRAP64_LEN);
    mem_copy_bytes(DDR_WASM_SLOT_DOS,  g_wasm_attack_dos,    WASM_ATTACK_DOS_LEN);
    fence_i();
}

// ============================================================================
// 4. Execute Sandboxed Wasm Container on Chimera-Nano Hardware
// ============================================================================
uint64_t chimera_run_wasm_3d(uint32_t ay, uint32_t ax, uint32_t scene, uint32_t style,
                             uint64_t *pixels_out, uint64_t *cycles_out) {
    // Configure 66-bit wrap-safe I08 linear-memory sandbox (64 KiB @ 0x4004_0000)
    csr_write(0x7C4, DDR_WASM_ARENA);
    csr_write(0x7C5, DDR_WASM_LIMIT);

    // Zero all 32 hardware locals, then set params 0..3
    for (uint64_t i = 0; i < 32; ++i) {
        csr_write(0x7C8, i);
        csr_write(0x7C9, 0ULL);
    }
    csr_write(0x7C8, 0ULL); csr_write(0x7C9, (uint64_t)ay);
    csr_write(0x7C8, 1ULL); csr_write(0x7C9, (uint64_t)ax);
    csr_write(0x7C8, 2ULL); csr_write(0x7C9, (uint64_t)scene);
    csr_write(0x7C8, 3ULL); csr_write(0x7C9, (uint64_t)style);

    // Mode word: mode_key=0 (native until mret), saved_mode_key=3 (Wasm guest),
    // cond_pop_op=0x0D (br_if pops cond), bit24=cstack_flush, bit25=ostack_flush!
    uint64_t mode_val = (3ULL << 8) | ((uint64_t)CHIMERA_COND_POP_OP << 16) |
                        (1ULL << 24) | (1ULL << 25);

    uint64_t c0 = csr_read(mcycle);
    uint64_t ret_val = 0;
    uint64_t cause = chimera_launch_guest_asm(g_rtos.flash_wasm_pc ? g_rtos.flash_wasm_pc : DDR_WASM_SLOT_3D,
                                              mode_val, WASM_RENDER_WDT, &ret_val);
    uint64_t c1 = csr_read(mcycle);
    if (pixels_out) *pixels_out = ret_val;
    if (cycles_out) *cycles_out = c1 - c0;
    return cause;
}

uint64_t chimera_run_attack_payload(uint64_t code_addr, uint64_t wdt_quota, uint64_t *tval_out) {
    csr_write(0x7C4, DDR_WASM_ARENA);
    csr_write(0x7C5, DDR_WASM_LIMIT);
    uint64_t mode_val = (3ULL << 8) | ((uint64_t)CHIMERA_COND_POP_OP << 16) |
                        (1ULL << 24) | (1ULL << 25);
    return chimera_launch_guest_asm(code_addr, mode_val, wdt_quota, tval_out);
}

// ============================================================================
// 5. Stage-0 SPI Flash Bootloader & Persistent Manifest Verification
// ============================================================================
static uint8_t spi_flash_xfer(uint8_t tx) {
    while (FLASH_STATUS & 1ULL) {}
    FLASH_TXRX = (uint64_t)tx;
    while (FLASH_STATUS & 1ULL) {}
    return (uint8_t)(FLASH_TXRX & 0xFFULL);
}

static void spi_flash_read(uint32_t addr24, uint8_t *dst, uint32_t len) {
    FLASH_CTRL = 1ULL | (2ULL << 8); // CS low, half_div=2
    spi_flash_xfer(0x03U);
    spi_flash_xfer((uint8_t)((addr24 >> 16) & 0xFFU));
    spi_flash_xfer((uint8_t)((addr24 >> 8)  & 0xFFU));
    spi_flash_xfer((uint8_t)(addr24 & 0xFFU));
    for (uint32_t i = 0; i < len; ++i) {
        dst[i] = spi_flash_xfer(0xFFU);
    }
    FLASH_CTRL = 0ULL | (2ULL << 8); // CS high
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

// Flash Manifest at offset 0x0040_0000 (4 MiB, right after ~3.5 MiB GW5AST-138B bitstream):
//   [0..3]  magic = 0x354D4843 ("CHM5" LE)
//   [4..7]  wasm_code_len
//   [8..11] wasm_code_crc32c
//   [12..15] flags / version
//   [16..]  raw Wasm 3D bytecode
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
        return 0; // Blank or unprogrammed SPI Flash -> clean BRAM fallback
    }

    uint8_t *dst = (uint8_t *)(uintptr_t)DDR_WASM_SLOT_FLASH;
    spi_flash_read(0x00400010U, dst, plen);
    uint32_t calc = sw_crc32c(dst, plen);
    if (len_out) *len_out = plen;
    if (crc_out) *crc_out = calc;

    if (calc != pcrc) {
        return -1; // Corrupt Flash image -> reject & fall back to BRAM!
    }
    fence_i();
    g_rtos.flash_wasm_pc = DDR_WASM_SLOT_FLASH;
    return 1; // Verified SPI Flash boot!
}
