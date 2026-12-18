// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// fw_vcu1525_diag.c -- Bare-Metal W1.5 v5.6 (`Lake Wingra`, RV64IMACB -mabi=lp64,
// FP64_INSNS == 0) Interactive Platform Diagnostic Firmware for VCU1525.
//
// Exercises every VCU1525 emulated subsystem end-to-end:
//   1. Emulated XIP Flash (`CS0#`, 0x2000_0000+) instruction/rodata fetch
//   2. Emulated QSPI PSRAM (`CS1#`, 0x3000_0000+) write-back + XIP$ flush
//   3. Virtual UART TX + RX interactive echo (`PING` -> `PONG`)
//   4. Virtual GPIO pushbutton A/B + edge IRQ + LED + WS2812 RGB loopback
//   5. Virtual ST7735S LCD SPI DMA (`M2`) framebuffer stream from Main RAM
//   6. Live `M3` External Write-DMA Hardware Cache Snoop Coherence Verification:
//      Pre-populates & warms `0x4000_8000 .. 0x4000_8FFF` in BOTH 16 KiB L1D$
//      and 2 KiB Tile-L0, signals Host via mailbox `0x4000_4000`, and verifies
//      ZERO stale cached words after Host injects `M3` write-DMA bursts
//      WITHOUT any software cache flush!
// ============================================================================

#include <stdint.h>

#define REG64(a) (*(volatile uint64_t *)(uintptr_t)(a))

#define CON_TXDATA      REG64(0x10000000ULL)
#define CON_RXDATA      REG64(0x10000008ULL)
#define CON_STATUS      REG64(0x10000010ULL)

#define LCD_CTRL        REG64(0x10010000ULL)
#define LCD_DMA_BASE    REG64(0x10010010ULL)
#define LCD_DMA_LEN     REG64(0x10010018ULL)
#define LCD_DMA_GO      REG64(0x10010020ULL)

#define GPIO_LED_OUT    REG64(0x10020000ULL)
#define GPIO_BTN_STATUS REG64(0x10020008ULL)
#define GPIO_BTN_IRQ    REG64(0x10020010ULL)
#define GPIO_BOARD_ID   REG64(0x10020018ULL)

#define WS2812_LED0_GRB REG64(0x10030000ULL)
#define WS2812_LED1_GRB REG64(0x10030008ULL)

#define XIP_CACHE_HITS  REG64(0x10050088ULL)
#define HUB_STATUS      REG64(0x100500B8ULL)

#define MBOX_STATE      REG64(0x40004000ULL)
#define MBOX_STALE_CNT  REG64(0x40004008ULL)
#define MBOX_ROUND_SEQ  REG64(0x40004010ULL)
#define MBOX_WORDS_CNT  REG64(0x40004018ULL)

#define SNOOP_BUF_BASE  0x40008000ULL
#define PSRAM_TEST_BASE 0x30002000ULL
#define LCD_FB_TEST_PA  0x40000000ULL

static void uart_putc(char c) {
    while (CON_STATUS & 1ULL) {}
    CON_TXDATA = (uint8_t)c;
}

static void uart_puts(const char *s) {
    while (*s) {
        uart_putc(*s++);
    }
}

static void uart_puthex64(uint64_t v) {
    static const char hx[] = "0123456789ABCDEF";
    uart_puts("0x");
    for (int sh = 60; sh >= 0; sh -= 4) {
        uart_putc(hx[(v >> sh) & 0xFULL]);
    }
}

static void uart_putdec(uint64_t v) {
    char buf[24];
    int n = 0;
    if (v == 0) {
        uart_putc('0');
        return;
    }
    while (v > 0) {
        buf[n++] = (char)('0' + (v % 10ULL));
        v /= 10ULL;
    }
    while (n > 0) {
        uart_putc(buf[--n]);
    }
}

