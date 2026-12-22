// SPDX-License-Identifier: Apache-2.0
// Tang Console 138K v4 Physical Memory Map, MMIO Registers, 64-Bit PMU CSRs,
// BPU CSRs, Multi-Function Chimera-Nano CSRs, RV64A/Zabha/Zacas, & RVV Helpers
#ifndef SOC_REGS_H_
#define SOC_REGS_H_

#include <stdint.h>
#include <stddef.h>

#define REG64(addr) (*(volatile uint64_t *)(uintptr_t)(addr))

// ============================================================================
// 1. Exact Core Clock & Timing Constants (`ODIV0=125` -> 10.000000 MHz exact)
// ============================================================================
#define SYS_CLK_HZ          10000000ULL
#define WASM_WDT_QUOTA      2048ULL
#define WASM_RENDER_WDT     50000000ULL

#ifdef SIM_FAST_TIMING
#define RTOS_TICK_CYCLES    2500ULL
#define LCD_RESET_DELAY_CYC 32ULL
#define SW_WDT_DEADLINE_MS  4ULL
#else
#define RTOS_TICK_CYCLES    10000ULL
#define LCD_RESET_DELAY_CYC 50000ULL
#define SW_WDT_DEADLINE_MS  250ULL
#endif

// ============================================================================
// 2. DDR3 Physical Memory Layout (Clean Non-Overlapping 4 MiB Base in 1 GiB DDR3)
// ============================================================================
#define DDR_FB0_BASE        0x40000000ULL  // 64 KiB: ST7735S RGB565 Framebuffer 0 (40 KiB)
#define DDR_FB1_BASE        0x40010000ULL  // 64 KiB: ST7735S RGB565 Framebuffer 1 (40 KiB)
#define DDR_NATIVE_DATA     0x40020000ULL  // 120 KiB: Native CoreMark/Dhrystone DDR3 working arrays
#define DDR_TELEM_BASE      0x4003E000ULL  // 4 KiB: RTOS Telemetry Struct
#define DDR_L0_DTCM_BASE    0x4003F000ULL  // 2 KiB: Hybrid Canonical mosaic_tile_l0 Hard-RT DTCM Window (Way 1)
#define DDR_L0_DTCM_SIZE    2048U
#define DDR_PRE_CANARY      0x4003FF00ULL  // 256 B: Guard Canary BEFORE Container Arena
#define DDR_WASM_ARENA      0x40040000ULL  // 64 KiB: Sandboxed Guest Arena (3D/CM/Dhry/Thumb2/Atk)
#define DDR_WASM_LIMIT      0x00010000ULL  // Exact 64 KiB default arena limit
#define DDR_POST_CANARY     0x40050000ULL  // 256 B: Guard Canary AFTER Container Arena
#define DDR_WASM_CODE_BASE  0x40050400ULL  // Staged single-func Wasm bytecode slots
#define DDR_WASM_SLOT_3D    (DDR_WASM_CODE_BASE + 0x0000ULL) // 2 KiB
#define DDR_WASM_SLOT_OOB   (DDR_WASM_CODE_BASE + 0x0800ULL) // 512 B
#define DDR_WASM_SLOT_WRAP  (DDR_WASM_CODE_BASE + 0x0A00ULL) // 512 B
#define DDR_WASM_SLOT_DOS   (DDR_WASM_CODE_BASE + 0x0C00ULL) // 512 B
#define DDR_WASM_SLOT_V128  (DDR_WASM_CODE_BASE + 0x0E00ULL) // 512 B
#define DDR_WASM_SLOT_VSCA  (DDR_WASM_CODE_BASE + 0x1000ULL) // 512 B
#define DDR_WASM_SLOT_VOPS  (DDR_WASM_CODE_BASE + 0x1200ULL) // 512 B
#define DDR_WASM_SLOT_CFI   (DDR_WASM_CODE_BASE + 0x1400ULL) // 512 B
#define DDR_WASM_SLOT_BAD   (DDR_WASM_CODE_BASE + 0x1600ULL) // 512 B
#define DDR_WASM_SLOT_DYN   (DDR_WASM_CODE_BASE + 0x1800ULL) // 1.5 KiB
#define DDR_WASM_SLOT_F32   (DDR_WASM_CODE_BASE + 0x1E00ULL) // 512 B: W3C Wasm f32 HW FP32 test
#define DDR_WASM_SLOT_FLASH (DDR_WASM_CODE_BASE + 0x2000ULL) // 8 KiB

