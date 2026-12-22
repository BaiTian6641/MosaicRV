/* SPDX-License-Identifier: Apache-2.0 */
/* ELF 1 (`w15_v58_smoke_vpu_zbc.elf`) -- Lake Wingra W1.5 v5.8 VCU1525 Silicon Bring-Up
 *
 * Verifies live on real Xilinx VU9P silicon + C2 4 GiB @ 2400 MT/s DDR4:
 *   1. Boot identity (`MISA` D==0 / V==0, `MVENDORID`, `MARCHID`, `MIMPID`, `MHARTID`)
 *   2. Live `SYSMONE4` MMIO telemetry (`0x1005_0100..0108`, die temp + VCC rails + trip==0)
 *   3. Real `C2` DDR4 R/W anti-aliasing & write-back L2 cache stress across 4 KiB..1 MiB offsets
 *   4. Native RV64 `Zbc` (`clmul`, `clmulh`, `clmulr`) bit-exact against carry-less oracle
 *   5. 128-bit VPU (`mcu_vpu_128`) architectural guards:
 *        - `mstatus.VS == Off` traps `mcause=2`
 *        - `sstatus.VS` transitions Initial(01) -> Dirty(11) & Clean(10) -> Dirty(11)
 *        - `SEW=64` FP64 `vfadd.vv` cleanly traps `mcause=2` (`FP64_INSNS == 0`) & preserves `v3`
 *   6. 128-bit VPU heavy DSP/TinyML kernels (100% bit-exact against C golden):
 *        - INT8 64x32 Quantized GEMV (2048 MACs) + Vector ReLU (64/64 exact)
 *        - INT16 16-tap FIR Filter (64 samples, 1024 MACs, aligned+unaligned `vle16`)
 *        - FP32 Softmax-Prep (64 logits) + Vector Dot-Product (`vfmacc.vf`/`vfmacc.vv`)
 *        - RVV 1.0 Widening `vwmacc.vv` (INT8->INT16 8/8 & INT16->INT32 4/4)
 */

#include "w15_silicon_common.h"

static volatile uint64_t g_trap_cnt   = 0ULL;
static volatile uint64_t g_last_cause = 0ULL;

uint64_t w15_trap_handler_c(uint64_t mcause, uint64_t mepc, uint64_t mtval) {
    (void)mtval;
    g_trap_cnt++;
    g_last_cause = mcause;
    return mepc + 4ULL;
}

static int g_pass = 0;
static int g_fail = 0;

static void chk(const char *name, int ok, uint64_t val) {
    uart_puts("[E1_CHK] "); uart_puts(name);
    if (ok) { g_pass++; uart_puts(" PASS val="); }
    else    { g_fail++; uart_puts(" FAIL val="); }
    uart_put_hex64(val);
    uart_putc('\n');
}

static inline uint32_t f32_bits(float f) {
    union { float f; uint32_t u; } x;
    x.f = f;
    return x.u;
}
static inline float u32_f32(uint32_t u) {
    union { float f; uint32_t u; } x;
    x.u = u;
    return x.f;
}

/* Raw RV64 Zbc & RVV 1.0 assembly kernels in elf1_vpu_kernels.S */
extern uint64_t e1_zbc_clmul(uint64_t a, uint64_t b);
extern uint64_t e1_zbc_clmulh(uint64_t a, uint64_t b);
extern uint64_t e1_zbc_clmulr(uint64_t a, uint64_t b);
extern void     e1_vpu_probe_vs_off(void);
extern uint64_t e1_vpu_probe_vs_dirty(const uint32_t *in_p, uint64_t *out_states);
extern uint64_t e1_vpu_probe_fp64_trap(uint64_t sentinel);
extern void     e1_vpu_int8_gemv_relu(const int8_t *x32, const int8_t *w64x32,
                                      int8_t *y64, int8_t *relu64);
extern void     e1_vpu_int16_fir(const int16_t *h16, const int16_t *sig80, int16_t *y64);
extern uint32_t e1_vpu_fp32_sm_dot(const float *x64, const float *a64, float *p64, float *scr4);
extern void     e1_vpu_vwmacc_test(const int8_t *x8, const int8_t *w8, int16_t *out16,
                                   const int16_t *h4, const int16_t *s4, int32_t *out32);

