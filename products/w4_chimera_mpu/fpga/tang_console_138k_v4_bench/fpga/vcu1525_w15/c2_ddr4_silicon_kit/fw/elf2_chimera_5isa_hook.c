/* SPDX-License-Identifier: Apache-2.0 */
/* ELF 2 (`w15_v58_chimera_5isa_hook.elf`) -- Lake Wingra W1.5 v5.8 Chimera-Nano v3.2
 * 5-ISA Multi-Guest + Active Slot-0 Hook CAM + I08/SP_BOUND Security Containment Suite.
 *
 * Strictly zero hardcoded guest opcodes in RTL (`R01 == 0`): all 6 signed `"CP32"` packs
 * are loaded at runtime via `CSR_CHIM_XCMD`/`CSR_CHIM_CFG_ADDR`/`CSR_CHIM_CFG_DATA`
 * and verified by hardware Castagnoli CRC-32C (`CSR_CHIM_PATCH_STAT`).
 */

#include "w15_silicon_common.h"
#include "packs_v32_bundle.h"

/* Chimera-Nano v3.2 CSR helpers */
static inline void csrw_7c0(uint64_t v) { __asm__ volatile("csrw 0x7C0, %0" :: "r"(v)); }
static inline void csrw_7c1(uint64_t v) { __asm__ volatile("csrw 0x7C1, %0" :: "r"(v)); }
static inline void csrw_7c2(uint64_t v) { __asm__ volatile("csrw 0x7C2, %0" :: "r"(v)); }
static inline void csrw_7c3(uint64_t v) { __asm__ volatile("csrw 0x7C3, %0" :: "r"(v)); }
static inline void csrw_7c4(uint64_t v) { __asm__ volatile("csrw 0x7C4, %0" :: "r"(v)); }
static inline void csrw_7c5(uint64_t v) { __asm__ volatile("csrw 0x7C5, %0" :: "r"(v)); }
static inline void csrw_7c8(uint64_t v) { __asm__ volatile("csrw 0x7C8, %0" :: "r"(v)); }
static inline void csrw_7d3(uint64_t v) { __asm__ volatile("csrw 0x7D3, %0" :: "r"(v)); }
static inline uint64_t csrr_7d5(void) { uint64_t v; __asm__ volatile("csrr %0, 0x7D5" : "=r"(v)); return v; }
static inline uint64_t csrr_fc1(void) { uint64_t v; __asm__ volatile("csrr %0, 0xFC1" : "=r"(v)); return v; }

extern uint64_t e2_hook_divw_minstret(int64_t num, int64_t den, uint64_t *dinstret);
extern uint64_t e2_hook_custom3_milli(uint64_t x, uint64_t y);
extern uint64_t e2_run_guest(uint64_t code_pa, uint64_t guest_sp, uint64_t mode,
                             uint64_t s0_init, uint64_t a5_init, uint64_t vm_ctx);

extern volatile uint64_t g_e2_guest_r0;
extern volatile uint64_t g_e2_guest_t0;
extern volatile uint64_t g_e2_guest_a6;
extern volatile uint64_t g_e2_csum_ptr;
extern volatile uint64_t g_e2_ebpf_mem_pa;
extern volatile uint64_t g_e2_r10_off;
extern volatile uint64_t g_e2_soft_fp64_cnt;
extern volatile uint64_t g_e2_alu_ovf_cnt;
extern volatile uint64_t g_e2_ic_miss_cnt;
extern volatile uint64_t g_e2_qjs_ic_fill_pkt;

static int g_pass = 0;
static int g_fail = 0;

static void chk(const char *name, int ok, uint64_t val) {
    uart_puts("[E2_CHK] "); uart_puts(name);
    if (ok) { g_pass++; uart_puts(" PASS val="); }
    else    { g_fail++; uart_puts(" FAIL val="); }
    uart_put_hex64(val);
    uart_putc('\n');
}

