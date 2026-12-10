// SPDX-License-Identifier: Apache-2.0
// Exact SoC Physical Memory Map, MMIO Registers, Chimera-Nano v3 CSRs,
// RV64A + Zabha + Zacas Atomics, & Native RVV 1.0 (VLEN=128) Helpers
#ifndef SOC_REGS_H_
#define SOC_REGS_H_

#include <stdint.h>
#include <stddef.h>

#define REG64(addr) (*(volatile uint64_t *)(uintptr_t)(addr))

// ============================================================================
// 1. DDR3 Physical Memory Layout (Compact 256 KiB = 128 SP Unified BSRAM Map)
// ============================================================================
#define DDR_FB0_BASE        0x40000000ULL  // ST7735S RGB565 Framebuffer 0 (40 KiB, sync DMA)
#define DDR_FB1_BASE        0x40010000ULL  // ST7735S RGB565 Framebuffer 1 (40 KiB, sync DMA)
#define DDR_NATIVE_ZBUF     0x40020000ULL  // Unused (native uses arena Z-buffer)
#define DDR_TELEM_BASE      0x4003E000ULL  // RTOS Telemetry Struct (persistent slot 3)
#define DDR_PRE_CANARY      0x4003FF00ULL  // 256B RTOS Guard Canary BEFORE Container Arena (slot 3)
#define DDR_WASM_ARENA      0x40040000ULL  // 64 KiB Sandboxed Guest Arena (I08 Wasm & Thumb-2!)
#define DDR_WASM_LIMIT      0x00010000ULL  // Exact 64 KiB linear-memory limit
#define DDR_POST_CANARY     0x40050000ULL  // 256B RTOS Guard Canary AFTER Container Arena (slot 8)
#define DDR_WASM_CODE_BASE  0x40050400ULL  // Staged Wasm bytecode slots (15 KiB inside slot 8)
#define DDR_WASM_SLOT_3D    (DDR_WASM_CODE_BASE + 0x0000ULL) // 2 KiB (0x50400..0x50BFF)
#define DDR_WASM_SLOT_OOB   (DDR_WASM_CODE_BASE + 0x0800ULL) // 512 B (0x50C00)
#define DDR_WASM_SLOT_WRAP  (DDR_WASM_CODE_BASE + 0x0A00ULL) // 512 B (0x50E00)
#define DDR_WASM_SLOT_DOS   (DDR_WASM_CODE_BASE + 0x0C00ULL) // 512 B (0x51000)
#define DDR_WASM_SLOT_V128  (DDR_WASM_CODE_BASE + 0x0E00ULL) // 512 B (0x51200)
#define DDR_WASM_SLOT_VSCA  (DDR_WASM_CODE_BASE + 0x1000ULL) // 512 B (0x51400)
#define DDR_WASM_SLOT_VOPS  (DDR_WASM_CODE_BASE + 0x1200ULL) // 512 B (0x51600)
#define DDR_WASM_SLOT_DYN   (DDR_WASM_CODE_BASE + 0x1400ULL) // 2 KiB (0x51800..0x51FFF)
#define DDR_WASM_SLOT_FLASH (DDR_WASM_CODE_BASE + 0x1C00ULL) // 8 KiB (0x52000..0x53FFF)

// Thumb-2 guest code lives inside DDR_WASM_ARENA + 0x1000 (bounds-guarded by I08!)
#define DDR_THUMB2_CODE_OFF 0x00001000ULL
#define DDR_THUMB2_CODE_ADR (DDR_WASM_ARENA + DDR_THUMB2_CODE_OFF)

// Static 192 KiB heap for unmodified upstream wasm3 (MIT) — fits render_3d, Dhrystone & CoreMark!
// (Bottom 80 KiB dedicated; upper 112 KiB overlays idle Arena/FB while wasm3 executes, with L0 inv)
#define DDR_WASM3_HEAP      0x40080000ULL
#define DDR_WASM3_HEAP_SIZE 196608U