// Thumb-2 guest code inside DDR_WASM_ARENA + 0x1000 (bounds-guarded by I08!)
#define DDR_THUMB2_CODE_OFF 0x00001000ULL
#define DDR_THUMB2_CODE_ADR (DDR_WASM_ARENA + DDR_THUMB2_CODE_OFF)

// Multi-function Wasm loader staging (CoreMark, Dhrystone, GBA Emulator!)
#define DDR_MOD_CODE_BASE   0x40060000ULL  // 32 KiB: Packed Wasm function bodies
#define DDR_UPLOAD_BUF      0x40068000ULL  // 32 KiB: Persistent UART upload buffer
#define DDR_MOD_CF_BASE     0x40080000ULL  // 256 KiB: Control-flow side table (8B/code-byte + br_table)
#define DDR_GBA_ARENA       0x400C0000ULL  // 256 KiB: 4-page Wasm arena for gba_emu.wasm!
#define DDR_GBA_LIMIT       0x00040000ULL

// Cache-Stress Sweep & 1 MiB Contiguous DDR3 Memtest Region
#define DDR_CACHEBENCH_BASE 0x40100000ULL  // 1 MiB (0x4010_0000 .. 0x401F_FFFF)
#define DDR_CACHEBENCH_SIZE 0x00100000U

// FreeRTOS-Kernel 1.5 MiB Heap (`ucHeap[]` via linker/section or explicit base)
#define DDR_FREERTOS_HEAP   0x40200000ULL  // 1.5 MiB (0x4020_0000 .. 0x4037_FFFF)

// Dedicated 512 KiB Heap for Unmodified Upstream wasm3 (MIT) — zero overlap!
#define DDR_WASM3_HEAP      0x40380000ULL  // 512 KiB (0x4038_0000 .. 0x403F_FFFF)
#define DDR_WASM3_HEAP_SIZE (512U * 1024U)

// ============================================================================
// 3. MMIO Peripheral Base Addresses
// ============================================================================
#define CLINT_MSIP          REG64(0x02000000ULL)
#define CLINT_MTIMECMP      REG64(0x02004000ULL)
#define CLINT_MTIME         REG64(0x0200BFF8ULL)

#define CON_TXDATA          REG64(0x10000000ULL)
#define CON_RXDATA          REG64(0x10000008ULL)
#define CON_STATUS          REG64(0x10000010ULL)
#define CON_BAUDDIV         REG64(0x10000018ULL)
#define CON_USB_STATUS      REG64(0x10000020ULL)

#define LCD_CTRL            REG64(0x10010000ULL)
#define LCD_TXBYTE          REG64(0x10010008ULL)
#define LCD_DMA_BASE        REG64(0x10010010ULL)
#define LCD_DMA_LEN         REG64(0x10010018ULL)
#define LCD_DMA_GO          REG64(0x10010020ULL)

#define GPIO_LED_OUT        REG64(0x10020000ULL)
#define GPIO_BTN_STATUS     REG64(0x10020008ULL)
#define GPIO_BTN_IRQ        REG64(0x10020010ULL)
#define GPIO_BOARD_ID       REG64(0x10020018ULL)
#define GPIO_SOFT_RST       REG64(0x10020020ULL)

#define WS2812_LED0_GRB     REG64(0x10030000ULL)
#define WS2812_LED1_GRB     REG64(0x10030008ULL)
#define WS2812_CTRL         REG64(0x10030010ULL)

#define FLASH_TXRX          REG64(0x10040000ULL)
#define FLASH_CTRL          REG64(0x10040008ULL)
#define FLASH_STATUS        REG64(0x10040010ULL)

