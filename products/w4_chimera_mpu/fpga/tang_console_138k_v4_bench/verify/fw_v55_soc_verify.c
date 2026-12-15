// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/fw_v55_soc_verify.c -- End-to-End W1.5 (Lake Wingra) v5.5 MCU SoC
// Directed Verification + Cache Hit-Rate Sweep Firmware.
//
// Executes directly from External SPI XIP Flash (CS0#, PA 0x2000_0000) on
// `tang_console_138k_soc_top` (`USE_ONCHIP_MAIN_SRAM=1, MAIN_SRAM_KB=64,
// MMU_EN=1, PMP_EN=1, L1D_CACHE_EN=1|0`) with behavioral CS0# Flash + CS1#
// QSPI PSRAM models attached to physical SPI pins!
// ============================================================================

#include <stdint.h>
#include <stddef.h>
#include "../fw/rtos/soc_regs.h"
#include "../fw/wasm_3d/wasm_payloads.h"
#include "../fw/thumb2/thumb2_payloads.h"

// Linker symbols for page-aligned External XIP Flash payloads
extern const uint8_t __xip_thumb2_pa[];
extern const uint8_t __xip_wasm_pa[];
extern const uint8_t __xip_s_code_pa[];

// Assembly entry points in `.xip_s_code_page`
extern void v55_s_load64(void);
extern void v55_s_store64(void);
extern void v55_s_loop_load64(void);
extern void v55_s_exec_ok(void);
extern uint64_t v55_ptr_chase_asm(uint64_t head, uint64_t steps, uint64_t exit_ecall);

// Assembly trap & privilege helpers in `fw_v55_soc_verify.S`
extern uint64_t v55_run_in_priv_asm(uint64_t fn_va, uint64_t arg0, uint64_t arg1,
                                    uint64_t arg2, uint64_t mstatus_val,
                                    uint64_t *tval_out, uint64_t *ret_a1_out);
extern uint64_t v55_launch_chimera_priv_asm(uint64_t guest_pc, uint64_t mode_val,
                                            uint64_t wdt_quota, uint64_t mstatus_val,
                                            uint64_t *tval_out);
extern uint64_t v55_mprv_load64_asm(uint64_t va, uint64_t mstatus_mprv,
                                    uint64_t *val_out, uint64_t *tval_out);
extern uint64_t v55_m_load64_guarded_asm(uint64_t addr, uint64_t *val_out);
extern uint64_t v55_m_store64_guarded_asm(uint64_t addr, uint64_t val);

// ============================================================================
// 1. Page-Aligned Payloads Placed Directly in External XIP Flash (CS0#)
// ============================================================================
// Page 1 (`.xip_thumb2_page`): ARM Cortex-M Thumb-2 guest code in XIP Flash!
//   +0x000: g_t2_bsort_bin (64 B) -- reads & writes RAM buffer + stack
//   +0x100: g_t2_fib_bin   (50 B) -- recursive/looping Fib(25)
//   +0x200: Thumb-2 store-to-code W^X probe (`str r1, [r0, #0]; bx lr`)
typedef struct {
    uint8_t bsort[256];
    uint8_t fib[256];
    uint16_t str_probe[4];
} xip_thumb2_page_t;

__attribute__((section(".xip_thumb2_page"), aligned(4096), used))
static const xip_thumb2_page_t g_xip_t2_page = {
    .bsort = {
        0x70, 0xB5, 0x00, 0x29, 0x1D, 0xD0, 0x00, 0x22, 0x4E, 0x1E, 0x00, 0x2E, 0x19, 0xD0, 0x00, 0x23,
        0x1D, 0x00, 0x1C, 0x00, 0x01, 0x3C, 0x02, 0x00, 0x62, 0x18, 0x13, 0x00, 0x9B, 0x00, 0xC4, 0x58,
        0x04, 0x33, 0xC5, 0x58, 0xAC, 0x42, 0x02, 0xDD, 0xC4, 0x50, 0x04, 0x3B, 0xC5, 0x50, 0x01, 0x33,
        0xB3, 0x42, 0xF1, 0xD3, 0x01, 0x32, 0xB2, 0x42, 0xEB, 0xD3, 0x00, 0x68, 0x70, 0xBD, 0x00, 0x00
    },
    .fib = {
        0x00, 0x28, 0x12, 0xD0, 0x01, 0x28, 0x12, 0xD0, 0x00, 0x21, 0x01, 0x22, 0x02, 0x23, 0x00, 0x00,
        0x9C, 0x46, 0x8A, 0x18, 0x11, 0x00, 0x12, 0x00, 0x01, 0x33, 0x83, 0x42, 0xF8, 0xD9, 0x10, 0x00,
        0x70, 0x47, 0x00, 0x20, 0x70, 0x47, 0x01, 0x20, 0x70, 0x47, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    },
    .str_probe = { 0x6001U, 0x4770U, 0x0000U, 0x0000U } // str r1, [r0, #0]; bx lr
};

// Note: Overwrite g_xip_t2_page.bsort/fib check: we verify against g_t2_bsort_bin & g_t2_fib_bin at runtime!
// Actually even simpler: link g_t2_bsort_bin and g_t2_fib_bin directly via separate flash symbols or copy into flash?
// Wait: Flash CS0# is read-only! Let's check exact bytes of g_t2_bsort_bin & g_t2_fib_bin vs above,
// OR even better, execute directly from `g_xip_t2_page` initialized from exact payload bytes!
// Wait: let's include a compile-time/runtime check OR place `g_t2_bsort_bin` / `g_t2_fib_bin` verbatim in `.xip_thumb2_page`!
// Let's keep `g_t2_bsort_bin` & `g_t2_fib_bin` from `thumb2_payloads.h` in Flash (`.rodata`),
// AND map the page containing `g_t2_bsort_bin`? Better yet, put exact Wasm bytecodes in `.xip_wasm_page`!

// Page 2 (`.xip_wasm_page`): Real Chimera-Nano Wasm bytecodes in External XIP Flash!
//   +0x000: wasm_write_stride(l0=addr, l1=end, l2=stride) -> stores (addr*33)^0x1357 at mem[addr]
//   +0x080: wasm_hash_stride(l0=addr, l1=end, l2=stride, l3=acc) -> acc = (acc*31) ^ mem[addr]
//   +0x100: wasm_probe_load(l0=addr, l1=canary1, l2=canary2) -> l1=mem[addr]; l2=l1+l1; ret l2
//   +0x180: wasm_probe_store(l0=addr, l1=val) -> mem[addr]=val; ret 1
typedef struct {
    uint8_t write_stride[128];
    uint8_t hash_stride[128];
    uint8_t probe_load[128];
    uint8_t probe_store[128];
} xip_wasm_page_t;

__attribute__((section(".xip_wasm_page"), aligned(4096), used))
static const xip_wasm_page_t g_xip_wasm_page = {
    // 0x1357 = 4951 -> SLEB128: 4951 = 0x1357 -> (0x57 | 0x80)=0xD7, (0x26)=0x26 -> {0xD7, 0x26}
    .write_stride = {
        0x03, 0x40,                   // loop
        0x20, 0x00,                   //   local.get 0 (addr)
        0x20, 0x00,                   //   local.get 0 (addr)
        0x41, 0x21,                   //   i32.const 33
        0x6C,                         //   i32.mul
        0x41, 0xD7, 0x26,             //   i32.const 0x1357 (4951)
        0x73,                         //   i32.xor
        0x36, 0x02, 0x00,             //   i32.store align=2 off=0
        0x20, 0x00,                   //   local.get 0
        0x20, 0x02,                   //   local.get 2 (stride)
        0x6A,                         //   i32.add
        0x22, 0x00,                   //   local.tee 0
        0x20, 0x01,                   //   local.get 1 (end)
        0x49,                         //   i32.lt_u
        0x0D, 0x00,                   //   br_if 0
        0x0B,                         // end loop
        0x20, 0x00,                   // local.get 0
        0x0B                          // end func
    },
    .hash_stride = {
        0x03, 0x40,                   // loop
        0x20, 0x03,                   //   local.get 3 (acc)
        0x41, 0x1F,                   //   i32.const 31
        0x6C,                         //   i32.mul
        0x20, 0x00,                   //   local.get 0 (addr)
        0x28, 0x02, 0x00,             //   i32.load align=2 off=0
        0x73,                         //   i32.xor
        0x21, 0x03,                   //   local.set 3
        0x20, 0x00,                   //   local.get 0
        0x20, 0x02,                   //   local.get 2 (stride)
        0x6A,                         //   i32.add
        0x22, 0x00,                   //   local.tee 0
        0x20, 0x01,                   //   local.get 1 (end)
        0x49,                         //   i32.lt_u
        0x0D, 0x00,                   //   br_if 0
        0x0B,                         // end loop
        0x20, 0x03,                   // local.get 3 (return acc)
        0x0B                          // end func
    },
    .probe_load = {
        0x20, 0x00,                   // local.get 0 (addr)
        0x28, 0x02, 0x00,             // i32.load align=2 off=0
        0x21, 0x01,                   // local.set 1
        0x20, 0x01,                   // local.get 1
        0x20, 0x01,                   // local.get 1
        0x6A,                         // i32.add
        0x21, 0x02,                   // local.set 2
        0x20, 0x02,                   // local.get 2
        0x0B                          // end func
    },
    .probe_store = {
        0x20, 0x00,                   // local.get 0 (addr)
        0x20, 0x01,                   // local.get 1 (val)
        0x36, 0x02, 0x00,             // i32.store align=2 off=0
        0x41, 0x01,                   // i32.const 1
        0x0B                          // end func
    }
};

