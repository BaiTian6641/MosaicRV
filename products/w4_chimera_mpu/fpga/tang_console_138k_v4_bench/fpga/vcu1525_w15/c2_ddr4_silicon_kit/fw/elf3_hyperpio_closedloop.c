/* SPDX-License-Identifier: Apache-2.0 */
/* ELF 3 (`w15_v58_hyperpio_closedloop.elf`) -- Lake Wingra W1.5 v5.8 HyperPIO v2.1
 * Live Wire-Level Real-Silicon Closed-Loop Verification Suite.
 *
 * Exercises live on VU9P silicon through `tang_hyperpio_wb_bridge` + `pio_core`
 * + synthesizable `w15_hpio_wire_bench` pad/loopback verifier:
 *   B0: Identity (`BR_ID=0x48505742`, `PIO_ID=0x504F0001`), NS16550A loopback, DMEM 2c SRAM
 *   B1: `eth_10baset_tx.pio` Clause 14 NLP + 60B ARP + 576b Manchester (0 jitter) + TP_IDL
 *       + HW CRC-32-IEEE FCS == `0x57EDB2DE` verified on wire!
 *   B2: `i2c_master_stretch.pio` HW open-drain clamp (0 violations) + 37-cycle SCL stretch
 *       + Repeated-START Read `0xE7` + NACK `0x100` (`[0xA0, 0x5C, 0xA1, 0xEE]`)!
 *   B3: Closed-Loop Edge-IoT: HyperPIO SM0 UART TX (`uo_out[5]`) -> live wire loopback ->
 *       SM1 UART RX (`ui_in[4]`) -> PLIC ID 2 ISR -> `ebpf_v32` XDP filter (`0x102`) ->
 *       `mcu_vpu_128` INT16 DSP (`sum == 668`) -> SM0 UART TX 4B echo (`'O','K',0x9C,0x02`)
 *       + ST7735S LCD DMA (`PLIC ID 4`) + WS2812 RGB + GPIO PMOD LEDs!
 *   B4: `PINMASK` conflict W1C IRQ (`BR_IRQ_STAT[2]` -> PLIC ID 3) + 0 bus errors!
 */

#include "w15_silicon_common.h"
#include "v58_hyperpio_assets.h"

#define PLIC_SRC_UART    1U
#define PLIC_SRC_HPIO0   2U
#define PLIC_SRC_HPIO1   3U
#define PLIC_SRC_LCD     4U

#define HPIO_SM_EN       0x000U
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
#define SM_R_FTHR        0x38U
#define SM_R_FIFOCTL     0x3CU

#define SM_V2_CFG        0x00U
#define SM_V2_CRC_INIT   0x04U
#define SM_V2_CRC_XOR    0x08U

#define CRC_POLY_MAXIM8  2U
#define CRC_POLY_IEEE32  4U
#define LINE_MODE_BYPASS   0U
#define LINE_MODE_MANCH_2W 2U

extern uint64_t v58_run_ebpf_guest(uint64_t code_pa, uint64_t pkt_off,
                                   uint64_t r10_off, uint64_t r10_pa,
                                   uint64_t chim_mode);
extern int64_t v58_vpu_dsp_i16(const int16_t *in8, int16_t *out8,
                               int64_t scale, int64_t bias);

static inline void csrw_7c1(uint64_t v) { __asm__ volatile("csrw 0x7C1, %0" :: "r"(v)); }
static inline void csrw_7c2(uint64_t v) { __asm__ volatile("csrw 0x7C2, %0" :: "r"(v)); }
static inline void csrw_7c3(uint64_t v) { __asm__ volatile("csrw 0x7C3, %0" :: "r"(v)); }
static inline void csrw_7c4(uint64_t v) { __asm__ volatile("csrw 0x7C4, %0" :: "r"(v)); }
static inline void csrw_7c5(uint64_t v) { __asm__ volatile("csrw 0x7C5, %0" :: "r"(v)); }
static inline uint64_t csrr_fc1(void)   { uint64_t v; __asm__ volatile("csrr %0, 0xFC1" : "=r"(v)); return v; }

static inline uint64_t hpio_sm_reg(uint32_t sm, uint32_t off) { return HPIO_BASE + 0x100U + (sm << 6) + off; }
static inline uint64_t hpio_sm_v2(uint32_t sm, uint32_t off)  { return HPIO_BASE + 0x300U + (sm << 5) + off; }