// 2 KiB Canonical mosaic_tile_l0 (64-bit hardware PMU counters!)
#define L0_CTRL             REG64(0x10050000ULL)
#define L0_HITS             REG64(0x10050008ULL)
#define L0_MISSES           REG64(0x10050010ULL)
#define L0_FLASH_INVS       REG64(0x10050018ULL)
#define L0_SCRUBS           REG64(0x10050020ULL)
#define L1D_PMU_HITS        REG64(0x10050028ULL) // 16 KiB 2-way PIPT L1D hits
#define L1D_PMU_MISSES      REG64(0x10050030ULL) // 16 KiB 2-way PIPT L1D misses
#define SOC_MEM_CFG         REG64(0x10050038ULL) // R: [31:16]=MAIN_SRAM_KB, [5:0]={xip_flush_busy,fpga_ocsram,use_sram,l1d,pmp,mmu}; W[0]=clr SRAM ctrs

// 64 KiB Write-Back L2 Cache (64-bit demand + word + DDR3 burst + 32 KiB L1 I$ PMUs!)
#define L2_CTRL             REG64(0x10050040ULL)
#define L2_HITS             REG64(0x10050048ULL) // Demand hits only (!is_dma)
#define L2_MISSES           REG64(0x10050050ULL) // Demand misses
#define L2_WB_EVICTS        REG64(0x10050058ULL) // Dirty writebacks
#define L2_WORD_TXNS        REG64(0x10050060ULL) // All word txns incl. L0 fill bursts
#define DDR3_RD_BURSTS      REG64(0x10050068ULL) // 256-bit DDR3 read bursts
#define DDR3_WR_BURSTS      REG64(0x10050070ULL) // 256-bit DDR3 write bursts
#define ICACHE_HITS         REG64(0x10050078ULL) // 32 KiB L1 I-Cache 64b fetch hits
#define ICACHE_MISSES       REG64(0x10050080ULL) // 32 KiB L1 I-Cache 32B line fills

// 32 KiB Hardware XIP Cache + Next-Line Stream Prefetcher & AXI4 Smart Bus Hub PMUs
#define XIP_CACHE_HITS      REG64(0x10050088ULL) // R: XIP cache hits; W: bit0=clr XIP+Hub ctrs, bit1=flush XIP
#define XIP_CACHE_MISSES    REG64(0x10050090ULL) // R: XIP cache demand misses
#define XIP_PREF_ISSUED     REG64(0x10050098ULL) // R: Autonomous next-line prefetches issued
#define XIP_PREF_HITS       REG64(0x100500A0ULL) // R: Demand hits served/promoted from prefetched lines
#define HUB_TXN_CNT         REG64(0x100500A8ULL) // R: AXI4 Smart Bus Hub completed transactions
#define HUB_ERR_CNT         REG64(0x100500B0ULL) // R: AXI4 Smart Bus Hub SLVERR/DECERR count
#define HUB_STATUS          REG64(0x100500B8ULL) // R: bit0=sticky watchdog timeout_alert_o, bit1=xip_flush_busy
#define XIP_PSRAM_WB        REG64(0x100500C0ULL) // R: Dual-CS XIP$ CS1# PSRAM dirty 32B writebacks
#define MMU_PMU_HITS        REG64(0x100500C8ULL) // R: Micro-MMU (16-entry TLB + uITLB) hits
#define MMU_PMU_MISSES      REG64(0x100500D0ULL) // R: Micro-MMU TLB misses
#define MMU_PMU_WALKS       REG64(0x100500D8ULL) // R: Micro-MMU hardware Sv39 PTW walks
#define MMU_PMU_FAULTS      REG64(0x100500E0ULL) // R: Micro-MMU Sv39/Svade/PMP faults
#define SRAM_PMU_RD         REG64(0x100500E8ULL) // R: On-chip Main SRAM read txns
#define SRAM_PMU_WR         REG64(0x100500F0ULL) // R: On-chip Main SRAM write txns
#define SRAM_PMU_OOB        REG64(0x100500F8ULL) // R: On-chip Main SRAM OOB DECERR count

static inline void xip_clear_pmu(void)   { XIP_CACHE_HITS = 1ULL; }
static inline void xip_flush_cache(void) { XIP_CACHE_HITS = 2ULL; }

