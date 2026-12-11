// SPDX-License-Identifier: Apache-2.0
// Tang Console 138K v4 Stage-0 On-Chip BootROM (`0x8000_0000`, <= 4 KiB code in 16 KiB BRAM)
// Probes W25Q64 JEDEC via MMIO, waits for DDR3 calibration, verifies the 64-byte MRV4
// header & streaming Castagnoli CRC-32C directly over Hardware SPI Flash XIP (`0x2050_0000`),
// copies `.data` & zeroes `.bss`, writes the Stage-0 handoff struct (`0x8000_3F00`),
// executes `fence.i`, and jumps straight into XIP main firmware (`0x2050_0040`)!
#include <stdint.h>

#define REG64(addr)         (*(volatile uint64_t *)(uintptr_t)(addr))
#define CON_TXDATA          REG64(0x10000000ULL)
#define CON_RXDATA          REG64(0x10000008ULL)
#define CON_STATUS          REG64(0x10000010ULL)
#define GPIO_BTN_STATUS     REG64(0x10020008ULL)
#define FLASH_TXRX          REG64(0x10040000ULL)
#define FLASH_CTRL          REG64(0x10040008ULL)
#define FLASH_STATUS        REG64(0x10040010ULL)
#define L2_CTRL             REG64(0x10050040ULL)

#define XIP_FW_BASE         0x20600000ULL
#define XIP_HDR_MAGIC       0x4D525634U  // "MRV4"
#define STAGE0_HANDOFF_ADDR 0x80003F00ULL
#define STAGE0_HANDOFF_MAG  0x53544730U  // "STG0"

typedef struct {
    uint32_t magic;
    uint32_t header_ver;
    uint32_t payload_len;
    uint32_t crc32c;
    uint64_t entry_pc;
    uint64_t data_lma;
    uint64_t data_vma;
    uint64_t data_len;
    uint64_t bss_vma;
    uint64_t bss_len;
} xip_mrv4_hdr_t;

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

static inline uint64_t rd_mcycle(void) {
    uint64_t v;
    __asm__ volatile("csrr %0, mcycle" : "=r"(v));
    return v;
}

static void s0_putc(char c) {
    if (c == '\n') {
        while (CON_STATUS & 1ULL) {}
        CON_TXDATA = (uint64_t)'\r';
    }
    while (CON_STATUS & 1ULL) {}
    CON_TXDATA = (uint64_t)(uint8_t)c;
}

static void s0_puts(const char *s) {
    while (*s) s0_putc(*s++);
}

static void s0_put_hex(uint64_t v, int nibbles) {
    static const char hx[] = "0123456789ABCDEF";
    for (int i = nibbles - 1; i >= 0; --i) {
        s0_putc(hx[(v >> (i * 4)) & 0xFULL]);
    }
}

static void s0_put_u64(uint64_t v) {
    char buf[24];
    int n = 0;
    if (v == 0ULL) { s0_putc('0'); return; }
    while (v > 0ULL) { buf[n++] = (char)('0' + (v % 10ULL)); v /= 10ULL; }
    while (n > 0) s0_putc(buf[--n]);
}

static uint8_t s0_spi_xfer(uint8_t tx) {
    while (FLASH_STATUS & 1ULL) {}
    FLASH_TXRX = (uint64_t)tx;
    while (FLASH_STATUS & 1ULL) {}
    return (uint8_t)(FLASH_TXRX & 0xFFULL);
}

static uint32_t s0_read_jedec(void) {
    FLASH_CTRL = 1ULL | (2ULL << 8);
    s0_spi_xfer(0x9FU);
    uint32_t b0 = s0_spi_xfer(0xFFU);
    uint32_t b1 = s0_spi_xfer(0xFFU);
    uint32_t b2 = s0_spi_xfer(0xFFU);
    FLASH_CTRL = 0ULL | (2ULL << 8);
    return (b0 << 16) | (b1 << 8) | b2;
}

