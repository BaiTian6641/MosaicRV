/* SPDX-License-Identifier: Apache-2.0 */
/* Shared Bare-Metal Runtime & MMIO Definitions for Lake Wingra W1.5 v5.8 VCU1525 Silicon ELFs */
#ifndef W15_SILICON_COMMON_H_
#define W15_SILICON_COMMON_H_

#include <stdint.h>
#include <stddef.h>

/* Canonical Lake Wingra v5.8 SoC MMIO Map */
#define CLINT_BASE          0x02000000ULL
#define PLIC_BASE           0x0C000000ULL
#define CON_BASE            0x10000000ULL
#define UART16550_BASE      0x10001000ULL
#define LCD_BASE            0x10010000ULL
#define GPIO_BASE           0x10020000ULL
#define WS2812_BASE         0x10030000ULL
#define L0_PMU_BASE         0x10050000ULL
#define HPIO_BASE           0x10060000ULL
#define DDR_BASE            0x40000000ULL
#define MILLI_ROM_BASE      0x00010000ULL

/* VCU1525 Extended Bench Registers inside SLV_L0 (`0x1005_0100..0x1005_0138`) */
#define REG_SYSMON_RAW      (L0_PMU_BASE + 0x100ULL)
#define REG_SYSMON_TRIP     (L0_PMU_BASE + 0x108ULL)
#define REG_TOHOST          (L0_PMU_BASE + 0x110ULL)
#define REG_HPIO_BENCH_MODE (L0_PMU_BASE + 0x118ULL)
#define REG_HPIO_BENCH_ST0  (L0_PMU_BASE + 0x120ULL)
#define REG_HPIO_BENCH_ST1  (L0_PMU_BASE + 0x128ULL)
#define REG_M3_DMA_PA       (L0_PMU_BASE + 0x130ULL)
#define REG_M3_DMA_DATA     (L0_PMU_BASE + 0x138ULL)

static inline void     wr32(uint64_t a, uint32_t v) { *(volatile uint32_t *)a = v; }
static inline uint32_t rd32(uint64_t a)             { return *(volatile uint32_t *)a; }
static inline void     wr64(uint64_t a, uint64_t v) { *(volatile uint64_t *)a = v; }
static inline uint64_t rd64(uint64_t a)             { return *(volatile uint64_t *)a; }

static inline uint64_t rd_mcycle(void) {
    uint64_t v;
    __asm__ volatile("csrr %0, mcycle" : "=r"(v));
    return v;
}
static inline uint64_t rd_minstret(void) {
    uint64_t v;
    __asm__ volatile("csrr %0, minstret" : "=r"(v));
    return v;
}

static inline void delay_cycles(uint64_t n) {
    uint64_t t0 = rd_mcycle();
    while ((rd_mcycle() - t0) < n) {
        __asm__ volatile("nop");
    }
}

/* NS16550A TX (`0x1000_1000`, `BAUD_DIV=16` captured into 8 KiB JTAG BRAM!) */
static inline void uart_putc(char c) {
    while ((rd32(UART16550_BASE + 0x14U) & 0x20U) == 0U) { }
    wr32(UART16550_BASE + 0x00U, (uint32_t)(uint8_t)c);
}

static inline void uart_puts(const char *s) {
    while (*s) uart_putc(*s++);
}

static inline void uart_put_hex64(uint64_t v) {
    static const char h[] = "0123456789abcdef";
    uart_puts("0x");
    for (int i = 60; i >= 0; i -= 4) uart_putc(h[(v >> i) & 0xFU]);
}

static inline void uart_put_hex32(uint32_t v) {
    static const char h[] = "0123456789abcdef";
    uart_puts("0x");
    for (int i = 28; i >= 0; i -= 4) uart_putc(h[(v >> i) & 0xFU]);
}

static inline void uart_put_dec(int64_t v) {
    char buf[24];
    int n = 0;
    uint64_t u;
    if (v < 0) {
        uart_putc('-');
        u = (uint64_t)(-v);
    } else {
        u = (uint64_t)v;
    }
    if (u == 0U) {
        uart_putc('0');
        return;
    }
    while (u > 0U) {
        buf[n++] = (char)('0' + (u % 10U));
        u /= 10U;
    }
    while (n > 0) uart_putc(buf[--n]);
}

static inline void uart_put_u64(uint64_t u) {
    char buf[24];
    int n = 0;
    if (u == 0U) {
        uart_putc('0');
        return;
    }
    while (u > 0U) {
        buf[n++] = (char)('0' + (u % 10U));
        u /= 10U;
    }
    while (n > 0) uart_putc(buf[--n]);
}

static inline void uart_flush(void) {
    while ((rd32(UART16550_BASE + 0x14U) & 0x40U) == 0U) { }
    delay_cycles(400ULL);
}

static inline void l2_flush_wb(void) {
    wr64(L0_PMU_BASE + 0x40ULL, 0x3ULL); /* L2_EN=1 | L2_FLUSH_WB=1 */
    while (((rd64(L0_PMU_BASE + 0x40ULL) >> 31) & 1ULL) != 0ULL) {
        __asm__ volatile("nop");
    }
}

static inline void silicon_finish(uint64_t tohost_code) {
    uart_flush();
    l2_flush_wb();
    wr64(REG_TOHOST, tohost_code);
    for (;;) {
        __asm__ volatile("wfi");
    }
}

/* Convert SYSMONE4 ADC16 raw temperature to deci-Celsius (0.1 C units) in pure integer math!
 * UltraScale+ SYSMONE4 formula: T(C) = raw * 509.3140064 / 65536 - 280.2308787
 * T_dC = (raw * 5093140ULL) / 65536000ULL - 2802 (wait: 5093.14 * raw / 65536 - 2802.31) */
static inline int32_t sysmon_raw_to_deci_c(uint16_t raw) {
    int64_t num = (int64_t)raw * 509314LL;
    int64_t dc  = (num / 6553600LL) - 2802LL;
    return (int32_t)dc;
}

/* Convert SYSMONE4 ADC16 raw voltage to millivolts: V(mV) = raw * 3000 / 65536 */
static inline uint32_t sysmon_raw_to_mv(uint16_t raw) {
    return (uint32_t)(((uint64_t)raw * 3000ULL) >> 16);
}

static inline void print_sysmon_line(const char *tag) {
    uint64_t raw = rd64(REG_SYSMON_RAW);
    uint64_t trp = rd64(REG_SYSMON_TRIP);
    uint16_t t_raw = (uint16_t)(raw & 0xFFFFU);
    uint16_t vi    = (uint16_t)((raw >> 16) & 0xFFFFU);
    uint16_t va    = (uint16_t)((raw >> 32) & 0xFFFFU);
    uint16_t vb    = (uint16_t)((raw >> 48) & 0xFFFFU);
    int32_t  dc    = sysmon_raw_to_deci_c(t_raw);
    uart_puts("[SYSMON "); uart_puts(tag);
    uart_puts("] temp=");
    if (dc < 0) { uart_putc('-'); dc = -dc; }
    uart_put_dec(dc / 10); uart_putc('.'); uart_put_dec(dc % 10);
    uart_puts("C (raw="); uart_put_hex32(t_raw);
    uart_puts(") vccint="); uart_put_u64(sysmon_raw_to_mv(vi));
    uart_puts("mV vccaux="); uart_put_u64(sysmon_raw_to_mv(va));
    uart_puts("mV vccbram="); uart_put_u64(sysmon_raw_to_mv(vb));
    uart_puts("mV trip="); uart_put_u64(trp);
    uart_putc('\n');
}

#endif /* W15_SILICON_COMMON_H_ */