static inline uint32_t enc_clkdiv(uint32_t d) { return d & 0x00FFFFFFU; }
static inline uint32_t enc_pinctrl(uint32_t ob, uint32_t oc, uint32_t sb, uint32_t sc,
                                   uint32_t side_b, uint32_t side_c, uint32_t side_o, uint32_t side_pd) {
    return (ob & 0x1FU) | ((oc & 0x3FU) << 5) | ((sb & 0x1FU) << 11) | ((sc & 0x0FU) << 16) |
           ((side_b & 0x1FU) << 20) | ((side_c & 0x07U) << 25) |
           ((side_o & 1U) << 28) | ((side_pd & 1U) << 29);
}
static inline uint32_t enc_inctrl(uint32_t ib, uint32_t ic, uint32_t jp) {
    return (ib & 0x1FU) | ((ic & 0x3FU) << 5) | ((jp & 0x1FU) << 16);
}
static inline uint32_t enc_shift(uint32_t ir, uint32_t or_, uint32_t ap, uint32_t apl,
                                 uint32_t jt, uint32_t jr, uint32_t pt, uint32_t plt) {
    return (ir & 1U) | ((or_ & 1U) << 1) | ((ap & 1U) << 2) | ((apl & 1U) << 3) |
           ((jt & 1U) << 4) | ((jr & 1U) << 5) |
           (((pt == 32U) ? 0U : (pt & 0x1FU)) << 10) |
           (((plt == 32U) ? 0U : (plt & 0x1FU)) << 15);
}
static inline uint32_t enc_v2_cfg(uint32_t poly, uint32_t ai, uint32_t ao, uint32_t lm) {
    return (poly & 0x7U) | ((ai & 1U) << 3) | ((ao & 1U) << 4) | ((lm & 0x3U) << 5);
}

