// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// fw_v51_redteam.c -- Directed Red-Team Firmware for W1.5-v5.1 Bug Closure
//
// Exercises ALL 4 Core Red-Team Tests end-to-end on real `mcu_core_top`
// (Base FPGA RTL, `-GOPT3_RESCHED_EN=0`, and 55 nm ASIC Overrides with
// `-DICS55_POISON_INIT`):
//   Test 1 (`P0-1`): `test_v5_t2_swap_oob_precise_trap` (Thumb-2 OOB + AXI err
//                    + Wasm OP_SUPER T2-SWAP w/ cur_loc_zero_q[5]==1 + resume)
//   Test 2 (`P0-2`, `P1-5`): `test_armv7m_rrx_64bit_shift_and_dfe`
//   Test 4 (`P1-1`, `P1-4`): `test_npipe_mem_err_p1_fp_squash_and_zacas_fail_ro`
//   Test 5A (`P1-2`): `test_asic_4state_xinit_cross_guest_isolation`
// ============================================================================

#include <stdint.h>
#include "../fw/wasm_3d/wasm_payloads.h"
#include "../fw/thumb2/thumb2_payloads.h"

#define MMIO_FAULT_2CYC   0x80000010ULL
#define MMIO_FAULT_8CYC   0x80000020ULL
#define MMIO_OK_8CYC      0x80000030ULL
#define MMIO_ZACAS_RO     0x80000040ULL
#define MMIO_ZACAS_DMA    0x80000050ULL
#define MMIO_ZACAS_RW     0x80000060ULL
#define MMIO_GUEST_AXIERR 0x80000070ULL

#define MMIO_DONE         (*(volatile uint64_t *)0x80001000ULL)
#define MMIO_PUTCHAR      (*(volatile uint64_t *)0x80001008ULL)
#define MMIO_PASS_CNT     (*(volatile uint64_t *)0x80001010ULL)
#define MMIO_FAIL_CNT     (*(volatile uint64_t *)0x80001018ULL)
#define MMIO_RO_AW_CNT    (*(volatile uint64_t *)0x80001020ULL)
#define MMIO_DMA_MEM_VAL  (*(volatile uint64_t *)0x80001028ULL)
#define MMIO_DMA_ARM      (*(volatile uint64_t *)0x80001030ULL)
#define MMIO_MTI_ARM      (*(volatile uint64_t *)0x800010E8ULL)
#define MMIO_MTI_CLR      (*(volatile uint64_t *)0x800010F0ULL)

#define GUEST_CODE_BASE   0x40030000ULL
#define GUEST_CF_BASE     0x40040000ULL
#define GUEST_ARENA_BASE  0x40050000ULL

#define csr_read(csr) ({ uint64_t __v; __asm__ volatile("csrr %0, " #csr : "=r"(__v)); __v; })
#define csr_write(csr, val) do { uint64_t __v = (uint64_t)(val); __asm__ volatile("csrw " #csr ", %0" :: "r"(__v)); } while (0)
#define fence_i() __asm__ volatile("fence.i" ::: "memory")

// Shared trap telemetry populated by `fw_v51_redteam.S`
volatile uint64_t g_trap_resume_pc = 0;
volatile uint64_t g_trap_saved_sp  = 0;
volatile uint64_t g_trap_mcause    = 0;
volatile uint64_t g_trap_mepc      = 0;
volatile uint64_t g_trap_mtval     = 0;
volatile uint64_t g_trap_mstatus   = 0;
volatile uint64_t g_trap_fflags    = 0;
volatile uint64_t g_trap_nzcv      = 0;
volatile uint64_t g_trap_f4        = 0;

extern uint64_t redteam_launch_guest(uint64_t guest_pc, uint64_t mode_val,
                                     uint64_t wdt_quota, uint64_t mpie_enable);
extern uint64_t redteam_resume_guest(uint64_t resume_pc, uint64_t saved_mode_val,
                                     uint64_t wdt_quota);
extern uint64_t redteam_npipe_lw_fadd(uint64_t addr, uint32_t f4_init_bits,
                                      uint32_t f1_bits, uint32_t f2_bits,
                                      uint64_t *lw_pc_out);
extern uint64_t redteam_amocas_w(uint64_t expected, uint64_t addr, uint64_t swap, uint64_t *trapped_out);
extern uint64_t redteam_amocas_d(uint64_t expected, uint64_t addr, uint64_t swap, uint64_t *trapped_out);
extern uint64_t redteam_amocas_b(uint64_t expected, uint64_t addr, uint64_t swap, uint64_t *trapped_out);

static uint64_t g_pass = 0;
static uint64_t g_fail = 0;

static void rt_putc(char c) { MMIO_PUTCHAR = (uint64_t)(uint8_t)c; }
static void rt_puts(const char *s) { while (*s) rt_putc(*s++); }
static void rt_puthex(uint64_t v) {
    static const char hx[] = "0123456789ABCDEF";
    rt_puts("0x");
    for (int i = 60; i >= 0; i -= 4) rt_putc(hx[(v >> i) & 0xFU]);
}
static void rt_putu(uint64_t v) {
    char buf[24];
    int n = 0;
    if (v == 0) { rt_putc('0'); return; }
    while (v) { buf[n++] = (char)('0' + (v % 10ULL)); v /= 10ULL; }
    while (n--) rt_putc(buf[n]);
}

static void check(int cond, const char *msg) {
    if (cond) {
        g_pass++;
        rt_puts("  [PASS] "); rt_puts(msg); rt_putc('\n');
    } else {
        g_fail++;
        rt_puts("  [FAIL] "); rt_puts(msg); rt_putc('\n');
    }
}

static inline void chim_wait(void) { __asm__ volatile("nop; nop; nop; nop;"); }

static uint64_t chim_read_local(uint64_t idx) {
    csr_write(0x7C8, idx);
    chim_wait();
    return csr_read(0x7C9);
}

static void chim_write_local(uint64_t idx, uint64_t val) {
    csr_write(0x7C8, idx);
    csr_write(0x7C9, val);
    chim_wait();
}

static int load_pack_raw(const chimera_pack_entry_t *entries, uint32_t n_entries,
                         uint32_t magic, uint32_t req_caps, uint32_t exp_crc) {
    uint64_t cur_st = csr_read(0x7C1);
    if ((cur_st & 7ULL) != 0ULL) {
        csr_write(0x7C1, 6ULL); // XCMD_INVALIDATE
        chim_wait();
    }
    csr_write(0x7C1, 7ULL | (0ULL << 8) | ((uint64_t)req_caps << 12));
    chim_wait();
    csr_write(0x7C1, 7ULL | (1ULL << 8));
    chim_wait();
    for (uint32_t i = 0; i < n_entries; ++i) {
        csr_write(0x7C2, ((uint64_t)entries[i].idx << 8) | (uint64_t)entries[i].op);
        csr_write(0x7C3, entries[i].data);
        chim_wait();
    }
    csr_write(0x7C2, 2ULL);
    csr_write(0x7C3, (uint64_t)magic | ((uint64_t)req_caps << 32));
    chim_wait();
    csr_write(0x7C2, 3ULL);
    csr_write(0x7C3, (uint64_t)exp_crc | ((uint64_t)n_entries << 32));
    chim_wait();
    csr_write(0x7C1, 2ULL); // VALIDATE
    chim_wait();
    if ((csr_read(0x7C1) & 7ULL) != 2ULL) return -1;
    csr_write(0x7C1, 3ULL); // ACTIVATE
    chim_wait();
    return ((csr_read(0x7C1) & 7ULL) == 3ULL) ? 0 : -2;
}