// Fast 16-entry Castagnoli (0x82F63B78) nibble lookup table (64 B, 8x faster than bit-loop!)
static const uint32_t k_crc32c_nib[16] = {
    0x00000000U, 0x105EC76FU, 0x20BD8EDEU, 0x30E349B1U,
    0x417B1DBCU, 0x5125DAD3U, 0x61C69362U, 0x7198540DU,
    0x82F63B78U, 0x92A8FC17U, 0xA24BB5A6U, 0xB21572C9U,
    0xC38D26C4U, 0xD3D3E1ABU, 0xE330A81AU, 0xF36E6F75U
};

static inline uint32_t crc32c_byte(uint32_t c, uint8_t b) {
    c ^= (uint32_t)b;
    c = (c >> 4) ^ k_crc32c_nib[c & 0xFU];
    c = (c >> 4) ^ k_crc32c_nib[c & 0xFU];
    return c;
}

static uint32_t s0_crc32c_xip64(uint64_t addr, uint32_t len) {
    uint32_t c = 0xFFFFFFFFU;
    uint32_t n_words = len >> 3;
    const volatile uint64_t *p = (const volatile uint64_t *)(uintptr_t)addr;
    for (uint32_t i = 0; i < n_words; ++i) {
        uint64_t w = p[i];
        c = crc32c_byte(c, (uint8_t)(w));
        c = crc32c_byte(c, (uint8_t)(w >> 8));
        c = crc32c_byte(c, (uint8_t)(w >> 16));
        c = crc32c_byte(c, (uint8_t)(w >> 24));
        c = crc32c_byte(c, (uint8_t)(w >> 32));
        c = crc32c_byte(c, (uint8_t)(w >> 40));
        c = crc32c_byte(c, (uint8_t)(w >> 48));
        c = crc32c_byte(c, (uint8_t)(w >> 56));
    }
    uint32_t rem = len & 7U;
    if (rem) {
        uint64_t w = p[n_words];
        for (uint32_t k = 0; k < rem; ++k) {
            c = crc32c_byte(c, (uint8_t)(w >> (k * 8U)));
        }
    }
    return ~c;
}

static void s0_rescue_shell(uint32_t jedec, uint32_t magic, uint32_t exp_crc, uint32_t got_crc) {
    s0_puts("[STAGE0] XIP_CRC_FAIL jedec=0x"); s0_put_hex(jedec, 6);
    s0_puts(" magic=0x"); s0_put_hex(magic, 8);
    s0_puts(" exp=0x"); s0_put_hex(exp_crc, 8);
    s0_puts(" got=0x"); s0_put_hex(got_crc, 8);
    s0_puts("\n[STAGE0] Rescue halt (reflash W25Q64 @ 0x600000 or send 'r' to retry)\n");
    while (1) {
        if ((CON_STATUS & (1ULL << 2)) == 0ULL) {
            uint64_t rx = CON_RXDATA;
            if ((rx & (1ULL << 31)) == 0ULL && ((rx & 0xFFULL) == 'r')) {
                void (*restart_fn)(void) = (void (*)(void))(uintptr_t)0x80000000ULL;
                restart_fn();
            }
        }
    }
}