static void hpio_load_prog(const v58_pio_prog_t *p) {
    for (uint32_t i = 0U; i < p->len; ++i) {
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
    uint32_t wrap_w = (p->wrap_bottom & 0xFFU) | ((p->wrap_top & 0xFFU) << 8) | ((p->entry & 0xFFU) << 16);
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
    wr32(HPIO_BASE + HPIO_BR_CTRL, 0x05U);
    delay_cycles(4U);
    wr32(HPIO_BASE + HPIO_BR_CTRL, 0x04U);
    delay_cycles(4U);
    wr32(HPIO_BASE + HPIO_BR_IRQ_STAT, 0x3FU);
}

static inline int hpio_tx_full(uint32_t sm)  { return (int)((rd32(HPIO_BASE + HPIO_FSTAT) >> (16U + sm)) & 1U); }
static inline int hpio_rx_empty(uint32_t sm) { return (int)((rd32(HPIO_BASE + HPIO_FSTAT) >> (8U + sm)) & 1U); }

/* Shared ISR state */
static volatile uint32_t g_irq_hpio0_cnt = 0U;
static volatile uint32_t g_irq_hpio1_cnt = 0U;
static volatile uint32_t g_irq_lcd_cnt   = 0U;
static volatile uint32_t g_hpio_conflict_mask = 0U;
static volatile uint32_t g_hpio_uart_rx_cnt   = 0U;
static volatile uint8_t  g_hpio_uart_rx_buf[32];

static void plic_m_init(void) {
    wr32(PLIC_BASE + 0x002000U, 0U);
    for (uint32_t id = 1U; id <= 15U; ++id) wr32(PLIC_BASE + id * 4U, 0U);
    wr32(PLIC_BASE + 0x200000U, 0U);
}
static void plic_m_enable(uint32_t id, uint32_t prio) {
    wr32(PLIC_BASE + id * 4U, prio & 7U);
    wr32(PLIC_BASE + 0x002000U, rd32(PLIC_BASE + 0x002000U) | (1U << id));
}
static void irq_enable_meip(void) {
    uint64_t mie_v = (1ULL << 11);
    __asm__ volatile("csrs mie, %0" :: "r"(mie_v));
    __asm__ volatile("csrsi mstatus, 8");
}
static void irq_disable_meip(void) {
    __asm__ volatile("csrci mstatus, 8");
    uint64_t mie_v = (1ULL << 11);
    __asm__ volatile("csrc mie, %0" :: "r"(mie_v));
}

uint64_t v58_m_irq_handler(uint64_t mcause, uint64_t mepc, uint64_t mtval) {
    (void)mepc; (void)mtval;
    if ((mcause >> 63) && ((mcause & 0xFFU) == 11U)) {
        uint32_t id = rd32(PLIC_BASE + 0x200004U);
        if (id == PLIC_SRC_HPIO0) {
            g_irq_hpio0_cnt++;
            while (!hpio_rx_empty(1U)) {
                uint32_t w = rd32(hpio_sm_reg(1U, SM_R_RXF));
                uint8_t  b = (uint8_t)((w >> 24) & 0xFFU);
                if (g_hpio_uart_rx_cnt < 32U) g_hpio_uart_rx_buf[g_hpio_uart_rx_cnt++] = b;
            }
            wr32(HPIO_BASE + HPIO_BR_IRQ_STAT, (1U << 4) | (1U << 0));
        } else if (id == PLIC_SRC_HPIO1) {
            g_irq_hpio1_cnt++;
            g_hpio_conflict_mask |= rd32(HPIO_BASE + HPIO_BR_CONFLICT);
            wr32(HPIO_BASE + HPIO_SM_EN, 0U);
            wr32(hpio_sm_reg(1U, SM_R_PINMASK), 0U);
            wr32(HPIO_BASE + HPIO_CONFLICT, 0xFFFFU);
            wr32(HPIO_BASE + HPIO_BR_IRQ_STAT, (1U << 2) | (1U << 1));
        } else if (id == PLIC_SRC_LCD) {
            g_irq_lcd_cnt++;
        }
        if (id != 0U) wr32(PLIC_BASE + 0x200004U, id);
    }
    return 0ULL;
}

typedef struct { uint8_t op; uint8_t p0; uint16_t idx; uint32_t p1; uint64_t data; } cp32_rec_t;
static uint64_t load_cp32_pack(const uint8_t *blob) {
    uint32_t pay_len = *(const uint32_t *)(blob + 20U);
    uint32_t cfg_off = 192U;
    uint32_t cfg_cnt = (pay_len > cfg_off) ? ((pay_len - cfg_off) / 16U) : 0U;
    csrw_7c1(6ULL); csrw_7c1(1ULL);
    for (uint32_t w = 0U; w < 8U; ++w) {
        csrw_7c2(((uint64_t)w << 8) | 0ULL);
        csrw_7c3(*(const uint64_t *)(blob + w * 8U));
    }
    const cp32_rec_t *recs = (const cp32_rec_t *)(blob + cfg_off);
    for (uint32_t i = 0U; i < cfg_cnt; ++i) {
        csrw_7c2(((uint64_t)recs[i].idx << 8) | (uint64_t)(recs[i].op & 0x1FU));
        csrw_7c3(recs[i].data);
    }
    csrw_7c1(2ULL); csrw_7c1(3ULL);
    return csrr_fc1();
}

static inline uint64_t make_chim_mode(uint8_t pid, uint8_t sid, int db, int sp, int bm, int lm) {
    return ((uint64_t)pid) | ((uint64_t)sid << 8) | ((uint64_t)(db ? 1U : 0U) << 18) |
           ((uint64_t)(sp ? 1U : 0U) << 22) | ((uint64_t)(bm & 3U) << 24) |
           ((uint64_t)(lm ? 1U : 0U) << 31) | (2ULL << 32) | (8ULL << 38);
}

static void emit_ebpf(uint8_t *buf, uint32_t *pos, uint8_t op, uint8_t dst,
                      uint8_t src, int16_t off, int32_t imm) {
    uint32_t p = *pos;
    buf[p+0] = op;
    buf[p+1] = (uint8_t)((dst & 0xFU) | ((src & 0xFU) << 4));
    buf[p+2] = (uint8_t)((uint16_t)off & 0xFFU);
    buf[p+3] = (uint8_t)(((uint16_t)off >> 8) & 0xFFU);
    buf[p+4] = (uint8_t)((uint32_t)imm & 0xFFU);
    buf[p+5] = (uint8_t)(((uint32_t)imm >> 8) & 0xFFU);
    buf[p+6] = (uint8_t)(((uint32_t)imm >> 16) & 0xFFU);
    buf[p+7] = (uint8_t)(((uint32_t)imm >> 24) & 0xFFU);
    *pos = p + 8U;
}

static int g_pass = 0, g_fail = 0;
static void chk(const char *name, int ok, uint64_t val) {
    uart_puts("[E3_CHK] "); uart_puts(name);
    if (ok) { g_pass++; uart_puts(" PASS val="); }
    else    { g_fail++; uart_puts(" FAIL val="); }
    uart_put_hex64(val);
    uart_putc('\n');
}

static uint8_t  g_ebpf_code[256] __attribute__((aligned(64)));
static uint8_t  g_ebpf_mem[4096] __attribute__((aligned(4096)));
static int16_t  g_vpu_in[8]      __attribute__((aligned(16)));
static int16_t  g_vpu_out[8]     __attribute__((aligned(16)));
static uint16_t g_lcd_fb[32]     __attribute__((aligned(64)));

void main_v58_hyperpio_silicon(void) {
    wr64(L0_PMU_BASE + 0x00ULL, 1ULL);
    wr64(L0_PMU_BASE + 0x40ULL, 1ULL);

    uart_puts("[E3_BOOT] Lake Wingra W1.5 v5.8 HyperPIO v2.1 Live Wire Closed-Loop\n");
    print_sysmon_line("BOOT");

    /* B0: Identity, NS16550A loopback, DMEM 2c SRAM */
    uint32_t br_id   = rd32(HPIO_BASE + HPIO_BR_ID);
    uint32_t pio_id  = rd32(HPIO_BASE + HPIO_ID);
    uint32_t pio_v2  = rd32(HPIO_BASE + HPIO_V2_CAP);
    uint32_t pio_cfg = rd32(HPIO_BASE + HPIO_CONFIG);
    uint64_t brd_id  = rd64(GPIO_BASE + 0x18U);
    chk("E3_B0_HPIO_SOC_IDS",
        (br_id == 0x48505742U && pio_id == 0x504F0001U &&
         (pio_v2 >> 16) == 0x4850U && pio_cfg == ((64U<<16)|(16U<<8)|3U) &&
         brd_id == 0x54433133384B4E41ULL),
        ((uint64_t)br_id << 32) | pio_id);

    wr32(UART16550_BASE + 0x1CU, 0xA7U);
    uint32_t scr_rb = rd32(UART16550_BASE + 0x1CU) & 0xFFU;
    wr32(UART16550_BASE + 0x10U, 0x10U);
    wr32(UART16550_BASE + 0x00U, 0x5AU);
    wr32(UART16550_BASE + 0x00U, 0xC3U);
    uint32_t lb0 = rd32(UART16550_BASE + 0x00U) & 0xFFU;
    uint32_t lb1 = rd32(UART16550_BASE + 0x00U) & 0xFFU;
    wr32(UART16550_BASE + 0x10U, 0x00U);
    chk("E3_B0_NS16550_LOOPBACK", (scr_rb == 0xA7U && lb0 == 0x5AU && lb1 == 0xC3U), (lb0 << 8) | lb1);

    int dmem_ok = 1;
    for (uint32_t i = 0U; i < 16U; ++i) wr32(HPIO_BASE + HPIO_DMEM_BASE + i*4U, 0xCAFE0000U ^ (i*0x01010101U) ^ 0x5A3CU);
    for (uint32_t i = 0U; i < 16U; ++i) {
        if (rd32(HPIO_BASE + HPIO_DMEM_BASE + i*4U) != (0xCAFE0000U ^ (i*0x01010101U) ^ 0x5A3CU)) dmem_ok = 0;
    }
    chk("E3_B0_HPIO_DMEM_2C", dmem_ok, 16ULL);

    /* B1: 10BASE-T Clause 14 NLP + 576b Manchester + TP_IDL + HW CRC-32-IEEE FCS 0x57EDB2DE */
    hpio_soft_reset();
    hpio_load_prog(&kPioProg_eth_10baset_tx);
    int imem_ok = 1;
    for (uint32_t i = 0U; i < kPioProg_eth_10baset_tx.len; ++i) {
        uint32_t rb = rd32(HPIO_BASE + HPIO_IMEM_BASE + (kPioProg_eth_10baset_tx.origin + i)*4U);
        if ((rb & 0x00FFFFFFU) != (kPioProg_eth_10baset_tx.words[i] & 0x00FFFFFFU)) imem_ok = 0;
    }
    chk("E3_B1_HPIO_IMEM_READBACK", imem_ok, kPioProg_eth_10baset_tx.len);

    static const uint8_t arp60[60] = {
        0xFF,0xFF,0xFF,0xFF,0xFF,0xFF, 0x02,0xBA,0x17,0x1A,0x48,0x50, 0x08,0x06,
        0x00,0x01,0x08,0x00,0x06,0x04,0x00,0x01,
        0x02,0xBA,0x17,0x1A,0x48,0x50, 0xC0,0xA8,0x01,0x32,
        0x00,0x00,0x00,0x00,0x00,0x00, 0xC0,0xA8,0x01,0x01,
        0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0
    };
    uint32_t pay_words[15];
    for (uint32_t i = 0U; i < 15U; ++i) {
        uint32_t w = (uint32_t)arp60[i*4+0] | ((uint32_t)arp60[i*4+1]<<8) |
                     ((uint32_t)arp60[i*4+2]<<16) | ((uint32_t)arp60[i*4+3]<<24);
        wr32(HPIO_BASE + HPIO_DMEM_BASE + i*4U, w);
    }
    for (uint32_t i = 0U; i < 15U; ++i) pay_words[i] = rd32(HPIO_BASE + HPIO_DMEM_BASE + i*4U);

    wr32(HPIO_BASE + HPIO_LOOPBACK, 0x0300U);
    hpio_config_sm(0U, &kPioProg_eth_10baset_tx, 256U,
                   enc_shift(1U,1U,0U,1U,1U,0U,32U,32U),
                   enc_pinctrl(8U,2U,8U,2U,0U,0U,0U,0U),
                   enc_inctrl(8U,2U,0U), 0x0300U,
                   enc_v2_cfg(CRC_POLY_IEEE32, 0U, 1U, LINE_MODE_MANCH_2W),
                   0xFFFFFFFFU, 0xFFFFFFFFU);
    /* Arm hardware 10BASE-T wire monitor (Mode 1) */
    wr64(REG_HPIO_BENCH_MODE, 1ULL);
    wr32(HPIO_BASE + HPIO_SM_START, 0x01U);
    delay_cycles(8U);
    wr32(hpio_sm_reg(0U, SM_R_TXF), 0U); /* Clause 14 NLP */
    delay_cycles(64U);

    wr32(HPIO_BASE + HPIO_SM_EN, 0U);
    wr32(hpio_sm_reg(0U, SM_R_FIFOCTL), 0x03U);
    uint32_t tx_stream[18];
    tx_stream[0] = 60U * 8U - 1U;
    tx_stream[1] = 0x55555555U;
    tx_stream[2] = 0xD5555555U;
    for (uint32_t i = 0U; i < 15U; ++i) tx_stream[3U + i] = pay_words[i];
    for (uint32_t i = 0U; i < 7U; ++i) wr32(hpio_sm_reg(0U, SM_R_TXF), tx_stream[i]);
    wr32(HPIO_BASE + HPIO_SM_START, 0x01U);
    for (uint32_t i = 7U; i < 18U; ++i) {
        while (hpio_tx_full(0U)) { }
        wr32(hpio_sm_reg(0U, SM_R_TXF), tx_stream[i]);
    }
    delay_cycles(4400U);
    uint64_t eth_st0 = rd64(REG_HPIO_BENCH_ST0);
    uint64_t eth_st1 = rd64(REG_HPIO_BENCH_ST1);
    uint32_t rx_fcs  = (uint32_t)(eth_st0 >> 32);
    uint32_t calc_fcs= (uint32_t)(eth_st1 >> 32);
    uint32_t jitter  = (uint32_t)((eth_st0 >> 16) & 0xFFFFU);
    uint32_t nlp_len = (uint32_t)((eth_st0 >> 8) & 0xFFU);
    uint32_t frame_ok= (uint32_t)((eth_st0 >> 7) & 1U);
    uint32_t nlp_ok  = (uint32_t)((eth_st0 >> 6) & 1U);
    uint32_t bits    = (uint32_t)((eth_st1 >> 16) & 0xFFFFU);
    uint32_t tpidl   = (uint32_t)((eth_st1 >> 8) & 0xFFU);
    int eth_ok = (rx_fcs == 0x57EDB2DEU) && (calc_fcs == 0x57EDB2DEU) &&
                 (jitter == 0U) && (nlp_len == 6U) && (nlp_ok == 1U) &&
                 (frame_ok == 1U) && (bits == 576U) && (tpidl == 16U);
    chk("E3_B1_ETH_10BASET_WIRE_FCS", eth_ok, ((uint64_t)rx_fcs << 32) | (bits << 16) | (jitter << 8) | nlp_len);

    /* B2: Open-Drain I2C Master + 37-Cycle SCL Stretch + Sr Read 0xE7 + NACK 0x100 */
    hpio_soft_reset();
    hpio_load_prog(&kPioProg_i2c_master_stretch);
    wr32(HPIO_BASE + HPIO_OPEN_DRAIN, 0x03U);
    wr32(hpio_sm_reg(0U, SM_R_PINCTRL), enc_pinctrl(0U,0U,0U,2U,0U,0U,0U,0U));
    wr32(hpio_sm_reg(0U, SM_R_INSTR), PIO_INSN_SET_PINS_3);
    wr32(hpio_sm_reg(0U, SM_R_INSTR), PIO_INSN_SET_PINDIRS_3);
    hpio_config_sm(0U, &kPioProg_i2c_master_stretch, 6U * 256U,
                   enc_shift(0U,0U,0U,0U,0U,0U,32U,16U),
                   enc_pinctrl(0U,1U,0U,1U,1U,1U,1U,0U),
                   enc_inctrl(0U,1U,0U), 0x0003U,
                   enc_v2_cfg(CRC_POLY_MAXIM8, 0U, 0U, LINE_MODE_BYPASS), 0U, 0U);
    /* Arm hardware Open-Drain I2C target (Mode 2) */
    wr64(REG_HPIO_BENCH_MODE, 2ULL);
    wr32(HPIO_BASE + HPIO_SM_START, 0x01U);
    delay_cycles(24U);

    #define I2C_CMD(b, st, sp, rd, rn) \
        ((((uint32_t)(st)<<15)|((uint32_t)(sp)<<14)|((uint32_t)(rd)<<13)|((uint32_t)(rn)<<12)|((uint32_t)(b)&0xFFU))<<16)

    wr32(hpio_sm_reg(0U, SM_R_TXF), I2C_CMD(0xA0U, 1U, 0U, 0U, 0U));
    wr32(hpio_sm_reg(0U, SM_R_TXF), I2C_CMD(0x5CU, 0U, 0U, 0U, 0U));
    wr32(hpio_sm_reg(0U, SM_R_TXF), I2C_CMD(0xA1U, 1U, 0U, 0U, 0U));
    wr32(hpio_sm_reg(0U, SM_R_TXF), I2C_CMD(0xFFU, 0U, 1U, 1U, 1U));
    uint32_t i2c_r[4];
    for (uint32_t k = 0U; k < 4U; ++k) {
        uint64_t t0 = rd_mcycle();
        while (hpio_rx_empty(0U) && (rd_mcycle() - t0) < 30000U) { }
        i2c_r[k] = rd32(hpio_sm_reg(0U, SM_R_RXF));
    }
    wr32(hpio_sm_reg(0U, SM_R_TXF), I2C_CMD(0xEEU, 1U, 1U, 0U, 0U));
    uint64_t tn = rd_mcycle();
    while (hpio_rx_empty(0U) && (rd_mcycle() - tn) < 30000U) { }
    uint32_t r_nack = rd32(hpio_sm_reg(0U, SM_R_RXF));
    delay_cycles(64U);
    uint64_t i2c_st0 = rd64(REG_HPIO_BENCH_ST0);
    uint64_t i2c_st1 = rd64(REG_HPIO_BENCH_ST1);
    uint32_t i2c_rx32    = (uint32_t)(i2c_st0 >> 32);
    uint32_t i2c_stretch = (uint32_t)((i2c_st0 >> 16) & 0xFFFFU);
    uint32_t i2c_od_viol = (uint32_t)(i2c_st0 & 0xFFFFU);
    uint32_t i2c_mnack   = (uint32_t)((i2c_st1 >> 8) & 1U);
    int i2c_ok = (i2c_r[0] == 0U && i2c_r[1] == 0U && i2c_r[2] == 0U && i2c_r[3] == 0xE7U &&
                  r_nack == 0x100U && i2c_od_viol == 0U && i2c_stretch == 37U &&
                  i2c_rx32 == 0xEEA15CA0U && i2c_mnack == 1U);
    chk("E3_B2_I2C_OD_37C_STRETCH_NACK", i2c_ok, ((uint64_t)i2c_rx32 << 32) | ((uint64_t)i2c_stretch << 16) | i2c_r[3]);

    /* B3: Live Wire Pin-Loopback UART -> PLIC ID 2 -> eBPF XDP -> 128b VPU -> UART Echo + LCD DMA */
    hpio_soft_reset();
    hpio_load_prog(&kPioProg_uart_tx);
    hpio_load_prog(&kPioProg_uart_rx);
    hpio_config_sm(0U, &kPioProg_uart_tx, 640U,
                   enc_shift(1U,1U,0U,0U,0U,0U,32U,32U),
                   enc_pinctrl(10U,1U,10U,1U,10U,1U,1U,0U),
                   0U, (1U << 10),
                   enc_v2_cfg(CRC_POLY_MAXIM8, 0U, 0U, LINE_MODE_BYPASS), 0U, 0U);
    wr32(hpio_sm_reg(0U, SM_R_INSTR), PIO_INSN_SET_PINS_1);
    hpio_config_sm(1U, &kPioProg_uart_rx, 640U,
                   enc_shift(1U,1U,0U,0U,0U,1U,8U,32U),
                   0U, enc_inctrl(12U,1U,12U), 0U,
                   enc_v2_cfg(CRC_POLY_MAXIM8, 0U, 0U, LINE_MODE_BYPASS), 0U, 0U);
    wr32(hpio_sm_reg(1U, SM_R_FTHR), (1U << 8) | 1U);

    uint64_t pstat = load_cp32_pack(kV58EbpfCp32Blob);
    chk("E3_B3_EBPF_PACK_CRC32C", ((pstat & 0xAULL) == 0xAULL && (pstat >> 32) == 0x462F6205ULL), pstat);

    plic_m_init();
    plic_m_enable(PLIC_SRC_HPIO0, 5U);
    plic_m_enable(PLIC_SRC_LCD,   4U);
    wr32(HPIO_BASE + HPIO_BR_IRQ_STAT, 0x3FU);
    wr32(HPIO_BASE + HPIO_BR_IRQ_EN, (1U << 4));

    /* Arm Mode 3 wire loopback (`ui_in[4] <= uo_out[5]`) */
    wr64(REG_HPIO_BENCH_MODE, 3ULL);
    g_hpio_uart_rx_cnt = 0U;
    g_irq_hpio0_cnt    = 0U;
    wr32(HPIO_BASE + HPIO_SM_START, 0x03U);
    delay_cycles(40U);
    irq_enable_meip();

    /* Transmit 24-byte industrial telemetry packet over SM0 -> wire loopback -> SM1 RX -> PLIC ID 2! */
    static const uint8_t telem24[24] = {
        0x5A, 0xA5, 0x11, 0x00, 0x88, 0x13, 0x00, 0x00,
        10, 0,  20, 0,  30, 0,  40, 0,
        50, 0,  60, 0,  0xF6, 0xFF, 4, 0 /* {10,20,30,40,50,60,-10,4} -> sum*3+8*7 = 668! */
    };
    for (uint32_t i = 0U; i < 24U; ++i) {
        while (hpio_tx_full(0U)) { }
        wr32(hpio_sm_reg(0U, SM_R_TXF), telem24[i]);
    }
    uint64_t t_rx = rd_mcycle();
    while (g_hpio_uart_rx_cnt < 24U && (rd_mcycle() - t_rx) < 80000U) {
        __asm__ volatile("nop");
    }
    int rx_ok = (g_hpio_uart_rx_cnt == 24U && g_irq_hpio0_cnt >= 1U &&
                 g_hpio_uart_rx_buf[0] == 0x5AU && g_hpio_uart_rx_buf[1] == 0xA5U);
    chk("E3_B3_UART_LOOPBACK_PLIC_ID2", rx_ok, ((uint64_t)g_irq_hpio0_cnt << 32) | g_hpio_uart_rx_cnt);

    /* Run eBPF XDP filter over received 24B frame */
    const uint64_t R10_OFF = 0x0400ULL;
    for (uint32_t i = 0U; i < 24U; ++i) g_ebpf_mem[i] = g_hpio_uart_rx_buf[i];
    *(volatile uint64_t *)(g_ebpf_mem + R10_OFF - 16ULL) = 0ULL;
    uint32_t ep = 0U;
    emit_ebpf(g_ebpf_code, &ep, 0x69U, 2, 1, 0,  0);
    emit_ebpf(g_ebpf_code, &ep, 0x55U, 2, 0, 8,  0xA55A);
    emit_ebpf(g_ebpf_code, &ep, 0x71U, 2, 1, 2,  0);
    emit_ebpf(g_ebpf_code, &ep, 0x55U, 2, 0, 6,  0x11);
    emit_ebpf(g_ebpf_code, &ep, 0x69U, 2, 1, 4,  0);
    emit_ebpf(g_ebpf_code, &ep, 0x55U, 2, 0, 4,  0x1388);
    emit_ebpf(g_ebpf_code, &ep, 0xB7U, 9, 0, 0,  1);
    emit_ebpf(g_ebpf_code, &ep, 0xDBU, 10, 9, -16, 0);
    emit_ebpf(g_ebpf_code, &ep, 0xB7U, 0, 0, 0,  2);
    emit_ebpf(g_ebpf_code, &ep, 0x95U, 0, 0, 0,  0);
    emit_ebpf(g_ebpf_code, &ep, 0xB7U, 0, 0, 0,  1);
    emit_ebpf(g_ebpf_code, &ep, 0x95U, 0, 0, 0,  0);
    __asm__ volatile("fence rw, rw; fence.i");

    csrw_7c4((uint64_t)(uintptr_t)g_ebpf_mem);
    csrw_7c5(0x1000ULL);
    uint64_t xdp_act  = v58_run_ebpf_guest((uint64_t)(uintptr_t)g_ebpf_code, 0ULL, R10_OFF,
                                           (uint64_t)(uintptr_t)(g_ebpf_mem + R10_OFF),
                                           make_chim_mode(0U, 7U, 1, 1, 2, 1));
    uint64_t pass_cnt = *(volatile uint64_t *)(g_ebpf_mem + R10_OFF - 16ULL);
    chk("E3_B3_EBPF_XDP_FILTER", (xdp_act == 2ULL && pass_cnt == 1ULL), (pass_cnt << 8) | xdp_act);

    /* Run 128-bit VPU INT16 DSP */
    for (uint32_t i = 0U; i < 8U; ++i) {
        g_vpu_in[i] = (int16_t)((uint16_t)g_hpio_uart_rx_buf[8U + i*2U] |
                                ((uint16_t)g_hpio_uart_rx_buf[9U + i*2U] << 8));
    }
    int64_t vpu_sum = v58_vpu_dsp_i16(g_vpu_in, g_vpu_out, 3, 7);
    chk("E3_B3_VPU128_INT16_DSP", (vpu_sum == 668), (uint64_t)vpu_sum);

    /* Reset Mode 3 monitor (disable SM1 RX IRQ first) and transmit 4-byte echo `'O','K',sum_lo,sum_hi` */
    wr32(HPIO_BASE + HPIO_BR_IRQ_EN, 0U);
    wr64(REG_HPIO_BENCH_MODE, 3ULL);
    delay_cycles(40U);
    wr32(hpio_sm_reg(0U, SM_R_TXF), 0x4FU); /* 'O' */
    wr32(hpio_sm_reg(0U, SM_R_TXF), 0x4BU); /* 'K' */
    wr32(hpio_sm_reg(0U, SM_R_TXF), (uint32_t)(vpu_sum & 0xFFU));
    wr32(hpio_sm_reg(0U, SM_R_TXF), (uint32_t)((vpu_sum >> 8) & 0xFFU));
    delay_cycles(1200U);
    uint64_t u_st0   = rd64(REG_HPIO_BENCH_ST0);
    uint32_t u_echo  = (uint32_t)(u_st0 >> 32);
    uint32_t u_txcnt = (uint32_t)(u_st0 & 0xFFFFU);
    chk("E3_B3_UART_TX_4B_ECHO", (u_txcnt == 4U && u_echo == 0x029C4B4FU), u_st0);

    /* ST7735S LCD DMA PLIC ID 4 + WS2812 + GPIO PMOD */
    for (uint32_t i = 0U; i < 32U; ++i) g_lcd_fb[i] = (uint16_t)(0x07E0U ^ ((uint16_t)g_vpu_out[i & 7U] & 0x1FU));
    wr64(LCD_BASE + 0x00U, (1ULL << 8) | 0x01ULL);
    {
        static const uint16_t seq[5] = { 0x0211U, 0x023AU, 0x0305U, 0x0229U, 0x022CU };
        for (uint32_t i = 0U; i < 5U; ++i) {
            while (rd64(LCD_BASE + 0x08U) & 0x3ULL) { }
            wr64(LCD_BASE + 0x08U, seq[i]);
        }
        while (rd64(LCD_BASE + 0x08U) & 0x3ULL) { }
    }
    g_irq_lcd_cnt = 0U;
    wr64(LCD_BASE + 0x10U, (uint64_t)(uintptr_t)g_lcd_fb);
    wr64(LCD_BASE + 0x18U, 64ULL);
    wr64(LCD_BASE + 0x20U, 0x03ULL);
    wr64(WS2812_BASE + 0x10U, 0x00ULL);
    wr64(WS2812_BASE + 0x00U, 0x400000ULL);
    wr64(WS2812_BASE + 0x08U, 0x200040ULL);
    wr64(WS2812_BASE + 0x10U, 0x03ULL);
    wr64(GPIO_BASE + 0x00U, 0x0000FFA5ULL);
    uint64_t to = rd_mcycle();
    while ((g_irq_lcd_cnt == 0U || (rd64(WS2812_BASE + 0x10U) & 1ULL)) && (rd_mcycle() - to) < 40000U) { }
    chk("E3_B3_LCD_DMA_PLIC_ID4", (g_irq_lcd_cnt >= 1U), g_irq_lcd_cnt);

    /* B4: PINMASK Conflict W1C IRQ -> PLIC ID 3 + 0 Bus Errors */
    irq_disable_meip();
    plic_m_init();
    plic_m_enable(PLIC_SRC_HPIO1, 6U);
    hpio_soft_reset();
    wr32(HPIO_BASE + HPIO_BR_IRQ_EN, (1U << 2));
    wr32(hpio_sm_reg(0U, SM_R_PINCTRL), enc_pinctrl(0U,0U,2U,1U,0U,0U,0U,0U));
    wr32(hpio_sm_reg(1U, SM_R_PINCTRL), enc_pinctrl(0U,0U,2U,1U,0U,0U,0U,0U));
    wr32(hpio_sm_reg(0U, SM_R_PINMASK), (1U << 2));
    wr32(hpio_sm_reg(1U, SM_R_PINMASK), (1U << 2));
    g_irq_hpio1_cnt = 0U; g_hpio_conflict_mask = 0U;
    irq_enable_meip();
    wr32(hpio_sm_reg(0U, SM_R_INSTR), PIO_INSN_SET_PINS_1);
    wr32(hpio_sm_reg(0U, SM_R_INSTR), PIO_INSN_SET_PINDIRS_1);
    wr32(hpio_sm_reg(1U, SM_R_INSTR), PIO_INSN_SET_PINS_0);
    wr32(hpio_sm_reg(1U, SM_R_INSTR), PIO_INSN_SET_PINDIRS_1);
    uint64_t tc = rd_mcycle();
    while (g_irq_hpio1_cnt == 0U && (rd_mcycle() - tc) < 20000U) { }
    uint32_t br_after = rd32(HPIO_BASE + HPIO_BR_IRQ_STAT);
    uint64_t hub_errs = rd64(L0_PMU_BASE + 0xB0U);
    uint64_t hub_alrt = rd64(L0_PMU_BASE + 0xB8U) & 1ULL;
    chk("E3_B4_PINMASK_CONFLICT_W1C",
        (g_irq_hpio1_cnt == 1U && (g_hpio_conflict_mask & 4U) && ((br_after & 4U) == 0U) &&
         hub_errs == 0ULL && hub_alrt == 0ULL),
        ((uint64_t)g_irq_hpio1_cnt << 32) | g_hpio_conflict_mask);

    print_sysmon_line("DONE");
    uart_puts("[E3_DONE] pass="); uart_put_dec(g_pass);
    uart_puts(" fail="); uart_put_dec(g_fail);
    uart_puts(" eth_fcs="); uart_put_hex32(rx_fcs);
    uart_puts(" i2c_rx32="); uart_put_hex32(i2c_rx32);
    uart_puts(" vpu_sum="); uart_put_dec(vpu_sum);
    uart_puts(" echo="); uart_put_hex32(u_echo);
    uart_puts(" tot_cyc="); uart_put_u64(rd_mcycle());
    uart_putc('\n');

    uint64_t code = (g_fail == 0) ? 0x5803000000000001ULL
                                  : (0x5803DEAD00000000ULL | (uint64_t)g_fail);
    silicon_finish(code);
}