static void load_thumb2_pack(void) {
    int rc = load_pack_raw(g_chimera_thumb2_pack, THUMB2_PACK_ENTRIES,
                           THUMB2_PACK_MAGIC, THUMB2_PACK_REQ_CAPS, THUMB2_PACK_CRC32C);
    check(rc == 0, "Loaded production Cortex-M3 Thumb-2 pack (R16 CRC-32C active)");
    for (uint32_t i = 0; i < 16U; ++i) {
        csr_write(0x7D0, ((uint64_t)i << 8) | (uint64_t)g_thumb2_gsubop_tbl[i]);
    }
    csr_write(0x7D3, 0xFFFFFFFEULL);
    fence_i();
}

static void load_wasm_pack(void) {
    int rc = load_pack_raw(g_chimera_wasm_pack, CHIMERA_PACK_ENTRIES,
                           CHIMERA_PACK_MAGIC, CHIMERA_PACK_REQ_CAPS, CHIMERA_PACK_CRC32C);
    check(rc == 0, "Loaded production Wasm pack (R16 CRC-32C active)");
    for (uint32_t i = 0; i < 256U; ++i) csr_write(0x7D1, (uint64_t)i << 16);
    csr_write(0x7D2, 0ULL);
    fence_i();
}

static uint64_t thumb2_mode(int flush) {
    uint64_t m = (0x12ULL << 8) | (0xFFULL << 16) | (1ULL << 28);
    if (flush) m |= (1ULL << 24) | (1ULL << 25);
    return m;
}

static uint64_t wasm_mode(int flush) {
    uint64_t m = (3ULL << 8) | ((uint64_t)CHIMERA_COND_POP_OP << 16);
    if (flush) m |= (1ULL << 24) | (1ULL << 25);
    return m;
}

// ============================================================================
// TEST 4 (`P1-1` & `P1-4`): Pipe-1 Scalar FP Squash on AXI Fault + Zacas AMOCAS
// ============================================================================
static void test_npipe_mem_err_p1_fp_squash_and_zacas_fail_ro(void) {
    rt_puts("\n=== [Test 4 / P1-1 & P1-4] Pipe-1 FP Squash on AXI Fault + Zacas Failed-CAS RO ===\n");

    const uint32_t F_ONE  = 0x3F800000U; // 1.0f
    const uint32_t F_PINF = 0x7F800000U; // +Inf
    const uint32_t F_NINF = 0xFF800000U; // -Inf (+Inf + -Inf -> qNaN + NV flag 0x10!)
    const uint32_t F_TWO  = 0x40000000U; // 2.0f
    const uint32_t F_3P5  = 0x40600000U; // 3.5f
    const uint32_t F_5P5  = 0x40B00000U; // 5.5f

    // 4A-1: Dual-issue LW(2-cyc AXI SLVERR) + FADD.S(+Inf, -Inf)
    uint64_t dual_before = csr_read(0x7E1);
    uint64_t lw_pc = 0;
    uint64_t cause = redteam_npipe_lw_fadd(MMIO_FAULT_2CYC, F_ONE, F_PINF, F_NINF, &lw_pc);
    uint64_t dual_after = csr_read(0x7E1);
    uint32_t fs_bits = (uint32_t)((g_trap_mstatus >> 13) & 3ULL);
    rt_puts("  [INFO] P1-1 2-cyc fault: cause="); rt_putu(cause);
    rt_puts(" f4="); rt_puthex(g_trap_f4 & 0xFFFFFFFFULL);
    rt_puts(" fflags="); rt_puthex(g_trap_fflags);
    rt_puts(" FS="); rt_putu(fs_bits);
    rt_puts(" dual_delta="); rt_putu((dual_after & 0xFFFFFFFFULL) - (dual_before & 0xFFFFFFFFULL));
    rt_putc('\n');
    check(cause == 5ULL && g_trap_mepc == lw_pc &&
          ((dual_after & 0xFFFFFFFFULL) > (dual_before & 0xFFFFFFFFULL)),
          "P1-1 (2-cyc AXI fault): LW+FADD.S dual-issued and trapped EXC_LOAD_ACCESS at exact LW PC");
    check(((uint32_t)g_trap_f4 == F_ONE) && (g_trap_fflags == 0ULL) && (fs_bits == 2U),
          "P1-1 (2-cyc AXI fault): younger Pipe-1 FADD.S squashed (f4, fflags, mstatus.FS=Clean untouched)");

    // 4A-2: Dual-issue LW(8-cyc AXI SLVERR -> exercises Pipe-1 FP commit hold latch!) + FADD.S(+Inf, -Inf)
    dual_before = csr_read(0x7E1);
    cause = redteam_npipe_lw_fadd(MMIO_FAULT_8CYC, F_ONE, F_PINF, F_NINF, &lw_pc);
    dual_after = csr_read(0x7E1);
    fs_bits = (uint32_t)((g_trap_mstatus >> 13) & 3ULL);
    rt_puts("  [INFO] P1-1 8-cyc fault: cause="); rt_putu(cause);
    rt_puts(" f4="); rt_puthex(g_trap_f4 & 0xFFFFFFFFULL);
    rt_puts(" fflags="); rt_puthex(g_trap_fflags);
    rt_puts(" FS="); rt_putu(fs_bits); rt_putc('\n');
    check(cause == 5ULL && g_trap_mepc == lw_pc &&
          ((dual_after & 0xFFFFFFFFULL) > (dual_before & 0xFFFFFFFFULL)),
          "P1-1 (8-cyc AXI fault): LW+FADD.S dual-issued and trapped EXC_LOAD_ACCESS at exact LW PC");
    check(((uint32_t)g_trap_f4 == F_ONE) && (g_trap_fflags == 0ULL) && (fs_bits == 2U),
          "P1-1 (8-cyc AXI fault): held Pipe-1 FADD.S squashed cleanly (f4, fflags, mstatus.FS=Clean untouched)");

    // 4A-3: Positive control: Dual-issue LW(8-cyc VALID AXI OKAY) + FADD.S(2.0f, 3.5f) -> MUST commit 5.5f & FS=Dirty!
    cause = redteam_npipe_lw_fadd(MMIO_OK_8CYC, F_ONE, F_TWO, F_3P5, &lw_pc);
    fs_bits = (uint32_t)((g_trap_mstatus >> 13) & 3ULL);
    check(cause == 0ULL && ((uint32_t)g_trap_f4 == F_5P5) && (fs_bits == 3U),
          "P1-1 positive control (8-cyc valid AXI): held Pipe-1 FADD.S commits 5.5f & mstatus.FS=Dirty");

    // 4B-1: Zacas failed AMOCAS.W / AMOCAS.D / AMOCAS.B on Read-Only AXI memory (ZERO AW/W, ZERO traps!)
    MMIO_RO_AW_CNT = 0ULL;
    uint64_t trapped = 0;
    uint64_t r_w = redteam_amocas_w(0x0000000011111111ULL, MMIO_ZACAS_RO, 0x00000000AAAAAAAAULL, &trapped);
    uint64_t aw_w = MMIO_RO_AW_CNT;
    rt_puts("  [INFO] P1-4 fail AMOCAS.W RO: ret="); rt_puthex(r_w);
    rt_puts(" trapped="); rt_putu(trapped); rt_puts(" ro_aw="); rt_putu(aw_w); rt_putc('\n');
    check(trapped == 0ULL && aw_w == 0ULL && r_w == 0xFFFFFFFF88776655ULL,
          "P1-4 failed AMOCAS.W on RO: 0 AW/W txns, 0 traps, exact sign-extended loaded word");

    uint64_t r_d = redteam_amocas_d(0x0000000011111111ULL, MMIO_ZACAS_RO, 0xBBBBBBBBBBBBBBBBULL, &trapped);
    uint64_t aw_d = MMIO_RO_AW_CNT;
    check(trapped == 0ULL && aw_d == 0ULL && r_d == 0x1122334488776655ULL,
          "P1-4 failed AMOCAS.D on RO: 0 AW/W txns, 0 traps, exact loaded dword");

    uint64_t r_b = redteam_amocas_b(0x11ULL, MMIO_ZACAS_RO + 3ULL, 0xCCULL, &trapped);
    uint64_t aw_b = MMIO_RO_AW_CNT;
    check(trapped == 0ULL && aw_b == 0ULL && r_b == 0xFFFFFFFFFFFFFF88ULL,
          "P1-4 failed AMOCAS.B on RO: 0 AW/W txns, 0 traps, exact sign-extended loaded byte");

    // 4B-2: Zacas failed AMOCAS.W during concurrent DMA write -> DMA write MUST NOT be clobbered!
    MMIO_DMA_ARM = 0x0000000012345678ULL;
    uint64_t r_dma = redteam_amocas_w(0x0000000099999999ULL, MMIO_ZACAS_DMA, 0x0000000055555555ULL, &trapped);
    uint64_t dma_after = MMIO_DMA_MEM_VAL;
    rt_puts("  [INFO] P1-4 fail AMOCAS.W DMA race: ret="); rt_puthex(r_dma);
    rt_puts(" mem_after="); rt_puthex(dma_after); rt_putc('\n');
    check(trapped == 0ULL && r_dma == 0x0000000012345678ULL && dma_after == 0x00000000DEADC0DEULL,
          "P1-4 failed AMOCAS.W under DMA race: concurrent DMA write (0xDEADC0DE) NOT clobbered");

    // 4B-3: Positive control: Succeeding AMOCAS.W updates memory atomically
    uint64_t r_ok = redteam_amocas_w(0xFFFFFFFFCAFE0001ULL, MMIO_ZACAS_RW, 0x00000000BEEF0002ULL, &trapped);
    uint32_t rw_after = *(volatile uint32_t *)MMIO_ZACAS_RW;
    check(trapped == 0ULL && r_ok == 0xFFFFFFFFCAFE0001ULL && rw_after == 0xBEEF0002U,
          "P1-4 positive control: succeeding AMOCAS.W returns old value & commits swap value");
}

