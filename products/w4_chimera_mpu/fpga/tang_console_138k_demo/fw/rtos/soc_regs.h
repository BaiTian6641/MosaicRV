// SPDX-License-Identifier: Apache-2.0
// Exact SoC Physical Memory Map, MMIO Registers, Chimera-Nano CSRs, & RV64A Atomics
#ifndef SOC_REGS_H_
#define SOC_REGS_H_

#include <stdint.h>
#include <stddef.h>

#define REG64(addr) (*(volatile uint64_t *)(uintptr_t)(addr))

// ============================================================================
// 1. DDR3 Physical Memory Layout (0x4000_0000 .. 0x4007_FFFF = 512 KiB window)
// ============================================================================
#define DDR_FB0_BASE        0x40000000ULL  // ST7735S RGB565 Framebuffer 0 (40 KiB)
#define DDR_FB1_BASE        0x40010000ULL  // ST7735S RGB565 Framebuffer 1 (40 KiB)
#define DDR_NATIVE_ZBUF     0x40020000ULL  // Native RV64IMA 8-bit Z-buffer (20 KiB)
#define DDR_TELEM_BASE      0x40030000ULL  // RTOS Telemetry Struct
#define DDR_PRE_CANARY      0x4003FF00ULL  // 256B RTOS Guard Canary BEFORE Wasm Arena
#define DDR_WASM_ARENA      0x40040000ULL  // 64 KiB Sandboxed Wasm Container Arena (I08)
#define DDR_WASM_LIMIT      0x00010000ULL  // Exact 64 KiB linear-memory limit
#define DDR_POST_CANARY     0x40050000ULL  // 256B RTOS Guard Canary AFTER Wasm Arena
#define DDR_WASM_CODE_BASE  0x40060000ULL  // Staged Wasm bytecode slots (aligned 2 KiB each)
#define DDR_WASM_SLOT_3D    (DDR_WASM_CODE_BASE + 0x0000ULL)
#define DDR_WASM_SLOT_OOB   (DDR_WASM_CODE_BASE + 0x1000ULL)
#define DDR_WASM_SLOT_WRAP  (DDR_WASM_CODE_BASE + 0x1800ULL)
#define DDR_WASM_SLOT_DOS   (DDR_WASM_CODE_BASE + 0x2000ULL)
#define DDR_WASM_SLOT_FLASH (DDR_WASM_CODE_BASE + 0x3000ULL)

// ============================================================================
// 2. MMIO Peripheral Base Addresses
// ============================================================================
// CLINT Timer (50 MHz wall-clock)
#define CLINT_MSIP          REG64(0x02000000ULL)
#define CLINT_MTIMECMP      REG64(0x02004000ULL)
#define CLINT_MTIME         REG64(0x0200BFF8ULL)

// Unified Console MMIO Tee (BL616 UART + USB-CDC Virtual Serial)
#define CON_TXDATA          REG64(0x10000000ULL)
#define CON_RXDATA          REG64(0x10000008ULL)
#define CON_STATUS          REG64(0x10000010ULL)
#define CON_BAUDDIV         REG64(0x10000018ULL)
#define CON_USB_STATUS      REG64(0x10000020ULL)

// ST7735S SPI Master & DDR3 DMA Streamer (PMOD0)
#define LCD_CTRL            REG64(0x10010000ULL)
#define LCD_TXBYTE          REG64(0x10010008ULL)
#define LCD_DMA_BASE        REG64(0x10010010ULL)
#define LCD_DMA_LEN         REG64(0x10010018ULL)
#define LCD_DMA_GO          REG64(0x10010020ULL)

// GPIO Debounced Buttons (AA13/AB13) + 8-Bit LED PMOD1 (W19..D21)
#define GPIO_LED_OUT        REG64(0x10020000ULL)
#define GPIO_BTN_STATUS     REG64(0x10020008ULL)
#define GPIO_BTN_IRQ        REG64(0x10020010ULL)
#define GPIO_BOARD_ID       REG64(0x10020018ULL)
#define GPIO_SOFT_RST       REG64(0x10020020ULL)

// WS2812 800 kHz NZR Dual RGB Controller (J16)
#define WS2812_LED0_GRB     REG64(0x10030000ULL)
#define WS2812_LED1_GRB     REG64(0x10030008ULL)
#define WS2812_CTRL         REG64(0x10030010ULL)

// SPI Flash Master Controller
#define FLASH_TXRX          REG64(0x10040000ULL)
#define FLASH_CTRL          REG64(0x10040008ULL)
#define FLASH_STATUS        REG64(0x10040010ULL)

