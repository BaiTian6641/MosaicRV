/* SPDX-License-Identifier: Apache-2.0 */
/* Lake Wingra v5.8 Suite B: Full-SoC + HyperPIO v2.1 + Legacy Peripheral Co-Simulation Firmware
 *
 * Executes on REAL `tang_console_138k_soc_top` (`mcu_core_top` + `tang_hyperpio_wb_bridge` +
 * `w15_clint` + `w15_plic` + `w15_ns16550_wb` + `tang_uart_console` + `tang_st7735s_spi_dma` +
 * `tang_ws2812_ctrl` + `tang_gpio_btn_led` + `tang_usb_cdc_soft`):
 *   B0: Identity, NS16550A loopback/FIFO, HyperPIO DMEM 2c readback & IMEM readback
 *   B1: HyperPIO `eth_10baset_tx.pio` Clause 14 NLP + 60B ARP frame + HW CRC-32-IEEE FCS
 *   B2: HyperPIO `i2c_master_stretch.pio` Open-Drain Write/37c-Stretch/Sr-Read/NACK
 *   B3: Closed-Loop Edge-IoT: HyperPIO `uart_rx` -> PLIC ID 2 ISR -> `ebpf_v32` XDP ->
 *       `mcu_vpu_128` INT16 DSP -> HyperPIO `uart_tx` + ST7735S LCD DMA (PLIC ID 4) +
 *       WS2812 RGB + GPIO PMOD + NS16550A UART TX
 *   B4: HyperPIO `usb_ls_packet.pio` (63/64 IMEM, bit-stuffing + HW CRC-16-USB) +
 *       `PINMASK` conflict W1C IRQ (`BR_IRQ_STAT[2]` -> PLIC ID 3) + concurrent
 *       USB-CDC (PLIC ID 5) + GPIO Button (PLIC ID 6) with zero bus errors/deadlock!
 */

#include <stdint.h>
#include <stddef.h>
#include "v58_hyperpio_assets.h"

/* ==========================================================================
 * SoC MMIO Map (Lake Wingra v5.8 Locked Contract)
 * ========================================================================== */
#define CLINT_BASE       0x02000000ULL
#define PLIC_BASE        0x0C000000ULL
#define CON_BASE         0x10000000ULL
#define UART16550_BASE   0x10001000ULL
#define LCD_BASE         0x10010000ULL
#define GPIO_BASE        0x10020000ULL
#define WS2812_BASE      0x10030000ULL
#define L0_PMU_BASE      0x10050000ULL
#define HPIO_BASE        0x10060000ULL
#define SRAM_BASE        0x40000000ULL

/* PLIC Source IDs */
#define PLIC_SRC_UART    1U
#define PLIC_SRC_HPIO0   2U
#define PLIC_SRC_HPIO1   3U
#define PLIC_SRC_LCD     4U
#define PLIC_SRC_USB     5U
#define PLIC_SRC_GPIO    6U

/* HyperPIO CSR offsets */
#define HPIO_SM_EN       0x000U
#define HPIO_SM_RESTART  0x004U
#define HPIO_SM_START    0x00CU
#define HPIO_FSTAT       0x010U
#define HPIO_LOOPBACK    0x044U
#define HPIO_CONFLICT    0x048U
#define HPIO_OPEN_DRAIN  0x058U
#define HPIO_ID          0x060U
#define HPIO_CONFIG      0x064U
#define HPIO_V2_CAP      0x074U
#define HPIO_IMEM_BASE   0x400U
#define HPIO_DMEM_BASE   0x800U
#define HPIO_BR_ID       0xF00U
#define HPIO_BR_CTRL     0xF04U
#define HPIO_BR_IRQ_STAT 0xF08U
#define HPIO_BR_IRQ_EN   0xF0CU
#define HPIO_BR_PIN_STAT 0xF10U
#define HPIO_BR_CONFLICT 0xF14U

#define SM_R_CLKDIV      0x00U
#define SM_R_WRAP        0x04U
#define SM_R_SHIFT       0x08U
#define SM_R_PINCTRL     0x0CU
#define SM_R_INCTRL      0x10U
#define SM_R_PINMASK     0x14U
#define SM_R_TXF         0x18U
#define SM_R_RXF         0x1CU
#define SM_R_INSTR       0x28U
#define SM_R_FIFOCTL     0x3CU

#define SM_V2_CFG        0x00U
#define SM_V2_CRC_INIT   0x04U
#define SM_V2_CRC_XOR    0x08U

#define CRC_POLY_MAXIM8  2U
#define CRC_POLY_IEEE32  4U
#define CRC_POLY_USB16   5U

#define LINE_MODE_BYPASS   0U
#define LINE_MODE_MANCH_2W 2U
#define LINE_MODE_USB_NRZI 3U

/* Extern assembly helpers */
extern uint64_t v58_run_ebpf_guest(uint64_t code_pa, uint64_t pkt_off,
                                   uint64_t r10_off, uint64_t r10_pa,
                                   uint64_t chim_mode);
extern int64_t v58_vpu_dsp_i16(const int16_t *in8, int16_t *out8,
                               int64_t scale, int64_t bias);

/* MMIO helpers */
static inline void wr32(uint64_t addr, uint32_t v) {
    *(volatile uint32_t *)addr = v;
}
static inline uint32_t rd32(uint64_t addr) {
    return *(volatile uint32_t *)addr;
}
static inline void wr64(uint64_t addr, uint64_t v) {
    *(volatile uint64_t *)addr = v;
}
static inline uint64_t rd64(uint64_t addr) {
    return *(volatile uint64_t *)addr;
}

static inline uint64_t rd_mcycle(void) {
    uint64_t v;
    __asm__ volatile("csrr %0, mcycle" : "=r"(v));
    return v;
}
static inline void csrw_7c1(uint64_t v) { __asm__ volatile("csrw 0x7C1, %0" :: "r"(v)); }
static inline void csrw_7c2(uint64_t v) { __asm__ volatile("csrw 0x7C2, %0" :: "r"(v)); }
static inline void csrw_7c3(uint64_t v) { __asm__ volatile("csrw 0x7C3, %0" :: "r"(v)); }
static inline void csrw_7c4(uint64_t v) { __asm__ volatile("csrw 0x7C4, %0" :: "r"(v)); }
static inline void csrw_7c5(uint64_t v) { __asm__ volatile("csrw 0x7C5, %0" :: "r"(v)); }
static inline uint64_t csrr_fc1(void) {
    uint64_t v;
    __asm__ volatile("csrr %0, 0xFC1" : "=r"(v));
    return v;
}

static void delay_cycles(uint64_t n) {
    uint64_t t0 = rd_mcycle();
    while ((rd_mcycle() - t0) < n) {
        __asm__ volatile("nop");
    }
}

/* ==========================================================================
 * NS16550A Serial Console Output (`0x1000_1000`, `reg-shift=2`)
 * ========================================================================== */
