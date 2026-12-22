/* SPDX-License-Identifier: Apache-2.0 */
/* Test 1 Smoke ELF: Virtual 16550A UART + CLINT mtime + DDR4 + tohost=1 */
#include <stdint.h>

extern void write_tohost_and_halt(uint64_t code);

static inline void uart_putc(char c) {
    volatile uint32_t *thr = (volatile uint32_t *)0x10000000ULL;
    volatile uint32_t *lsr = (volatile uint32_t *)0x10000014ULL;
    while (((*lsr) & 0x20U) == 0U) { }
    *thr = (uint32_t)(uint8_t)c;
}

static void uart_puts(const char *s) {
    while (*s) uart_putc(*s++);
}

static void uart_puthex64(uint64_t v) {
    static const char hex[] = "0123456789abcdef";
    uart_puts("0x");
    for (int i = 60; i >= 0; i -= 4) uart_putc(hex[(v >> i) & 0xFU]);
}

int main(void) {
    volatile uint64_t *mtime = (volatile uint64_t *)0x0200BFF8ULL;
    volatile uint64_t *res   = (volatile uint64_t *)0x80001040ULL;

    uint64_t t0 = *mtime;
    uint64_t sum = 0;
    for (uint64_t i = 1; i <= 256; ++i) sum += i * i;
    uint64_t t1 = *mtime;

    uint64_t cyc = 0, ins = 0;
    __asm__ volatile("csrr %0, mcycle"   : "=r"(cyc));
    __asm__ volatile("csrr %0, minstret" : "=r"(ins));

    res[0] = 0x5734333150415353ULL; /* "W431PASS" */
    res[1] = sum;                   /* sum_{i=1..256} i^2 = 5625216 = 0x55D580 */
    res[2] = t0;
    res[3] = t1;
    res[4] = cyc;
    res[5] = ins;

    uart_puts("W4_V31_SILICON_OK\n");
    uart_puts("SUM="); uart_puthex64(sum);
    uart_puts(" MT0="); uart_puthex64(t0);
    uart_puts(" MT1="); uart_puthex64(t1);
    uart_puts(" CYC="); uart_puthex64(cyc);
    uart_puts(" INS="); uart_puthex64(ins);
    uart_puts("\n");

    __asm__ volatile(".word 0x0025200F" :: "r"(res)); /* cbo.flush (a0) */
    uint64_t ok = (sum == 5625216ULL && t1 > t0) ? 1ULL : 3ULL;
    write_tohost_and_halt(ok);
    return 0;
}