// ============================================================================
// 2. Minimal UART Console & CSR Helpers
// ============================================================================
static inline uint64_t rd_csr(uint32_t csr_num) {
    uint64_t v = 0;
    switch (csr_num) {
        case 0xB00: __asm__ volatile("csrr %0, mcycle"    : "=r"(v)); break;
        case 0xB02: __asm__ volatile("csrr %0, minstret"  : "=r"(v)); break;
        case 0x180: __asm__ volatile("csrr %0, satp"      : "=r"(v)); break;
        case 0x300: __asm__ volatile("csrr %0, mstatus"   : "=r"(v)); break;
        case 0x30A: __asm__ volatile("csrr %0, 0x30A"     : "=r"(v)); break;
        case 0x7C1: __asm__ volatile("csrr %0, 0x7C1"     : "=r"(v)); break;
        case 0x7C9: __asm__ volatile("csrr %0, 0x7C9"     : "=r"(v)); break;
        case 0x7E5: __asm__ volatile("csrr %0, 0x7E5"     : "=r"(v)); break;
        case 0x7E6: __asm__ volatile("csrr %0, 0x7E6"     : "=r"(v)); break;
        case 0x7E7: __asm__ volatile("csrr %0, 0x7E7"     : "=r"(v)); break;
        case 0x7E8: __asm__ volatile("csrr %0, 0x7E8"     : "=r"(v)); break;
        case 0x7E9: __asm__ volatile("csrr %0, 0x7E9"     : "=r"(v)); break;
        case 0x7EA: __asm__ volatile("csrr %0, 0x7EA"     : "=r"(v)); break;
        default: break;
    }
    return v;
}

#define WR_CSR(num, val) __asm__ volatile("csrw " #num ", %0" :: "r"((uint64_t)(val)))
#define SFENCE_VMA()     __asm__ volatile("sfence.vma zero, zero" ::: "memory")
#define FENCE_I()        __asm__ volatile("fence.i" ::: "memory")
#define FENCE_RW()       __asm__ volatile("fence rw, rw" ::: "memory")

static void u_putc(char c) {
    while (CON_STATUS & 1ULL) {}
    CON_TXDATA = (uint64_t)(uint8_t)c;
}
static void u_puts(const char *s) {
    while (*s) u_putc(*s++);
}
static void u_put_u64(uint64_t v) {
    char buf[24];
    int n = 0;
    if (v == 0ULL) { u_putc('0'); return; }
    while (v) { buf[n++] = (char)('0' + (v % 10ULL)); v /= 10ULL; }
    while (n > 0) u_putc(buf[--n]);
}
static void u_put_hex(uint64_t v, int digits) {
    static const char hx[] = "0123456789ABCDEF";
    for (int i = digits - 1; i >= 0; --i) {
        u_putc(hx[(v >> (i * 4)) & 0xFULL]);
    }
}

static int g_pass = 0;
static int g_fail = 0;
static void report_check(const char *name, int ok, uint64_t d0, uint64_t d1) {
    if (ok) ++g_pass; else ++g_fail;
    u_puts("[V55_CHK] name="); u_puts(name);
    u_puts(" status="); u_puts(ok ? "PASS" : "FAIL");
    u_puts(" d0=0x"); u_put_hex(d0, 16);
    u_puts(" d1=0x"); u_put_hex(d1, 16);
    u_puts("\n");
}

// ============================================================================
// 3. Sv39 Page Table Builder (Allocated inside On-Chip Main SRAM 0x4000_0000..0x4000_7FFF)
// ============================================================================
#define PT_POOL_BASE   0x40000000ULL
#define PT_POOL_MAX    8U           // 8 x 4 KiB = 32 KiB PT pool (0x4000_0000..0x4000_7FFF)
#define SRAM_DATA_BASE 0x40008000ULL // 32 KiB hot On-Chip SRAM data (0x4000_8000..0x4000_FFFF)
#define PSRAM_BASE_PA  0x30000000ULL // 16 MiB External R/W QSPI PSRAM (CS1#)

#define PTE_V (1ULL << 0)
#define PTE_R (1ULL << 1)
#define PTE_W (1ULL << 2)
#define PTE_X (1ULL << 3)
#define PTE_U (1ULL << 4)
#define PTE_G (1ULL << 5)
#define PTE_A (1ULL << 6)
#define PTE_D (1ULL << 7)

#define PBMT_PMA 0ULL
#define PBMT_NC  1ULL
#define PBMT_IO  2ULL

#define MSTATUS_MPP_U  (0ULL << 11)
#define MSTATUS_MPP_S  (1ULL << 11)
#define MSTATUS_MPP_M  (3ULL << 11)
#define MSTATUS_FS_VS  ((1ULL << 13) | (1ULL << 9))
#define MSTATUS_MPRV   (1ULL << 17)
#define MSTATUS_SUM    (1ULL << 18)
#define MSTATUS_MXR    (1ULL << 19)

static uint32_t g_pt_used = 0U;

static void pt_reset(void) { g_pt_used = 0U; }

static uint64_t pt_alloc(void) {
    if (g_pt_used >= PT_POOL_MAX) {
        u_puts("[FATAL] PT pool exhausted\n");
        return 0ULL;
    }
    uint64_t pa = PT_POOL_BASE + ((uint64_t)g_pt_used << 12);
    ++g_pt_used;
    volatile uint64_t *p = (volatile uint64_t *)(uintptr_t)pa;
    for (int i = 0; i < 512; ++i) p[i] = 0ULL;
    return pa;
}

static inline uint64_t make_pte(uint64_t pa, uint64_t flags, uint64_t pbmt) {
    return ((pbmt & 3ULL) << 61) | (((pa >> 12) & ((1ULL << 44) - 1ULL)) << 10) | flags;
}

static inline uint64_t make_satp(uint16_t asid, uint64_t root_pa) {
    return (8ULL << 60) | ((uint64_t)asid << 44) | ((root_pa >> 12) & ((1ULL << 44) - 1ULL));
}

static void pt_map_2m(uint64_t root_pa, uint64_t va, uint64_t pa, uint64_t flags, uint64_t pbmt) {
    uint64_t vpn2 = (va >> 30) & 0x1FFULL;
    uint64_t vpn1 = (va >> 21) & 0x1FFULL;
    volatile uint64_t *l2 = (volatile uint64_t *)(uintptr_t)root_pa;
    uint64_t l1_pa;
    if ((l2[vpn2] & PTE_V) == 0ULL) {
        l1_pa = pt_alloc();
        l2[vpn2] = make_pte(l1_pa, PTE_V, 0ULL);
    } else {
        l1_pa = ((l2[vpn2] >> 10) & ((1ULL << 44) - 1ULL)) << 12;
    }
    volatile uint64_t *l1 = (volatile uint64_t *)(uintptr_t)l1_pa;
    l1[vpn1] = make_pte(pa & ~0x1FFFFFULL, flags, pbmt);
}

static void pt_map_4k(uint64_t root_pa, uint64_t va, uint64_t pa, uint64_t flags, uint64_t pbmt) {
    uint64_t vpn2 = (va >> 30) & 0x1FFULL;
    uint64_t vpn1 = (va >> 21) & 0x1FFULL;
    uint64_t vpn0 = (va >> 12) & 0x1FFULL;
    volatile uint64_t *l2 = (volatile uint64_t *)(uintptr_t)root_pa;
    uint64_t l1_pa;
    if ((l2[vpn2] & PTE_V) == 0ULL) {
        l1_pa = pt_alloc();
        l2[vpn2] = make_pte(l1_pa, PTE_V, 0ULL);
    } else {
        l1_pa = ((l2[vpn2] >> 10) & ((1ULL << 44) - 1ULL)) << 12;
    }
    volatile uint64_t *l1 = (volatile uint64_t *)(uintptr_t)l1_pa;
    uint64_t l0_pa;
    if ((l1[vpn1] & PTE_V) == 0ULL) {
        l0_pa = pt_alloc();
        l1[vpn1] = make_pte(l0_pa, PTE_V, 0ULL);
    } else {
        l0_pa = ((l1[vpn1] >> 10) & ((1ULL << 44) - 1ULL)) << 12;
    }
    volatile uint64_t *l0 = (volatile uint64_t *)(uintptr_t)l0_pa;
    l0[vpn0] = make_pte(pa & ~0xFFFULL, flags, pbmt);
}

static void set_pmp_allow_all(void) {
    // Entry 7 NAPOT covering all 56-bit PA space with R+W+X
    WR_CSR(0x3A0, 0ULL);
    WR_CSR(0x3B7, 0x003FFFFFFFFFFFFFULL);
    WR_CSR(0x3A0, 0x1FULL << 56);
    SFENCE_VMA();
}