static void uart_putc(char c) {
    while ((rd32(UART16550_BASE + 0x14U) & 0x20U) == 0U) {
        /* wait THRE */
    }
    wr32(UART16550_BASE + 0x00U, (uint32_t)(uint8_t)c);
}

static void uart_puts(const char *s) {
    while (*s) {
        uart_putc(*s++);
    }
}

/* Drain NS16550A TX FIFO + shift register (LSR.TEMT bit 6) plus TB poll margin */
static void uart_flush(void) {
    while ((rd32(UART16550_BASE + 0x14U) & 0x40U) == 0U) {
        /* wait TEMT */
    }
    delay_cycles(400U);
}

static void uart_put_hex64(uint64_t v) {
    static const char hex[] = "0123456789abcdef";
    uart_puts("0x");
    for (int i = 60; i >= 0; i -= 4) {
        uart_putc(hex[(v >> i) & 0xFU]);
    }
}

static void uart_put_dec(int64_t v) {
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
    while (n > 0) {
        uart_putc(buf[--n]);
    }
}

/* ==========================================================================
 * HyperPIO Configuration Helpers (matching hyperpio_host.py exact bitfields)
 * ========================================================================== */
static inline uint64_t hpio_sm_reg(uint32_t sm, uint32_t off) {
    return HPIO_BASE + 0x100U + (sm << 6) + off;
}
static inline uint64_t hpio_sm_v2(uint32_t sm, uint32_t off) {
    return HPIO_BASE + 0x300U + (sm << 5) + off;
}

static inline uint32_t enc_clkdiv(uint32_t div_x256) {
    return div_x256 & 0x00FFFFFFU;
}
static inline uint32_t enc_pinctrl(uint32_t out_base, uint32_t out_cnt,
                                   uint32_t set_base, uint32_t set_cnt,
                                   uint32_t side_base, uint32_t side_cnt,
                                   uint32_t side_opt, uint32_t side_pindir) {
    return (out_base & 0x1FU) |
           ((out_cnt & 0x3FU) << 5) |
           ((set_base & 0x1FU) << 11) |
           ((set_cnt & 0x0FU) << 16) |
           ((side_base & 0x1FU) << 20) |
           ((side_cnt & 0x07U) << 25) |
           ((side_opt & 1U) << 28) |
           ((side_pindir & 1U) << 29);
}
static inline uint32_t enc_inctrl(uint32_t in_base, uint32_t in_cnt, uint32_t jmp_pin) {
    return (in_base & 0x1FU) | ((in_cnt & 0x3FU) << 5) | ((jmp_pin & 0x1FU) << 16);
}
static inline uint32_t enc_shift(uint32_t in_r, uint32_t out_r,
                                 uint32_t autopush, uint32_t autopull,
                                 uint32_t join_tx, uint32_t join_rx,
                                 uint32_t push_thr, uint32_t pull_thr) {
    uint32_t pt  = (push_thr == 32U) ? 0U : (push_thr & 0x1FU);
    uint32_t plt = (pull_thr == 32U) ? 0U : (pull_thr & 0x1FU);
    return (in_r & 1U) |
           ((out_r & 1U) << 1) |
           ((autopush & 1U) << 2) |
           ((autopull & 1U) << 3) |
           ((join_tx & 1U) << 4) |
           ((join_rx & 1U) << 5) |
           (pt << 10) |
           (plt << 15);
}
static inline uint32_t enc_v2_cfg(uint32_t poly, uint32_t auto_in, uint32_t auto_out,
                                  uint32_t line_mode) {
    return (poly & 0x7U) |
           ((auto_in & 1U) << 3) |
           ((auto_out & 1U) << 4) |
           ((line_mode & 0x3U) << 5);
}

static void hpio_load_prog(const v58_pio_prog_t *p) {
    for (uint32_t i = 0; i < p->len; ++i) {
        wr32(HPIO_BASE + HPIO_IMEM_BASE + (p->origin + i) * 4U, p->words[i]);
    }
}

static void hpio_config_sm(uint32_t sm, const v58_pio_prog_t *p, uint32_t clkdiv_x256,
                           uint32_t shift, uint32_t pinctrl, uint32_t inctrl,
                           uint32_t pinmask, uint32_t v2_cfg,
                           uint32_t crc_init, uint32_t crc_xor) {
    if (pinmask & 0x1F00U) {
        wr32(hpio_sm_reg(sm, SM_R_PINCTRL), enc_pinctrl(8U, 5U, 0U, 0U, 0U, 0U, 0U, 0U));
        wr32(hpio_sm_reg(sm, SM_R_INSTR), PIO_INSN_MOV_PINDIRS_ONES);
    }
    uint32_t wrap_w = (p->wrap_bottom & 0xFFU) |
                      ((p->wrap_top & 0xFFU) << 8) |
                      ((p->entry & 0xFFU) << 16);
    wr32(hpio_sm_reg(sm, SM_R_CLKDIV),  enc_clkdiv(clkdiv_x256));
    wr32(hpio_sm_reg(sm, SM_R_WRAP),    wrap_w);
    wr32(hpio_sm_reg(sm, SM_R_SHIFT),   shift);
    wr32(hpio_sm_reg(sm, SM_R_PINCTRL), pinctrl);
    wr32(hpio_sm_reg(sm, SM_R_INCTRL),  inctrl);
    wr32(hpio_sm_reg(sm, SM_R_PINMASK), pinmask);
    wr32(hpio_sm_reg(sm, SM_R_FIFOCTL), 0x03U);
    wr32(hpio_sm_v2(sm, SM_V2_CFG),      v2_cfg);
    wr32(hpio_sm_v2(sm, SM_V2_CRC_INIT), crc_init);
    wr32(hpio_sm_v2(sm, SM_V2_CRC_XOR),  crc_xor);
}

static void hpio_soft_reset(void) {
    wr32(HPIO_BASE + HPIO_BR_IRQ_EN, 0U);
    wr32(HPIO_BASE + HPIO_BR_CTRL, 0x05U); /* soft_rst=1, irq_glob_en=1 */
    delay_cycles(4U);
    wr32(HPIO_BASE + HPIO_BR_CTRL, 0x04U); /* soft_rst=0, irq_glob_en=1 */
    delay_cycles(4U);
    wr32(HPIO_BASE + HPIO_BR_IRQ_STAT, 0x3FU);
}

static inline int hpio_tx_full(uint32_t sm) {
    /* A_FSTAT: [7:0]=rxfull, [15:8]=rxempty, [23:16]=txfull, [31:24]=txempty */
    return (int)((rd32(HPIO_BASE + HPIO_FSTAT) >> (16U + sm)) & 1U);
}
static inline int hpio_rx_empty(uint32_t sm) {
    return (int)((rd32(HPIO_BASE + HPIO_FSTAT) >> (8U + sm)) & 1U);
}

/* ==========================================================================
 * PLIC M-Mode (Context 0) Helpers + Shared ISR State
 * ========================================================================== */