// Hardware SPI Flash XIP Read-Only Window & Stage-0 BootROM Handoff (`0x8000_3F00`)
#define XIP_FLASH_BASE      0x20000000ULL
#define XIP_CHM5_ADDR       0x20580000ULL
#define XIP_FW_BASE         0x20600000ULL
#define STAGE0_HANDOFF_ADDR 0x80003F00ULL
#define STAGE0_HANDOFF_MAG  0x53544730U

typedef struct {
    uint32_t magic;
    uint32_t header_ver;
    uint32_t xip_base;
    uint32_t payload_len;
    uint32_t crc32c;
    uint32_t jedec;
    uint32_t xip_crc_ok;
    uint32_t boot_cycles;
} stage0_handoff_t;

static inline uint64_t l0_make_ctrl_dtcm(uint32_t en, uint32_t flash_inv, uint32_t dtcm_en,
                                         uint32_t ddr_lat, uint32_t dom, uint32_t clr_ctrs) {
    return ((uint64_t)(en & 1U)) |
           ((uint64_t)(flash_inv & 1U) << 1) |
           ((uint64_t)(dtcm_en & 1U) << 2) |
           ((uint64_t)(ddr_lat & 0x3FU) << 8) |
           ((uint64_t)(dom & 0xFU) << 16) |
           ((uint64_t)(clr_ctrs & 1U) << 24);
}

static inline uint64_t l0_make_ctrl(uint32_t en, uint32_t flash_inv,
                                    uint32_t ddr_lat, uint32_t dom, uint32_t clr_ctrs) {
    return l0_make_ctrl_dtcm(en, flash_inv, 0U, ddr_lat, dom, clr_ctrs);
}

static inline void l0_trigger_flash_inv(void) {
    uint64_t c = L0_CTRL;
    L0_CTRL = (c & 0x000F3F05ULL) | (1ULL << 1);
}

static inline void l2_wait_idle(void) {
    while ((L2_CTRL & (1ULL << 31)) != 0ULL) {}
}

static inline uint32_t l2_get_lat(void) {
    return (uint32_t)((L2_CTRL >> 8) & 0xFULL);
}

static inline void l2_flush_wb(void) {
    uint64_t mie_saved;
    __asm__ volatile("csrrci %0, mstatus, 8" : "=r"(mie_saved));
    l2_wait_idle();
    uint64_t keep = L2_CTRL & 0x00000F01ULL;
    L2_CTRL = keep | (1ULL << 1);
    l2_wait_idle();
    if (mie_saved & 8ULL) __asm__ volatile("csrsi mstatus, 8");
}

static inline void l2_set_cfg(uint32_t en, uint32_t lat_cyc, uint32_t clr_ctrs) {
    uint64_t mie_saved;
    __asm__ volatile("csrrci %0, mstatus, 8" : "=r"(mie_saved));
    if (!en) {
        l2_wait_idle();
        uint64_t keep = L2_CTRL & 0x00000F01ULL;
        L2_CTRL = keep | (1ULL << 1);
        l2_wait_idle();
    } else {
        l2_wait_idle();
    }
    L2_CTRL = ((uint64_t)(en & 1U)) |
              ((uint64_t)(lat_cyc & 0xFU) << 8) |
              ((uint64_t)(clr_ctrs & 1U) << 24);
    l2_wait_idle();
    if (mie_saved & 8ULL) __asm__ volatile("csrsi mstatus, 8");
}

static inline void l2_set_en(uint32_t en, uint32_t clr_ctrs) {
    l2_set_cfg(en, l2_get_lat(), clr_ctrs);
}

static inline void l2_set_lat(uint32_t lat_cyc) {
    l2_wait_idle();
    uint32_t en = (uint32_t)(L2_CTRL & 1ULL);
    L2_CTRL = (uint64_t)en | ((uint64_t)(lat_cyc & 0xFU) << 8);
    l2_wait_idle();
}

static inline int l2_is_real_ddr3(void) {
    return (int)((L2_CTRL >> 29) & 1ULL);
}

static inline int l2_ddr3_calib_done(void) {
    return (int)((L2_CTRL >> 30) & 1ULL);
}