// Unmodified Canonical MosaicRV `mosaic_tile_l0` & DDR3 Latency Controller (`0x1005_0000`)
#define L0_CTRL             REG64(0x10050000ULL)
#define L0_HITS             REG64(0x10050008ULL)
#define L0_MISSES           REG64(0x10050010ULL)
#define L0_FLASH_INVS       REG64(0x10050018ULL)
#define L0_SCRUBS           REG64(0x10050020ULL)

static inline uint64_t l0_make_ctrl(uint32_t en, uint32_t flash_inv,
                                    uint32_t ddr_lat, uint32_t dom, uint32_t clr_ctrs) {
    return ((uint64_t)(en & 1U)) |
           ((uint64_t)(flash_inv & 1U) << 1) |
           ((uint64_t)(ddr_lat & 0x3FU) << 8) |
           ((uint64_t)(dom & 0xFU) << 16) |
           ((uint64_t)(clr_ctrs & 1U) << 24);
}

static inline void l0_trigger_flash_inv(void) {
    uint64_t c = L0_CTRL;
    L0_CTRL = (c & 0x000F3F01ULL) | (1ULL << 1);
}

// ============================================================================
// 3. Chimera-Nano Supervisor CSRs (0x7C0 .. 0x7CF) & XCMD Opcodes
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

#define XCMD_QUERY           0ULL
#define XCMD_STAGE           1ULL
#define XCMD_VALIDATE        2ULL
#define XCMD_ACTIVATE        3ULL
#define XCMD_ENTER           4ULL
#define XCMD_LEAVE           5ULL
#define XCMD_INVALIDATE      6ULL
#define XCMD_STAGE_CTL       7ULL

#define EXC_CHIM_OOB         20ULL
#define EXC_CHIM_UNKNOWN_OP  21ULL
#define EXC_CHIM_INACTIVE    22ULL
#define EXC_CHIM_CS_OVF      24ULL
#define EXC_CHIM_CS_UDF      25ULL
#define EXC_CHIM_WDT         26ULL
#define EXC_CHIM_GUEST_RET   27ULL

#define IRQ_MTI_CAUSE        0x8000000000000007ULL
#define IRQ_MEI_CAUSE        0x800000000000000BULL

// Inline CSR read/write helpers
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
// 4. Real RV64A Atomic Primitives (amoswap.w, amoadd.d, lr.d/sc.d CAS)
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

static inline void spin_lock(volatile uint32_t *lock) {
    while (rv64a_amoswap_w(lock, 1U) != 0U) {
        /* spin */
    }
}

static inline void spin_unlock(volatile uint32_t *lock) {
    rv64a_amoswap_w(lock, 0U);
}

// ============================================================================
// 5. System Clock & Timing Constants
// ============================================================================
#define SYS_CLK_HZ 50000000ULL

#ifdef SIM_FAST_TIMING
#define RTOS_TICK_CYCLES       50000ULL   // 1.0 ms (1 kHz) real-time tick @ 50 MHz (matches HW 1:1!)
#define LCD_RESET_DELAY_CYC    64ULL
#define WASM_WDT_QUOTA         120000ULL  // Fast deterministic HW I16 WDT trigger on DoS attack
#define WASM_RENDER_WDT        25000000ULL
#define SW_WDT_DEADLINE_TICKS  8ULL       // 8 ms (8 real 1 kHz ticks) genuine RTOS WDT kill in sim
#define SHOWDOWN_HOLD_TICKS    2ULL       // Brief banner hold during automated showdown in sim
#else
#define RTOS_TICK_CYCLES       50000ULL   // 1.0 ms (1 kHz) real-time tick @ 50 MHz on Tang Console 138K
#define LCD_RESET_DELAY_CYC    250000ULL  // 5 ms panel reset pulse on hardware
#define WASM_WDT_QUOTA         2500000ULL // 50 ms deterministic HW I16 DoS watchdog on hardware
#define WASM_RENDER_WDT        25000000ULL
#define SW_WDT_DEADLINE_TICKS  200ULL     // 200 ms genuine frame-deadline miss -> RTOS WDT hard-kill
#define SHOWDOWN_HOLD_TICKS    1200ULL    // 1.2 s visible crash banner hold during live HW showdown
#endif

// WS2812 GRB color helper (0xGGRRBB)
static inline uint64_t ws_grb(uint8_t r, uint8_t g, uint8_t b) {
    return ((uint64_t)g << 16) | ((uint64_t)r << 8) | (uint64_t)b;
}

#endif // SOC_REGS_H_