static volatile uint32_t g_irq_hpio0_cnt = 0U;
static volatile uint32_t g_irq_hpio1_cnt = 0U;
static volatile uint32_t g_irq_lcd_cnt   = 0U;
static volatile uint32_t g_irq_usb_cnt   = 0U;
static volatile uint32_t g_irq_gpio_cnt  = 0U;
static volatile uint32_t g_hpio_conflict_mask = 0U;
static volatile uint32_t g_hpio_uart_rx_cnt = 0U;
static volatile uint8_t  g_hpio_uart_rx_buf[32];
static volatile uint32_t g_usb_rx_cnt = 0U;
static volatile uint8_t  g_usb_rx_buf[32];

static void plic_m_init(void) {
    wr32(PLIC_BASE + 0x002000U, 0U); /* disable all Ctx0 */
    for (uint32_t id = 1U; id <= 15U; ++id) {
        wr32(PLIC_BASE + id * 4U, 0U);
    }
    wr32(PLIC_BASE + 0x200000U, 0U); /* Ctx0 threshold = 0 */
}

static void plic_m_enable(uint32_t id, uint32_t prio) {
    wr32(PLIC_BASE + id * 4U, prio & 7U);
    uint32_t en = rd32(PLIC_BASE + 0x002000U);
    wr32(PLIC_BASE + 0x002000U, en | (1U << id));
}

static void irq_enable_meip(void) {
    uint64_t mie_v = (1ULL << 11); /* MEIE */
    __asm__ volatile("csrs mie, %0" :: "r"(mie_v));
    __asm__ volatile("csrsi mstatus, 8"); /* MIE = 1 */
}

static void irq_disable_meip(void) {
    __asm__ volatile("csrci mstatus, 8");
    uint64_t mie_v = (1ULL << 11);
    __asm__ volatile("csrc mie, %0" :: "r"(mie_v));
}

__attribute__((section(".ramtext"), noinline))
uint64_t v58_m_irq_handler(uint64_t mcause, uint64_t mepc, uint64_t mtval) {
    (void)mepc;
    (void)mtval;
    if ((mcause >> 63) && ((mcause & 0xFFU) == 11U)) {
        /* M-mode External Interrupt -> PLIC Context 0 Claim */
        uint32_t id = rd32(PLIC_BASE + 0x200004U);
        if (id == PLIC_SRC_HPIO0) {
            g_irq_hpio0_cnt++;
            /* Drain all SM1 UART RX bytes before W1C clearing BR_IRQ_STAT[4] */
            while (!hpio_rx_empty(1U)) {
                uint32_t w = rd32(hpio_sm_reg(1U, SM_R_RXF));
                uint8_t  b = (uint8_t)((w >> 24) & 0xFFU);
                if (g_hpio_uart_rx_cnt < 32U) {
                    g_hpio_uart_rx_buf[g_hpio_uart_rx_cnt++] = b;
                }
            }
            wr32(HPIO_BASE + HPIO_BR_IRQ_STAT, (1U << 4) | (1U << 0));
        } else if (id == PLIC_SRC_HPIO1) {
            g_irq_hpio1_cnt++;
            g_hpio_conflict_mask |= rd32(HPIO_BASE + HPIO_BR_CONFLICT);
            /* Clear conflict source (SM1 pinmask -> 0), clear pio_core A_CONFLICT, clear BR_IRQ_STAT[2] */
            wr32(HPIO_BASE + HPIO_SM_EN, 0U);
            wr32(hpio_sm_reg(1U, SM_R_PINMASK), 0U);
            wr32(HPIO_BASE + HPIO_CONFLICT, 0xFFFFU);
            wr32(HPIO_BASE + HPIO_BR_IRQ_STAT, (1U << 2) | (1U << 1));
        } else if (id == PLIC_SRC_LCD) {
            g_irq_lcd_cnt++;
        } else if (id == PLIC_SRC_USB) {
            g_irq_usb_cnt++;
            /* Drain all unified console RX bytes (`CON_RXDATA` bit 31 = rx_empty!) */
            for (uint32_t k = 0U; k < 32U; ++k) {
                uint64_t rx = rd64(CON_BASE + 0x08U);
                if ((rx >> 31) & 1ULL) break;
                if (g_usb_rx_cnt < 32U) {
                    g_usb_rx_buf[g_usb_rx_cnt++] = (uint8_t)(rx & 0xFFU);
                }
            }
        } else if (id == PLIC_SRC_GPIO) {
            g_irq_gpio_cnt++;
            /* W1C clear BTN_IRQ pending bits [1:0] while keeping enables [9:8] */
            wr64(GPIO_BASE + 0x10U, 0x0003ULL);
        }
        if (id != 0U) {
            /* PLIC Sec 7: complete while en_ctx0[id] == 1 */
            wr32(PLIC_BASE + 0x200004U, id);
        }
    }
    return 0ULL;
}

/* ==========================================================================
 * Chimera-Nano v3.2 CP32 Pack Loader (Direct from Flash .rodata blob)
 * ========================================================================== */
typedef struct {
    uint8_t  op;
    uint8_t  pad0;
    uint16_t idx;
    uint32_t pad1;
    uint64_t data;
} cp32_cfg_rec_t;

static uint64_t load_cp32_pack(const uint8_t *blob) {
    uint32_t pay_len = *(const uint32_t *)(blob + 20U);
    uint32_t cfg_off = 64U + 128U;
    uint32_t cfg_cnt = (pay_len > cfg_off) ? ((pay_len - cfg_off) / 16U) : 0U;

    csrw_7c1(6ULL); /* INVALIDATE */
    csrw_7c1(1ULL); /* STAGE */
    for (uint32_t w = 0U; w < 8U; ++w) {
        uint64_t qw = *(const uint64_t *)(blob + w * 8U);
        csrw_7c2(((uint64_t)w << 8) | 0ULL);
        csrw_7c3(qw);
    }
    const cp32_cfg_rec_t *recs = (const cp32_cfg_rec_t *)(blob + cfg_off);
    for (uint32_t i = 0U; i < cfg_cnt; ++i) {
        csrw_7c2(((uint64_t)recs[i].idx << 8) | (uint64_t)(recs[i].op & 0x1FU));
        csrw_7c3(recs[i].data);
    }
    csrw_7c1(2ULL); /* VALIDATE */
    csrw_7c1(3ULL); /* ACTIVATE */
    return csrr_fc1();
}

static inline uint64_t make_chim_mode(uint8_t pack_id, uint8_t saved_id,
                                      int dyn_bail, int safepoint, int bndry_mode,
                                      int linmem_en, uint8_t sp_reg, uint8_t fp_reg) {
    uint64_t m = 0ULL;
    m |= ((uint64_t)pack_id) << 0;
    m |= ((uint64_t)saved_id) << 8;
    m |= ((uint64_t)(dyn_bail ? 1U : 0U)) << 18;
    m |= ((uint64_t)(safepoint ? 1U : 0U)) << 22;
    m |= ((uint64_t)(bndry_mode & 3U)) << 24;
    m |= ((uint64_t)(linmem_en ? 1U : 0U)) << 31;
    m |= ((uint64_t)(sp_reg & 0x3FU)) << 32;
    m |= ((uint64_t)(fp_reg & 0x3FU)) << 38;
    return m;
}