// ============================================================================
// 4. Chimera-Nano v4 + BPU + 64-Bit PMU CSRs (0x7C0 .. 0x7DE)
// ============================================================================
#define CSR_CHIM_MODE        0x7C0
#define CSR_CHIM_XCMD        0x7C1
#define CSR_CHIM_CFG_ADDR    0x7C2
#define CSR_CHIM_CFG_DATA    0x7C3
#define CSR_CHIM_LINMEM_BASE 0x7C4
#define CSR_CHIM_LINMEM_LIM  0x7C5
#define CSR_CHIM_WDT_QUOTA   0x7C6
#define CSR_CHIM_STATUS      0x7C7
#define CSR_CHIM_LOCAL_IDX   0x7C8
#define CSR_CHIM_LOCAL_DATA  0x7C9
#define CSR_CHIM_TRAP_INFO   0x7CA
#define CSR_CHIM_CRC_LIVE    0x7CB
#define CSR_CHIM_GUEST_CNT   0x7CC
#define CSR_CHIM_PMU_UOC     0x7CD
#define CSR_CHIM_PMU_SEC     0x7CE
#define CSR_CHIM_CF_TBL      0x7CF
#define CSR_CHIM_GSUB_CFG    0x7D0
#define CSR_CHIM_VSUB_CFG    0x7D1
#define CSR_CHIM_VLOC_MASK   0x7D2
#define CSR_CHIM_RET_SENT    0x7D3
#define CSR_CHIM_VPU_PMU     0x7D4
#define CSR_CHIM_UOC_HITS64  0x7D5
#define CSR_CHIM_UOC_MISS64  0x7D6
#define CSR_CHIM_CSTACK64    0x7D7
#define CSR_CHIM_OOB64       0x7D8
#define CSR_BPU_PREDS        0x7D9
#define CSR_BPU_MISPREDS     0x7DA
#define CSR_CHIM_CODE_BASE   0x7DB
#define CSR_CHIM_CF_BASE     0x7DC
#define CSR_CHIM_FTBL_WR     0x7DD
#define CSR_CHIM_ITBL_WR     0x7DE
#define CSR_MCU_PWR_STAT     0x7DF
#define CSR_FP_OPS64         0x7E0
#define CSR_FP_DUAL64        0x7E1
#define CSR_CHIM_CODE_LIM    0x7E2
#define CSR_CHIM_CF_LIM      0x7E3
#define CSR_MCU_BUS_ERR      0x7E4

// v5.7 Chimera-Nano v3.2 Compact 4-CSR RTOS Context Block (0x7C0, 0x7C7..0x7C9),
// Dynamic Script / Post-Silicon Errata Patch CSRs (0x7CA..0x7D6, 0xFC1), and
// U/S/M Runtime CSR Aliases (0x805..0x808, matching Omni MPU security split)
#define CSR_CHIM_USTATE        0x7C7
#define CSR_CHIM_SP_BOUND      0x7C8
#define CSR_CHIM_VM_CTX        0x7C9
#define CSR_CHIM_HELPER_BASE   0x7CA
#define CSR_CHIM_OBJ_CFG       0x7CB
#define CSR_CHIM_TAG_CFG0      0x7CC
#define CSR_CHIM_TAG_CFG1      0x7CD
#define CSR_CHIM_TAG_CFG2      0x7CE
#define CSR_CHIM_TAG_CFG3      0x7CF
#define CSR_CHIM_IC_FILL       0x7D0
#define CSR_CHIM_IC_INV        0x7D1
#define CSR_CHIM_SAFEPOINT     0x7D2
#define CSR_CHIM_SP_HI_BOUND   0x7D3
#define CSR_CHIM_PATCH_CTRL    0x7D4
#define CSR_CHIM_PATCH_DATA    0x7D5
#define CSR_CHIM_PATCH_IDX     0x7D6
#define CSR_CHIM_PATCH_STAT    0xFC1
#define CSR_CHIM_U_VM_CTX      0x805
#define CSR_CHIM_U_HELPER_BASE 0x806
#define CSR_CHIM_U_IC_FILL     0x807
#define CSR_CHIM_U_IC_INV      0x808