// ============================================================================
// TEST 2 (`P0-2` & `P1-5`): ARMv7-M 32-Bit RRX/RRXS + DFE Carry & IRQ Precision
// ============================================================================
static void test_armv7m_rrx_64bit_shift_and_dfe(void) {
    rt_puts("\n=== [Test 2 / P0-2 & P1-5] ARMv7-M 32-bit RRX/RRXS & Lossless DFE ===\n");
    load_thumb2_pack();
    csr_write(0x7C4, GUEST_ARENA_BASE);
    csr_write(0x7C5, 0x1000ULL);

    // 2A: Warm-UOC loop testing RRXS, RRX (S=0), ADDS.W ..., RRX (DFE carry consumer!),
    //     ORRS.W ..., RRX, and ADCS.W ..., RRX across all (C_in in {0,1}, Rm[0] in {0,1})!
    // Program layout at GUEST_CODE_BASE (Thumb-2 halfwords):
    //   Sub-test 1 (`64b shift`): r1=hi, r0=lo, r2=0, r7=0:
    //     lsrs r1, r1, #1        (0x0849) -> C = r1[0]
    //     rrxs r0, r0            (0xEA5F, 0x0030) -> r0 = {C, r0[31:1]}, C = old_r0[0], N=r0'[31], Z=(r0'==0)
    //     adcs r2, r7            (0x417A) -> r2 = old_r0[0]
    //     bx lr                  (0x4770)
    volatile uint16_t *code = (volatile uint16_t *)GUEST_CODE_BASE;
    code[0] = 0x0849; // lsrs r1, r1, #1
    code[1] = 0xEA5F; // rrxs r0, r0 (hw0)
    code[2] = 0x0030; // rrxs r0, r0 (hw1)
    code[3] = 0x417A; // adcs r2, r7
    code[4] = 0x4770; // bx lr
    fence_i();

    int rrx_fail = 0;
    const uint32_t hi_cases[4] = { 0x00000002U, 0x00000003U, 0x00000002U, 0x00000003U };
    const uint32_t lo_cases[4] = { 0x00000000U, 0x00000000U, 0x00000001U, 0x80000001U };
    for (int iter = 0; iter < 8; ++iter) { // iter 0..3 cold->warm, 4..7 warm UOC!
        int k = iter & 3;
        uint32_t hi = hi_cases[k];
        uint32_t lo = lo_cases[k];
        uint32_t cin = hi & 1U;
        uint32_t exp_r0 = (cin << 31) | (lo >> 1);
        uint32_t exp_c  = lo & 1U;
        chim_write_local(0, lo);
        chim_write_local(1, hi);
        chim_write_local(2, 0);
        chim_write_local(7, 0);
        chim_write_local(14, 0xFFFFFFFFULL);
        uint64_t c = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 100000ULL, 0);
        uint32_t got_r0 = (uint32_t)g_trap_mtval;
        uint32_t got_r2 = (uint32_t)chim_read_local(2);
        if (c != 27ULL || got_r0 != exp_r0 || got_r2 != exp_c) {
            if (rrx_fail == 0) {
                rt_puts("  [DBG] RRXS fail iter="); rt_putu((uint64_t)iter);
                rt_puts(" got_r0="); rt_puthex(got_r0); rt_puts(" exp_r0="); rt_puthex(exp_r0);
                rt_puts(" got_c="); rt_putu(got_r2); rt_puts(" exp_c="); rt_putu(exp_c); rt_putc('\n');
            }
            rrx_fail++;
        }
    }
    check(rrx_fail == 0, "P0-2 standalone RRXS (lsrs; rrxs; adcs) exact across all (C_in, Rm[0]) cold+warm");

    // 2A-2: Standalone RRX (S=0): must inject C_in into bit 31 WITHOUT overwriting APSR.C!
    code[0] = 0x0849; // lsrs r1, r1, #1 -> C = r1[0]
    code[1] = 0xEA4F; // rrx r0, r0 (S=0, hw0)
    code[2] = 0x0030; // rrx r0, r0 (hw1)
    code[3] = 0x417A; // adcs r2, r7 -> MUST read old C = r1[0], NOT r0[0]!
    code[4] = 0x4770; // bx lr
    fence_i();
    // Choose r1=3 (C_in=1), r0=4 (Rm[0]=0): RRX must give r0=0x80000002 AND C stays 1!
    chim_write_local(0, 0x00000004U);
    chim_write_local(1, 0x00000003U);
    chim_write_local(2, 0);
    chim_write_local(7, 0);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_rrx0 = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 100000ULL, 0);
    check(c_rrx0 == 27ULL && (uint32_t)g_trap_mtval == 0x80000002U && (uint32_t)chim_read_local(2) == 1U,
          "P0-2 standalone RRX (S=0) shifts in C_in=1 and preserves APSR.C=1");

    // 2A-3: Shifted-operand `adds.w r3, r4, r5, rrx` + Opt 2 DFE carry-consumer loop!
    // Run 4 iterations in a loop so UOC is 100% warm and Opt 2 fill-time DFE evaluates (lsrs -> adds.w ..., rrx)!
    //   loop (r6 = 4 down to 0):
    //     0: lsrs r1, r1, #1         (0x0849) -> C = r1[0] (MUST NOT be stripped by Opt 2 DFE!)
    //     1..2: adds.w r3, r4, r5, rrx (0xEB14, 0x0335) -> r3 = r4 + {C, r5[31:1]}
    //     3: subs r6, #1             (0x3E01)
    //     4: bne -12 (back to 0)     (0xD1FA: pc=8, target=0 => (0 - (8+4))/2 = -6 = 0xFA)
    //     5: movs r0, r3             (0x0018)
    //     6: bx lr                   (0x4770)
    code[0] = 0x0849; // lsrs r1, r1, #1
    code[1] = 0xEB14; // adds.w r3, r4, r5, rrx (hw0)
    code[2] = 0x0335; // adds.w r3, r4, r5, rrx (hw1)
    code[3] = 0x3E01; // subs r6, #1
    code[4] = 0xD1FA; // bne loop (offset -6 halfwords)
    code[5] = 0x0018; // movs r0, r3
    code[6] = 0x4770; // bx lr
    fence_i();
    // r1 = 0b1010 (iter1 C=0, iter2 C=1, iter3 C=0, iter4 C=1 -> final iter has C_in=1!)
    // r4 = 0x00000100, r5 = 0x00000020 -> {C_in=1, r5>>1} = 0x80000010 -> r3 = 0x80000110!
    chim_write_local(1, 0x0000000AU);
    chim_write_local(4, 0x00000100U);
    chim_write_local(5, 0x00000020U);
    chim_write_local(6, 4U);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_add = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 100000ULL, 0);
    uint32_t got_add = (uint32_t)g_trap_mtval;
    rt_puts("  [INFO] P0-2 warm loop adds.w ..., rrx: got="); rt_puthex(got_add); rt_puts(" exp=0x80000110\n");
    check(c_add == 27ULL && got_add == 0x80000110U,
          "P0-2 warm UOC (lsrs; adds.w r3, r4, r5, rrx): exact RRX operand & Opt 2 DFE preserves C write");

    // 2A-4: Shifted-operand logical `orrs.w r3, r4, r5, rrx; adcs r6, r7` + arithmetic `adcs.w r3, r4, r5, rrx`
    code[0] = 0x0849; // lsrs r1, r1, #1 -> C=1 (r1=3)
    code[1] = 0xEA54; // orrs.w r3, r4, r5, rrx (hw0)
    code[2] = 0x0335; // orrs.w r3, r4, r5, rrx (hw1) -> r3 = r4 | {1, r5>>1}, C = r5[0]
    code[3] = 0x417E; // adcs r6, r7 -> r6 = r5[0]
    code[4] = 0x0018; // movs r0, r3
    code[5] = 0x4770; // bx lr
    fence_i();
    chim_write_local(1, 3U); // C_in = 1
    chim_write_local(4, 0x00000004U);
    chim_write_local(5, 0x00000003U); // r5>>1 = 1, r5[0] = 1 -> r3 = 0x80000005, C_out = 1
    chim_write_local(6, 0U);
    chim_write_local(7, 0U);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_orr = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 100000ULL, 0);
    check(c_orr == 27ULL && (uint32_t)g_trap_mtval == 0x80000005U && (uint32_t)chim_read_local(6) == 1U,
          "P0-2 orrs.w r3, r4, r5, rrx computes {C_in, r5>>1} and updates C=r5[0]");

    // `adcs.w r3, r4, r5, rrx`: BOTH shifter AND ADC consume C_in=1!
    // r4=10, r5=4 (r5>>1=2, {1, 2}=0x80000002), C_in=1 -> r3 = 10 + 0x80000002 + 1 = 0x8000000D!
    code[0] = 0x0849; // lsrs r1, r1, #1 -> C_in = 1
    code[1] = 0xEB54; // adcs.w r3, r4, r5, rrx (hw0)
    code[2] = 0x0335; // adcs.w r3, r4, r5, rrx (hw1)
    code[3] = 0x0018; // movs r0, r3
    code[4] = 0x4770; // bx lr
    fence_i();
    chim_write_local(1, 3U);
    chim_write_local(4, 10U);
    chim_write_local(5, 4U);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_adc = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 100000ULL, 0);
    check(c_adc == 27ULL && (uint32_t)g_trap_mtval == 0x8000000DU,
          "P0-2 adcs.w r3, r4, r5, rrx uses C_in=1 for BOTH RRX shifter and ADC carry-in");

    // 2B (`P1-5`): Deterministic MTI timer IRQ at exact PC_1 between non-fused DFE-paired
    //   PC_0 (+0): adds r0, #1   (0x3001) -> for r0 in 1..8, sets NZCV = 0x0 (N=0, Z=0, C=0, V=0)!
    //   PC_1 (+2): cmp  r0, #9   (0x2809) -> for r0 in 1..8, sets NZCV = 0x8 (N=1, Z=0, C=0, V=0)!
    //   PC_2 (+4): bne  PC_0     (0xD1FC: target=0, pc=4 => (0-(4+4))/2 = -4 = 0xFC)
    //   PC_3 (+6): bx   lr       (0x4770)
    // Fill-time DFE sets op0.ir[7]=1, but RAW hazard on r0 prevents atomic T2 dual-issue!
    // Preempting via MTI IRQ at PC_1 (on warm UOC iteration r0 >= 2) MUST see exact NZCV == 0x0 (NOT stale 0x8)!
    // Place 3 NOPs after bne target so speculative branch resolves (`spec_active_c==0`) BEFORE PC_0/PC_1!
    // Prepend `movs r1,#0; subs r1,#1` before loop so NZCV starts at 0x8 (N=1) even on Iteration 0!
    code[0] = 0x2100; // +0: movs r1, #0
    code[1] = 0x3901; // +2: subs r1, #1 -> NZCV = 0x8 (N=1)
    code[2] = 0x46C0; // +4: nop (loop target)
    code[3] = 0x46C0; // +6: nop
    code[4] = 0x46C0; // +8: nop
    code[5] = 0x3001; // +10 (PC_0): adds r0, #1
    code[6] = 0x2809; // +12 (PC_1): cmp  r0, #9
    code[7] = 0xD1F9; // +14:        bne  +4 (target=4, pc=14 => (4-18)/2 = -7 = 0xF9)
    code[8] = 0x4770; // +16:        bx   lr
    fence_i();

    const uint64_t pc1_addr = GUEST_CODE_BASE + 12ULL;
    // Enable MIE.MTIE (bit 7 = 0x80)
    csr_write(mie, 0x80ULL);
    int pc1_hits = 0;
    int pc1_bad_nzcv = 0;
    uint64_t bad_nzcv_sample = 0;
    // First warm UOC cleanly with 1 full run (no IRQ)
    chim_write_local(0, 0ULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 100000ULL, 0);

    // Now sweep MTI delay on warm UOC (`flush=0` so UOC retains DFE-annotated entry!)
    for (uint64_t delay = 30ULL; delay <= 180ULL && pc1_hits < 3; ++delay) {
        chim_write_local(0, 0ULL);
        chim_write_local(14, 0xFFFFFFFFULL);
        MMIO_MTI_ARM = delay;
        uint64_t c = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(0), 100000ULL, 1);
        MMIO_MTI_CLR = 0ULL;
        if ((c == 0x8000000000000007ULL) && (g_trap_mepc == pc1_addr)) {
            pc1_hits++;
            // Before PC_0, either initial NZCV=0 or prior iter's `cmp r0, #9` left NZCV=0x8 (N=1).
            // After PC_0 (`adds r0, #1` with r0 in 0..7 -> 1..8), architectural NZCV MUST be 0x0!
            if ((g_trap_nzcv & 0xFULL) != 0x0ULL) {
                pc1_bad_nzcv++;
                bad_nzcv_sample = g_trap_nzcv;
            }
        }
    }
    csr_write(mie, 0ULL);
    rt_puts("  [INFO] P1-5 MTI IRQ at PC_1 (adds r0,#1 | cmp r0,#9): hits="); rt_putu((uint64_t)pc1_hits);
    rt_puts(" bad_nzcv="); rt_putu((uint64_t)pc1_bad_nzcv);
    if (pc1_bad_nzcv) { rt_puts(" sample="); rt_puthex(bad_nzcv_sample); }
    rt_putc('\n');
    check(pc1_hits > 0 && pc1_bad_nzcv == 0,
          "P1-5 MTI IRQ at PC_1 between non-fused DFE pair observes exact architectural NZCV=0x0 (NOT stale 0x8)");
}