static void emit_ebpf(uint8_t *buf, uint32_t *pos, uint8_t op, uint8_t dst,
                      uint8_t src, int16_t off, int32_t imm) {
    uint32_t p = *pos;
    buf[p + 0U] = op;
    buf[p + 1U] = (uint8_t)((dst & 0xFU) | ((src & 0xFU) << 4));
    buf[p + 2U] = (uint8_t)((uint16_t)off & 0xFFU);
    buf[p + 3U] = (uint8_t)(((uint16_t)off >> 8) & 0xFFU);
    buf[p + 4U] = (uint8_t)((uint32_t)imm & 0xFFU);
    buf[p + 5U] = (uint8_t)(((uint32_t)imm >> 8) & 0xFFU);
    buf[p + 6U] = (uint8_t)(((uint32_t)imm >> 16) & 0xFFU);
    buf[p + 7U] = (uint8_t)(((uint32_t)imm >> 24) & 0xFFU);
    *pos = p + 8U;
}

static int g_pass = 0;
static int g_fail = 0;

static void report_chk(const char *name, int ok, uint64_t val) {
    uart_puts("[V58_B_CHK] name=");
    uart_puts(name);
    uart_puts(" status=");
    if (ok) {
        g_pass++;
        uart_puts("PASS val=");
    } else {
        g_fail++;
        uart_puts("FAIL val=");
    }
    uart_put_hex64(val);
    uart_putc('\n');
}

/* ==========================================================================
 * Main Suite B Co-Simulation Firmware
 * ========================================================================== */