// Dedicated persistent 32 KiB dynamic UART upload buffer (never aliases wasm3 heap!)
#define DDR_UPLOAD_BUF      0x400C0000ULL
#define DDR_UPLOAD_MAX      32768U

// ============================================================================
// 2. MMIO Peripheral Base Addresses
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

#define L0_CTRL             REG64(0x10050000ULL)
#define L0_HITS             REG64(0x10050008ULL)
#define L0_MISSES           REG64(0x10050010ULL)
#define L0_FLASH_INVS       REG64(0x10050018ULL)
#define L0_SCRUBS           REG64(0x10050020ULL)

#define L2_CTRL             REG64(0x10050040ULL)
#define L2_HITS             REG64(0x10050048ULL)
#define L2_MISSES           REG64(0x10050050ULL)
#define L2_WB_EVICTS        REG64(0x10050058ULL)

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

static inline void l2_wait_idle(void) {
    while ((L2_CTRL & (1ULL << 31)) != 0ULL) {}
}

static inline void l2_flush_wb(void) {
    l2_wait_idle();
    uint64_t en = L2_CTRL & 1ULL;
    L2_CTRL = en | (1ULL << 1);
    l2_wait_idle();
}

static inline void l2_set_en(uint32_t en, uint32_t clr_ctrs) {
    if (!en) l2_flush_wb();
    else     l2_wait_idle();
    L2_CTRL = ((uint64_t)(en & 1U)) | ((uint64_t)(clr_ctrs & 1U) << 24);
    l2_wait_idle();
}

static inline int l2_is_real_ddr3(void) {
    return (int)((L2_CTRL >> 29) & 1ULL);
}

static inline int l2_ddr3_calib_done(void) {
    return (int)((L2_CTRL >> 30) & 1ULL);
}

// ============================================================================
// 3. Chimera-Nano v3 Supervisor CSRs (0x7C0 .. 0x7D4) & XCMD Opcodes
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
// 4. Real RV64A + Zabha (.b/.h) + Zacas (amocas.b/h/w/d) Atomic Primitives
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

// Zabha byte/halfword AMOs (opcode=0x2F, f3=0(.b)/1(.h), f7={f5, aq=1, rl=1})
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

// Zacas Atomic Compare-And-Swap (`amocas.b/h/w/d`: f5=00101 -> f7=0x17, rd=expected/old, rs2=desired)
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

static inline void spin_lock(volatile uint32_t *lock) {
    while (rv64a_amoswap_w(lock, 1U) != 0U) {}
}

static inline void spin_unlock(volatile uint32_t *lock) {
    rv64a_amoswap_w(lock, 0U);
}

// ============================================================================
// 5. System Clock & Timing Constants
// ============================================================================
#define SYS_CLK_HZ 30487805ULL

#ifdef SIM_FAST_TIMING
#define RTOS_TICK_CYCLES       30000ULL   // 1.0 ms (1 kHz) real-time tick @ 30 MHz
#define LCD_RESET_DELAY_CYC    64ULL
#define WASM_WDT_QUOTA         120000ULL
#define WASM_RENDER_WDT        25000000ULL
#define SW_WDT_DEADLINE_TICKS  8ULL       // 8 ms genuine RTOS WDT kill in sim
#define SHOWDOWN_HOLD_TICKS    2ULL
#else
#define RTOS_TICK_CYCLES       30000ULL   // 1.0 ms (1 kHz) real-time tick @ 30 MHz
#define LCD_RESET_DELAY_CYC    150000ULL
#define WASM_WDT_QUOTA         1500000ULL // 50 ms deterministic HW I16 DoS watchdog
#define WASM_RENDER_WDT        25000000ULL
#define SW_WDT_DEADLINE_TICKS  200ULL     // 200 ms genuine frame-deadline miss -> RTOS WDT kill
#define SHOWDOWN_HOLD_TICKS    1200ULL
#endif

static inline uint64_t ws_grb(uint8_t r, uint8_t g, uint8_t b) {
    return ((uint64_t)g << 16) | ((uint64_t)r << 8) | (uint64_t)b;
}

#endif // SOC_REGS_H_