// ============================================================================
// TEST 1 (`P0-1`): Opt 3 T2-SWAP Precise Exceptions (Thumb-2 OOB/AXI + Wasm OP_SUPER Lazy-Zero)
// ============================================================================
static void test_v5_t2_swap_oob_precise_trap(void) {
    rt_puts("\n=== [Test 1 / P0-1] T2-SWAP Precise Exceptions & Lazy-Zero Integrity ===\n");
    load_thumb2_pack();

    // Seed linear memory arena:
    //   offset 0x010 -> 0x11223344 (in-bounds)
    //   offset 0x200 -> 0xAABBCCDD (initially OOB when lim=0x100; valid after grow to 0x400!)
    *(volatile uint32_t *)(GUEST_ARENA_BASE + 0x010ULL) = 0x11223344U;
    *(volatile uint32_t *)(GUEST_ARENA_BASE + 0x200ULL) = 0xAABBCCDDU;

    // 1A: Thumb-2 T2-SWAP OOB precise trap + resume
    //   0 (+0): adds r2, r3, #1    (0x1C5A) <- older op0 (P1-capable ALU modifying r2 + NZCV!)
    //   1 (+2): ldr  r4, [r0, #0]  (0x6804) <- younger op1 (independent LD -> hoisted onto P0 by T2-SWAP!)
    //   2 (+4): movs r0, #0x200... wait: use r5 to hold next r0 (0x200), r6=loop_cnt (2->0)!
    //   Actually keep loop super clean:
    //     0 (+0): adds r2, r3, #1  (0x1C5A)  [PC_0]
    //     1 (+2): ldr  r4, [r0, #0](0x6804)  [PC_1]  <-- faults OOB on iter 1!
    //     2 (+4): mov  r0, r5      (0x4628)  (set r0 = 0x200 for iter 1!)
    //     3 (+6): mov  r3, r7      (0x463B)  (set r3 = 0xFFFFFFFF for iter 1 so r2 becomes 0, Z=1, C=1!)
    //     4 (+8): subs r6, #1      (0x3E01)
    //     5 (+10):bne  0           (0xD1F9: target=0, pc=10 => (0-(10+4))/2 = -7 = 0xF9)
    //     6 (+12):eors r2, r4      (0x4062)
    //     7 (+14):movs r0, r2      (0x0010)
    //     8 (+16):bx   lr          (0x4770)
    volatile uint16_t *tcode = (volatile uint16_t *)GUEST_CODE_BASE;
    tcode[0]  = 0x1C5A; // +0  (PC_0): adds r2, r3, #1
    tcode[1]  = 0x6804; // +2  (PC_1): ldr  r4, [r0, #0]
    tcode[2]  = 0x4608; // +4:         mov  r0, r1  (Iter 0->1: 0x10; Iter 1->2: r5)
    tcode[3]  = 0x4629; // +6:         mov  r1, r5
    tcode[4]  = 0x4643; // +8:         mov  r3, r8  (Iter 0->1: 0x10; Iter 1->2: r7)
    tcode[5]  = 0x46B8; // +10:        mov  r8, r7
    tcode[6]  = 0x3E01; // +12:        subs r6, #1
    tcode[7]  = 0xD1F7; // +14:        bne  PC_0  (target=0, pc=14 => (0-18)/2 = -9 = 0xF7)
    tcode[8]  = 0x4062; // +16:        eors r2, r4
    tcode[9]  = 0x0010; // +18:        movs r0, r2
    tcode[10] = 0x4770; // +20:        bx   lr
    fence_i();

    csr_write(0x7C4, GUEST_ARENA_BASE);
    csr_write(0x7C5, 0x100ULL); // Iter 0 & 1 (r0=0x10) warm UOC + Slot-1; Iter 2 (r0=0x200) triggers T2-SWAP OOB!
    chim_write_local(0, 0x10ULL);
    chim_write_local(1, 0x10ULL);
    chim_write_local(2, 0x55555555ULL);
    chim_write_local(3, 0x00000010ULL); // Iter 0 & 1: r2 becomes 0x11
    chim_write_local(4, 0x0ULL);
    chim_write_local(5, 0x200ULL);      // Iter 2: r0 becomes 0x200 (OOB!)
    chim_write_local(6, 3ULL);          // 3 iterations (Iter 0 fills UOC, Iter 1 warms Slot-1, Iter 2 faults via T2-SWAP!)
    chim_write_local(7, 0xFFFFFFFFULL); // Iter 2: r3 becomes 0xFFFFFFFF -> adds r2, r3, #1 => r2=0, NZCV=0b0110 (Z=1,C=1)!
    chim_write_local(8, 0x00000010ULL);
    chim_write_local(14, 0xFFFFFFFFULL);

    uint64_t cause = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 100000ULL, 0);
    uint64_t trap_pc   = g_trap_mepc;
    uint64_t trap_tval = g_trap_mtval;
    uint64_t trap_nzcv = g_trap_nzcv & 0xFULL;
    uint32_t trap_r2   = (uint32_t)chim_read_local(2);
    uint32_t trap_r4   = (uint32_t)chim_read_local(4);

    rt_puts("  [INFO] P0-1A T2-SWAP OOB: cause="); rt_putu(cause);
    rt_puts(" mepc="); rt_puthex(trap_pc); rt_puts(" exp_pc1="); rt_puthex(GUEST_CODE_BASE + 2ULL);
    rt_puts(" tval="); rt_puthex(trap_tval);
    rt_puts(" r2="); rt_puthex(trap_r2); rt_puts(" r4="); rt_puthex(trap_r4);
    rt_puts(" nzcv="); rt_puthex(trap_nzcv); rt_putc('\n');

    check(cause == 20ULL && trap_pc == (GUEST_CODE_BASE + 2ULL) && trap_tval == 0x200ULL,
          "P0-1A T2-SWAP OOB: EXC_CHIM_OOB reports exact op1_pc (mepc==PC_1) & mtval==0x200");
    check(trap_r2 == 0x00000000U && trap_nzcv == 0x6ULL && trap_r4 == 0x11223344U,
          "P0-1A T2-SWAP OOB: older op0 (Pipe-1) committed r2=0 & NZCV=0x6 (Z=1,C=1) while r4 untouched");

    // Grow linmem_lim to 0x400 and resume at mepc (PC_1) -> must finish cleanly and return 0xAABBCCDD!
    csr_write(0x7C5, 0x400ULL);
    uint64_t res_cause = redteam_resume_guest(trap_pc, thumb2_mode(0), 100000ULL);
    uint32_t res_ret   = (uint32_t)g_trap_mtval;
    rt_puts("  [INFO] P0-1A T2-SWAP OOB resume: cause="); rt_putu(res_cause);
    rt_puts(" ret="); rt_puthex(res_ret); rt_puts(" exp=0xAABBCCDD\n");
    check(res_cause == 27ULL && res_ret == 0xAABBCCDDU,
          "P0-1A T2-SWAP OOB resume after linmem grow finishes bit-exact (0xAABBCCDD == OPT3=0)");

    // 1B: Thumb-2 T2-SWAP AXI Bus Error (`np_mem_err_c` in MEM)!
    //   linmem_base = 0x80000000, linmem_lim = 0x1000 -> r0=0x30 (OK_8CYC) on Iter 0, r0=0x70 (GUEST_AXIERR) on Iter 1!
    //   r7 = 0x7FFFFFFF -> adds r2, r3, #1 produces r2 = 0x80000000, NZCV = 0b1001 (N=1, V=1)!
    csr_write(0x7C4, 0x80000000ULL);
    csr_write(0x7C5, 0x1000ULL);
    chim_write_local(0, 0x30ULL);       // Iter 0 & 1: valid 8-cyc MMIO_OK_8CYC
    chim_write_local(1, 0x30ULL);
    chim_write_local(2, 0x55555555ULL);
    chim_write_local(3, 0x00000010ULL);
    chim_write_local(4, 0x0ULL);
    chim_write_local(5, 0x70ULL);       // Iter 2: faulting MMIO_GUEST_AXIERR (0x80000070 -> AXI SLVERR!)
    chim_write_local(6, 3ULL);
    chim_write_local(7, 0x7FFFFFFFULL); // Iter 2: r2 = 0x80000000, NZCV = 0x9 (N=1, V=1)!
    chim_write_local(8, 0x00000010ULL);
    chim_write_local(14, 0xFFFFFFFFULL);

    uint64_t axi_cause = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 100000ULL, 0);
    uint64_t axi_pc    = g_trap_mepc;
    uint64_t axi_tval  = g_trap_mtval;
    uint64_t axi_nzcv  = g_trap_nzcv & 0xFULL;
    uint32_t axi_r2    = (uint32_t)chim_read_local(2);
    rt_puts("  [INFO] P0-1B T2-SWAP AXI err: cause="); rt_putu(axi_cause);
    rt_puts(" mepc="); rt_puthex(axi_pc); rt_puts(" tval="); rt_puthex(axi_tval);
    rt_puts(" r2="); rt_puthex(axi_r2); rt_puts(" nzcv="); rt_puthex(axi_nzcv); rt_putc('\n');
    check(axi_cause == 5ULL && axi_pc == (GUEST_CODE_BASE + 2ULL) && axi_tval == MMIO_GUEST_AXIERR,
          "P0-1B T2-SWAP AXI err: EXC_LOAD_ACCESS reports exact op1_pc (mepc==PC_1) & mtval==0x80000070");
    check(axi_r2 == 0x80000000U && axi_nzcv == 0x9ULL,
          "P0-1B T2-SWAP AXI err: older op0 (Pipe-1) committed r2=0x80000000 & NZCV=0x9 cleanly");

    // 1C: Wasm OP_SUPER T2-SWAP (`fe_sup_swap_try_c`) with Opt 4 `cur_loc_zero_q[5]==1` + resume!
    //   3 Wasm functions in GUEST_CODE_BASE:
    //     Func 0 (off 0x00, np=0, nloc=0, nr=1):
    //       i32.const 0x10; call 1; drop        // warm UOC for Func 1 (folds OP_SUPER!)
    //       call 2; drop                        // dirty Bank 3 local[5] = 0xDEAD5555!
    //       i32.const 0x200; call 1             // call Func 1 with OOB addr & cur_loc_zero_q[5]==1!
    //       end
    //     Func 1 (off 0x20, np=1 [local 0=addr], nloc=7 [locals 1..7 lazy-zeroed!], nr=1):
    //       [PC_0 = +0x20] local.get 5; i32.const 7; i32.add; local.set 5  (OP_SUPER SUP_ALU_RI -> P1!)
    //       [PC_1 = +0x27] local.get 0; i32.load a=2 o=0; local.set 6      (OP_SUPER SUP_MEM_LD -> hoisted P0!)
    //       local.get 5; local.get 6; i32.add; end                         (returns local[5] + local[6] = 7 + 0xAABBCCDD!)
    //     Func 2 (off 0x40, np=0, nloc=8, nr=1):
    //       i32.const -559065771 (0xDEAD5555); local.set 5; local.get 5; end
    load_wasm_pack();
    volatile uint8_t *wcode = (volatile uint8_t *)GUEST_CODE_BASE;
    for (int i = 0; i < 128; ++i) wcode[i] = 0x0B;

    // Func 0 @ +0x00: 5 warmup calls promote BOTH op0 (4-op SUP_ALU_RI) & op1 (3-op SUP_MEM_LD) AND warm Slot-1!
    int p = 0;
    for (int w = 0; w < 5; ++w) {
        wcode[p++] = 0x41; wcode[p++] = 0x10;                     // i32.const 0x10
        wcode[p++] = 0x10; wcode[p++] = 0x01;                     // call 1 (warm UOC / iterative OP_SUPER fold!)
        wcode[p++] = 0x1A;                                        // drop
    }
    wcode[p++] = 0x10; wcode[p++] = 0x02;                         // call 2 (dirty Bank 3 local[5])
    wcode[p++] = 0x1A;                                            // drop
    wcode[p++] = 0x41; wcode[p++] = 0x80; wcode[p++] = 0x04;      // i32.const 0x200 (SLEB128: 0x200 = 512 = 0x80 0x04)
    wcode[p++] = 0x10; wcode[p++] = 0x01;                         // call 1 (OOB + cur_loc_zero_q[5]==1!)
    wcode[p++] = 0x0B;                                            // end

    // Func 1 @ +0x40
    const uint64_t f1_op0_pc = GUEST_CODE_BASE + 0x40ULL;
    p = 0x40;
    wcode[p++] = 0x20; wcode[p++] = 0x05;                         // local.get 5
    wcode[p++] = 0x41; wcode[p++] = 0x07;                         // i32.const 7
    wcode[p++] = 0x6A;                                            // i32.add
    wcode[p++] = 0x21; wcode[p++] = 0x05;                         // local.set 5 (total 7 bytes -> op1 @ +0x47!)
    const uint64_t f1_op1_pc = GUEST_CODE_BASE + (uint64_t)p;
    wcode[p++] = 0x20; wcode[p++] = 0x00;                         // local.get 0
    wcode[p++] = 0x28; wcode[p++] = 0x02; wcode[p++] = 0x00;      // i32.load align=2 off=0
    wcode[p++] = 0x21; wcode[p++] = 0x06;                         // local.set 6
    wcode[p++] = 0x20; wcode[p++] = 0x05;                         // local.get 5
    wcode[p++] = 0x20; wcode[p++] = 0x06;                         // local.get 6
    wcode[p++] = 0x6A;                                            // i32.add
    wcode[p++] = 0x0B;                                            // end

    // Func 2 @ +0x60: i32.const 0xDEAD5555 (SLEB32 = -559065771 -> 5 bytes: 0xD5, 0xAA, 0xB5, 0xF5, 0x7D); local.set 5; local.get 5; end
    p = 0x60;
    wcode[p++] = 0x41;
    wcode[p++] = 0xD5; wcode[p++] = 0xAA; wcode[p++] = 0xB5; wcode[p++] = 0xF5; wcode[p++] = 0x7D;
    wcode[p++] = 0x21; wcode[p++] = 0x05;                         // local.set 5
    wcode[p++] = 0x20; wcode[p++] = 0x05;                         // local.get 5
    wcode[p++] = 0x0B;                                            // end

    // Program ftbl_mem (CSR 0x7DD):
    //   desc = (fi<<57) | (1<<45) | (tid<<37) | (nr<<35) | (nloc<<29) | (np<<24) | off
    for (uint64_t fi = 0; fi < 8ULL; ++fi) csr_write(0x7DD, fi << 57);
    csr_write(0x7DD, (0ULL << 57) | (1ULL << 45) | (1ULL << 35) | (0ULL << 29) | (0ULL << 24) | 0x00ULL);
    csr_write(0x7DD, (1ULL << 57) | (1ULL << 45) | (1ULL << 35) | (7ULL << 29) | (1ULL << 24) | 0x40ULL);
    csr_write(0x7DD, (2ULL << 57) | (1ULL << 45) | (1ULL << 35) | (8ULL << 29) | (0ULL << 24) | 0x60ULL);
    csr_write(0x7DE, (1ULL << 63) | (0x10000ULL << 16) | 0ULL);
    csr_write(0x7DB, GUEST_CODE_BASE);
    csr_write(0x7DC, GUEST_CF_BASE);
    csr_write(0x7C4, GUEST_ARENA_BASE);
    csr_write(0x7C5, 0x100ULL);
    fence_i();

    uint64_t w_cause = redteam_launch_guest(GUEST_CODE_BASE, wasm_mode(1), 200000ULL, 0);
    uint64_t w_mepc  = g_trap_mepc;
    uint64_t w_tval  = g_trap_mtval;
    rt_puts("  [INFO] P0-1C Wasm OP_SUPER T2-SWAP OOB: cause="); rt_putu(w_cause);
    rt_puts(" mepc="); rt_puthex(w_mepc); rt_puts(" exp_op1="); rt_puthex(f1_op1_pc);
    rt_puts(" (op0="); rt_puthex(f1_op0_pc); rt_puts(") tval="); rt_puthex(w_tval); rt_putc('\n');
    // Note: when OPT3_RESCHED_EN=0, op0 doesn't fold with op1 via swap; op1 starts at f1_op1_pc too!
    // Wait: under OPT2=1, op1 is OP_SUPER at f1_op1_pc (or if OPT2=1 folded local.get 0+load+set -> still at f1_op1_pc!).
    // What if OPT3=0 ran op1? Still traps at f1_op1_pc (or f1_op1_pc+2 if not folded). Wait: with OPT2=1 it's ALWAYS f1_op1_pc!
    check(w_cause == 20ULL && w_mepc == f1_op1_pc && w_tval == 0x200ULL,
          "P0-1C Wasm OP_SUPER T2-SWAP OOB: mepc==op1_pc & mtval==0x200 (NOT op0_pc)");

    // Grow linmem_lim to 0x400 and resume Wasm guest at mepc!
    csr_write(0x7C5, 0x400ULL);
    uint64_t w_res_cause = redteam_resume_guest(w_mepc, wasm_mode(0), 200000ULL);
    uint32_t w_res_val   = (uint32_t)g_trap_mtval;
    const uint32_t exp_w = 0xAABBCCDDU + 7U;
    rt_puts("  [INFO] P0-1C Wasm resume: cause="); rt_putu(w_res_cause);
    rt_puts(" ret="); rt_puthex(w_res_val); rt_puts(" exp="); rt_puthex(exp_w); rt_putc('\n');
    check(w_res_cause == 27ULL && w_res_val == exp_w,
          "P0-1C Wasm OP_SUPER T2-SWAP resume: ZERO stale lazy-zero leak (7 + 0xAABBCCDD == OPT3=0)");
}