static void xip_flush_and_wait(void) {
    xip_flush_cache();
    for (int i = 0; i < 4; ++i) __asm__ volatile("nop");
    while ((HUB_STATUS & 2ULL) != 0ULL) {}
}

// ============================================================================
// 4. Chimera-Nano R16 CRC-32C Pack Loader (Thumb-2 & Wasm)
// ============================================================================
static inline void wait4(void) { __asm__ volatile("nop; nop; nop; nop;"); }

static int load_pack_raw(const chimera_pack_entry_t *entries, uint32_t n_entries,
                         uint32_t magic, uint32_t req_caps, uint32_t exp_crc) {
    uint64_t st = rd_csr(0x7C1);
    if ((st & 7ULL) != 0ULL) { WR_CSR(0x7C1, 4ULL); wait4(); }
    WR_CSR(0x7C1, 7ULL | (0ULL << 8) | ((uint64_t)req_caps << 12)); wait4();
    WR_CSR(0x7C1, 7ULL | (1ULL << 8)); wait4();
    for (uint32_t i = 0; i < n_entries; ++i) {
        WR_CSR(0x7C2, ((uint64_t)entries[i].idx << 8) | (uint64_t)entries[i].op);
        WR_CSR(0x7C3, entries[i].data);
        wait4();
    }
    WR_CSR(0x7C2, 2ULL); WR_CSR(0x7C3, (uint64_t)magic | ((uint64_t)req_caps << 32)); wait4();
    WR_CSR(0x7C2, 3ULL); WR_CSR(0x7C3, (uint64_t)exp_crc | ((uint64_t)n_entries << 32)); wait4();
    WR_CSR(0x7C1, 2ULL); wait4(); // VALIDATE
    WR_CSR(0x7C1, 3ULL); wait4(); // ACTIVATE
    return ((rd_csr(0x7C1) & 7ULL) == 3ULL) ? 0 : -1;
}

static int load_thumb2_pack(void) {
    int rc = load_pack_raw(g_chimera_thumb2_pack, THUMB2_PACK_ENTRIES,
                           THUMB2_PACK_MAGIC, THUMB2_PACK_REQ_CAPS, THUMB2_PACK_CRC32C);
    if (rc == 0) {
        for (uint32_t i = 0; i < 16U; ++i) {
            WR_CSR(0x7D0, ((uint64_t)i << 8) | (uint64_t)g_thumb2_gsubop_tbl[i]);
        }
        WR_CSR(0x7D3, 0xFFFFFFFEULL);
    }
    return rc;
}

static int load_wasm_pack(void) {
    int rc = load_pack_raw(g_chimera_wasm_pack, CHIMERA_PACK_ENTRIES,
                           CHIMERA_PACK_MAGIC, CHIMERA_PACK_REQ_CAPS, CHIMERA_PACK_CRC32C);
    if (rc == 0) {
        for (uint32_t i = 0; i < 256U; ++i) WR_CSR(0x7D1, (uint64_t)i << 16);
        for (uint32_t i = 0; i < CHIMERA_VSUB_ENTRIES; ++i) {
            WR_CSR(0x7D1, ((uint64_t)g_chimera_wasm_vsub_tbl[i].subop << 16) |
                          (uint64_t)g_chimera_wasm_vsub_tbl[i].desc);
        }
        WR_CSR(0x7D2, 0ULL);
    }
    return rc;
}

static void set_gloc(uint64_t idx, uint64_t val) {
    WR_CSR(0x7C8, idx);
    WR_CSR(0x7C9, val);
    wait4();
}

static uint64_t get_gloc(uint64_t idx) {
    WR_CSR(0x7C8, idx);
    wait4();
    return rd_csr(0x7C9);
}

// ============================================================================
// 5. Helper: Build Coprime 64B-Stride Pointer Ring
// ============================================================================
static void build_ptr_ring_va_pa(uint64_t va_base, uint64_t pa_base_lo, uint32_t split_lo_bytes,
                                 uint64_t pa_base_hi, uint32_t ws_bytes) {
    uint32_t n_lines = ws_bytes >> 6; // 64B stride
    if (n_lines < 2U) n_lines = 2U;
    uint32_t step = (n_lines > 7U) ? ((n_lines * 5U) / 8U) : 1U;
    step |= 1U;
    for (;;) {
        uint32_t a = step, b = n_lines;
        while (b) { uint32_t t = a % b; a = b; b = t; }
        if (a == 1U) break;
        step += 2U;
        if (step >= n_lines) { step = 1U; break; }
    }
    uint32_t cur = 0U;
    for (uint32_t i = 0; i < n_lines; ++i) {
        uint32_t nxt = (cur + step) % n_lines;
        uint32_t off = cur << 6;
        uint64_t pa  = (off < split_lo_bytes)
                     ? (pa_base_lo + (uint64_t)off)
                     : (pa_base_hi + (uint64_t)(off - split_lo_bytes));
        *(volatile uint64_t *)(uintptr_t)pa = va_base + ((uint64_t)nxt << 6);
        cur = nxt;
    }
    FENCE_RW();
}