void stage0_main(void) {
    uint64_t t0 = rd_mcycle();

    // Wait for POR stable & DDR3 calibration
    while ((GPIO_BTN_STATUS & (1ULL << 2)) == 0ULL) {}
    while ((L2_CTRL & (1ULL << 30)) == 0ULL) {}

    // Probe W25Q64 JEDEC via MMIO before any XIP reads (zero bus contention!)
    uint32_t jedec = s0_read_jedec();

    s0_puts("\n[STAGE0] Tang138K-v4 BootROM (16KiB/8-DPB) JEDEC=0x");
    s0_put_hex(jedec, 6);
    s0_puts(" XIP=0x20600000\n");

    // Read 64-byte MRV4 header straight through Hardware SPI Flash XIP!
    union {
        uint64_t       w[8];
        xip_mrv4_hdr_t h;
    } hdr_u;
    const volatile uint64_t *xip_hdr = (const volatile uint64_t *)(uintptr_t)XIP_FW_BASE;
    for (int i = 0; i < 8; ++i) hdr_u.w[i] = xip_hdr[i];
    const xip_mrv4_hdr_t *hdr = &hdr_u.h;

    if (hdr->magic != XIP_HDR_MAGIC || hdr->header_ver != 1U ||
        hdr->payload_len == 0U || hdr->payload_len > (3U * 1024U * 1024U) ||
        hdr->entry_pc != (XIP_FW_BASE + 0x40ULL)) {
        s0_rescue_shell(jedec, hdr->magic, hdr->crc32c, 0U);
    }

    // Verify full XIP payload via streaming Castagnoli CRC-32C over Hardware XIP
    uint32_t got_crc = s0_crc32c_xip64(XIP_FW_BASE + 0x40ULL, hdr->payload_len);
    if (got_crc != hdr->crc32c) {
        s0_rescue_shell(jedec, hdr->magic, hdr->crc32c, got_crc);
    }

    // Copy initialized .data from XIP LMA -> BRAM_RAM VMA (64-bit aligned)
    if (hdr->data_len > 0ULL && hdr->data_vma >= 0x80001000ULL &&
        (hdr->data_vma + hdr->data_len) <= STAGE0_HANDOFF_ADDR) {
        const volatile uint64_t *src = (const volatile uint64_t *)(uintptr_t)hdr->data_lma;
        volatile uint64_t       *dst = (volatile uint64_t *)(uintptr_t)hdr->data_vma;
        uint64_t n64 = (hdr->data_len + 7ULL) >> 3;
        for (uint64_t i = 0; i < n64; ++i) dst[i] = src[i];
    }

    // Zero .bss in BRAM_RAM
    if (hdr->bss_len > 0ULL && hdr->bss_vma >= 0x80001000ULL &&
        (hdr->bss_vma + hdr->bss_len) <= STAGE0_HANDOFF_ADDR) {
        volatile uint64_t *dst = (volatile uint64_t *)(uintptr_t)hdr->bss_vma;
        uint64_t n64 = (hdr->bss_len + 7ULL) >> 3;
        for (uint64_t i = 0; i < n64; ++i) dst[i] = 0ULL;
    }

    uint64_t boot_cyc = rd_mcycle() - t0;

    // Write Stage-0 -> XIP Firmware Handoff Struct (`0x8000_3F00`)
    volatile stage0_handoff_t *ho = (volatile stage0_handoff_t *)(uintptr_t)STAGE0_HANDOFF_ADDR;
    ho->magic       = STAGE0_HANDOFF_MAG;
    ho->header_ver  = hdr->header_ver;
    ho->xip_base    = (uint32_t)XIP_FW_BASE;
    ho->payload_len = hdr->payload_len;
    ho->crc32c      = got_crc;
    ho->jedec       = jedec;
    ho->xip_crc_ok  = 1U;
    ho->boot_cycles = (uint32_t)boot_cyc;

    s0_puts("[STAGE0] XIP_HDR_OK len="); s0_put_u64(hdr->payload_len);
    s0_puts(" crc=0x"); s0_put_hex(got_crc, 8);
    s0_puts(" entry=0x"); s0_put_hex(hdr->entry_pc, 8);
    s0_puts(" cyc="); s0_put_u64(boot_cyc);
    s0_puts("\n");

    // Flush 32 KiB L1 I-Cache & jump directly into Hardware SPI Flash XIP!
    __asm__ volatile("fence.i" ::: "memory");
    void (*entry_fn)(void) = (void (*)(void))(uintptr_t)hdr->entry_pc;
    entry_fn();
    while (1) { __asm__ volatile("wfi"); }
}