static uint64_t load_cp32_bundle(unsigned id) {
    const pack_v32_bundle_entry_t *e = &kPackV32Bundle[id];
    const uint8_t *blob = e->data;
    uint32_t pay_len = *(const uint32_t *)(blob + 20U);
    uint32_t cfg_off = 64U + 128U;
    uint32_t cfg_cnt = (pay_len > cfg_off) ? ((pay_len - cfg_off) / 16U) : 0U;

    csrw_7c1(V32_XCMD_INVALIDATE_U8);
    csrw_7c1(V32_XCMD_STAGE_U8);
    for (uint32_t w = 0U; w < 8U; ++w) {
        uint64_t qw = 0ULL;
        for (uint32_t b = 0U; b < 8U; ++b) qw |= ((uint64_t)blob[w * 8U + b]) << (b * 8U);
        csrw_7c2(((uint64_t)w << 8) | V32_CFG_HDR_WORD_U8);
        csrw_7c3(qw);
    }
    const pack_v32_cfg_write_t *recs = (const pack_v32_cfg_write_t *)(blob + cfg_off);
    for (uint32_t i = 0U; i < cfg_cnt; ++i) {
        csrw_7c2(((uint64_t)recs[i].idx << 8) | (uint64_t)(recs[i].op & 0x1FU));
        csrw_7c3(recs[i].data);
    }
    csrw_7c1(V32_XCMD_VALIDATE_U8);
    csrw_7c1(V32_XCMD_ACTIVATE_U8);
    return csrr_fc1();
}

static inline uint64_t make_mode(uint8_t pack_id, uint8_t saved_id,
                                 int tos, int ic, int dyn_bail, int sp_bnd,
                                 int safept, int bndry, int varint_msb, int linmem) {
    uint64_t m = 0ULL;
    m |= ((uint64_t)pack_id)  << 0;
    m |= ((uint64_t)saved_id) << 8;
    m |= ((uint64_t)(tos        ? 1U : 0U)) << 16;
    m |= ((uint64_t)(ic         ? 1U : 0U)) << 17;
    m |= ((uint64_t)(dyn_bail   ? 1U : 0U)) << 18;
    m |= ((uint64_t)(sp_bnd     ? 1U : 0U)) << 20;
    m |= ((uint64_t)(safept     ? 1U : 0U)) << 22;
    m |= ((uint64_t)(bndry & 3U))           << 24;
    m |= ((uint64_t)(varint_msb ? 1U : 0U)) << 28;
    m |= ((uint64_t)(linmem     ? 1U : 0U)) << 31;
    m |= (2ULL << 32); /* guest_sp = x2 */
    m |= (8ULL << 38); /* guest_fp = x8 */
    return m;
}

static inline uint64_t make_ic_fill_pkt(uint64_t guest_pc, uint32_t shape_id,
                                        uint16_t key_atom, uint16_t slot_idx, uint8_t flags) {
    uint64_t v = 0ULL;
    v |= ((guest_pc >> 1) & 0x3FFULL) << 54;
    v |= ((uint64_t)shape_id & 0x3FFFFFULL) << 32;
    v |= ((uint64_t)key_atom & 0xFFFFULL) << 16;
    v |= ((uint64_t)slot_idx & 0xFFFULL) << 4;
    v |= ((uint64_t)flags & 0xFULL);
    return v;
}

static void emit_ebpf(uint8_t *buf, uint32_t *pos, uint8_t op, uint8_t dst,
                      uint8_t src, int16_t off, int32_t imm) {
    uint32_t p = *pos;
    buf[p + 0] = op;
    buf[p + 1] = (uint8_t)((dst & 0xFU) | ((src & 0xFU) << 4));
    buf[p + 2] = (uint8_t)((uint16_t)off & 0xFFU);
    buf[p + 3] = (uint8_t)(((uint16_t)off >> 8) & 0xFFU);
    buf[p + 4] = (uint8_t)((uint32_t)imm & 0xFFU);
    buf[p + 5] = (uint8_t)(((uint32_t)imm >> 8) & 0xFFU);
    buf[p + 6] = (uint8_t)(((uint32_t)imm >> 16) & 0xFFU);
    buf[p + 7] = (uint8_t)(((uint32_t)imm >> 24) & 0xFFU);
    *pos = p + 8U;
}

static void emit_ebpf_ld_imm64(uint8_t *buf, uint32_t *pos, uint8_t dst, uint64_t imm64) {
    emit_ebpf(buf, pos, 0x18U, dst, 0U, 0, (int32_t)(imm64 & 0xFFFFFFFFULL));
    emit_ebpf(buf, pos, 0x00U, 0U,  0U, 0, (int32_t)(imm64 >> 32));
}

/* Guest CODE buffers strictly separated onto their own 4 KiB W^X code pages
 * (prevents stores to locals/objects/stacks from triggering 4 KiB-page hardware SMC flushes!) */