#define CHIM_MODE_TOS_EN         (1ULL << 16)
#define CHIM_MODE_IC_EN          (1ULL << 17)
#define CHIM_MODE_DYN_BAILOUT_EN (1ULL << 18)
#define CHIM_MODE_RT_DET         (1ULL << 19)
#define CHIM_MODE_SP_BOUND_EN    (1ULL << 20)
#define CHIM_MODE_SP_SPLIT32     (1ULL << 21)
#define CHIM_MODE_SAFEPOINT_EN   (1ULL << 22)
#define CHIM_MODE_UOC_DIS        (1ULL << 23)
#define CHIM_MODE_LINMEM_EN      (1ULL << 31)
#define CHIM_MODE_SP_REG_SHIFT   32
#define CHIM_MODE_FP_REG_SHIFT   38
#define CHIM_MODE_BAILOUT_ACTIVE (1ULL << 48)

// Canonical FreeRTOS guest operand stack register (s1/x9, disjoint from native x2 sp!)
#define CHIM_FREERTOS_GUEST_SP_REG 9ULL

// v3.2 Hardened CHIMERA.RESUME a0, a1 (OP_CUSTOM0, f3=0, f7=7'b000_0010, rd=0, rs1=a0, rs2=a1)
// Atomically updates guest_sp_reg <= new_gsp, clears bailout_active, restores saved_pack_id,
// and resumes guest execution at next_gpc in caller privilege (0 FP64 instructions!).
static inline void chimera_v32_resume(uint64_t next_gpc, uint64_t new_gsp) {
    register uint64_t _a0 __asm__("a0") = next_gpc;
    register uint64_t _a1 __asm__("a1") = new_gsp;
    __asm__ volatile(".word 0x04B5000B" : : "r"(_a0), "r"(_a1) : "memory");
}

static inline void chimera_v32_cfg_write(uint32_t cfg_op5, uint32_t cfg_idx11, uint64_t data64) {
    uint64_t addr_v = ((uint64_t)(cfg_idx11 & 0x7FFU) << 8) | (uint64_t)(cfg_op5 & 0x1FU);
    __asm__ volatile("csrw 0x7C2, %0" :: "r"(addr_v) : "memory");
    __asm__ volatile("csrw 0x7C3, %0" :: "r"(data64) : "memory");
}

static inline void chimera_v32_patch_write(uint32_t cfg_op5, uint32_t cfg_idx11, uint64_t data64) {
    uint64_t idx_v = ((uint64_t)(cfg_idx11 & 0x7FFU) << 8) | (uint64_t)(cfg_op5 & 0x1FU);
    __asm__ volatile("csrw 0x7D6, %0" :: "r"(idx_v) : "memory");
    __asm__ volatile("csrw 0x7D5, %0" :: "r"(data64) : "memory");
}

static inline void chimera_v32_patch_xcmd(uint32_t xcmd_op3, uint64_t arg56) {
    uint64_t ctrl_v = (arg56 << 8) | (uint64_t)(xcmd_op3 & 0x7U);
    __asm__ volatile("csrw 0x7D4, %0" :: "r"(ctrl_v) : "memory");
}

static inline uint64_t chimera_v32_patch_stat(void) {
    uint64_t v;
    __asm__ volatile("csrr %0, 0xFC1" : "=r"(v));
    return v;
}

#define XCMD_QUERY           0ULL
#define XCMD_STAGE           1ULL
#define XCMD_VALIDATE        2ULL
#define XCMD_ACTIVATE        3ULL
#define XCMD_ENTER           4ULL
#define XCMD_LEAVE           5ULL
#define XCMD_INVALIDATE      6ULL
#define XCMD_STAGE_CTL       7ULL

#define EXC_ILLEGAL_INSN     2ULL
#define EXC_CHIM_OOB         20ULL
#define EXC_CHIM_UNKNOWN_OP  21ULL
#define EXC_CHIM_INACTIVE    22ULL
#define EXC_CHIM_CALL_TRAP   23ULL
#define EXC_CHIM_CS_OVF      24ULL
#define EXC_CHIM_CS_UDF      25ULL
#define EXC_CHIM_WDT         26ULL
#define EXC_CHIM_GUEST_RET   27ULL

#define IRQ_MTI_CAUSE        0x8000000000000007ULL
#define IRQ_MEI_CAUSE        0x800000000000000BULL

#define csr_read(csr_num) ({                                     \
    uint64_t _v;                                                 \
    __asm__ volatile("csrr %0, " #csr_num : "=r"(_v));           \
    _v;                                                          \
})