/* Buffers placed in DDR4 BSS (16-byte aligned) */
static int8_t   g_gemv_x[32]      __attribute__((aligned(16)));
static int8_t   g_gemv_w[64 * 32] __attribute__((aligned(16)));
static int8_t   g_gemv_y[64]      __attribute__((aligned(16)));
static int8_t   g_gemv_relu[64]   __attribute__((aligned(16)));
static int16_t  g_fir_h[16]       __attribute__((aligned(16))) = {
    2, -3, 5, -7, 11, 17, 23, 31, 31, 23, 17, 11, -7, 5, -3, 2
};
static int16_t  g_fir_sig[80]     __attribute__((aligned(16)));
static int16_t  g_fir_y[64]       __attribute__((aligned(16)));
static float    g_fp_x[64]        __attribute__((aligned(16)));
static float    g_fp_a[64]        __attribute__((aligned(16)));
static float    g_fp_p[64]        __attribute__((aligned(16)));
static float    g_fp_scr[4]       __attribute__((aligned(16)));
static int16_t  g_wm8_out[8]      __attribute__((aligned(16)));
static int32_t  g_wm16_out[4]     __attribute__((aligned(16)));

int main(void) {
    /* Enable Tile-L0 + 64 KiB WB L2 Cache */
    wr64(L0_PMU_BASE + 0x00ULL, 1ULL);
    wr64(L0_PMU_BASE + 0x40ULL, 1ULL);

    uart_puts("[E1_BOOT] Lake Wingra W1.5 v5.8 VCU1525 Silicon Smoke+VPU+Zbc\n");
    print_sysmon_line("BOOT");

    /* 1. Core CSR Identity (strict D==0, V==0!) */
    uint64_t misa, mvid, maid, mimp, mhid;
    __asm__ volatile("csrr %0, misa"      : "=r"(misa));
    __asm__ volatile("csrr %0, mvendorid" : "=r"(mvid));
    __asm__ volatile("csrr %0, marchid"   : "=r"(maid));
    __asm__ volatile("csrr %0, mimpid"    : "=r"(mimp));
    __asm__ volatile("csrr %0, mhartid"   : "=r"(mhid));
    int id_ok = (((misa >> 3) & 1ULL) == 0ULL) && (((misa >> 21) & 1ULL) == 0ULL) &&
                (mvid == 0x4D535256ULL) && (maid == 4ULL) &&
                (mimp == 0x4E414E34ULL) && (mhid == 0ULL);
    chk("E1_CSR_IDENTITY_NO_FP64", id_ok, misa);

    /* 2. SYSMONE4 MMIO live check (temp in [10 C, 75 C] and trip == 0) */
    uint64_t sm_raw  = rd64(REG_SYSMON_RAW);
    uint64_t sm_trip = rd64(REG_SYSMON_TRIP);
    int32_t  t_dc    = sysmon_raw_to_deci_c((uint16_t)(sm_raw & 0xFFFFU));
    chk("E1_SYSMON4_THERM_OK", (sm_trip == 0ULL && t_dc >= 100 && t_dc <= 750), sm_raw);

    /* 3. C2 DDR4 Multi-Offset Anti-Aliasing Check (across 0x4030_0000..0x403F_0000) */
    static const uint64_t offs[8] = {
        0x00300000ULL, 0x00301000ULL, 0x00304000ULL, 0x00310000ULL,
        0x00320000ULL, 0x00340000ULL, 0x00380000ULL, 0x003F0000ULL
    };
    for (int i = 0; i < 8; ++i) {
        uint64_t pat = 0x5731353800000000ULL ^ ((uint64_t)i * 0x1122334455667788ULL) ^ 0xA5A55A5AULL;
        wr64(DDR_BASE + offs[i], pat);
    }
    l2_flush_wb();
    int ddr_ok = 1;
    for (int i = 0; i < 8; ++i) {
        uint64_t exp = 0x5731353800000000ULL ^ ((uint64_t)i * 0x1122334455667788ULL) ^ 0xA5A55A5AULL;
        if (rd64(DDR_BASE + offs[i]) != exp) ddr_ok = 0;
    }
    chk("E1_C2_DDR4_ANTIALIAS", ddr_ok, 8ULL);

    /* 4. Native RV64 Zbc (clmul / clmulh / clmulr) */
    const uint64_t zbc_a = 0x8123456789ABCDEFULL;
    const uint64_t zbc_b = 0xFEDCBA9876543211ULL;
    uint64_t exp_cl = 0ULL, exp_clh = 0ULL, exp_clr = 0ULL;
    for (int i = 0; i < 64; ++i) {
        if ((zbc_b >> i) & 1ULL) {
            exp_cl ^= (zbc_a << i);
            if (i > 0) exp_clh ^= (zbc_a >> (64 - i));
            exp_clr ^= (zbc_a >> (63 - i));
        }
    }
    uint64_t got_cl  = e1_zbc_clmul(zbc_a, zbc_b);
    uint64_t got_clh = e1_zbc_clmulh(zbc_a, zbc_b);
    uint64_t got_clr = e1_zbc_clmulr(zbc_a, zbc_b);
    chk("E1_RV64_ZBC_CLMUL",
        (got_cl == exp_cl && got_clh == exp_clh && got_clr == exp_clr), got_cl);

    /* 5. 128-bit VPU Architectural Guards (VS=Off trap, VS dirty transitions, SEW=64 FP64 trap) */
    g_trap_cnt = 0ULL; g_last_cause = 0ULL;
    e1_vpu_probe_vs_off();
    chk("E1_VPU_VS_OFF_TRAP", (g_trap_cnt == 1ULL && g_last_cause == 2ULL), g_last_cause);

    uint32_t dummy_v[4] __attribute__((aligned(16))) = { 1U, 2U, 3U, 4U };
    uint64_t st_arr[4] = { 0, 0, 0, 0 };
    (void)e1_vpu_probe_vs_dirty(dummy_v, st_arr);
    int vs_trans_ok = (((st_arr[0] >> 9) & 3ULL) == 1ULL) && (((st_arr[0] >> 63) & 1ULL) == 0ULL) &&
                      (((st_arr[1] >> 9) & 3ULL) == 3ULL) && (((st_arr[1] >> 63) & 1ULL) == 1ULL) &&
                      (((st_arr[2] >> 9) & 3ULL) == 2ULL) && (((st_arr[3] >> 9) & 3ULL) == 3ULL);
    chk("E1_VPU_VS_STATE_MACHINE", vs_trans_ok,
        (((st_arr[0] >> 9) & 3ULL) << 12) | (((st_arr[1] >> 9) & 3ULL) << 8) |
        (((st_arr[2] >> 9) & 3ULL) << 4)  | ((st_arr[3] >> 9) & 3ULL));

    g_trap_cnt = 0ULL; g_last_cause = 0ULL;
    const uint64_t v3_sent = 0x123456789ABCDEF0ULL;
    uint64_t v3_rb = e1_vpu_probe_fp64_trap(v3_sent);
    chk("E1_VPU_SEW64_FP64_TRAP",
        (g_trap_cnt == 1ULL && g_last_cause == 2ULL && v3_rb == v3_sent), v3_rb);

    /* 6A. 128-bit VPU INT8 64x32 GEMV + Vector ReLU */
    for (int j = 0; j < 32; ++j) g_gemv_x[j] = (int8_t)(((j * 7 + 3) % 5) - 2);
    for (int i = 0; i < 64; ++i) {
        for (int j = 0; j < 32; ++j) {
            int8_t w = (((i + j) & 1) == 0) ? (int8_t)(((i * 5 + j * 3) % 5) - 2) : (int8_t)0;
            if ((i & 3) == 3 && (j & 3) == 1) w = -1;
            g_gemv_w[i * 32 + j] = w;
        }
    }
    uint64_t c0 = rd_mcycle();
    e1_vpu_int8_gemv_relu(g_gemv_x, g_gemv_w, g_gemv_y, g_gemv_relu);
    uint64_t gemv_cyc = rd_mcycle() - c0;

    int gemv_bad = 0;
    for (int i = 0; i < 64; ++i) {
        int32_t acc = 0;
        for (int j = 0; j < 32; ++j) acc += (int32_t)g_gemv_w[i * 32 + j] * (int32_t)g_gemv_x[j];
        int8_t ey = (int8_t)(acc & 0xFF);
        int8_t er = (ey > 0) ? ey : (int8_t)0;
        if (g_gemv_y[i] != ey || g_gemv_relu[i] != er) gemv_bad++;
    }
    chk("E1_VPU_INT8_GEMV_64x32", (gemv_bad == 0), gemv_cyc);

    /* 6B. 128-bit VPU INT16 16-Tap FIR (64 samples, aligned+unaligned vle16) */
    for (int n = 0; n < 80; ++n) g_fir_sig[n] = (int16_t)(((n * 19 + (int)g_gemv_x[n & 31] * 7) % 127) - 63);
    c0 = rd_mcycle();
    e1_vpu_int16_fir(g_fir_h, g_fir_sig, g_fir_y);
    uint64_t fir_cyc = rd_mcycle() - c0;

    int fir_bad = 0;
    for (int n = 0; n < 64; ++n) {
        int32_t acc = 0;
        for (int k = 0; k < 16; ++k) acc += (int32_t)g_fir_sig[n + k] * (int32_t)g_fir_h[k];
        if (g_fir_y[n] != (int16_t)(acc & 0xFFFF)) fir_bad++;
    }
    chk("E1_VPU_INT16_FIR_16TAP", (fir_bad == 0), fir_cyc);

    /* 6C. 128-bit VPU FP32 Softmax-Prep + Dot-Product (exact binary32 quarter/eighth fractions) */
    float max_x = -1.0e30f;
    for (int i = 0; i < 64; ++i) {
        g_fp_x[i] = (float)(((i * 11 + 5) % 17) - 8) * 0.125f;
        g_fp_a[i] = (float)(((i * 7 + 3) % 9) - 4) * 0.25f;
        if (g_fp_x[i] > max_x) max_x = g_fp_x[i];
    }
    c0 = rd_mcycle();
    uint32_t got_dot_u = e1_vpu_fp32_sm_dot(g_fp_x, g_fp_a, g_fp_p, g_fp_scr);
    uint64_t fp_cyc = rd_mcycle() - c0;

    /* Pure binary32 golden using scalar RV64F FMA (`fmadd.s`) so zero FP64 is emitted! */
    float lane_dot[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
    int fp_bad = 0;
    for (int i = 0; i < 64; ++i) {
        float z = g_fp_x[i] - max_x;
        float t1, t2;
        __asm__("fmadd.s %0, %1, %2, %3" : "=f"(t1) : "f"(0.5f), "f"(z),  "f"(1.0f));
        __asm__("fmadd.s %0, %1, %2, %3" : "=f"(t2) : "f"(z),    "f"(t1), "f"(1.0f));
        float p = (t2 > 0.0f) ? t2 : 0.0f;
        if (f32_bits(g_fp_p[i]) != f32_bits(p)) fp_bad++;
        float ld = lane_dot[i & 3];
        __asm__("fmadd.s %0, %1, %2, %3" : "=f"(ld) : "f"(g_fp_a[i]), "f"(p), "f"(ld));
        lane_dot[i & 3] = ld;
    }
    float exp_dot = (lane_dot[0] + lane_dot[1]) + (lane_dot[2] + lane_dot[3]);
    uint32_t exp_dot_u = f32_bits(exp_dot);
    chk("E1_VPU_FP32_SM_DOT", (fp_bad == 0 && got_dot_u == exp_dot_u),
        ((uint64_t)fp_cyc << 32) | got_dot_u);

    /* 6D. RVV 1.0 Widening `vwmacc.vv` (INT8->INT16 8/8 & INT16->INT32 4/4) */
    e1_vpu_vwmacc_test(g_gemv_x, g_gemv_w, g_wm8_out, g_fir_h, g_fir_sig, g_wm16_out);
    int wm_bad = 0;
    for (int i = 0; i < 8; ++i) {
        int16_t exp16 = (int16_t)(100 + (int)g_gemv_x[i] * (int)g_gemv_w[i]);
        if (g_wm8_out[i] != exp16) wm_bad++;
    }
    for (int i = 0; i < 4; ++i) {
        int32_t exp32 = -50000 + (int32_t)g_fir_h[i] * (int32_t)g_fir_sig[i];
        if (g_wm16_out[i] != exp32) wm_bad++;
    }
    chk("E1_VPU_VWMACC_WIDENING", (wm_bad == 0), (uint64_t)(uint32_t)g_wm16_out[0]);

    print_sysmon_line("DONE");
    uart_puts("[E1_DONE] pass="); uart_put_dec(g_pass);
    uart_puts(" fail="); uart_put_dec(g_fail);
    uart_puts(" gemv_cyc="); uart_put_u64(gemv_cyc);
    uart_puts(" fir_cyc="); uart_put_u64(fir_cyc);
    uart_puts(" fp32_cyc="); uart_put_u64(fp_cyc);
    uart_puts(" fp32_dot="); uart_put_hex32(got_dot_u);
    uart_puts(" tot_cyc="); uart_put_u64(rd_mcycle());
    uart_putc('\n');

    uint64_t code = (g_fail == 0) ? 0x5801000000000001ULL
                                  : (0x5801DEAD00000000ULL | (uint64_t)g_fail);
    silicon_finish(code);
    return 0;
}