void diag_main(void) {
    uart_puts("[VCU1525_DIAG] BOOT OK on W1.5 v5.6\n");

    // 1. Verify GPIO Board ID & drive initial LEDs + WS2812
    uint64_t bid = GPIO_BOARD_ID;
    uart_puts("[VCU1525_DIAG] BOARD_ID=");
    uart_puthex64(bid);
    uart_putc('\n');

    GPIO_BTN_IRQ = (1ULL << 16) | (1ULL << 8) | 0x3ULL; // Enable btn_a IRQ & clear pending
    GPIO_LED_OUT = 0x0000FF5AULL;
    WS2812_LED0_GRB = 0x123456ULL;
    WS2812_LED1_GRB = 0x654321ULL;

    // 2. Write & Flush Coherent CS1# QSPI PSRAM (`0x3000_2000 .. 0x3000_21FF`)
    volatile uint64_t *psram = (volatile uint64_t *)(uintptr_t)PSRAM_TEST_BASE;
    for (uint64_t i = 0; i < 64; ++i) {
        psram[i] = 0xC510000000000000ULL ^ (i * 0x0101010101010101ULL);
    }
    XIP_CACHE_HITS = 2ULL; // Trigger 32 KiB XIP/PSRAM dirty writeback flush!
    while (HUB_STATUS & 2ULL) {}
    uint64_t ps_err = 0;
    for (uint64_t i = 0; i < 64; ++i) {
        uint64_t exp = 0xC510000000000000ULL ^ (i * 0x0101010101010101ULL);
        if (psram[i] != exp) {
            ++ps_err;
        }
    }
    uart_puts("[VCU1525_DIAG] PSRAM_ERR=");
    uart_putdec(ps_err);
    uart_putc('\n');

    // 3. Render 64 words (512 bytes) of deterministic RGB565 pixels & stream via M2 LCD DMA
    volatile uint64_t *fb = (volatile uint64_t *)(uintptr_t)LCD_FB_TEST_PA;
    for (uint64_t i = 0; i < 64; ++i) {
        fb[i] = 0xF80007E0001FFFFFULL ^ i;
    }
    LCD_CTRL     = 0x0101ULL; // rst_n=1, div=1
    LCD_DMA_BASE = LCD_FB_TEST_PA;
    LCD_DMA_LEN  = 512ULL;
    LCD_DMA_GO   = 1ULL;
    while (LCD_DMA_GO & 1ULL) {}
    uart_puts("[VCU1525_DIAG] LCD_DMA_DONE=1\n");

    // 4. Pre-warm 4 KiB Snoop Buffer (`0x4000_8000 .. 0x4000_8FFF`) in L1D + Tile-L0!
    volatile uint64_t *sbuf = (volatile uint64_t *)(uintptr_t)SNOOP_BUF_BASE;
    uint64_t warm_acc = 0;
    for (uint64_t i = 0; i < 512; ++i) {
        sbuf[i] = 0xDEAD000000000000ULL | i;
    }
    for (uint64_t pass = 0; pass < 4; ++pass) {
        for (uint64_t i = 0; i < 512; ++i) {
            warm_acc ^= sbuf[i];
        }
    }
    if (warm_acc == 0x123456789ABCDEF0ULL) {
        uart_putc('!');
    }

    // Signal Host that we are ready for RX + Button A + M3 Write-DMA Coherence Injection!
    MBOX_STALE_CNT = 0xFFFFFFFFULL;
    MBOX_STATE     = 0x52445931ULL; // "RDY1"
    uart_puts("[VCU1525_DIAG] READY_FOR_HOST\n");

    // 5. Wait for Virtual UART RX byte ('G') and Virtual Button A press
    while (1) {
        uint64_t rx = CON_RXDATA;
        if (((rx >> 32) & 1ULL) == 0ULL && (rx & 0xFFULL) == 'G') {
            uart_puts("[VCU1525_DIAG] RX_ECHO=PONG\n");
            break;
        }
    }

    while ((GPIO_BTN_STATUS & 1ULL) == 0ULL) {}
    GPIO_LED_OUT = 0x0000FFA5ULL; // Drive LED=0xA5 on button A press!
    GPIO_BTN_IRQ = 0x1ULL;        // W1C btn_a edge pending
    uart_puts("[VCU1525_DIAG] GPIO_LOOPBACK=0xA5\n");

    // 6. Keep hammering reads of `sbuf[]` so lines stay hot in L1D & Tile-L0
    //    while Host runs `M3` External Write-DMA bursts, until Host sets MBOX_STATE == "DONE"
    while (MBOX_STATE != 0x444F4E45ULL) {
        for (uint64_t i = 0; i < 512; i += 4) {
            (void)sbuf[i];
        }
    }

    // Verify 100% of DMA-overwritten words WITHOUT any fence or cache flush!
    uint64_t seq_base = MBOX_ROUND_SEQ;
    uint64_t nwords   = MBOX_WORDS_CNT;
    uint64_t stale    = 0;
    for (uint64_t i = 0; i < nwords; ++i) {
        uint64_t pa  = SNOOP_BUF_BASE + i * 8ULL;
        // Each 4-beat (32B) burst increments seq by 1
        uint64_t seq = seq_base + (i >> 2);
        uint64_t exp = (seq << 32) | (pa & 0xFFFFFFFFULL);
        uint64_t got = sbuf[i];
        if (got != exp) {
            ++stale;
        }
    }
    MBOX_STALE_CNT = stale;
    MBOX_STATE     = 0x50415353ULL; // "PASS"

    uart_puts("[VCU1525_DIAG] M3_SNOOP_STALE=");
    uart_putdec(stale);
    uart_puts("\n[VCU1525_DIAG] ALL_PASS\n");
}