#define csr_write(csr_num, val) do {                             \
    uint64_t _v = (uint64_t)(val);                               \
    __asm__ volatile("csrw " #csr_num ", %0" :: "r"(_v));        \
} while (0)

static inline void fence_i(void) {
    __asm__ volatile("fence.i" ::: "memory");
}

// ============================================================================
// 5. Real RV64A + Zabha (.b/.h) + Zacas (amocas.b/h/w/d) Atomic Primitives
// ============================================================================
static inline uint32_t rv64a_amoswap_w(volatile uint32_t *ptr, uint32_t val) {
    uint32_t old;
    __asm__ volatile("amoswap.w.aqrl %0, %2, (%1)"
                     : "=r"(old) : "r"(ptr), "r"(val) : "memory");
    return old;
}

static inline uint64_t rv64a_amoadd_d(volatile uint64_t *ptr, uint64_t val) {
    uint64_t old;
    __asm__ volatile("amoadd.d.aqrl %0, %2, (%1)"
                     : "=r"(old) : "r"(ptr), "r"(val) : "memory");
    return old;
}

static inline int rv64a_cas_d(volatile uint64_t *ptr, uint64_t expected, uint64_t desired) {
    uint64_t cur;
    uint32_t sc_res;
    __asm__ volatile(
        "1: lr.d.aq %0, (%2)\n"
        "   bne %0, %3, 2f\n"
        "   sc.d.rl %1, %4, (%2)\n"
        "   bnez %1, 1b\n"
        "   j 3f\n"
        "2: li %1, 1\n"
        "3:\n"
        : "=&r"(cur), "=&r"(sc_res)
        : "r"(ptr), "r"(expected), "r"(desired)
        : "memory");
    return (sc_res == 0U);
}

static inline int8_t zabha_amoadd_b(volatile uint8_t *ptr, uint8_t val) {
    int64_t old;
    __asm__ volatile(".insn r 0x2F, 0, 0x03, %0, %1, %2"
                     : "=r"(old) : "r"(ptr), "r"((uint64_t)val) : "memory");
    return (int8_t)old;
}

static inline int16_t zabha_amoswap_h(volatile uint16_t *ptr, uint16_t val) {
    int64_t old;
    __asm__ volatile(".insn r 0x2F, 1, 0x07, %0, %1, %2"
                     : "=r"(old) : "r"(ptr), "r"((uint64_t)val) : "memory");
    return (int16_t)old;
}

static inline int8_t zacas_amocas_b(volatile uint8_t *ptr, int8_t exp, uint8_t des) {
    int64_t rd = (int64_t)exp;
    __asm__ volatile(".insn r 0x2F, 0, 0x17, %0, %1, %2"
                     : "+r"(rd) : "r"(ptr), "r"((uint64_t)des) : "memory");
    return (int8_t)rd;
}

static inline int16_t zacas_amocas_h(volatile uint16_t *ptr, int16_t exp, uint16_t des) {
    int64_t rd = (int64_t)exp;
    __asm__ volatile(".insn r 0x2F, 1, 0x17, %0, %1, %2"
                     : "+r"(rd) : "r"(ptr), "r"((uint64_t)des) : "memory");
    return (int16_t)rd;
}

static inline int32_t zacas_amocas_w(volatile uint32_t *ptr, int32_t exp, uint32_t des) {
    int64_t rd = (int64_t)exp;
    __asm__ volatile(".insn r 0x2F, 2, 0x17, %0, %1, %2"
                     : "+r"(rd) : "r"(ptr), "r"((uint64_t)des) : "memory");
    return (int32_t)rd;
}

static inline uint64_t zacas_amocas_d(volatile uint64_t *ptr, uint64_t exp, uint64_t des) {
    uint64_t rd = exp;
    __asm__ volatile(".insn r 0x2F, 3, 0x17, %0, %1, %2"
                     : "+r"(rd) : "r"(ptr), "r"(des) : "memory");
    return rd;
}

// ============================================================================
// 6. Lake Wingra v5.8 Linux-RT / PLIC / NS16550A / HyperPIO / SYSMON / Zbc
// ============================================================================
#define REG8(addr)          (*(volatile uint8_t  *)(uintptr_t)(addr))
#define REG32(addr)         (*(volatile uint32_t *)(uintptr_t)(addr))