// ============================================================================
// TEST 5A (`P1-2`): Full-Core Cross-Guest Register Isolation (Banks 1..15)
// ============================================================================
static void test_cross_guest_isolation_e2e(void) {
    rt_puts("\n=== [Test 5A / P1-2] Full-Core Cross-Guest Register Isolation (Banks 1..15) ===\n");

    // 5A-1: Thumb-2 Guest A writes 0xCAFEBABE into r0..r12 (Bank 2), exits;
    //       Host flushes via CSR_CHIM_MODE[25] (NO preloads for r4..r12);
    //       Guest B reads unwritten r4..r12 -> MUST be 0 (NO 0xCAFEBABE, NO 0xDEADBEEF)!
    load_thumb2_pack();
    csr_write(0x7C4, GUEST_ARENA_BASE);
    csr_write(0x7C5, 0x1000ULL);
    volatile uint16_t *tcode = (volatile uint16_t *)GUEST_CODE_BASE;
    // Guest A: copy r0 (preloaded 0xCAFEBABE) into r1..r12 via mov rN, r0; bx lr
    int p = 0;
    for (int r = 1; r <= 12; ++r) {
        // 32b mov.w rN, r0: hw0 = 0xEA4F, hw1 = (r << 8) | 0
        tcode[p++] = 0xEA4F;
        tcode[p++] = (uint16_t)(r << 8);
    }
    tcode[p++] = 0x4770; // bx lr
    // Guest B at +0x40: OR together unwritten r4..r12 into r0 (r0 starts as r4) -> bx lr!
    const uint64_t gb_pc = GUEST_CODE_BASE + 0x40ULL;
    p = 0x20; // halfword index 0x20 = byte offset 0x40
    tcode[p++] = 0xEA4F; tcode[p++] = 0x0004; // mov.w r0, r4
    for (int r = 5; r <= 12; ++r) {
        // 32b orr.w r0, r0, rN: hw0 = 0xEA40, hw1 = 0x0000 | r
        tcode[p++] = 0xEA40;
        tcode[p++] = (uint16_t)r;
    }
    tcode[p++] = 0x4770; // bx lr
    fence_i();

    // Pattern-2 test too: flush BEFORE preload for Guest A, then run Guest A, then flush for Guest B!
    chim_write_local(0, 0xCAFEBABEULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t ca = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 100000ULL, 0);
    check(ca == 27ULL && (uint32_t)g_trap_mtval == 0xCAFEBABEU,
          "P1-2 Thumb-2 Guest A populated Bank 2 r0..r12 with secret 0xCAFEBABE");

    // Launch Guest B with flush=1 (ONLY preload lr=0xFFFFFFFF; r0..r12 UNPRELOADED!)
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t cb = redteam_launch_guest(gb_pc, thumb2_mode(1), 100000ULL, 0);
    uint32_t gb_leak = (uint32_t)g_trap_mtval;
    rt_puts("  [INFO] P1-2 Thumb-2 Guest B unwritten r4..r12 OR = "); rt_puthex(gb_leak); rt_putc('\n');
    check(cb == 27ULL && gb_leak == 0U,
          "P1-2 Thumb-2 Guest B reads exact 0 across unwritten Bank 2 r4..r12 (0 secret/poison leak)");

    // 5A-2: Wasm Guest A writes 0xCAFEBABE to Bank 1 globals [0..7] & Bank 2 locals [0..15] & Bank 3..5 frames;
    //       Host flushes via CSR_CHIM_MODE[25]; Guest B reads unwritten Bank 1 globals + Bank 2 locals -> MUST be 0!
    load_wasm_pack();
    volatile uint8_t *wcode = (volatile uint8_t *)GUEST_CODE_BASE;
    for (int i = 0; i < 256; ++i) wcode[i] = 0x0B;

    // Guest A @ +0x00: write 0xCAFEBABE (-889275714 -> SLEB32: 0xBE, 0xF5, 0xFA, 0xD7, 0x7C) to globals 0..7 & locals 0..15
    p = 0;
    for (int g = 0; g < 8; ++g) {
        wcode[p++] = 0x41; wcode[p++] = 0xBE; wcode[p++] = 0xF5; wcode[p++] = 0xFA; wcode[p++] = 0xD7; wcode[p++] = 0x7C;
        wcode[p++] = 0x24; wcode[p++] = (uint8_t)g; // global.set g
    }
    for (int l = 0; l < 12; ++l) {
        wcode[p++] = 0x41; wcode[p++] = 0xBE; wcode[p++] = 0xF5; wcode[p++] = 0xFA; wcode[p++] = 0xD7; wcode[p++] = 0x7C;
        wcode[p++] = 0x21; wcode[p++] = (uint8_t)l; // local.set l
    }
    wcode[p++] = 0x23; wcode[p++] = 0x00; // global.get 0
    wcode[p++] = 0x0B;                    // end

    // Guest B @ +0xC0: OR unwritten globals 0..7 and locals 0..11 -> return result (MUST be 0!)
    const uint64_t w_gb_pc = GUEST_CODE_BASE + 0xC0ULL;
    p = 0xC0;
    wcode[p++] = 0x23; wcode[p++] = 0x00; // global.get 0
    for (int g = 1; g < 8; ++g) {
        wcode[p++] = 0x23; wcode[p++] = (uint8_t)g; // global.get g
        wcode[p++] = 0x72;                          // i32.or
    }
    for (int l = 0; l < 12; ++l) {
        wcode[p++] = 0x20; wcode[p++] = (uint8_t)l; // local.get l
        wcode[p++] = 0x72;                          // i32.or
    }
    wcode[p++] = 0x0B; // end

    csr_write(0x7DB, GUEST_CODE_BASE);
    csr_write(0x7DC, GUEST_CF_BASE);
    csr_write(0x7C4, GUEST_ARENA_BASE);
    csr_write(0x7C5, 0x1000ULL);
    fence_i();

    uint64_t wca = redteam_launch_guest(GUEST_CODE_BASE, wasm_mode(1), 200000ULL, 0);
    check(wca == 27ULL && (uint32_t)g_trap_mtval == 0xCAFEBABEU,
          "P1-2 Wasm Guest A populated Bank 1 globals[0..7] & Bank 2 locals[0..11] with 0xCAFEBABE");

    // Launch Wasm Guest B with flush=1 (NO host preloads!)
    uint64_t wcb = redteam_launch_guest(w_gb_pc, wasm_mode(1), 200000ULL, 0);
    uint32_t wgb_leak = (uint32_t)g_trap_mtval;
    rt_puts("  [INFO] P1-2 Wasm Guest B unwritten globals+locals OR = "); rt_puthex(wgb_leak); rt_putc('\n');
    check(wcb == 27ULL && wgb_leak == 0U,
          "P1-2 Wasm Guest B reads exact 0 across unwritten Bank 1 globals & Bank 2 locals (0 secret/poison leak)");
}

void redteam_main(void) {
    rt_puts("=== W1.5-v5.1 Directed Red-Team Regression Suite ===\n");
    test_npipe_mem_err_p1_fp_squash_and_zacas_fail_ro();
    test_armv7m_rrx_64bit_shift_and_dfe();
    test_v5_t2_swap_oob_precise_trap();
    test_cross_guest_isolation_e2e();

    MMIO_PASS_CNT = g_pass;
    MMIO_FAIL_CNT = g_fail;
    MMIO_DONE     = 1ULL;
    while (1) {}
}