static struct {
    uint8_t ebpf_code[1024];
    uint8_t ebpf_atk1[64];
    uint8_t ebpf_atk2[64];
    uint8_t mpy_code[64];
    uint8_t qjs_code[64];
    uint8_t wasm_code[128];
    uint8_t wasm_atk[64];
    uint8_t t2_code[64];
    uint8_t _pad_wx[4096 - 1536];
} g_guest_code_page __attribute__((aligned(4096)));

#define g_ebpf_code  (g_guest_code_page.ebpf_code)
#define g_ebpf_atk1  (g_guest_code_page.ebpf_atk1)
#define g_ebpf_atk2  (g_guest_code_page.ebpf_atk2)
#define g_mpy_code   (g_guest_code_page.mpy_code)
#define g_qjs_code   (g_guest_code_page.qjs_code)
#define g_wasm_code  (g_guest_code_page.wasm_code)
#define g_wasm_atk   (g_guest_code_page.wasm_atk)
#define g_t2_code    (g_guest_code_page.t2_code)

/* Guest DATA / LOCALS / HEAP / STACK buffers on separate 4 KiB RW pages */
static uint8_t  g_ebpf_mem[8192]   __attribute__((aligned(4096)));
static uint64_t g_ebpf_csums[16]   __attribute__((aligned(64)));

static uint64_t g_mpy_locals[512]  __attribute__((aligned(4096)));
static uint8_t  g_mpy_stack[8192]  __attribute__((aligned(4096)));

static uint64_t g_qjs_locals[512]  __attribute__((aligned(4096)));
static uint64_t g_qjs_obj[512]     __attribute__((aligned(4096)));
static uint8_t  g_qjs_stack[8192]  __attribute__((aligned(4096)));

static uint8_t  g_wasm_mem[4096]   __attribute__((aligned(4096)));
static uint8_t  g_wasm_stack[8192] __attribute__((aligned(4096)));