#define PLIC_BASE_ADDR      0x0C000000ULL
#define PLIC_PRIO(id)       REG32(PLIC_BASE_ADDR + ((uint64_t)(id) << 2))
#define PLIC_PENDING        REG32(PLIC_BASE_ADDR + 0x001000ULL)
#define PLIC_ENABLE_M       REG32(PLIC_BASE_ADDR + 0x002000ULL)
#define PLIC_ENABLE_S       REG32(PLIC_BASE_ADDR + 0x002080ULL)
#define PLIC_THRESH_M       REG32(PLIC_BASE_ADDR + 0x200000ULL)
#define PLIC_CLAIM_M        REG32(PLIC_BASE_ADDR + 0x200004ULL)
#define PLIC_THRESH_S       REG32(PLIC_BASE_ADDR + 0x201000ULL)
#define PLIC_CLAIM_S        REG32(PLIC_BASE_ADDR + 0x201004ULL)

#define PLIC_IRQ_NS16550A   1U
#define PLIC_IRQ_HYPERPIO0  2U
#define PLIC_IRQ_HYPERPIO1  3U
#define PLIC_IRQ_LCD_DMA    4U
#define PLIC_IRQ_USB_RX     5U
#define PLIC_IRQ_GPIO_BTN   6U
#define PLIC_IRQ_EXT_DMA    7U
#define PLIC_IRQ_HUB_WDT    8U
#define PLIC_IRQ_SYSMON     9U

#define NS16550_BASE_ADDR   0x10001000ULL
#define NS16550_RBR_THR     REG8(NS16550_BASE_ADDR + 0U)
#define NS16550_IER         REG8(NS16550_BASE_ADDR + 1U)
#define NS16550_IIR_FCR     REG8(NS16550_BASE_ADDR + 2U)
#define NS16550_LCR         REG8(NS16550_BASE_ADDR + 3U)
#define NS16550_MCR         REG8(NS16550_BASE_ADDR + 4U)
#define NS16550_LSR         REG8(NS16550_BASE_ADDR + 5U)
#define NS16550_MSR         REG8(NS16550_BASE_ADDR + 6U)
#define NS16550_SCR         REG8(NS16550_BASE_ADDR + 7U)

#define HYPERPIO_BASE_ADDR  0x10060000ULL
#define HYPERPIO_BR_CTRL    REG32(HYPERPIO_BASE_ADDR + 0xF00ULL)
#define HYPERPIO_BR_STATUS  REG32(HYPERPIO_BASE_ADDR + 0xF04ULL)
#define HYPERPIO_BR_IRQ_ST  REG32(HYPERPIO_BASE_ADDR + 0xF08ULL)
#define HYPERPIO_BR_IRQ_EN  REG32(HYPERPIO_BASE_ADDR + 0xF0CULL)
#define HYPERPIO_BR_BUILD   REG32(HYPERPIO_BASE_ADDR + 0xF10ULL)

#define SYSMON_TELEM_RAW    REG64(0x10050100ULL) // {vccbram[11:0], vccaux[11:0], vccint[11:0], temp[11:0]}
#define SYSMON_THERM_TRIP   REG64(0x10050108ULL) // bit[0] sticky thermal-trip guard

static inline uint64_t zbc_clmul(uint64_t a, uint64_t b) {
    uint64_t r;
    __asm__ volatile(".insn r 0x33, 1, 0x05, %0, %1, %2" : "=r"(r) : "r"(a), "r"(b));
    return r;
}

static inline uint64_t zbc_clmulh(uint64_t a, uint64_t b) {
    uint64_t r;
    __asm__ volatile(".insn r 0x33, 3, 0x05, %0, %1, %2" : "=r"(r) : "r"(a), "r"(b));
    return r;
}

static inline uint64_t zbc_clmulr(uint64_t a, uint64_t b) {
    uint64_t r;
    __asm__ volatile(".insn r 0x33, 2, 0x05, %0, %1, %2" : "=r"(r) : "r"(a), "r"(b));
    return r;
}

#endif // SOC_REGS_H_