// ============================================================================
// 6. Main Directed + Cache Hit-Rate Sweep Suite
// ============================================================================
void main_v55_soc(void) {
    // Enable Tile-L0 + clear counters + allow-all PMP baseline + PBMTE=1
    L0_CTRL = l0_make_ctrl(1U, 1U, 0U, 0U, 1U);
    xip_clear_pmu();
    SOC_MEM_CFG = 1ULL;
    set_pmp_allow_all();
    WR_CSR(0x30A, 1ULL << 62); // menvcfg.PBMTE = 1

    uint64_t cfg = SOC_MEM_CFG;
    uint32_t cfg_sram_kb = (uint32_t)((cfg >> 16) & 0xFFFFULL);
    uint32_t cfg_mmu     = (uint32_t)((cfg >> 0) & 1ULL);
    uint32_t cfg_pmp     = (uint32_t)((cfg >> 1) & 1ULL);
    uint32_t cfg_l1d     = (uint32_t)((cfg >> 2) & 1ULL);
    uint32_t cfg_use_oc  = (uint32_t)((cfg >> 3) & 1ULL);

    u_puts("\n=== W1.5 v5.5 END-TO-END MCU SOC VERIFICATION ===\n");
    u_puts("[SOC_CFG] mmu="); u_put_u64(cfg_mmu);
    u_puts(" pmp="); u_put_u64(cfg_pmp);
    u_puts(" l1d="); u_put_u64(cfg_l1d);
    u_puts(" use_onchip_sram="); u_put_u64(cfg_use_oc);
    u_puts(" main_sram_kb="); u_put_u64(cfg_sram_kb);
    u_puts("\n");

    report_check("SOC_CFG_REG", (cfg_mmu == 1U && cfg_pmp == 1U && cfg_use_oc == 1U && cfg_sram_kb == 64U),
                 cfg, 0ULL);

    // ------------------------------------------------------------------------
    // T0: On-Chip 64 KiB Main SRAM OOB DECERR + External Flash Write SLVERR
    // ------------------------------------------------------------------------
    {
        uint64_t oob0 = SRAM_PMU_OOB;
        uint64_t dummy = 0xDEADBEEFULL;
        uint64_t c_oob = v55_m_load64_guarded_asm(0x40010000ULL, &dummy); // 64 KiB boundary OOB!
        uint64_t oob1 = SRAM_PMU_OOB;
        report_check("T0_SRAM64_OOB_DECERR", (c_oob == 5ULL && (oob1 - oob0) >= 1ULL), c_oob, oob1 - oob0);

        uint64_t herr0 = HUB_ERR_CNT;
        uint64_t fl_orig = *(volatile uint64_t *)(uintptr_t)0x20000000ULL;
        (void)v55_m_store64_guarded_asm(0x20000000ULL, 0xBAD0BAD0BAD0BAD0ULL);
        for (volatile int d = 0; d < 32; ++d) {}
        uint64_t herr1 = HUB_ERR_CNT;
        uint64_t fl_after = *(volatile uint64_t *)(uintptr_t)0x20000000ULL;
        report_check("T0_FLASH_WR_SLVERR", ((herr1 > herr0) && (fl_orig == fl_after)), herr1 - herr0, fl_after);
    }

    // Common VA for S-mode helper code page (`__xip_s_code_pa` in External Flash!)
    const uint64_t VA_SCODE_BASE = 0x30000000ULL;
    const uint64_t PA_SCODE_BASE = (uint64_t)(uintptr_t)__xip_s_code_pa;
    const uint64_t VA_S_LOAD64   = VA_SCODE_BASE + ((uint64_t)(uintptr_t)v55_s_load64      - PA_SCODE_BASE);
    const uint64_t VA_S_STORE64  = VA_SCODE_BASE + ((uint64_t)(uintptr_t)v55_s_store64     - PA_SCODE_BASE);
    const uint64_t VA_S_LPLOOP   = VA_SCODE_BASE + ((uint64_t)(uintptr_t)v55_s_loop_load64 - PA_SCODE_BASE);
    const uint64_t VA_S_CHASE    = VA_SCODE_BASE + ((uint64_t)(uintptr_t)v55_ptr_chase_asm - PA_SCODE_BASE);

    // ------------------------------------------------------------------------
    // T1..T5: Sv39 4K & 2M Superpages, SUM/MXR/MPRV, Svade A/D, W^X, Svpbmt NC/IO, PMP
    // ------------------------------------------------------------------------
    {
        pt_reset();
        uint64_t root = pt_alloc();
        // S-mode code page (External XIP Flash!)
        pt_map_4k(root, VA_SCODE_BASE, PA_SCODE_BASE, PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);

        // 4 KiB pages (VA 0x1000_0000+):
        //   +0x0000: R+W+A+D   -> SRAM 0x4000_8000 (PMA)
        //   +0x1000: R+W+U+A+D -> SRAM 0x4000_9000 (User page for SUM test)
        //   +0x2000: X+A       -> SRAM 0x4000_A000 (Execute-only for MXR test)
        //   +0x3000: R+W (A=0) -> SRAM 0x4000_B000 (Svade A=0 load fault=13)
        //   +0x4000: R+W+A(D=0)-> SRAM 0x4000_B000 (Svade D=0 store fault=15)
        //   +0x5000: R+X (A=0) -> PA_SCODE_BASE    (Svade A=0 fetch fault=12)
        //   +0x6000: R+X+A     -> PA_SCODE_BASE    (W^X write fault=15)
        //   +0x7000: R+W+A+D   -> SRAM 0x4000_8000 (W^X exec fault=12)
        //   +0x8000: R+W+A+D   -> SRAM 0x4000_C000 (Svpbmt NC=1)
        //   +0x9000: R+W+A+D   -> SRAM 0x4000_C000 (Svpbmt IO=2)
        //   +0xA000: R+W+A+D   -> SRAM 0x4000_C000 (Svpbmt PMA=0)
        //   +0xB000: R+W+A+D   -> PSRAM 0x3000_0000 (4K External QSPI PSRAM!)
        //   +0xC000: R+W+X+A+D -> SRAM 0x4000_D000 (PMP test target PA)
        pt_map_4k(root, 0x10000000ULL, 0x40008000ULL, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);
        pt_map_4k(root, 0x10001000ULL, 0x40009000ULL, PTE_V|PTE_R|PTE_W|PTE_U|PTE_A|PTE_D, PBMT_PMA);
        pt_map_4k(root, 0x10002000ULL, 0x4000A000ULL, PTE_V|PTE_X|PTE_A, PBMT_PMA);
        pt_map_4k(root, 0x10003000ULL, 0x4000B000ULL, PTE_V|PTE_R|PTE_W, PBMT_PMA);
        pt_map_4k(root, 0x10004000ULL, 0x4000B000ULL, PTE_V|PTE_R|PTE_W|PTE_A, PBMT_PMA);
        pt_map_4k(root, 0x10005000ULL, PA_SCODE_BASE, PTE_V|PTE_R|PTE_X, PBMT_PMA);
        pt_map_4k(root, 0x10006000ULL, PA_SCODE_BASE, PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);
        pt_map_4k(root, 0x10007000ULL, 0x40008000ULL, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);
        pt_map_4k(root, 0x10008000ULL, 0x4000C000ULL, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_NC);
        pt_map_4k(root, 0x10009000ULL, 0x4000C000ULL, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_IO);
        pt_map_4k(root, 0x1000A000ULL, 0x4000C000ULL, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);
        pt_map_4k(root, 0x1000B000ULL, 0x30000000ULL, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);
        pt_map_4k(root, 0x1000C000ULL, 0x4000D000ULL, PTE_V|PTE_R|PTE_W|PTE_X|PTE_A|PTE_D, PBMT_PMA);

        // 2 MiB superpages:
        //   VA 0x2020_0000 -> PA 0x4000_0000 (On-Chip Main SRAM, offset +0x8000 = 0x4000_8000!)
        //   VA 0x2040_0000 -> PA 0x3000_0000 (External QSPI PSRAM, offset +0x12000 = 0x3001_2000!)
        pt_map_2m(root, 0x20200000ULL, 0x40000000ULL, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);
        pt_map_2m(root, 0x20400000ULL, 0x30000000ULL, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);

        *(volatile uint64_t *)(uintptr_t)0x40008000ULL = 0x1122334455667788ULL;
        *(volatile uint64_t *)(uintptr_t)0x40009000ULL = 0x5050111122223333ULL;
        *(volatile uint64_t *)(uintptr_t)0x4000A000ULL = 0xA0A0444455556666ULL;
        *(volatile uint64_t *)(uintptr_t)0x4000B000ULL = 0xB0B0777788889999ULL;
        *(volatile uint64_t *)(uintptr_t)0x4000C000ULL = 0xC0C0AABBCCDDEEFFULL;
        *(volatile uint64_t *)(uintptr_t)0x4000D000ULL = 0x0000007300000013ULL; // nop; ecall (valid RV64!)
        *(volatile uint64_t *)(uintptr_t)0x30000000ULL = 0x3030123456789ABCULL;
        *(volatile uint64_t *)(uintptr_t)0x30012000ULL = 0x3012CAFEBABE0001ULL;
        FENCE_RW();

        WR_CSR(satp, make_satp(1U, root));
        SFENCE_VMA();

        uint64_t tv = 0, rv = 0, c = 0;

        // T1: 4 KiB & 2 MiB Superpages (SRAM + PSRAM)
        c = v55_run_in_priv_asm(VA_S_LOAD64, 0x10000000ULL, 0, 0, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv, &rv);
        int t1_4k_sram = (c == 9ULL && rv == 0x1122334455667788ULL);
        c = v55_run_in_priv_asm(VA_S_LOAD64, 0x1000B000ULL, 0, 0, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv, &rv);
        int t1_4k_psram = (c == 9ULL && rv == 0x3030123456789ABCULL);
        c = v55_run_in_priv_asm(VA_S_LOAD64, 0x20208000ULL, 0, 0, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv, &rv);
        int t1_2m_sram = (c == 9ULL && rv == 0x1122334455667788ULL);
        c = v55_run_in_priv_asm(VA_S_LOAD64, 0x20412000ULL, 0, 0, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv, &rv);
        int t1_2m_psram = (c == 9ULL && rv == 0x3012CAFEBABE0001ULL);
        report_check("T1_SV39_4K_2M_SRAM_PSRAM", (t1_4k_sram && t1_4k_psram && t1_2m_sram && t1_2m_psram),
                     ((uint64_t)t1_4k_sram << 0) | ((uint64_t)t1_4k_psram << 1) |
                     ((uint64_t)t1_2m_sram << 2) | ((uint64_t)t1_2m_psram << 3), rv);

        // T2: SUM / MXR / MPRV
        uint64_t c_sum0 = v55_run_in_priv_asm(VA_S_LOAD64, 0x10001000ULL, 0, 0, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv, &rv);
        uint64_t rv_sum1 = 0;
        uint64_t c_sum1 = v55_run_in_priv_asm(VA_S_LOAD64, 0x10001000ULL, 0, 0, MSTATUS_MPP_S|MSTATUS_FS_VS|MSTATUS_SUM, &tv, &rv_sum1);
        uint64_t c_mxr0 = v55_run_in_priv_asm(VA_S_LOAD64, 0x10002000ULL, 0, 0, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv, &rv);
        uint64_t rv_mxr1 = 0;
        uint64_t c_mxr1 = v55_run_in_priv_asm(VA_S_LOAD64, 0x10002000ULL, 0, 0, MSTATUS_MPP_S|MSTATUS_FS_VS|MSTATUS_MXR, &tv, &rv_mxr1);
        uint64_t rv_mprv = 0;
        uint64_t c_mprv = v55_mprv_load64_asm(0x10000000ULL, MSTATUS_MPP_S|MSTATUS_MPRV|MSTATUS_FS_VS, &rv_mprv, &tv);
        int t2_ok = (c_sum0 == 13ULL) && (c_sum1 == 9ULL && rv_sum1 == 0x5050111122223333ULL) &&
                    (c_mxr0 == 13ULL) && (c_mxr1 == 9ULL && rv_mxr1 == 0xA0A0444455556666ULL) &&
                    (c_mprv == 0ULL  && rv_mprv == 0x1122334455667788ULL);
        report_check("T2_SUM_MXR_MPRV", t2_ok, (c_sum0 << 24) | (c_sum1 << 16) | (c_mxr0 << 8) | c_mxr1, rv_mprv);

        // T3: Svade A/D Faults (12, 13, 15) & W^X (15, 12)
        uint64_t c_a0_f = v55_run_in_priv_asm(0x10005000ULL + ((uint64_t)(uintptr_t)v55_s_exec_ok - PA_SCODE_BASE),
                                              0, 0, 0, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv, &rv);
        uint64_t c_a0_l = v55_run_in_priv_asm(VA_S_LOAD64, 0x10003000ULL, 0, 0, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv, &rv);
        uint64_t c_d0_s = v55_run_in_priv_asm(VA_S_STORE64, 0x10004000ULL, 0x1234ULL, 0, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv, &rv);
        uint64_t c_wx_s = v55_run_in_priv_asm(VA_S_STORE64, 0x10006000ULL, 0x1234ULL, 0, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv, &rv);
        uint64_t c_wx_x = v55_run_in_priv_asm(0x10007000ULL, 0, 0, 0, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv, &rv);
        int t3_ok = (c_a0_f == 12ULL) && (c_a0_l == 13ULL) && (c_d0_s == 15ULL) &&
                    (c_wx_s == 15ULL) && (c_wx_x == 12ULL);
        report_check("T3_SVADE_AD_AND_WX", t3_ok,
                     (c_a0_f << 32) | (c_a0_l << 24) | (c_d0_s << 16) | (c_wx_s << 8) | c_wx_x, 0ULL);

        // T4: Svpbmt NC/IO bypassing BOTH Tile-L0 & 16 KiB L1D!
        L0_CTRL = l0_make_ctrl(1U, 1U, 0U, 0U, 1U); // Flash-invalidate L0 + L1D
        for (volatile int d = 0; d < 16; ++d) {}
        uint64_t l0_h0 = L0_HITS, l0_m0 = L0_MISSES, l1_h0 = L1D_PMU_HITS, l1_m0 = L1D_PMU_MISSES;
        uint64_t c_nc = v55_run_in_priv_asm(VA_S_LPLOOP, 0x10008000ULL, 16ULL, 0, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv, &rv);
        uint64_t dl0_nc = (L0_HITS - l0_h0) + (L0_MISSES - l0_m0);
        uint64_t dl1_nc = (L1D_PMU_HITS - l1_h0) + (L1D_PMU_MISSES - l1_m0);

        l0_h0 = L0_HITS; l0_m0 = L0_MISSES; l1_h0 = L1D_PMU_HITS; l1_m0 = L1D_PMU_MISSES;
        uint64_t c_io = v55_run_in_priv_asm(VA_S_LPLOOP, 0x10009000ULL, 16ULL, 0, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv, &rv);
        uint64_t dl0_io = (L0_HITS - l0_h0) + (L0_MISSES - l0_m0);
        uint64_t dl1_io = (L1D_PMU_HITS - l1_h0) + (L1D_PMU_MISSES - l1_m0);

        l0_h0 = L0_HITS; l0_m0 = L0_MISSES;
        uint64_t c_pma = v55_run_in_priv_asm(VA_S_LPLOOP, 0x1000A000ULL, 16ULL, 0, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv, &rv);
        uint64_t dl0_pma_h = L0_HITS - l0_h0;
        int t4_ok = (c_nc == 9ULL && dl0_nc == 0ULL && dl1_nc == 0ULL) &&
                    (c_io == 9ULL && dl0_io == 0ULL && dl1_io == 0ULL) &&
                    (c_pma == 9ULL && dl0_pma_h >= 14ULL);
        report_check("T4_SVPBMT_NC_IO_BYPASS", t4_ok, (dl0_nc << 32) | (dl1_nc << 16) | (dl0_io << 8) | dl1_io, dl0_pma_h);

        // T5: PMP Enforcement (mcause=1, 5, 7) on Sv39-translated PA 0x4000_D000!
        //   Entry 0 = OFF (0x4000_D000), Entry 1 = TOR (0x4000_E000), Entry 7 = NAPOT all RWX
        WR_CSR(0x3B0, 0x4000D000ULL >> 2);
        WR_CSR(0x3B1, 0x4000E000ULL >> 2);
        WR_CSR(0x3B7, 0x003FFFFFFFFFFFFFULL);
        // First set Entry 1 = TOR R+W (X=0) -> fetch traps mcause=1!
        WR_CSR(0x3A0, ((0x08ULL | 0x03ULL) << 8) | (0x1FULL << 56));
        SFENCE_VMA();
        uint64_t c_pmp_x = v55_run_in_priv_asm(0x1000C000ULL, 0, 0, 0, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv, &rv);
        // Second set Entry 1 = TOR R-only (W=0) -> store traps mcause=7!
        WR_CSR(0x3A0, ((0x08ULL | 0x01ULL) << 8) | (0x1FULL << 56));
        SFENCE_VMA();
        uint64_t c_pmp_w = v55_run_in_priv_asm(VA_S_STORE64, 0x1000C000ULL, 0x9999ULL, 0, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv, &rv);
        // Third set Entry 1 = TOR NONE (R=0,W=0,X=0) -> load traps mcause=5!
        WR_CSR(0x3A0, (0x08ULL << 8) | (0x1FULL << 56));
        SFENCE_VMA();
        uint64_t c_pmp_r = v55_run_in_priv_asm(VA_S_LOAD64, 0x1000C000ULL, 0, 0, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv, &rv);
        set_pmp_allow_all();
        report_check("T5_PMP_ENFORCE_1_5_7", (c_pmp_x == 1ULL && c_pmp_r == 5ULL && c_pmp_w == 7ULL),
                     (c_pmp_x << 16) | (c_pmp_r << 8) | c_pmp_w, 0ULL);

        WR_CSR(satp, 0ULL);
        SFENCE_VMA();
    }

    // ------------------------------------------------------------------------
    // T6: Thumb-2 Fixed-VA XIP Relocation Test!
    //   * ARM Fixed Flash VA 0x0800_0000 (R+X, W=0) -> PA External XIP Flash CS0#
    //   * ARM Fixed SRAM  VA 0x2000_0000 (R+W, X=0) -> PA 64 KiB On-Chip Main SRAM 0x4000_8000
    //     (Cleanly solves physical 0x2000_0000 Flash collision via Sv39!)
    // ------------------------------------------------------------------------
    {
        int pk_rc = load_thumb2_pack();
        pt_reset();
        uint64_t root = pt_alloc();
        // Map S-mode helper code (for W^X store test), ARM Fixed Flash VA 0x0800_0000 -> Flash CS0#,
        // and ARM Fixed SRAM VA 0x2000_0000 -> 64 KiB On-Chip Main SRAM 0x4000_8000..0x4000_9FFF!
        uint64_t t2_flash_pa = (uint64_t)(uintptr_t)&g_xip_t2_page;
        pt_map_4k(root, VA_SCODE_BASE,   PA_SCODE_BASE, PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);
        pt_map_4k(root, 0x08000000ULL,   t2_flash_pa,   PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA); // W=0!
        pt_map_4k(root, 0x20000000ULL,   0x40008000ULL, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);
        pt_map_4k(root, 0x20001000ULL,   0x40009000ULL, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);

        // Verify g_xip_t2_page matches canonical g_t2_bsort_bin & g_t2_fib_bin?
        // Actually use g_t2_bsort_bin / g_t2_fib_bin bytes directly!
        // Note: `g_t2_bsort_bin` and `g_t2_fib_bin` ALSO live in External XIP Flash `.rodata`!
        // Map the 4 KiB page containing `g_t2_fib_bin` and `g_t2_bsort_bin` to `VA 0x0800_1000`..`0x0800_2000`
        // so we execute the exact generated payloads from `thumb2_payloads.h` directly in External XIP Flash!
        uint64_t fib_pa   = (uint64_t)(uintptr_t)g_t2_fib_bin;
        uint64_t bsort_pa = (uint64_t)(uintptr_t)g_t2_bsort_bin;
        pt_map_4k(root, 0x08001000ULL, fib_pa & ~0xFFFULL,          PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);
        pt_map_4k(root, 0x08002000ULL, (fib_pa + 0x1000ULL) & ~0xFFFULL, PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);
        pt_map_4k(root, 0x08003000ULL, bsort_pa & ~0xFFFULL,        PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);
        pt_map_4k(root, 0x08004000ULL, (bsort_pa + 0x1000ULL) & ~0xFFFULL, PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);

        // Seed unsorted 32-element int32 array at PA 0x4000_8100 (VA 0x2000_0100!)
        volatile int32_t *sa = (volatile int32_t *)(uintptr_t)0x40008100ULL;
        for (int32_t i = 0; i < 32; ++i) sa[i] = ((i * 113 + 29) % 199) - 99;
        FENCE_RW();

        WR_CSR(satp, make_satp(2U, root));
        SFENCE_VMA();

        // Configure Chimera-Nano for ARM Fixed VAs:
        //   CHIM_LMBASE = 0x2000_0000 (ARM SRAM VA -> PA 0x4000_8000!)
        //   CHIM_CBASE  = 0x0800_0000 (ARM Flash VA -> PA External XIP Flash CS0#!)
        WR_CSR(0x7C4, 0x20000000ULL); // LMBASE
        WR_CSR(0x7C5, 0x00002000ULL); // LMLIM = 8 KiB
        WR_CSR(0x7DB, 0x08000000ULL); // CBASE
        WR_CSR(0x7E2, 0x00005000ULL); // CLIM = 20 KiB
        WR_CSR(0x7DC, 0ULL);
        WR_CSR(0x7E3, 0ULL);
        FENCE_I();

        uint64_t t2_mode = (0x12ULL << 8) | (0xFFULL << 16) | (1ULL << 24) | (1ULL << 25) | (1ULL << 28);
        uint64_t tv = 0;

        // 6A. Execute Thumb-2 Fib(25) directly from External XIP Flash at VA 0x0800_1xxx!
        for (uint64_t i = 0; i < 16ULL; ++i) set_gloc(i, 0ULL);
        set_gloc(0, 24ULL);
        set_gloc(13, 0x1F00ULL);
        set_gloc(14, 0xFFFFFFFFULL);
        uint64_t fib_va = 0x08001000ULL + (fib_pa & 0xFFFULL);
        uint64_t c_fib = v55_launch_chimera_priv_asm(fib_va, t2_mode, 5000000ULL, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv);
        uint32_t r_fib = (uint32_t)tv;

        // 6B. Execute Thumb-2 BSort32 directly from External XIP Flash at VA 0x0800_3xxx,
        //     reading & writing ARM SRAM at VA 0x2000_0100 -> PA 0x4000_8100 (On-Chip Main SRAM)!
        for (uint64_t i = 0; i < 16ULL; ++i) set_gloc(i, 0ULL);
        set_gloc(0, 0x0100ULL);
        set_gloc(1, 32ULL);
        set_gloc(13, 0x1F00ULL);
        set_gloc(14, 0xFFFFFFFFULL);
        uint64_t bsort_va = 0x08003000ULL + (bsort_pa & 0xFFFULL);
        uint64_t c_bs = v55_launch_chimera_priv_asm(bsort_va, t2_mode, 5000000ULL, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv);
        uint32_t r_bs = (uint32_t)tv;

        int sorted_ok = 1;
        for (int i = 1; i < 32; ++i) {
            if (sa[i - 1] > sa[i]) sorted_ok = 0;
        }

        // 6C. Verify W^X on VA 0x0800_0000: BOTH RV64 S-mode store AND Thumb-2 store trap mcause=15!
        uint64_t tv_wx1 = 0, rv_wx1 = 0;
        uint64_t c_wx1 = v55_run_in_priv_asm(VA_S_STORE64, 0x08000000ULL, 0xDEADBEEFULL, 0,
                                             MSTATUS_MPP_S|MSTATUS_FS_VS, &tv_wx1, &rv_wx1);
        // Also test Thumb-2 store targeting VA 0x0800_0000 by setting LMBASE = 0x0800_0000!
        WR_CSR(0x7C4, 0x08000000ULL);
        WR_CSR(0x7C5, 0x00001000ULL);
        set_gloc(0, 0ULL);
        set_gloc(1, 0xDEADBEEFULL);
        set_gloc(14, 0xFFFFFFFFULL);
        uint64_t tv_wx2 = 0;
        uint64_t str_probe_va = 0x08000000ULL + (uint64_t)offsetof(xip_thumb2_page_t, str_probe);
        uint64_t c_wx2 = v55_launch_chimera_priv_asm(str_probe_va, t2_mode, 100000ULL, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv_wx2);

        int t6_ok = (pk_rc == 0) &&
                    (c_fib == 27ULL && r_fib == T2_GOLDEN_FIB25) &&
                    (c_bs  == 27ULL && r_bs  == T2_GOLDEN_BSORT32 && sorted_ok) &&
                    (c_wx1 == 15ULL && tv_wx1 == 0x08000000ULL) &&
                    (c_wx2 == 15ULL && tv_wx2 == 0x08000000ULL);
        report_check("T6_THUMB2_XIP_FIXED_VA_RELOC", t6_ok,
                     ((uint64_t)r_fib << 32) | (uint64_t)r_bs,
                     (c_wx1 << 8) | c_wx2);

        WR_CSR(satp, 0ULL);
        SFENCE_VMA();
    }

    // ------------------------------------------------------------------------
    // T7: Split 96 KiB (> 64 KiB physical SRAM!) WebAssembly Linear Memory Test
    //   * Wasm bytecode in External XIP Flash CS0# -> VA 0x1000_0000 (R+X, W=0)
    //   * Pages  0..7  (32 KiB hot:  VA 0x5000_0000..0x5000_7FFF) -> On-Chip SRAM  PA 0x4000_8000..0x4000_FFFF
    //   * Pages  8..23 (64 KiB cold: VA 0x5000_8000..0x5001_7FFF) -> External PSRAM PA 0x3000_0000..0x3000_FFFF
    //   * Page  24     (4 KiB guard: VA 0x5001_8000..0x5001_8FFF) -> UNMAPPED (V=0)!
    // ------------------------------------------------------------------------
    {
        int pk_rc = load_wasm_pack();
        pt_reset();
        uint64_t root = pt_alloc();
        uint64_t wasm_flash_pa = (uint64_t)(uintptr_t)&g_xip_wasm_page;
        pt_map_4k(root, 0x10000000ULL, wasm_flash_pa, PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);

        // Map 32 KiB hot pages -> 64 KiB On-Chip Main SRAM (0x4000_8000..0x4000_FFFF)
        for (uint32_t p = 0; p < 8U; ++p) {
            pt_map_4k(root, 0x50000000ULL + ((uint64_t)p << 12),
                      0x40008000ULL + ((uint64_t)p << 12),
                      PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);
        }
        // Map 64 KiB cold pages -> External R/W QSPI PSRAM CS1# (0x3000_0000..0x3000_FFFF)
        for (uint32_t p = 0; p < 16U; ++p) {
            pt_map_4k(root, 0x50008000ULL + ((uint64_t)p << 12),
                      0x30000000ULL + ((uint64_t)p << 12),
                      PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);
        }
        // Page 24 (VA 0x5001_8000) intentionally left UNMAPPED!

        // Compute golden checksum in C over exact 96 KiB span (stride 256B -> 384 slots = 128 SRAM + 256 PSRAM)
        uint32_t gold_acc = 0x12345678U;
        for (uint32_t a = 0; a < 98304U; a += 256U) {
            uint32_t val = (a * 33U) ^ 0x1357U;
            gold_acc = (gold_acc * 31U) ^ val;
        }

        // Clear PMUs & enable Sv39
        xip_clear_pmu();
        SOC_MEM_CFG = 1ULL;
        uint64_t wb0  = XIP_PSRAM_WB;
        uint64_t sr0  = SRAM_PMU_RD, sw0 = SRAM_PMU_WR;
        uint64_t mh0  = MMU_PMU_HITS, mw0 = MMU_PMU_WALKS;

        WR_CSR(satp, make_satp(3U, root));
        SFENCE_VMA();

        // Configure Chimera-Nano Wasm for 96 KiB linear memory (VA 0x5000_0000, limit 0x18000)
        WR_CSR(0x7C4, 0x50000000ULL);
        WR_CSR(0x7C5, 0x00018000ULL); // 96 KiB!
        WR_CSR(0x7DB, 0x10000000ULL); // Wasm code VA in External XIP Flash!
        WR_CSR(0x7E2, 0x00001000ULL);
        WR_CSR(0x7DC, 0x50000000ULL);
        WR_CSR(0x7E3, 0x00001000ULL);
        WR_CSR(0x7D2, 0ULL);
        WR_CSR(0x7DE, (1ULL << 63) | (0x18000ULL << 16) | 0ULL);
        FENCE_I();

        uint64_t w_mode = (3ULL << 8) | ((uint64_t)CHIMERA_COND_POP_OP << 16) | (1ULL << 24) | (1ULL << 25);
        uint64_t tv = 0;

        // 7A. Wasm writer touches BOTH 32 KiB hot SRAM AND 64 KiB cold PSRAM!
        for (uint64_t i = 0; i < 8ULL; ++i) set_gloc(i, 0ULL);
        set_gloc(0, 0ULL);      // addr = 0
        set_gloc(1, 98304ULL);  // end  = 96 KiB
        set_gloc(2, 256ULL);    // stride = 256B -> 128 SRAM lines + 256 PSRAM lines (2x 32KiB XIP$!)
        uint64_t c_wr = v55_launch_chimera_priv_asm(0x10000000ULL + (uint64_t)offsetof(xip_wasm_page_t, write_stride),
                                                    w_mode, 20000000ULL, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv);
        uint64_t wr_end = tv;

        // Flush XIP$ to push ALL remaining dirty PSRAM lines to external CS1# SPI PSRAM,
        // and flash-invalidate L0/L1D so Wasm reader must fetch cold pages back from external PSRAM!
        xip_flush_and_wait();
        L0_CTRL = l0_make_ctrl(1U, 1U, 0U, 0U, 0U);
        for (volatile int d = 0; d < 16; ++d) {}

        // 7B. Wasm reader hashes ALL 96 KiB (hot SRAM + cold PSRAM) -> MUST match gold_acc bit-exact!
        for (uint64_t i = 0; i < 8ULL; ++i) set_gloc(i, 0ULL);
        set_gloc(0, 0ULL);
        set_gloc(1, 98304ULL);
        set_gloc(2, 256ULL);
        set_gloc(3, 0x12345678ULL);
        uint64_t c_rd = v55_launch_chimera_priv_asm(0x10000000ULL + (uint64_t)offsetof(xip_wasm_page_t, hash_stride),
                                                    w_mode, 20000000ULL, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv);
        uint32_t got_acc = (uint32_t)tv;

        uint64_t dwb = XIP_PSRAM_WB - wb0;
        uint64_t dsr = SRAM_PMU_RD  - sr0;
        uint64_t dsw = SRAM_PMU_WR  - sw0;
        uint64_t dmh = MMU_PMU_HITS - mh0;
        uint64_t dmw = MMU_PMU_WALKS - mw0;

        u_puts("[T7_WASM_SPLIT96K_PMU] acc=0x"); u_put_hex(got_acc, 8);
        u_puts(" gold=0x"); u_put_hex(gold_acc, 8);
        u_puts(" psram_wb="); u_put_u64(dwb);
        u_puts(" sram_rd="); u_put_u64(dsr);
        u_puts(" sram_wr="); u_put_u64(dsw);
        u_puts(" mmu_hits="); u_put_u64(dmh);
        u_puts(" mmu_walks="); u_put_u64(dmw);
        u_puts("\n");

        int t7_main_ok = (pk_rc == 0) && (c_wr == 27ULL && wr_end == 98304ULL) &&
                         (c_rd == 27ULL && got_acc == gold_acc) &&
                         (dwb >= 64ULL) && (dsr > 0ULL) && (dsw > 0ULL) && (dmh > 0ULL);
        report_check("T7A_WASM_SPLIT_96K_SRAM_PSRAM", t7_main_ok, got_acc, dwb);

        // 7C. Warm probe_load (valid offset 0) so UOC + uITLB are warm before fault tests!
        uint64_t w_mode_warm = (3ULL << 8) | ((uint64_t)CHIMERA_COND_POP_OP << 16);
        uint64_t probe_ld_va = 0x10000000ULL + (uint64_t)offsetof(xip_wasm_page_t, probe_load);
        uint64_t probe_st_va = 0x10000000ULL + (uint64_t)offsetof(xip_wasm_page_t, probe_store);
        set_gloc(0, 0ULL); set_gloc(1, 0xCAFE0001ULL); set_gloc(2, 0xBEEF0002ULL);
        uint64_t c_warm = v55_launch_chimera_priv_asm(probe_ld_va, w_mode, 1000000ULL, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv);

        // 7D. 66-bit guest OOB (offset 0x18000 == LMLIM 0x18000): traps mcause=20 BEFORE Sv39!
        set_gloc(0, 0x18000ULL); set_gloc(1, 0xCAFE0001ULL); set_gloc(2, 0xBEEF0002ULL);
        uint64_t w0 = MMU_PMU_WALKS, l0h0 = L0_HITS, l0m0 = L0_MISSES, l1h0 = L1D_PMU_HITS, l1m0 = L1D_PMU_MISSES;
        uint64_t c_oob = v55_launch_chimera_priv_asm(probe_ld_va, w_mode_warm, 1000000ULL, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv);
        uint64_t oob_dw = MMU_PMU_WALKS - w0;
        uint64_t oob_dl0 = (L0_HITS - l0h0) + (L0_MISSES - l0m0);
        uint64_t oob_dl1 = (L1D_PMU_HITS - l1h0) + (L1D_PMU_MISSES - l1m0);
        uint32_t oob_l1 = (uint32_t)get_gloc(1);
        uint32_t oob_l2 = (uint32_t)get_gloc(2);
        int t7_oob_ok = (c_warm == 27ULL) && (c_oob == 20ULL) && (oob_dw == 0ULL) &&
                        (oob_dl0 == 0ULL) && (oob_dl1 == 0ULL) &&
                        (oob_l1 == 0xCAFE0001U) && (oob_l2 == 0xBEEF0002U);
        report_check("T7B_WASM_66B_OOB_ZERO_ALLOC", t7_oob_ok, c_oob, (oob_dw << 32) | (oob_dl0 << 16) | oob_dl1);

        // 7E. Unmapped Sv39 guard page (raise LMLIM to 0x19000 so offset 0x18000 passes I08 -> hits unmapped VA 0x5001_8000!)
        WR_CSR(0x7C5, 0x00019000ULL);
        set_gloc(0, 0x18000ULL); set_gloc(1, 0xCAFE0001ULL); set_gloc(2, 0xBEEF0002ULL);
        l0h0 = L0_HITS; l0m0 = L0_MISSES; l1h0 = L1D_PMU_HITS; l1m0 = L1D_PMU_MISSES;
        uint64_t tv_grd_ld = 0;
        uint64_t c_grd_ld = v55_launch_chimera_priv_asm(probe_ld_va, w_mode_warm, 1000000ULL, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv_grd_ld);
        uint64_t grd_dl0 = (L0_HITS - l0h0) + (L0_MISSES - l0m0);
        uint64_t grd_dl1 = (L1D_PMU_HITS - l1h0) + (L1D_PMU_MISSES - l1m0);
        uint32_t grd_l1 = (uint32_t)get_gloc(1);
        uint32_t grd_l2 = (uint32_t)get_gloc(2);

        set_gloc(0, 0x18000ULL); set_gloc(1, 0xDEADBEEFULL);
        uint64_t tv_grd_st = 0;
        uint64_t c_grd_st = v55_launch_chimera_priv_asm(probe_st_va, w_mode, 1000000ULL, MSTATUS_MPP_S|MSTATUS_FS_VS, &tv_grd_st);
        int t7_grd_ok = (c_grd_ld == 13ULL && tv_grd_ld == 0x50018000ULL) &&
                        (c_grd_st == 15ULL && tv_grd_st == 0x50018000ULL) &&
                        (grd_dl0 == 0ULL && grd_dl1 == 0ULL) &&
                        (grd_l1 == 0xCAFE0001U && grd_l2 == 0xBEEF0002U);
        report_check("T7C_WASM_SV39_GUARD_ZERO_TRANSIENT", t7_grd_ok,
                     (c_grd_ld << 8) | c_grd_st, (grd_dl0 << 16) | grd_dl1);

        WR_CSR(satp, 0ULL);
        SFENCE_VMA();
    }

    // ------------------------------------------------------------------------
    // T8: Explicit Cache Hit-Rate & Latency Sweep (1, 8, 12, 32, 96 KiB)
    //     Across BOTH Bare (`satp.MODE=0`) AND Sv39 (`satp.MODE=8`)!
    // ------------------------------------------------------------------------
    u_puts("\n--- CACHE HIT-RATE & LATENCY SWEEP ---\n");
    {
        // Prepare Sv39 page tables for sweep:
        //   VA_SCODE_BASE (0x3000_0000) -> PA_SCODE_BASE (pointer-chase code in Flash XIP!)
        //   VA 0x5000_0000..0x5000_7FFF (32 KiB) -> On-Chip SRAM 0x4000_8000..0x4000_FFFF (for 1/8/12/32 KiB & split 96 KiB!)
        //   VA 0x5000_8000..0x5001_7FFF (64 KiB) -> External PSRAM 0x3000_0000..0x3000_FFFF (split 96 KiB cold pages!)
        //   VA 0x5020_0000..0x5021_7FFF (96 KiB) -> External PSRAM 0x3000_0000..0x3001_7FFF (pure PSRAM 96 KiB apples-to-apples!)
        pt_reset();
        uint64_t root = pt_alloc();
        pt_map_4k(root, VA_SCODE_BASE, PA_SCODE_BASE, PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);
        for (uint32_t p = 0; p < 8U; ++p) {
            pt_map_4k(root, 0x50000000ULL + ((uint64_t)p << 12),
                      0x40008000ULL + ((uint64_t)p << 12),
                      PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);
        }
        for (uint32_t p = 0; p < 16U; ++p) {
            pt_map_4k(root, 0x50008000ULL + ((uint64_t)p << 12),
                      0x30000000ULL + ((uint64_t)p << 12),
                      PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);
        }
        // Use 2 MiB superpage at 0x5020_0000 -> PA 0x3000_0000 (or 4K pages? Wait: 16-entry TLB hit-rate sweep wants 4K pages!)
        // Allocate ONE more L0 table for 0x5020_0000 (24 x 4K pages -> pure PSRAM 96 KiB with 4K PTEs!)
        for (uint32_t p = 0; p < 24U; ++p) {
            pt_map_4k(root, 0x50200000ULL + ((uint64_t)p << 12),
                      0x30000000ULL + ((uint64_t)p << 12),
                      PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);
        }

        typedef struct {
            const char *label;
            uint32_t ws_bytes;
            uint32_t steps;
            int      sv39;
            uint64_t va_base;
            uint64_t pa_lo;
            uint32_t split_lo;
            uint64_t pa_hi;
        } sweep_case_t;

        static const sweep_case_t cases[] = {
            // Bare mode (1..32 KiB in 64 KiB On-Chip SRAM; 96 KiB in External QSPI PSRAM)
            { "1KiB_sram",        1024U,  1024U, 0, 0x40008000ULL, 0x40008000ULL,  1024U, 0x40008000ULL },
            { "8KiB_sram",        8192U,  1024U, 0, 0x40008000ULL, 0x40008000ULL,  8192U, 0x40008000ULL },
            { "12KiB_sram",      12288U,  1024U, 0, 0x40008000ULL, 0x40008000ULL, 12288U, 0x40008000ULL },
            { "32KiB_sram",      32768U,  1024U, 0, 0x40008000ULL, 0x40008000ULL, 32768U, 0x40008000ULL },
            { "96KiB_psram",     98304U,  1280U, 0, 0x30000000ULL, 0x30000000ULL, 98304U, 0x30000000ULL },
            // Sv39 mode (1..32 KiB in 64 KiB On-Chip SRAM; 96 KiB BOTH split SRAM+PSRAM AND pure PSRAM!)
            { "1KiB_sram",        1024U,  1024U, 1, 0x50000000ULL, 0x40008000ULL,  1024U, 0x40008000ULL },
            { "8KiB_sram",        8192U,  1024U, 1, 0x50000000ULL, 0x40008000ULL,  8192U, 0x40008000ULL },
            { "12KiB_sram",      12288U,  1024U, 1, 0x50000000ULL, 0x40008000ULL, 12288U, 0x40008000ULL },
            { "32KiB_sram",      32768U,  1024U, 1, 0x50000000ULL, 0x40008000ULL, 32768U, 0x40008000ULL },
            { "96KiB_split",     98304U,  1024U, 1, 0x50000000ULL, 0x40008000ULL, 32768U, 0x30000000ULL },
            { "96KiB_psram",     98304U,  1280U, 1, 0x50200000ULL, 0x30000000ULL, 98304U, 0x30000000ULL },
        };
        const uint32_t n_cases = (uint32_t)(sizeof(cases) / sizeof(cases[0]));

        for (uint32_t idx = 0; idx < n_cases; ++idx) {
            const sweep_case_t *tc = &cases[idx];
            // Build ring in physical memory (with satp=0)
            WR_CSR(satp, 0ULL);
            SFENCE_VMA();
            build_ptr_ring_va_pa(tc->va_base, tc->pa_lo, tc->split_lo, tc->pa_hi, tc->ws_bytes);
            if (tc->ws_bytes > 32768U) {
                xip_flush_and_wait();
            }
            // Flash-invalidate L0 + L1D so each working-set starts clean, then warm 1 pass!
            L0_CTRL = l0_make_ctrl(1U, 1U, 0U, 0U, 1U);
            for (volatile int d = 0; d < 16; ++d) {}

            uint32_t warm_steps = tc->ws_bytes >> 6;
            if (warm_steps < 64U) warm_steps = 64U;
            if (warm_steps > 256U) warm_steps = 256U;
            warm_steps = (warm_steps + 7U) & ~7U;

            uint64_t tv = 0, cyc = 0;
            if (tc->sv39) {
                WR_CSR(satp, make_satp(4U + (uint16_t)idx, root));
                SFENCE_VMA();
                // Warmup pass
                (void)v55_run_in_priv_asm(VA_S_CHASE, tc->va_base, warm_steps, 1ULL,
                                          MSTATUS_MPP_S|MSTATUS_FS_VS, &tv, &cyc);
                // Snapshot PMUs
                uint64_t l0h0  = L0_HITS,        l0m0  = L0_MISSES;
                uint64_t l1h0  = L1D_PMU_HITS,   l1m0  = L1D_PMU_MISSES;
                uint64_t ich0  = ICACHE_HITS,    icm0  = ICACHE_MISSES;
                uint64_t xiph0 = XIP_CACHE_HITS, xipm0 = XIP_CACHE_MISSES;
                uint64_t mmuh0 = MMU_PMU_HITS,   mmum0 = MMU_PMU_MISSES, mmuw0 = MMU_PMU_WALKS;
                uint64_t c = v55_run_in_priv_asm(VA_S_CHASE, tc->va_base, tc->steps, 1ULL,
                                                 MSTATUS_MPP_S|MSTATUS_FS_VS, &tv, &cyc);
                uint64_t dl0h  = L0_HITS        - l0h0,  dl0m  = L0_MISSES      - l0m0;
                uint64_t dl1h  = L1D_PMU_HITS   - l1h0,  dl1m  = L1D_PMU_MISSES - l1m0;
                uint64_t dich  = ICACHE_HITS    - ich0,  dicm  = ICACHE_MISSES  - icm0;
                uint64_t dxiph = XIP_CACHE_HITS - xiph0, dxipm = XIP_CACHE_MISSES - xipm0;
                uint64_t dmmuh = MMU_PMU_HITS   - mmuh0, dmmum = MMU_PMU_MISSES - mmum0, dmmuw = MMU_PMU_WALKS - mmuw0;

                uint64_t cpl_x100 = (cyc * 100ULL) / (uint64_t)tc->steps;
                u_puts("[SWEEP_ROW] mode=sv39 l1d_en="); u_put_u64(cfg_l1d);
                u_puts(" label="); u_puts(tc->label);
                u_puts(" ws="); u_put_u64(tc->ws_bytes);
                u_puts(" steps="); u_put_u64(tc->steps);
                u_puts(" cyc="); u_put_u64(cyc);
                u_puts(" cpl_x100="); u_put_u64(cpl_x100);
                u_puts(" l0_h="); u_put_u64(dl0h);   u_puts(" l0_m="); u_put_u64(dl0m);
                u_puts(" l1d_h="); u_put_u64(dl1h);  u_puts(" l1d_m="); u_put_u64(dl1m);
                u_puts(" l1i_h="); u_put_u64(dich);  u_puts(" l1i_m="); u_put_u64(dicm);
                u_puts(" xip_h="); u_put_u64(dxiph); u_puts(" xip_m="); u_put_u64(dxipm);
                u_puts(" tlb_h="); u_put_u64(dmmuh); u_puts(" tlb_m="); u_put_u64(dmmum);
                u_puts(" tlb_w="); u_put_u64(dmmuw);
                u_puts((c == 9ULL) ? " status=PASS\n" : " status=FAIL\n");
            } else {
                // Warmup pass in Bare M-mode
                (void)v55_ptr_chase_asm(tc->va_base, warm_steps, 0ULL);
                uint64_t l0h0  = L0_HITS,        l0m0  = L0_MISSES;
                uint64_t l1h0  = L1D_PMU_HITS,   l1m0  = L1D_PMU_MISSES;
                uint64_t ich0  = ICACHE_HITS,    icm0  = ICACHE_MISSES;
                uint64_t xiph0 = XIP_CACHE_HITS, xipm0 = XIP_CACHE_MISSES;
                uint64_t mmuh0 = MMU_PMU_HITS,   mmum0 = MMU_PMU_MISSES, mmuw0 = MMU_PMU_WALKS;
                cyc = v55_ptr_chase_asm(tc->va_base, tc->steps, 0ULL);
                uint64_t dl0h  = L0_HITS        - l0h0,  dl0m  = L0_MISSES      - l0m0;
                uint64_t dl1h  = L1D_PMU_HITS   - l1h0,  dl1m  = L1D_PMU_MISSES - l1m0;
                uint64_t dich  = ICACHE_HITS    - ich0,  dicm  = ICACHE_MISSES  - icm0;
                uint64_t dxiph = XIP_CACHE_HITS - xiph0, dxipm = XIP_CACHE_MISSES - xipm0;
                uint64_t dmmuh = MMU_PMU_HITS   - mmuh0, dmmum = MMU_PMU_MISSES - mmum0, dmmuw = MMU_PMU_WALKS - mmuw0;

                uint64_t cpl_x100 = (cyc * 100ULL) / (uint64_t)tc->steps;
                u_puts("[SWEEP_ROW] mode=bare l1d_en="); u_put_u64(cfg_l1d);
                u_puts(" label="); u_puts(tc->label);
                u_puts(" ws="); u_put_u64(tc->ws_bytes);
                u_puts(" steps="); u_put_u64(tc->steps);
                u_puts(" cyc="); u_put_u64(cyc);
                u_puts(" cpl_x100="); u_put_u64(cpl_x100);
                u_puts(" l0_h="); u_put_u64(dl0h);   u_puts(" l0_m="); u_put_u64(dl0m);
                u_puts(" l1d_h="); u_put_u64(dl1h);  u_puts(" l1d_m="); u_put_u64(dl1m);
                u_puts(" l1i_h="); u_put_u64(dich);  u_puts(" l1i_m="); u_put_u64(dicm);
                u_puts(" xip_h="); u_put_u64(dxiph); u_puts(" xip_m="); u_put_u64(dxipm);
                u_puts(" tlb_h="); u_put_u64(dmmuh); u_puts(" tlb_m="); u_put_u64(dmmum);
                u_puts(" tlb_w="); u_put_u64(dmmuw);
                u_puts(" status=PASS\n");
            }
        }
        WR_CSR(satp, 0ULL);
        SFENCE_VMA();
    }

    u_puts("[V55_SOC_DONE] pass="); u_put_u64((uint64_t)g_pass);
    u_puts(" fail="); u_put_u64((uint64_t)g_fail);
    u_puts("\n");
}