int main(void) {
    wr64(L0_PMU_BASE + 0x00ULL, 1ULL);
    wr64(L0_PMU_BASE + 0x40ULL, 1ULL);

    uart_puts("[E2_BOOT] Lake Wingra W1.5 v5.8 Chimera-Nano v3.2 5-ISA + Hook CAM\n");
    print_sysmon_line("BOOT");

    /* ======================================================================
     * 2A. Active Slot-0 Hook CAM (`rv64_errata_patch_v32`) + Millicode @ 0x0001_0400
     * ====================================================================== */
    /* Stage Millicode handler at 0x0001_0400 (remapped to C2 DDR4 0x3FFF_0400):
     *   xor  a0, a1, a2  (0x00C5C533)
     *   addi a0, a0, 0x58 (0x05850513)
     *   ret               (0x00008067) */
    wr32(MILLI_ROM_BASE + 0x400ULL, 0x00C5C533U);
    wr32(MILLI_ROM_BASE + 0x404ULL, 0x05850513U);
    wr32(MILLI_ROM_BASE + 0x408ULL, 0x00008067U);
    __asm__ volatile("fence rw, rw; fence.i");

    uint64_t pstat_hook = load_cp32_bundle(PACK_V32_ID_RV64_ERRATA_PATCH_V32);
    int hook_pack_ok = ((pstat_hook & 0xAULL) == 0xAULL) &&
                       ((uint32_t)(pstat_hook >> 32) == kPackV32Bundle[0].crc32c);
    chk("E2_HOOK_PACK_CRC32C", hook_pack_ok, pstat_hook);

    uint64_t dinst = 0ULL;
    uint64_t div_res = e2_hook_divw_minstret(-1000LL, 7LL, &dinst);
    chk("E2_HOOK0_DIVW_MINSTRET1", (div_res == (uint64_t)(-142LL) && dinst == 2ULL),
        (dinst << 32) | (div_res & 0xFFFFFFFFULL));

    uint64_t milli_res = e2_hook_custom3_milli(0xAA00ULL, 0x0055ULL);
    chk("E2_HOOK1_CUSTOM3_MILLI", (milli_res == 0xAAADULL), milli_res);

    /* ======================================================================
     * 2B. RFC 9669 eBPF (`ebpf_v32`) 16-Frame XDP + LD_IMM64 + AMOADD + I08
     * ====================================================================== */
    uint64_t pstat_ebpf = load_cp32_bundle(PACK_V32_ID_EBPF_V32);
    int ebpf_pack_ok = ((pstat_ebpf & 0xAULL) == 0xAULL) &&
                       ((uint32_t)(pstat_ebpf >> 32) == kPackV32Bundle[7].crc32c);
    chk("E2_EBPF_PACK_CRC32C", ebpf_pack_ok, pstat_ebpf);

    /* Construct 16 realistic 64B Eth/IPv4/UDP frames (12 pass, 4 drop) */
    uint32_t exp_csums[12];
    int pass_idx = 0;
    for (int i = 0; i < 16; ++i) {
        uint8_t *pkt = &g_ebpf_mem[i * 64];
        for (int b = 0; b < 64; ++b) pkt[b] = 0U;
        uint16_t etype = 0x0800U;
        uint8_t  proto = 17U;
        uint16_t dport = 0x1388U;
        if (i == 3)  etype = 0x0806U;
        if (i == 7)  proto = 6U;
        if (i == 11) dport = 0x0050U;
        if (i == 14) dport = 0x04D2U;
        /* Eth header */
        pkt[12] = (uint8_t)(etype >> 8);
        pkt[13] = (uint8_t)(etype & 0xFFU);
        /* IPv4 header [14..33] */
        pkt[14] = 0x45U; pkt[16] = 0x00U; pkt[17] = 0x32U;
        pkt[18] = (uint8_t)(0x10 + i); pkt[19] = (uint8_t)(0xA0 + i * 3);
        pkt[22] = 64U; pkt[23] = proto;
        pkt[26] = 192; pkt[27] = 168; pkt[28] = 1; pkt[29] = 10;
        pkt[30] = 192; pkt[31] = 168; pkt[32] = 1; pkt[33] = 20;
        /* UDP header [34..41] */
        pkt[34] = 0x30U; pkt[35] = 0x39U;
        pkt[36] = (uint8_t)(dport >> 8);
        pkt[37] = (uint8_t)(dport & 0xFFU);
        if (etype == 0x0800U && proto == 17U && dport == 0x1388U) {
            uint32_t s = 0U;
            for (int h = 14; h < 34; h += 2) {
                s += (uint32_t)pkt[h] | ((uint32_t)pkt[h + 1] << 8);
            }
            exp_csums[pass_idx++] = (s & 0xFFFFU) + (s >> 16);
        }
    }
    const uint64_t R10_OFF = 0x1000ULL;
    for (int off = 8; off <= 48; off += 8) {
        *(volatile uint64_t *)(g_ebpf_mem + R10_OFF - off) = 0ULL;
    }

    /* Emit 16-frame XDP filter bytecode */
    uint32_t ep = 0U;
    emit_ebpf(g_ebpf_code, &ep, 0x69U, 2, 1, 12, 0);        /* 0: LDX_MEM_H R2,[R1+12] */
    uint32_t jd0 = ep / 8U; emit_ebpf(g_ebpf_code, &ep, 0x55U, 2, 0, 0, 0x0008);
    emit_ebpf(g_ebpf_code, &ep, 0x71U, 2, 1, 23, 0);        /* 2: LDX_MEM_B R2,[R1+23] */
    uint32_t jd1 = ep / 8U; emit_ebpf(g_ebpf_code, &ep, 0x55U, 2, 0, 0, 17);
    emit_ebpf(g_ebpf_code, &ep, 0x69U, 2, 1, 36, 0);        /* 4: LDX_MEM_H R2,[R1+36] */
    uint32_t jd2 = ep / 8U; emit_ebpf(g_ebpf_code, &ep, 0x55U, 2, 0, 0, 0x8813);
    emit_ebpf(g_ebpf_code, &ep, 0xBFU, 3, 1, 0, 0);         /* MOV64_X R3, R1 */
    emit_ebpf(g_ebpf_code, &ep, 0x07U, 3, 0, 0, 14);        /* ADD64_K R3, 14 */
    emit_ebpf(g_ebpf_code, &ep, 0xBFU, 4, 1, 0, 0);
    emit_ebpf(g_ebpf_code, &ep, 0x07U, 4, 0, 0, 34);
    emit_ebpf(g_ebpf_code, &ep, 0xB7U, 5, 0, 0, 0);         /* R5 = 0 */
    uint32_t lbl_cs = ep / 8U;
    emit_ebpf(g_ebpf_code, &ep, 0x69U, 6, 3, 0, 0);
    emit_ebpf(g_ebpf_code, &ep, 0x0FU, 5, 6, 0, 0);
    emit_ebpf(g_ebpf_code, &ep, 0x07U, 3, 0, 0, 2);
    int16_t boff = (int16_t)((int)lbl_cs - (int)(ep / 8U) - 1);
    emit_ebpf(g_ebpf_code, &ep, 0x5DU, 3, 4, boff, 0);      /* JNE_X R3, R4 */
    emit_ebpf(g_ebpf_code, &ep, 0xBFU, 6, 5, 0, 0);
    emit_ebpf(g_ebpf_code, &ep, 0x77U, 6, 0, 0, 16);        /* RSH64_K R6, 16 */
    emit_ebpf(g_ebpf_code, &ep, 0x57U, 5, 0, 0, 0xFFFF);    /* AND64_K R5, 0xFFFF */
    emit_ebpf(g_ebpf_code, &ep, 0x0FU, 5, 6, 0, 0);
    emit_ebpf(g_ebpf_code, &ep, 0x7BU, 10, 5, -8, 0);       /* [R10-8] = folded csum */
    emit_ebpf_ld_imm64(g_ebpf_code, &ep, 7, 0xE0755800CAFE1234ULL);
    emit_ebpf(g_ebpf_code, &ep, 0x7BU, 10, 7, -24, 0);      /* [R10-24] = LD_IMM64 */
    emit_ebpf(g_ebpf_code, &ep, 0xB4U, 8, 0, 0, (int32_t)0x80000000U); /* MOV32_K */
    emit_ebpf(g_ebpf_code, &ep, 0x04U, 8, 0, 0, 0x15);                 /* ADD32_K */
    emit_ebpf(g_ebpf_code, &ep, 0x7BU, 10, 8, -40, 0);      /* [R10-40] = 0x0000000080000015 */
    emit_ebpf(g_ebpf_code, &ep, 0xB7U, 9, 0, 0, 1);
    emit_ebpf(g_ebpf_code, &ep, 0xDBU, 10, 9, -16, 0);      /* AMOADD.D [R10-16] += 1 */
    emit_ebpf(g_ebpf_code, &ep, 0x85U, 0, 0, 0, 1);         /* BPF_CALL #1 */
    emit_ebpf(g_ebpf_code, &ep, 0xB7U, 0, 0, 0, 2);         /* XDP_PASS */
    emit_ebpf(g_ebpf_code, &ep, 0x95U, 0, 0, 0, 0);         /* EXIT */
    uint32_t lbl_drop = ep / 8U;
    emit_ebpf(g_ebpf_code, &ep, 0xB7U, 9, 0, 0, 1);
    emit_ebpf(g_ebpf_code, &ep, 0xDBU, 10, 9, -32, 0);      /* AMOADD.D [R10-32] += 1 */
    emit_ebpf(g_ebpf_code, &ep, 0xB7U, 0, 0, 0, 1);         /* XDP_DROP */
    emit_ebpf(g_ebpf_code, &ep, 0x95U, 0, 0, 0, 0);         /* EXIT */
    /* Patch drop jumps */
    uint32_t jds[3] = { jd0, jd1, jd2 };
    for (int k = 0; k < 3; ++k) {
        uint16_t uo = (uint16_t)(int16_t)((int)lbl_drop - (int)jds[k] - 1);
        g_ebpf_code[jds[k] * 8U + 2U] = (uint8_t)(uo & 0xFFU);
        g_ebpf_code[jds[k] * 8U + 3U] = (uint8_t)((uo >> 8) & 0xFFU);
    }
    __asm__ volatile("fence rw, rw; fence.i");

    g_e2_ebpf_mem_pa = (uint64_t)(uintptr_t)g_ebpf_mem;
    g_e2_r10_off     = R10_OFF;
    g_e2_csum_ptr    = (uint64_t)(uintptr_t)g_ebpf_csums;
    csrw_7c4((uint64_t)(uintptr_t)g_ebpf_mem);
    csrw_7c5(0x2000ULL);
    uint64_t ebpf_mode = make_mode(0U, 7U, 0, 0, 1, 0, 1, 2, 0, 1);
    uint64_t uoc0 = csrr_7d5();
    uint64_t c0   = rd_mcycle();
    uint64_t act_sum = 0ULL;
    for (uint64_t i = 0ULL; i < 16ULL; ++i) {
        (void)e2_run_guest((uint64_t)(uintptr_t)g_ebpf_code,
                           (uint64_t)(uintptr_t)(g_ebpf_mem + R10_OFF),
                           ebpf_mode, R10_OFF, i * 64ULL, 7ULL);
        act_sum += g_e2_guest_r0;
    }
    uint64_t ebpf_cyc = rd_mcycle() - c0;
    uint64_t uoc_ebpf = csrr_7d5() - uoc0;
    uint64_t pass_cnt = *(volatile uint64_t *)(g_ebpf_mem + R10_OFF - 16);
    uint64_t drop_cnt = *(volatile uint64_t *)(g_ebpf_mem + R10_OFF - 32);
    uint64_t ld64_got = *(volatile uint64_t *)(g_ebpf_mem + R10_OFF - 24);
    uint64_t zext_got = *(volatile uint64_t *)(g_ebpf_mem + R10_OFF - 40);
    int csum_ok = 1;
    for (int i = 0; i < 12; ++i) {
        if (g_ebpf_csums[i] != (uint64_t)exp_csums[i]) csum_ok = 0;
    }
    chk("E2_EBPF_16F_XDP_AMO_LD64_UOC",
        (pass_cnt == 12ULL && drop_cnt == 4ULL && act_sum == 28ULL &&
         ld64_got == 0xE0755800CAFE1234ULL && zext_got == 0x80000015ULL &&
         csum_ok && uoc_ebpf > 0ULL),
        (uoc_ebpf << 32) | ebpf_cyc);

    /* I08 Signed [R10-8] Underflow & 66-bit Wraparound Containment */
    uint32_t ap = 0U;
    emit_ebpf(g_ebpf_atk1, &ap, 0xB7U, 2, 0, 0, 0x5555);
    emit_ebpf(g_ebpf_atk1, &ap, 0x79U, 2, 10, -8, 0);
    emit_ebpf(g_ebpf_atk1, &ap, 0x95U, 0, 0, 0, 0);
    ap = 0U;
    emit_ebpf(g_ebpf_atk2, &ap, 0xB7U, 2, 0, 0, 0x6666);
    emit_ebpf(g_ebpf_atk2, &ap, 0x79U, 2, 1, 32, 0);
    emit_ebpf(g_ebpf_atk2, &ap, 0x95U, 0, 0, 0, 0);
    __asm__ volatile("fence rw, rw; fence.i");

    uint64_t c_atk1 = e2_run_guest((uint64_t)(uintptr_t)g_ebpf_atk1,
                                   (uint64_t)(uintptr_t)(g_ebpf_mem + R10_OFF),
                                   ebpf_mode, 0ULL, 0ULL, 7ULL);
    uint64_t leak1  = g_e2_guest_a6;
    uint64_t c_atk2 = e2_run_guest((uint64_t)(uintptr_t)g_ebpf_atk2,
                                   (uint64_t)(uintptr_t)(g_ebpf_mem + R10_OFF),
                                   ebpf_mode, R10_OFF, 0xFFFFFFFFFFFFFFF0ULL, 7ULL);
    uint64_t leak2  = g_e2_guest_a6;
    chk("E2_I08_SIGNED_AND_66B_WRAP",
        (c_atk1 == 20ULL && leak1 == 0x5555ULL && c_atk2 == 20ULL && leak2 == 0x6666ULL),
        (c_atk1 << 16) | c_atk2);

    /* ======================================================================
     * 2C. MicroPython `.mpy v6` (`mpy_v6_v32`) TAG_CFG0 SMI + SOFT_FP64_BAILOUT
     * ====================================================================== */
    uint64_t pstat_mpy = load_cp32_bundle(PACK_V32_ID_MPY_V6_V32);
    g_mpy_locals[0] = (42ULL << 1) | 1ULL;
    g_mpy_locals[1] = (58ULL << 1) | 1ULL;
    g_mpy_locals[2] = 0ULL;
    static const uint8_t mpy_bc[8] = { 0xB0, 0xB1, 0xEC, 0xC2, 0xB0, 0xB1, 0xF0, 0x63 };
    for (int i = 0; i < 8; ++i) g_mpy_code[i] = mpy_bc[i];
    __asm__ volatile("fence rw, rw; fence.i");

    uint64_t mpy_sp = (uint64_t)(uintptr_t)(g_mpy_stack + 4096);
    csrw_7c8(mpy_sp - 0x1000ULL);
    csrw_7d3(mpy_sp + 0x1000ULL);
    g_e2_soft_fp64_cnt = 0ULL;
    uint64_t mpy_mode = make_mode(0U, 1U, 1, 1, 1, 1, 1, 2, 1, 0);
    (void)e2_run_guest((uint64_t)(uintptr_t)g_mpy_code, mpy_sp, mpy_mode,
                       (uint64_t)(uintptr_t)g_mpy_locals, 0ULL, 3ULL);
    chk("E2_MPY_V6_SMI_AND_SOFTFP64",
        (((pstat_mpy & 0xAULL) == 0xAULL) && g_mpy_locals[2] == ((100ULL << 1) | 1ULL) &&
         g_e2_soft_fp64_cnt == 1ULL),
        g_mpy_locals[2]);

    /* ======================================================================
     * 2D. QuickJS BC (`quickjs_bc_v32`) NaN-Box Overflow + Shape Micro-IC Hit
     * ====================================================================== */
    uint64_t pstat_qjs = load_cp32_bundle(PACK_V32_ID_QUICKJS_BC_V32);
    g_qjs_locals[0] = (0x7FF8ULL << 48) | 0x7FFFFFFFULL;
    g_qjs_locals[1] = (0x7FF8ULL << 48) | 1ULL;
    g_qjs_locals[2] = (0xFFF9ULL << 48) | ((uint64_t)(uintptr_t)g_qjs_obj & 0xFFFFFFFFFFFFULL);
    g_qjs_obj[1]    = 0x55ULL;                             /* +8: shape_id = 0x55 */
    g_qjs_obj[6]    = (0x7FF8ULL << 48) | 4321ULL;         /* +24 + 3*8 = +48 (index 6): prop slot 3 */
    static const uint8_t qjs_bc[12] = {
        0x3D, 0x3E, 0x9F, 0x41, 0x3F, 0x46, 0x2A, 0x00, 0x00, 0x00, 0x42, 0x28
    };
    for (int i = 0; i < 12; ++i) g_qjs_code[i] = qjs_bc[i];
    __asm__ volatile("fence rw, rw; fence.i");

    uint64_t qjs_sp = (uint64_t)(uintptr_t)(g_qjs_stack + 4096);
    csrw_7c8(qjs_sp - 0x1000ULL);
    csrw_7d3(qjs_sp + 0x1000ULL);
    g_e2_alu_ovf_cnt     = 0ULL;
    g_e2_ic_miss_cnt     = 0ULL;
    g_e2_qjs_ic_fill_pkt = make_ic_fill_pkt((uint64_t)(uintptr_t)g_qjs_code + 5ULL, 0x55U, 0x2AU, 3U, 1U);
    uint64_t qjs_mode    = make_mode(0U, 2U, 1, 1, 1, 1, 1, 2, 0, 0);
    (void)e2_run_guest((uint64_t)(uintptr_t)g_qjs_code, qjs_sp, qjs_mode,
                       (uint64_t)(uintptr_t)g_qjs_locals, 0ULL, 4ULL);
    chk("E2_QJS_OVF_AND_MICRO_IC_HIT",
        (((pstat_qjs & 0xAULL) == 0xAULL) &&
         g_qjs_locals[0] == 0x41E0000000000000ULL &&
         g_qjs_locals[1] == ((0x7FF8ULL << 48) | 4321ULL) &&
         g_e2_alu_ovf_cnt == 1ULL && g_e2_ic_miss_cnt == 1ULL),
        g_qjs_locals[1]);

    /* ======================================================================
     * 2E. Wasm 2.0 (`wasm2_v32`) 10-Deep ToS Spill/Fill + CSR_CHIM_SP_BOUND
     * ====================================================================== */
    uint64_t pstat_wasm = load_cp32_bundle(PACK_V32_ID_WASM2_V32);
    *(volatile uint32_t *)(g_wasm_mem + 0) = 0U;
    *(volatile uint32_t *)(g_wasm_mem + 4) = 50U;
    uint32_t wp = 0U;
    g_wasm_code[wp++] = 0x41; g_wasm_code[wp++] = 0x00;
    g_wasm_code[wp++] = 0x41; g_wasm_code[wp++] = 0x04;
    g_wasm_code[wp++] = 0x28; g_wasm_code[wp++] = 0x02; g_wasm_code[wp++] = 0x00;
    for (uint8_t v = 3; v <= 10; ++v) { g_wasm_code[wp++] = 0x41; g_wasm_code[wp++] = v; }
    for (int k = 0; k < 8; ++k) g_wasm_code[wp++] = 0x6A;
    g_wasm_code[wp++] = 0x36; g_wasm_code[wp++] = 0x02; g_wasm_code[wp++] = 0x00;
    g_wasm_code[wp++] = 0x00;

    uint32_t wap = 0U;
    for (uint8_t v = 1; v <= 8; ++v) { g_wasm_atk[wap++] = 0x41; g_wasm_atk[wap++] = v; }
    g_wasm_atk[wap++] = 0x00;
    __asm__ volatile("fence rw, rw; fence.i");

    uint64_t wasm_sp = (uint64_t)(uintptr_t)(g_wasm_stack + 4096);
    csrw_7c4((uint64_t)(uintptr_t)g_wasm_mem);
    csrw_7c5(0x1000ULL);
    csrw_7c8(wasm_sp - 0x1000ULL);
    csrw_7d3(wasm_sp + 0x1000ULL);
    uint64_t wasm_mode = make_mode(0U, 3U, 1, 0, 1, 1, 1, 2, 0, 1);
    (void)e2_run_guest((uint64_t)(uintptr_t)g_wasm_code, wasm_sp, wasm_mode, 0ULL, 0ULL, 11ULL);
    uint32_t wasm_res = *(volatile uint32_t *)(g_wasm_mem + 0);

    /* SP_BOUND overflow guard check */
    *(volatile uint64_t *)(wasm_sp - 16ULL) = 0xC0DEC0DEC0DEC0DEULL;
    csrw_7c8(wasm_sp - 8ULL);
    uint64_t sp_cause = e2_run_guest((uint64_t)(uintptr_t)g_wasm_atk, wasm_sp, wasm_mode, 0ULL, 0ULL, 11ULL);
    uint64_t canary   = *(volatile uint64_t *)(wasm_sp - 16ULL);
    chk("E2_WASM2_TOS10_AND_SP_BOUND",
        (((pstat_wasm & 0xAULL) == 0xAULL) && wasm_res == 102U &&
         sp_cause == 24ULL && canary == 0xC0DEC0DEC0DEC0DEULL),
        ((uint64_t)sp_cause << 32) | wasm_res);

    /* ======================================================================
     * 2F. ARM Thumb-2 (`thumb2_v32`) Pack-Driven 0xBF IT + BL J1/J2 PID Loop
     * ====================================================================== */
    uint64_t pstat_t2 = load_cp32_bundle(PACK_V32_ID_THUMB2_V32);
    static const uint8_t t2_bc[34] = {
        0x00, 0x20,             /* MOVS r0, #0 */
        0x0C, 0x21,             /* MOVS r1, #12 */
        0x07, 0x22,             /* MOVS r2, #7 */
        0x00, 0xF0, 0x09, 0xF8, /* BL +18 -> 0x1C */
        0x00, 0x29,             /* CMP r1, #0 */
        0x18, 0xBF,             /* IT NE */
        0x01, 0x30,             /* ADDS r0, #1 */
        0x01, 0x39,             /* SUBS r1, #1 */
        0x09, 0xB1,             /* CBZ r1, +2 -> 0x18 */
        0xFF, 0xF7, 0xF7, 0xBF, /* B.W -18 -> 0x06 */
        0x00, 0xDF,             /* SVC #0 */
        0x00, 0xBF,             /* NOP */
        0x80, 0x18,             /* ADDS r0, r0, r2 */
        0x03, 0x30,             /* ADDS r0, #3 */
        0x70, 0x47              /* BX LR */
    };
    for (int i = 0; i < 34; ++i) g_t2_code[i] = t2_bc[i];
    __asm__ volatile("fence rw, rw; fence.i");

    uint64_t t2_mode = make_mode(0U, 4U, 0, 0, 0, 0, 0, 2, 0, 0);
    (void)e2_run_guest((uint64_t)(uintptr_t)g_t2_code, wasm_sp, t2_mode, 0ULL, 0ULL, 10ULL);
    uint64_t t2_r0 = g_e2_guest_t0;
    chk("E2_THUMB2_BL_IT_PID_LOOP",
        (((pstat_t2 & 0xAULL) == 0xAULL) && t2_r0 == 132ULL), t2_r0);

    print_sysmon_line("DONE");
    uart_puts("[E2_DONE] pass="); uart_put_dec(g_pass);
    uart_puts(" fail="); uart_put_dec(g_fail);
    uart_puts(" ebpf_cyc="); uart_put_u64(ebpf_cyc);
    uart_puts(" ebpf_uoc="); uart_put_u64(uoc_ebpf);
    uart_puts(" tot_cyc="); uart_put_u64(rd_mcycle());
    uart_putc('\n');

    uint64_t code = (g_fail == 0) ? 0x5802000000000001ULL
                                  : (0x5802DEAD00000000ULL | (uint64_t)g_fail);
    silicon_finish(code);
    return 0;
}