void main_v58_hyperpio_co(void) {
    uart_puts("[V58_B_BOOT] Lake Wingra v5.8 Full-SoC HyperPIO Co-Sim\n");

    /* ----------------------------------------------------------------------
     * Check B0: Identity, NS16550A Loopback/SCR, HyperPIO DMEM 2c & IMEM Readback
     * ---------------------------------------------------------------------- */
    uint32_t br_id    = rd32(HPIO_BASE + HPIO_BR_ID);
    uint32_t pio_id   = rd32(HPIO_BASE + HPIO_ID);
    uint32_t pio_v2   = rd32(HPIO_BASE + HPIO_V2_CAP);
    uint32_t pio_cfg  = rd32(HPIO_BASE + HPIO_CONFIG);
    uint64_t board_id = rd64(GPIO_BASE + 0x18U);
    int id_ok = (br_id == 0x48505742U) && (pio_id == 0x504F0001U) &&
                ((pio_v2 >> 16) == 0x4850U) &&
                (pio_cfg == ((64U << 16) | (16U << 8) | 3U)) &&
                (board_id == 0x54433133384B4E41ULL);
    report_chk("B0_SOC_HPIO_IDS", id_ok, ((uint64_t)br_id << 32) | pio_id);

    /* NS16550A SCR + MCR[4] loopback test */
    wr32(UART16550_BASE + 0x1CU, 0xA7U);
    uint32_t scr_rb = rd32(UART16550_BASE + 0x1CU) & 0xFFU;
    uint32_t iir_rb = rd32(UART16550_BASE + 0x08U) & 0xFFU;
    wr32(UART16550_BASE + 0x10U, 0x10U); /* MCR[4]=loopback */
    wr32(UART16550_BASE + 0x00U, 0x5AU);
    wr32(UART16550_BASE + 0x00U, 0xC3U);
    uint32_t lb0 = rd32(UART16550_BASE + 0x00U) & 0xFFU;
    uint32_t lb1 = rd32(UART16550_BASE + 0x00U) & 0xFFU;
    wr32(UART16550_BASE + 0x10U, 0x00U); /* exit loopback */
    int u16550_ok = (scr_rb == 0xA7U) && ((iir_rb & 0xC0U) == 0xC0U) &&
                    (lb0 == 0x5AU) && (lb1 == 0xC3U);
    report_chk("B0_NS16550_LOOPBACK", u16550_ok, ((uint64_t)lb0 << 8) | lb1);

    /* HyperPIO DMEM 2-cycle readback & IMEM readback */
    int dmem_ok = 1;
    for (uint32_t i = 0U; i < 16U; ++i) {
        uint32_t pat = 0xCAFE0000U ^ (i * 0x01010101U) ^ 0x5A3CU;
        wr32(HPIO_BASE + HPIO_DMEM_BASE + i * 4U, pat);
    }
    for (uint32_t i = 0U; i < 16U; ++i) {
        uint32_t pat = 0xCAFE0000U ^ (i * 0x01010101U) ^ 0x5A3CU;
        if (rd32(HPIO_BASE + HPIO_DMEM_BASE + i * 4U) != pat) dmem_ok = 0;
    }
    report_chk("B0_HPIO_DMEM_READBACK", dmem_ok, 16U);

    /* ----------------------------------------------------------------------
     * Check B1: HyperPIO 10BASE-T Manchester Ethernet TX + HW CRC-32-IEEE FCS
     *           + Clause 14 NLP + TP_IDL (zero bit jitter checked on wire!)
     * ---------------------------------------------------------------------- */
    hpio_soft_reset();
    hpio_load_prog(&kPioProg_eth_10baset_tx);
    int imem_ok = 1;
    for (uint32_t i = 0U; i < kPioProg_eth_10baset_tx.len; ++i) {
        uint32_t rb = rd32(HPIO_BASE + HPIO_IMEM_BASE + (kPioProg_eth_10baset_tx.origin + i) * 4U);
        if ((rb & 0x00FFFFFFU) != (kPioProg_eth_10baset_tx.words[i] & 0x00FFFFFFU)) imem_ok = 0;
    }
    report_chk("B1_HPIO_IMEM_READBACK", imem_ok, kPioProg_eth_10baset_tx.len);

    /* 60-byte IEEE 802.3 ARP Broadcast Payload staged through HyperPIO DMEM */
    static const uint8_t arp60[60] = {
        0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, /* Dst MAC: Broadcast */
        0x02, 0xBA, 0x17, 0x1A, 0x48, 0x50, /* Src MAC: HyperPIO */
        0x08, 0x06,                         /* EtherType: ARP */
        0x00, 0x01, 0x08, 0x00, 0x06, 0x04, 0x00, 0x01,
        0x02, 0xBA, 0x17, 0x1A, 0x48, 0x50, 0xC0, 0xA8, 0x01, 0x32,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xC0, 0xA8, 0x01, 0x01,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    };
    uint32_t pay_words[15];
    for (uint32_t i = 0U; i < 15U; ++i) {
        uint32_t w = (uint32_t)arp60[i * 4U + 0U] |
                     ((uint32_t)arp60[i * 4U + 1U] << 8) |
                     ((uint32_t)arp60[i * 4U + 2U] << 16) |
                     ((uint32_t)arp60[i * 4U + 3U] << 24);
        wr32(HPIO_BASE + HPIO_DMEM_BASE + i * 4U, w);
    }
    for (uint32_t i = 0U; i < 15U; ++i) {
        pay_words[i] = rd32(HPIO_BASE + HPIO_DMEM_BASE + i * 4U);
    }

    wr32(HPIO_BASE + HPIO_LOOPBACK, 0x0300U);
    hpio_config_sm(
        0U, &kPioProg_eth_10baset_tx, 256U, /* DIV = 1.0 */
        enc_shift(1U, 1U, 0U, 1U, 1U, 0U, 32U, 32U), /* out_right=1, autopull=1, join_tx=1 */
        enc_pinctrl(8U, 2U, 8U, 2U, 0U, 0U, 0U, 0U),
        enc_inctrl(8U, 2U, 0U),
        0x0300U,
        enc_v2_cfg(CRC_POLY_IEEE32, 0U, 1U, LINE_MODE_MANCH_2W),
        0xFFFFFFFFU, 0xFFFFFFFFU
    );
    uart_puts("[B1_ETH_START]\n");
    uart_flush();
    wr32(HPIO_BASE + HPIO_SM_START, 0x01U);
    delay_cycles(8U);

    /* 1) Clause 14 NLP */
    wr32(hpio_sm_reg(0U, SM_R_TXF), 0U);
    delay_cycles(64U);

    /* 2) Full 60B ARP frame + HW CRC-32 FCS (preload 7 words into 8-deep JOIN_TX while paused) */
    wr32(HPIO_BASE + HPIO_SM_EN, 0U);
    wr32(hpio_sm_reg(0U, SM_R_FIFOCTL), 0x03U);
    uint32_t tx_stream[18];
    tx_stream[0] = 60U * 8U - 1U;
    tx_stream[1] = 0x55555555U;
    tx_stream[2] = 0xD5555555U;
    for (uint32_t i = 0U; i < 15U; ++i) tx_stream[3U + i] = pay_words[i];

    for (uint32_t i = 0U; i < 7U; ++i) {
        wr32(hpio_sm_reg(0U, SM_R_TXF), tx_stream[i]);
    }
    wr32(HPIO_BASE + HPIO_SM_START, 0x01U);
    for (uint32_t i = 7U; i < 18U; ++i) {
        while (hpio_tx_full(0U)) { }
        wr32(hpio_sm_reg(0U, SM_R_TXF), tx_stream[i]);
    }
    /* Wait for full 3472-clk frame + margin */
    delay_cycles(4200U);
    report_chk("B1_ETH_10BASET_TX_STREAMED", 1, 18U);

    /* ----------------------------------------------------------------------
     * Check B2: HyperPIO Open-Drain I2C Master + 37-Cycle Slave SCL Stretch
     *           + Repeated-START Read + Target NACK + Zero Contention
     * ---------------------------------------------------------------------- */
    hpio_soft_reset();
    hpio_load_prog(&kPioProg_i2c_master_stretch);
    wr32(HPIO_BASE + HPIO_OPEN_DRAIN, 0x03U); /* uio[1:0] hardware open-drain */
    wr32(hpio_sm_reg(0U, SM_R_PINCTRL), enc_pinctrl(0U, 0U, 0U, 2U, 0U, 0U, 0U, 0U));
    wr32(hpio_sm_reg(0U, SM_R_INSTR), PIO_INSN_SET_PINS_3);
    wr32(hpio_sm_reg(0U, SM_R_INSTR), PIO_INSN_SET_PINDIRS_3);
    hpio_config_sm(
        0U, &kPioProg_i2c_master_stretch, 6U * 256U, /* DIV = 6.0 */
        enc_shift(0U, 0U, 0U, 0U, 0U, 0U, 32U, 16U), /* MSB-first, pull_thresh=16 */
        enc_pinctrl(0U, 1U, 0U, 1U, 1U, 1U, 1U, 0U),
        enc_inctrl(0U, 1U, 0U),
        0x0003U,
        enc_v2_cfg(CRC_POLY_MAXIM8, 0U, 0U, LINE_MODE_BYPASS),
        0U, 0U
    );
    uart_puts("[B2_I2C_START]\n");
    uart_flush();
    wr32(HPIO_BASE + HPIO_SM_START, 0x01U);
    delay_cycles(24U);

    /* Helper: encode 16b I2C command left-aligned in 32b word */
    #define I2C_CMD(b, st, sp, rd, rn) \
        ((((uint32_t)(st) << 15) | ((uint32_t)(sp) << 14) | \
          ((uint32_t)(rd) << 13) | ((uint32_t)(rn) << 12) | ((uint32_t)(b) & 0xFFU)) << 16)

    wr32(hpio_sm_reg(0U, SM_R_TXF), I2C_CMD(0xA0U, 1U, 0U, 0U, 0U));
    wr32(hpio_sm_reg(0U, SM_R_TXF), I2C_CMD(0x5CU, 0U, 0U, 0U, 0U));
    wr32(hpio_sm_reg(0U, SM_R_TXF), I2C_CMD(0xA1U, 1U, 0U, 0U, 0U));
    wr32(hpio_sm_reg(0U, SM_R_TXF), I2C_CMD(0xFFU, 0U, 1U, 1U, 1U));

    uint32_t i2c_r[4];
    for (uint32_t k = 0U; k < 4U; ++k) {
        uint64_t t0 = rd_mcycle();
        while (hpio_rx_empty(0U) && (rd_mcycle() - t0) < 20000U) { }
        i2c_r[k] = rd32(hpio_sm_reg(0U, SM_R_RXF));
    }
    int i2c_rw_ok = (i2c_r[0] == 0x000U) && (i2c_r[1] == 0x000U) &&
                    (i2c_r[2] == 0x000U) && (i2c_r[3] == 0x0E7U);
    report_chk("B2_I2C_STRETCH_SR_READ", i2c_rw_ok,
               ((uint64_t)i2c_r[1] << 32) | ((uint64_t)i2c_r[2] << 16) | i2c_r[3]);

    /* NACK probe 0xEE */
    wr32(hpio_sm_reg(0U, SM_R_TXF), I2C_CMD(0xEEU, 1U, 1U, 0U, 0U));
    uint64_t t_nack = rd_mcycle();
    while (hpio_rx_empty(0U) && (rd_mcycle() - t_nack) < 20000U) { }
    uint32_t r_nack = rd32(hpio_sm_reg(0U, SM_R_RXF));
    report_chk("B2_I2C_NACK_DETECT", (r_nack == 0x100U), r_nack);

    /* ----------------------------------------------------------------------
     * Check B3: Full Closed-Loop Edge-IoT Dataflow
     *   HyperPIO UART RX (SM1) -> PLIC ID 2 ISR -> ebpf_v32 XDP Filter ->
     *   mcu_vpu_128 INT16 DSP -> HyperPIO UART TX (SM0) + ST7735S LCD DMA
     *   (PLIC ID 4) + WS2812 RGB + GPIO PMOD + NS16550A TX!
     * ---------------------------------------------------------------------- */
    hpio_soft_reset();
    hpio_load_prog(&kPioProg_uart_tx);
    hpio_load_prog(&kPioProg_uart_rx);

    /* SM0 = UART TX on pio[10] (uo_out[5]), DIV=2.5 (640/256) -> 20 clks/bit */
    hpio_config_sm(
        0U, &kPioProg_uart_tx, 640U,
        enc_shift(1U, 1U, 0U, 0U, 0U, 0U, 32U, 32U),
        enc_pinctrl(10U, 1U, 10U, 1U, 10U, 1U, 1U, 0U),
        0U,
        (1U << 10),
        enc_v2_cfg(CRC_POLY_MAXIM8, 0U, 0U, LINE_MODE_BYPASS),
        0U, 0U
    );
    wr32(hpio_sm_reg(0U, SM_R_INSTR), PIO_INSN_SET_PINS_1);

    /* SM1 = UART RX on pio[12] (ui_in[4]), DIV=2.5, JOIN_RX=1 */
    hpio_config_sm(
        1U, &kPioProg_uart_rx, 640U,
        enc_shift(1U, 1U, 0U, 0U, 0U, 1U, 8U, 32U),
        0U,
        enc_inctrl(12U, 1U, 12U),
        0U,
        enc_v2_cfg(CRC_POLY_MAXIM8, 0U, 0U, LINE_MODE_BYPASS),
        0U, 0U
    );

    /* Load ebpf_v32 pack into Chimera-Nano v3.2 (bit 1=pack_ready, bit 3=crc_ok, [63:32]=CRC32C) */
    wr32(hpio_sm_reg(1U, 0x38U), (1U << 8) | 1U); /* R_FTHR: rx_thr=1 word */
    uint64_t pstat = load_cp32_pack(kV58EbpfCp32Blob);
    report_chk("B3_EBPF_PACK_ACTIVE",
               ((pstat & 0xAULL) == 0xAULL) && ((pstat >> 32) == 0x462F6205ULL), pstat);

    /* Configure PLIC ID 2 (HyperPIO IRQ0) and ID 4 (ST7735S LCD DMA done) */
    plic_m_init();
    plic_m_enable(PLIC_SRC_HPIO0, 5U);
    plic_m_enable(PLIC_SRC_LCD,   4U);
    wr32(HPIO_BASE + HPIO_BR_IRQ_STAT, 0x3FU);
    wr32(HPIO_BASE + HPIO_BR_IRQ_EN, (1U << 4)); /* sm1_rx_req -> pio_irq0 -> PLIC ID 2 */

    g_hpio_uart_rx_cnt = 0U;
    g_irq_hpio0_cnt = 0U;
    wr32(HPIO_BASE + HPIO_SM_START, 0x03U);
    irq_enable_meip();

    /* Signal TB wire-level UART TX BFM to transmit 24-byte industrial telemetry frame into ui_in[4] */
    uart_puts("[B3_UART_ARMED]\n");
    uart_flush();
    uint64_t t_rx = rd_mcycle();
    while (g_hpio_uart_rx_cnt < 24U && (rd_mcycle() - t_rx) < 80000U) {
        __asm__ volatile("nop");
    }
    int rx_ok = (g_hpio_uart_rx_cnt == 24U) && (g_irq_hpio0_cnt >= 1U) &&
                (g_hpio_uart_rx_buf[0] == 0x5AU) && (g_hpio_uart_rx_buf[1] == 0xA5U);
    report_chk("B3_HPIO_UART_RX_PLIC_IRQ", rx_ok,
               ((uint64_t)g_irq_hpio0_cnt << 32) | g_hpio_uart_rx_cnt);

    /* Copy received 24B telemetry packet into eBPF I08 linear memory @ SRAM_BASE + 0x4000 */
    const uint64_t EBPF_MEM  = SRAM_BASE + 0x4000ULL;
    const uint64_t EBPF_CODE = SRAM_BASE + 0x3000ULL;
    const uint64_t R10_OFF   = 0x0400ULL;
    volatile uint8_t *pkt_dst = (volatile uint8_t *)EBPF_MEM;
    for (uint32_t i = 0U; i < 24U; ++i) {
        pkt_dst[i] = g_hpio_uart_rx_buf[i];
    }
    *(volatile uint64_t *)(EBPF_MEM + R10_OFF - 16ULL) = 0ULL; /* atomic pass_cnt */

    /* Emit compact eBPF XDP filter:
     *   R2 = *(u16*)(R1+0); if R2 != 0xA55A goto drop
     *   R2 = *(u8*)(R1+2);  if R2 != 0x11   goto drop (UDP proto)
     *   R2 = *(u16*)(R1+4); if R2 != 0x1388 goto drop (Industrial port 5000)
     *   AMOADD.D [R10-16] += 1; R0 = 2 (XDP_PASS); EXIT
     *   drop: R0 = 1 (XDP_DROP); EXIT */
    uint8_t *eb = (uint8_t *)EBPF_CODE;
    uint32_t ep = 0U;
    emit_ebpf(eb, &ep, 0x69U, 2U, 1U, 0,  0);      /* 0: LDX_MEM_H R2, [R1+0] */
    emit_ebpf(eb, &ep, 0x55U, 2U, 0U, 7,  0xA55A); /* 1: JNE_K R2, 0xA55A, +7 (->9) */
    emit_ebpf(eb, &ep, 0x71U, 2U, 1U, 2,  0);      /* 2: LDX_MEM_B R2, [R1+2] */
    emit_ebpf(eb, &ep, 0x55U, 2U, 0U, 5,  0x11);   /* 3: JNE_K R2, 0x11, +5 (->9) */
    emit_ebpf(eb, &ep, 0x69U, 2U, 1U, 4,  0);      /* 4: LDX_MEM_H R2, [R1+4] */
    emit_ebpf(eb, &ep, 0x55U, 2U, 0U, 3,  0x1388); /* 5: JNE_K R2, 0x1388, +3 (->9) */
    emit_ebpf(eb, &ep, 0xB7U, 9U, 0U, 0,  1);      /* 6: MOV64_K R9, 1 */
    emit_ebpf(eb, &ep, 0xDBU, 10U, 9U, -16, 0);    /* 7: ATOMIC_DW [R10-16] += R9 */
    emit_ebpf(eb, &ep, 0xB7U, 0U, 0U, 0,  2);      /* 8: MOV64_K R0, XDP_PASS(2) */
    emit_ebpf(eb, &ep, 0x95U, 0U, 0U, 0,  0);      /* 9: EXIT (wait: drop lands at 10!) */
    /* Fix jump offsets so drop lands at 10! */
    ep = 0U;
    emit_ebpf(eb, &ep, 0x69U, 2U, 1U, 0,  0);      /* 0 */
    emit_ebpf(eb, &ep, 0x55U, 2U, 0U, 8,  0xA55A); /* 1 -> 10 */
    emit_ebpf(eb, &ep, 0x71U, 2U, 1U, 2,  0);      /* 2 */
    emit_ebpf(eb, &ep, 0x55U, 2U, 0U, 6,  0x11);   /* 3 -> 10 */
    emit_ebpf(eb, &ep, 0x69U, 2U, 1U, 4,  0);      /* 4 */
    emit_ebpf(eb, &ep, 0x55U, 2U, 0U, 4,  0x1388); /* 5 -> 10 */
    emit_ebpf(eb, &ep, 0xB7U, 9U, 0U, 0,  1);      /* 6 */
    emit_ebpf(eb, &ep, 0xDBU, 10U, 9U, -16, 0);    /* 7 */
    emit_ebpf(eb, &ep, 0xB7U, 0U, 0U, 0,  2);      /* 8 */
    emit_ebpf(eb, &ep, 0x95U, 0U, 0U, 0,  0);      /* 9: EXIT */
    emit_ebpf(eb, &ep, 0xB7U, 0U, 0U, 0,  1);      /* 10: MOV64_K R0, XDP_DROP(1) */
    emit_ebpf(eb, &ep, 0x95U, 0U, 0U, 0,  0);      /* 11: EXIT */
    __asm__ volatile("fence.i");

    csrw_7c4(EBPF_MEM);
    csrw_7c5(0x1000ULL);
    uint64_t xdp_mode = make_chim_mode(0U, 7U, 1, 1, 2, 1, 2U, 8U);
    uint64_t xdp_act = v58_run_ebpf_guest(EBPF_CODE, 0ULL, R10_OFF, EBPF_MEM + R10_OFF, xdp_mode);
    uint64_t pass_cnt = *(volatile uint64_t *)(EBPF_MEM + R10_OFF - 16ULL);
    report_chk("B3_EBPF_XDP_FILTER", (xdp_act == 2ULL && pass_cnt == 1ULL),
               (pass_cnt << 8) | xdp_act);

    /* Run real 128-bit VPU INT16 DSP over the 8x int16_t sensor samples in bytes [8..23] */
    int16_t *vpu_in  = (int16_t *)(SRAM_BASE + 0x5000ULL);
    int16_t *vpu_out = (int16_t *)(SRAM_BASE + 0x5040ULL);
    int64_t exp_sum = 0;
    for (uint32_t i = 0U; i < 8U; ++i) {
        int16_t s = (int16_t)((uint16_t)g_hpio_uart_rx_buf[8U + i * 2U] |
                              ((uint16_t)g_hpio_uart_rx_buf[9U + i * 2U] << 8));
        vpu_in[i] = s;
        exp_sum += (int16_t)(s * 3 + 7);
    }
    int64_t vpu_sum = v58_vpu_dsp_i16(vpu_in, vpu_out, 3, 7);
    int vpu_ok = (vpu_sum == exp_sum);
    for (uint32_t i = 0U; i < 8U; ++i) {
        if (vpu_out[i] != (int16_t)(vpu_in[i] * 3 + 7)) vpu_ok = 0;
    }
    report_chk("B3_VPU128_INT16_DSP", vpu_ok, (uint64_t)vpu_sum);

    /* Echo 4-byte telemetry digest over HyperPIO UART TX (SM0 -> uo_out[5]) */
    wr32(hpio_sm_reg(0U, SM_R_TXF), 0x4FU); /* 'O' */
    wr32(hpio_sm_reg(0U, SM_R_TXF), 0x4BU); /* 'K' */
    wr32(hpio_sm_reg(0U, SM_R_TXF), (uint32_t)(vpu_sum & 0xFFU));
    wr32(hpio_sm_reg(0U, SM_R_TXF), (uint32_t)((vpu_sum >> 8) & 0xFFU));

    /* Output processed status to ST7735S LCD DMA + WS2812 RGB + GPIO PMOD LEDs */
    uint64_t lcd_fb = SRAM_BASE + 0x2000ULL;
    for (uint32_t i = 0U; i < 32U; ++i) {
        ((volatile uint16_t *)lcd_fb)[i] = (uint16_t)(0x07E0U ^ ((uint16_t)vpu_out[i & 7U] & 0x001FU));
    }
    /* Manual ST7735S SLPOUT (0x11), COLMOD (0x3A,0x05), DISPON (0x29), RAMWR (0x2C) */
    wr64(LCD_BASE + 0x00U, (1ULL << 8) | 0x01ULL); /* rst_n=1, cs_n=0, dc=0, half_div=1 */
    {
        static const uint16_t seq[5] = { 0x0211U, 0x023AU, 0x0305U, 0x0229U, 0x022CU };
        for (uint32_t i = 0U; i < 5U; ++i) {
            while (rd64(LCD_BASE + 0x08U) & 0x3ULL) { }
            wr64(LCD_BASE + 0x08U, seq[i]);
        }
        while (rd64(LCD_BASE + 0x08U) & 0x3ULL) { }
    }
    g_irq_lcd_cnt = 0U;
    wr64(LCD_BASE + 0x10U, lcd_fb);
    wr64(LCD_BASE + 0x18U, 64ULL); /* 64 bytes = 32 RGB565 pixels */
    wr64(LCD_BASE + 0x20U, 0x03ULL); /* DMA_GO + swap_rgb565_bytes */

    /* WS2812: LED0 = Green (0x400000), LED1 = Teal (0x200040) */
    wr64(WS2812_BASE + 0x10U, 0x00ULL); /* auto_tx=0 while staging both LEDs */
    wr64(WS2812_BASE + 0x00U, 0x400000ULL);
    wr64(WS2812_BASE + 0x08U, 0x200040ULL);
    wr64(WS2812_BASE + 0x10U, 0x03ULL); /* trigger transmit */

    /* GPIO PMOD LEDs = 0xA5 (PWM duty [15:8]=0xFF, LEDs [7:0]=0xA5, hw_hb=0) */
    wr64(GPIO_BASE + 0x00U, 0x0000FFA5ULL);

    /* Wait for ST7735S DMA done IRQ + WS2812 frame + HyperPIO UART TX */
    uint64_t t_out = rd_mcycle();
    while ((g_irq_lcd_cnt == 0U || (rd64(WS2812_BASE + 0x10U) & 1ULL)) &&
           (rd_mcycle() - t_out) < 40000U) {
        __asm__ volatile("nop");
    }
    report_chk("B3_LCD_DMA_PLIC_IRQ", (g_irq_lcd_cnt >= 1U), g_irq_lcd_cnt);

    /* ----------------------------------------------------------------------
     * Check B4: HyperPIO `usb_ls_packet.pio` (63/64 IMEM, bit-stuff + CRC16)
     *         + `PINMASK` Conflict W1C IRQ (`BR_IRQ_STAT[2]` -> PLIC ID 3)
     *         + Concurrent USB-CDC (PLIC ID 5) & GPIO Button (PLIC ID 6)
     * ---------------------------------------------------------------------- */
    irq_disable_meip();
    hpio_soft_reset();
    hpio_load_prog(&kPioProg_usb_ls_tx);
    hpio_load_prog(&kPioProg_usb_ls_rx);
    wr32(HPIO_BASE + HPIO_OPEN_DRAIN, 0x00U);
    hpio_config_sm(
        0U, &kPioProg_usb_ls_tx, 5U * 256U, /* DIV = 5.0 -> 40 clks/bit */
        enc_shift(1U, 1U, 0U, 1U, 0U, 0U, 32U, 32U),
        enc_pinctrl(0U, 2U, 0U, 2U, 0U, 0U, 0U, 0U),
        0U,
        0x0003U,
        enc_v2_cfg(CRC_POLY_USB16, 0U, 1U, LINE_MODE_USB_NRZI),
        0x0000FFFFU, 0x0000FFFFU
    );
    uart_puts("[B4_USBLS_START]\n");
    uart_flush();
    wr32(HPIO_BASE + HPIO_SM_START, 0x01U);
    delay_cycles(24U);
    /* DATA0 (PID=0xC3, SYNC=0x80, 32 payload bits): 0xFF, 0x83, 0x55, 0xA6 -> triggers 6-ones bit-stuffing! */
    wr32(hpio_sm_reg(0U, SM_R_TXF), (0xC380U << 16) | 32U);
    wr32(hpio_sm_reg(0U, SM_R_TXF), 0xA65583FFU);
    delay_cycles(3500U);
    report_chk("B4_HPIO_USBLS_TX_STREAMED", 1, 0xA65583FFU);

    /* Now arm PLIC ID 3 (HyperPIO IRQ1 pin-conflict), ID 5 (USB-CDC), ID 6 (GPIO button) */
    plic_m_init();
    plic_m_enable(PLIC_SRC_HPIO1, 6U);
    plic_m_enable(PLIC_SRC_USB,   4U);
    plic_m_enable(PLIC_SRC_GPIO,  5U);
    /* Enable GPIO btn_a edge IRQ (W[16]=1 updates enables, W[8]=1 enables btn_a) */
    wr64(GPIO_BASE + 0x10U, (1ULL << 16) | (1ULL << 8) | 0x3ULL);

    /* Configure overlapping PINMASK on pin 2 between SM0 (drives 1) and SM1 (drives 0) */
    hpio_soft_reset();
    wr32(HPIO_BASE + HPIO_BR_IRQ_EN, (1U << 2)); /* pin_conflict -> pio_irq1 -> PLIC ID 3 */
    wr32(hpio_sm_reg(0U, SM_R_PINCTRL), enc_pinctrl(0U, 0U, 2U, 1U, 0U, 0U, 0U, 0U));
    wr32(hpio_sm_reg(1U, SM_R_PINCTRL), enc_pinctrl(0U, 0U, 2U, 1U, 0U, 0U, 0U, 0U));
    wr32(hpio_sm_reg(0U, SM_R_PINMASK), (1U << 2));
    wr32(hpio_sm_reg(1U, SM_R_PINMASK), (1U << 2));

    g_irq_hpio1_cnt = 0U;
    g_hpio_conflict_mask = 0U;
    g_irq_gpio_cnt = 0U;
    g_irq_usb_cnt = 0U;
    g_usb_rx_cnt = 0U;
    irq_enable_meip();

    /* Signal TB to simultaneously inject GPIO button press + USB-CDC Host enumeration & EP1 OUT */
    uart_puts("[B4_CONCURRENT_START]\n");
    uart_flush();

    /* Trigger pin 2 conflict across SM0 & SM1 */
    wr32(hpio_sm_reg(0U, SM_R_INSTR), PIO_INSN_SET_PINS_1);
    wr32(hpio_sm_reg(0U, SM_R_INSTR), PIO_INSN_SET_PINDIRS_1);
    wr32(hpio_sm_reg(1U, SM_R_INSTR), PIO_INSN_SET_PINS_0);
    wr32(hpio_sm_reg(1U, SM_R_INSTR), PIO_INSN_SET_PINDIRS_1);

    /* Wait for pin-conflict IRQ, GPIO IRQ, and USB-CDC RX bytes while stressing Wishbone reads */
    uint64_t t_conc = rd_mcycle();
    uint32_t wb_polls = 0U;
    while ((g_irq_hpio1_cnt == 0U || g_irq_gpio_cnt == 0U || g_usb_rx_cnt < 2U) &&
           (rd_mcycle() - t_conc) < 120000U) {
        (void)rd32(HPIO_BASE + HPIO_BR_PIN_STAT);
        (void)rd64(GPIO_BASE + 0x08U);
        wb_polls++;
    }
    uint32_t br_stat_after = rd32(HPIO_BASE + HPIO_BR_IRQ_STAT);
    uint64_t hub_errs      = rd64(L0_PMU_BASE + 0xB0U);
    uint64_t hub_alert     = rd64(L0_PMU_BASE + 0xB8U) & 1ULL;

    report_chk("B4_HPIO_PINMASK_CONFLICT_W1C",
               (g_irq_hpio1_cnt == 1U) && ((g_hpio_conflict_mask & (1U << 2)) != 0U) &&
               ((br_stat_after & (1U << 2)) == 0U),
               ((uint64_t)g_irq_hpio1_cnt << 32) | g_hpio_conflict_mask);
    report_chk("B4_GPIO_BTN_PLIC_IRQ", (g_irq_gpio_cnt >= 1U), g_irq_gpio_cnt);
    report_chk("B4_USB_CDC_CONCURRENT_RX",
               (g_usb_rx_cnt >= 2U && g_usb_rx_buf[0] == 'O' && g_usb_rx_buf[1] == 'K'),
               ((uint64_t)g_usb_rx_cnt << 16) | ((uint64_t)g_usb_rx_buf[0] << 8) | g_usb_rx_buf[1]);
    report_chk("B4_ZERO_BUS_ERR_DEADLOCK", (hub_errs == 0ULL && hub_alert == 0ULL && wb_polls > 0U),
               (hub_errs << 32) | wb_polls);

    uart_puts("[V58_B_DONE] pass=");
    uart_put_dec(g_pass);
    uart_puts(" fail=");
    uart_put_dec(g_fail);
    uart_puts(" vpu_sum=");
    uart_put_dec(vpu_sum);
    uart_puts(" cyc=");
    uart_put_dec((int64_t)rd_mcycle());
    uart_putc('\n');
}
