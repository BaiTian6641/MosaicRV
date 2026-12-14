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
#define MMIO_ZACAS_Q_RO   0x80000080ULL
#define MMIO_SPLIT_TOP    0x7FFFFFF8ULL

#define MMIO_DONE         (*(volatile uint64_t *)0x80001000ULL)
#define MMIO_PUTCHAR      (*(volatile uint64_t *)0x80001008ULL)
#define MMIO_PASS_CNT     (*(volatile uint64_t *)0x80001010ULL)
#define MMIO_FAIL_CNT     (*(volatile uint64_t *)0x80001018ULL)
#define MMIO_RO_AW_CNT    (*(volatile uint64_t *)0x80001020ULL)
#define MMIO_DMA_MEM_VAL  (*(volatile uint64_t *)0x80001028ULL)
#define MMIO_DMA_ARM      (*(volatile uint64_t *)0x80001030ULL)
#define MMIO_IMEM_ERR_ADR (*(volatile uint64_t *)0x80001038ULL)
#define MMIO_IMEM_STALL_N (*(volatile uint64_t *)0x80001040ULL)
#define MMIO_BERR_ARM     (*(volatile uint64_t *)0x80001048ULL)
#define MMIO_L0_MISS_CNT  (*(volatile uint64_t *)0x80001050ULL)
#define MMIO_L0_INV_CNT   (*(volatile uint64_t *)0x80001058ULL)
#define MMIO_SPLIT_AW_CNT (*(volatile uint64_t *)0x80001060ULL)
#define MMIO_OOB_BUS_CNT  (*(volatile uint64_t *)0x80001068ULL)
#define MMIO_OOB_BUS_LO   (*(volatile uint64_t *)0x80001070ULL)
#define MMIO_OOB_BUS_HI   (*(volatile uint64_t *)0x80001078ULL)
#define MMIO_CYC_NOW      (*(volatile uint64_t *)0x80001080ULL)
#define MMIO_MTI_ARM      (*(volatile uint64_t *)0x800010E8ULL)
#define MMIO_MTI_CLR      (*(volatile uint64_t *)0x800010F0ULL)

#define GUEST_CODE_BASE   0x40030000ULL
#define GUEST_CF_BASE     0x40040000ULL
#define GUEST_ARENA_BASE  0x40050000ULL
#define SCRATCH_RAM_BASE  0x40060000ULL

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
extern uint64_t redteam_amocas_h(uint64_t expected, uint64_t addr, uint64_t swap, uint64_t *trapped_out);
extern uint64_t redteam_amocas_q(uint64_t exp_lo, uint64_t exp_hi, uint64_t sw_lo, uint64_t sw_hi,
                                 uint64_t addr, uint64_t *hi_out, uint64_t *trapped_out);
extern uint64_t redteam_amocas_q_x0rd(uint64_t sw_lo, uint64_t sw_hi, uint64_t addr, uint64_t *trapped_out);
extern uint64_t redteam_amocas_q_x0rs2(uint64_t exp_lo, uint64_t exp_hi, uint64_t addr,
                                       uint64_t *hi_out, uint64_t *trapped_out);
extern uint64_t redteam_launch_guest_fsoff(uint64_t guest_pc, uint64_t mode_val, uint64_t wdt_quota);
extern uint64_t redteam_trap_insn_1(uint64_t buf_pc, uint64_t arg0);
extern uint64_t redteam_trap_lr_w(uint64_t addr, uint64_t *rd_after);
extern uint64_t redteam_trap_lr_d(uint64_t addr, uint64_t *rd_after);
extern uint64_t redteam_trap_sc_w(uint64_t addr, uint64_t *rd_after);
extern uint64_t redteam_trap_sc_d(uint64_t addr, uint64_t *rd_after);
extern uint64_t redteam_trap_amoadd_w(uint64_t addr, uint64_t *rd_after);
extern uint64_t redteam_trap_amoadd_d(uint64_t addr, uint64_t *rd_after);
extern uint64_t redteam_lrsc_seq(uint64_t lr_addr, uint64_t sc_addr, uint64_t mode, uint64_t sw_addr);
extern uint64_t redteam_trap_sd(uint64_t addr, uint64_t val);
extern uint64_t redteam_call_trapped(uint64_t fn_pc, uint64_t *cause_out);
extern void     redteam_vset_change_x0x0(uint64_t *out_pair);
extern uint64_t redteam_vs_off_csr(uint64_t which);
extern uint64_t redteam_vs_dirty_csr(uint64_t which, uint64_t val);
extern uint64_t redteam_wrap_irq_latency(void);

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
    for (uint32_t i = 0; i < CHIMERA_VSUB_ENTRIES; ++i) {
        csr_write(0x7D1, ((uint64_t)g_chimera_wasm_vsub_tbl[i].subop << 16) |
                         (uint64_t)g_chimera_wasm_vsub_tbl[i].desc);
    }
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
    csr_write(0x7DB, GUEST_CODE_BASE);
    csr_write(0x7E2, 0x1000ULL);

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
    csr_write(0x7DB, GUEST_CODE_BASE);
    csr_write(0x7E2, 0x1000ULL);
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
    csr_write(0x7E2, 0x1000ULL);
    csr_write(0x7DC, GUEST_CF_BASE);
    csr_write(0x7E3, 0x8000ULL);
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
    csr_write(0x7DB, GUEST_CODE_BASE);
    csr_write(0x7E2, 0x1000ULL);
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
    csr_write(0x7E2, 0x1000ULL);
    csr_write(0x7DC, GUEST_CF_BASE);
    csr_write(0x7E3, 0x8000ULL);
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

// ============================================================================
// TEST 6 (`P2-NEW-1`): Resumable Demand-Paging Checkpoint Completeness (`flush=0`)
//   (a) Thumb-2 `ITE EQ; LDREQ r0, [r1]; ADDNE r2, r3` + `LDR; ITT NE` (`pred_blk_q`)
//   (b) Wasm deep spilled stack (`osp_mem_q > 0`) `i32.store` OOB + `drop` / `RAT_FILL`
//   (c) Wasm `i32.load` OOB followed by `end; block` (`gcstk_mem` overwrite guard)
// ============================================================================
static void test_p2_new1_resumable_demand_paging(void) {
    rt_puts("\n=== [Test 6 / P2-NEW-1] Resumable Demand-Paging (IT pred_blk, Spilled osp_mem, gcstk Guard) ===\n");
    *(volatile uint32_t *)(GUEST_ARENA_BASE + 0x010ULL) = 0x11223344U;
    *(volatile uint32_t *)(GUEST_ARENA_BASE + 0x200ULL) = 0xAABBCCDDU;

    // ------------------------------------------------------------------------
    // 6A-1: Thumb-2 `ITE EQ; LDREQ r0, [r1, #0]; ADDNE r2, r2, r3` (`Z=1`)
    //   Iter 0 (`r1=0x10`, in-bounds) warms UOC; Iter 1 (`r1=0x200`, OOB @ lim=0x100)
    //   faults on `LDREQ` AFTER `pred_blk_q` shifted `0x0C -> 0x18 -> 0x00`.
    //   M-mode grows `linmem_lim` to `0x400` and `mret`s (`flush=0`):
    //   - `LDREQ` MUST execute (`r0 == 0xAABBCCDD`, NOT falsely skipped!)
    //   - `ADDNE` MUST be skipped (`r2 == 0x100`, NOT falsely executed!)
    // ------------------------------------------------------------------------
    load_thumb2_pack();
    volatile uint16_t *tcode = (volatile uint16_t *)GUEST_CODE_BASE;
    tcode[0] = 0x42A4; // +0:  cmp r4, r4           (Z=1)
    tcode[1] = 0xBF0C; // +2:  ite eq               (pred_blk_q <= 0x0C: T=EQ, E=NE)
    tcode[2] = 0x6808; // +4:  ldreq r0, [r1, #0]   (PC_LD = +4; faults OOB on iter 1!)
    tcode[3] = 0x18D2; // +6:  addne r2, r2, r3     (MUST be skipped on Z=1!)
    tcode[4] = 0x4629; // +8:  mov r1, r5           (set r1 = 0x200 for iter 1)
    tcode[5] = 0x3E01; // +10: subs r6, #1
    tcode[6] = 0xD1F8; // +12: bne +0               (target=0, pc=12 => (0-16)/2 = -8 = 0xF8)
    tcode[7] = 0x4770; // +14: bx lr
    fence_i();

    csr_write(0x7C4, GUEST_ARENA_BASE);
    csr_write(0x7C5, 0x100ULL);
    csr_write(0x7DB, GUEST_CODE_BASE);
    csr_write(0x7E2, 0x1000ULL);
    chim_write_local(0, 0x0ULL);
    chim_write_local(1, 0x10ULL);
    chim_write_local(2, 0x100ULL);
    chim_write_local(3, 0x55ULL);
    chim_write_local(4, 0x42ULL);
    chim_write_local(5, 0x200ULL);
    chim_write_local(6, 2ULL);
    chim_write_local(14, 0xFFFFFFFFULL);

    uint64_t c_it1 = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 100000ULL, 0);
    uint64_t epc_it1 = g_trap_mepc;
    uint64_t tv_it1  = g_trap_mtval;
    csr_write(0x7C5, 0x400ULL); // demand-page grow (flush=0!)
    uint64_t cr_it1  = redteam_resume_guest(epc_it1, thumb2_mode(0), 100000ULL);
    uint32_t r0_it1  = (uint32_t)g_trap_mtval;
    uint32_t r2_it1  = (uint32_t)chim_read_local(2);
    rt_puts("  [INFO] P2-NEW-1A1 ITE EQ resume: cause="); rt_putu(c_it1);
    rt_puts(" epc="); rt_puthex(epc_it1); rt_puts(" tv="); rt_puthex(tv_it1);
    rt_puts(" res_cause="); rt_putu(cr_it1);
    rt_puts(" r0="); rt_puthex(r0_it1); rt_puts(" r2="); rt_puthex(r2_it1); rt_putc('\n');
    check(c_it1 == 20ULL && epc_it1 == (GUEST_CODE_BASE + 4ULL) && tv_it1 == 0x200ULL &&
          cr_it1 == 27ULL && r0_it1 == 0xAABBCCDDU && r2_it1 == 0x100U,
          "P2-NEW-1(a1) ITE EQ; LDREQ OOB; ADDNE resume: LDREQ executes (0xAABBCCDD) & ADDNE skipped (r2=0x100)");

    // ------------------------------------------------------------------------
    // 6A-2: Faulting `LDR r0, [r1, #0]` immediately followed by `ITT NE` (`0xBF1C`)
    //   `T2-PredBlk` fuses `LDR + ITT NE` and latches `pred_blk_q <= 0x1C` (NE) at T0!
    //   On OOB fault + `flush=0` resume, `pred_blk_q` MUST restore to `0x00` so `LDR`
    //   is NOT falsely skipped under `Z=1`, and BOTH subsequent `ADDNE`s are skipped!
    // ------------------------------------------------------------------------
    tcode[0] = 0x42A4; // +0:  cmp r4, r4           (Z=1)
    tcode[1] = 0x6808; // +2:  ldr r0, [r1, #0]     (PC_LD = +2; faults OOB on iter 1!)
    tcode[2] = 0xBF1C; // +4:  itt ne               (pred_blk_q <= 0x1C: 2x NE)
    tcode[3] = 0x18D2; // +6:  addne r2, r2, r3     (MUST be skipped!)
    tcode[4] = 0x18D2; // +8:  addne r2, r2, r3     (MUST be skipped!)
    tcode[5] = 0x4629; // +10: mov r1, r5           (r1 = 0x200 on iter 1)
    tcode[6] = 0x3E01; // +12: subs r6, #1
    tcode[7] = 0xD1F7; // +14: bne +0               (target=0, pc=14 => (0-18)/2 = -9 = 0xF7)
    tcode[8] = 0x4770; // +16: bx lr
    fence_i();

    csr_write(0x7C4, GUEST_ARENA_BASE);
    csr_write(0x7C5, 0x100ULL);
    csr_write(0x7DB, GUEST_CODE_BASE);
    csr_write(0x7E2, 0x1000ULL);
    chim_write_local(0, 0x0ULL);
    chim_write_local(1, 0x10ULL);
    chim_write_local(2, 0x200ULL);
    chim_write_local(3, 0x77ULL);
    chim_write_local(4, 0x42ULL);
    chim_write_local(5, 0x200ULL);
    chim_write_local(6, 2ULL);
    chim_write_local(14, 0xFFFFFFFFULL);

    uint64_t c_it2 = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 100000ULL, 0);
    uint64_t epc_it2 = g_trap_mepc;
    uint64_t tv_it2  = g_trap_mtval;
    csr_write(0x7C5, 0x400ULL);
    uint64_t cr_it2  = redteam_resume_guest(epc_it2, thumb2_mode(0), 100000ULL);
    uint32_t r0_it2  = (uint32_t)g_trap_mtval;
    uint32_t r2_it2  = (uint32_t)chim_read_local(2);
    rt_puts("  [INFO] P2-NEW-1A2 LDR+ITT NE resume: cause="); rt_putu(c_it2);
    rt_puts(" epc="); rt_puthex(epc_it2); rt_puts(" tv="); rt_puthex(tv_it2);
    rt_puts(" res_cause="); rt_putu(cr_it2);
    rt_puts(" r0="); rt_puthex(r0_it2); rt_puts(" r2="); rt_puthex(r2_it2); rt_putc('\n');
    check(c_it2 == 20ULL && epc_it2 == (GUEST_CODE_BASE + 2ULL) && tv_it2 == 0x200ULL &&
          cr_it2 == 27ULL && r0_it2 == 0xAABBCCDDU && r2_it2 == 0x200U,
          "P2-NEW-1(a2) LDR OOB + ITT NE resume: pred_blk restored to 0 (r0=0xAABBCCDD, r2=0x200)");

    // ------------------------------------------------------------------------
    // 6B: Wasm deep spilled stack (`osp_mem_q == 2`, `rat_cnt_q == 2`) `i32.store` OOB
    //     emptying `rat_cnt_q -> 0`, immediately followed by:
    //       (b1) `drop` (decrements `osp_mem_q: 2 -> 1` while store is in-flight!)
    //            + `i32.const 0x33; i32.add` -> MUST return `0x11 + 0x33 == 0x44`!
    //       (b2) `i32.add` (triggers `FE_STREAM_RAT_FILL` popping `osp_mem_q: 2 -> 1`!)
    //            -> MUST return `0x11 + 0x22 == 0x33`!
    // ------------------------------------------------------------------------
    load_wasm_pack();
    volatile uint8_t  *wcode  = (volatile uint8_t  *)GUEST_CODE_BASE;
    volatile uint64_t *cf_tbl = (volatile uint64_t *)GUEST_CF_BASE;
    for (int i = 0; i < 256; ++i) { wcode[i] = 0x0B; cf_tbl[i] = 0ULL; }

    // Func 0 @ +0x00: warm Func 1 (b1) with addr=0x10, then call Func 1 with OOB addr=0x200
    int p = 0;
    wcode[p++] = 0x41; wcode[p++] = 0x10;                // i32.const 0x10
    wcode[p++] = 0x10; wcode[p++] = 0x01;                // call 1 (warm UOC)
    wcode[p++] = 0x1A;                                   // drop
    wcode[p++] = 0x41; wcode[p++] = 0x80; wcode[p++] = 0x04; // i32.const 0x200 (OOB!)
    wcode[p++] = 0x10; wcode[p++] = 0x01;                // call 1
    wcode[p++] = 0x0B;                                   // end

    // Func 1 @ +0x20 (np=1 [addr], nloc=1, nr=1): deep spill (osp_mem=2) + i32.store + drop + RAT_FILL!
    p = 0x20;
    wcode[p++] = 0x41; wcode[p++] = 0x11;                // v0 = 0x11 -> spills to ostack_mem[0]
    wcode[p++] = 0x41; wcode[p++] = 0x22;                // v1 = 0x22 -> spills to ostack_mem[1]
    wcode[p++] = 0x20; wcode[p++] = 0x00;                // addr = local.get 0
    wcode[p++] = 0x41; wcode[p++] = 0x25;                // val  = 0x25 (1-byte SLEB128)
    for (int d = 0; d < 6; ++d) { wcode[p++] = 0x41; wcode[p++] = (uint8_t)(0x01 + d); } // 6 pushes -> spills v0, v1!
    for (int d = 0; d < 6; ++d) { wcode[p++] = 0x1A; }   // 6 drops -> rat_cnt=2 ([addr,val]), osp_mem=2 ([0x11,0x22])!
    const uint64_t b1_st_pc = GUEST_CODE_BASE + (uint64_t)p;
    wcode[p++] = 0x36; wcode[p++] = 0x02; wcode[p++] = 0x00; // i32.store a=2 o=0 (rat_cnt: 2->0, OOB on 0x200!)
    wcode[p++] = 0x1A;                                   // drop (osp_mem: 2->1 at T1 while store in-flight!)
    wcode[p++] = 0x41; wcode[p++] = 0x33;                // i32.const 0x33
    wcode[p++] = 0x6A;                                   // i32.add -> RAT_FILL pops 0x11 -> 0x11 + 0x33 = 0x44!
    wcode[p++] = 0x0B;                                   // end

    // Func 2 @ +0x60: warm Func 3 (b2) with addr=0x10, then call Func 3 with OOB addr=0x200
    p = 0x60;
    wcode[p++] = 0x41; wcode[p++] = 0x10;
    wcode[p++] = 0x10; wcode[p++] = 0x03;
    wcode[p++] = 0x1A;
    wcode[p++] = 0x41; wcode[p++] = 0x80; wcode[p++] = 0x04;
    wcode[p++] = 0x10; wcode[p++] = 0x03;
    wcode[p++] = 0x0B;

    // Func 3 @ +0x80 (np=1 [addr], nloc=1, nr=1): deep spill (osp_mem=2) + i32.store + immediate RAT_FILL (`i32.add`)!
    p = 0x80;
    wcode[p++] = 0x41; wcode[p++] = 0x11;                // v0 = 0x11 -> ostack_mem[0]
    wcode[p++] = 0x41; wcode[p++] = 0x22;                // v1 = 0x22 -> ostack_mem[1]
    wcode[p++] = 0x20; wcode[p++] = 0x00;                // addr = local.get 0
    wcode[p++] = 0x41; wcode[p++] = 0x26;                // val  = 0x26 (1-byte SLEB128)
    for (int d = 0; d < 6; ++d) { wcode[p++] = 0x41; wcode[p++] = (uint8_t)(0x01 + d); }
    for (int d = 0; d < 6; ++d) { wcode[p++] = 0x1A; }
    const uint64_t b2_st_pc = GUEST_CODE_BASE + (uint64_t)p;
    wcode[p++] = 0x36; wcode[p++] = 0x02; wcode[p++] = 0x00; // i32.store a=2 o=0 (rat_cnt: 2->0, OOB on 0x200!)
    wcode[p++] = 0x6A;                                   // i32.add -> immediate FE_STREAM_RAT_FILL pops 0x22, 0x11 -> 0x33!
    wcode[p++] = 0x0B;                                   // end

    for (uint64_t fi = 0; fi < 8ULL; ++fi) csr_write(0x7DD, fi << 57);
    csr_write(0x7DD, (0ULL << 57) | (1ULL << 45) | (1ULL << 35) | (0ULL << 29) | (0ULL << 24) | 0x00ULL);
    csr_write(0x7DD, (1ULL << 57) | (1ULL << 45) | (1ULL << 35) | (1ULL << 29) | (1ULL << 24) | 0x20ULL);
    csr_write(0x7DD, (2ULL << 57) | (1ULL << 45) | (1ULL << 35) | (0ULL << 29) | (0ULL << 24) | 0x60ULL);
    csr_write(0x7DD, (3ULL << 57) | (1ULL << 45) | (1ULL << 35) | (1ULL << 29) | (1ULL << 24) | 0x80ULL);
    csr_write(0x7DE, (1ULL << 63) | (0x10000ULL << 16) | 0ULL);
    csr_write(0x7DB, GUEST_CODE_BASE);
    csr_write(0x7E2, 0x1000ULL);
    csr_write(0x7DC, GUEST_CF_BASE);
    csr_write(0x7E3, 0x8000ULL);
    csr_write(0x7C4, GUEST_ARENA_BASE);
    csr_write(0x7C5, 0x100ULL);
    *(volatile uint32_t *)(GUEST_ARENA_BASE + 0x200ULL) = 0U;
    fence_i();

    uint64_t cb1 = redteam_launch_guest(GUEST_CODE_BASE, wasm_mode(1), 200000ULL, 0);
    uint64_t eb1 = g_trap_mepc;
    csr_write(0x7C5, 0x400ULL);
    uint64_t crb1 = redteam_resume_guest(eb1, wasm_mode(0), 200000ULL);
    uint32_t vb1  = (uint32_t)g_trap_mtval;
    uint32_t mb1  = *(volatile uint32_t *)(GUEST_ARENA_BASE + 0x200ULL);
    rt_puts("  [INFO] P2-NEW-1B1 Wasm osp_mem+drop resume: cause="); rt_putu(cb1);
    rt_puts(" epc="); rt_puthex(eb1); rt_puts(" res="); rt_putu(crb1);
    rt_puts(" ret="); rt_puthex(vb1); rt_puts(" mem200="); rt_puthex(mb1); rt_putc('\n');
    check(cb1 == 20ULL && eb1 == b1_st_pc && crb1 == 27ULL && vb1 == 0x44U && mb1 == 0x25U,
          "P2-NEW-1(b1) Wasm spilled osp_mem + i32.store OOB + drop resume: ret=0x44 & [0x200]=0x25");

    csr_write(0x7C5, 0x100ULL);
    *(volatile uint32_t *)(GUEST_ARENA_BASE + 0x200ULL) = 0U;
    uint64_t cb2 = redteam_launch_guest(GUEST_CODE_BASE + 0x60ULL, wasm_mode(1), 200000ULL, 0);
    uint64_t eb2 = g_trap_mepc;
    csr_write(0x7C5, 0x400ULL);
    uint64_t crb2 = redteam_resume_guest(eb2, wasm_mode(0), 200000ULL);
    uint32_t vb2  = (uint32_t)g_trap_mtval;
    uint32_t mb2  = *(volatile uint32_t *)(GUEST_ARENA_BASE + 0x200ULL);
    rt_puts("  [INFO] P2-NEW-1B2 Wasm osp_mem+RAT_FILL resume: cause="); rt_putu(cb2);
    rt_puts(" epc="); rt_puthex(eb2); rt_puts(" res="); rt_putu(crb2);
    rt_puts(" ret="); rt_puthex(vb2); rt_puts(" mem200="); rt_puthex(mb2); rt_putc('\n');
    check(cb2 == 20ULL && eb2 == b2_st_pc && crb2 == 27ULL && vb2 == 0x33U && mb2 == 0x26U,
          "P2-NEW-1(b2) Wasm spilled osp_mem + i32.store OOB + RAT_FILL resume: ret=0x33 & [0x200]=0x26");

    // ------------------------------------------------------------------------
    // 6C: Wasm `i32.load` OOB followed by `end; block` (`gcstk_mem` overwrite guard!)
    //   (c1) Speculative `br_if 0` after `i32.load` (iter 0 loads 0 -> trains NT and
    //        falls through `end B1; block B2`; iter 1 faults OOB at 0x200 where
    //        [0x200]==1 -> on resume `br_if 0` takes to TRUE `end_B1`, NOT `end_B2`!)
    //   (c2) Non-speculative `i32.load` OOB -> `local.set 1; end B1; block B2 (br 0)`
    //        where `end B1` drops `gcsp < ckpt.gcsp` with `spec_active_c == 0` so
    //        `lm_gc_push_safe_c` stalls `block B2` cleanly until OOB resolves!
    // ------------------------------------------------------------------------
    for (int i = 0; i < 256; ++i) { wcode[i] = 0x0B; cf_tbl[i] = 0ULL; }
    *(volatile uint32_t *)(GUEST_ARENA_BASE + 0x010ULL) = 0U;          // iter 0: br_if NOT taken
    *(volatile uint32_t *)(GUEST_ARENA_BASE + 0x200ULL) = 1U;          // iter 1: OOB -> after grow loads 1 -> TAKEN!

    // Func 0 @ +0x00: warm Func 1 with 0x10 (3x so UOC + BPU NT are 100% warm), then call with OOB 0x200
    p = 0;
    for (int w = 0; w < 3; ++w) {
        wcode[p++] = 0x41; wcode[p++] = 0x10;
        wcode[p++] = 0x10; wcode[p++] = 0x01;
        wcode[p++] = 0x1A;
    }
    wcode[p++] = 0x41; wcode[p++] = 0x80; wcode[p++] = 0x04; // i32.const 0x200
    wcode[p++] = 0x10; wcode[p++] = 0x01;                    // call 1
    wcode[p++] = 0x0B;

    // Func 1 @ +0x30 (np=1, nloc=2, nr=1):
    //   block $B0 (result i32) {
    //     block $B1 (void) {
    //       local.get 0; i32.load; br_if 0
    //       end $B1 -> falls through to block $B2 (void) { i32.const 0x22; br 1 } end $B2
    //                  Wait: if br_if 0 jumps to `end_B1`, it lands AT `block $B2`!
    //                  To distinguish `end_B1` from `end_B2`, put `$B1` around a `i32.const 0x11; br 1`!
    //   block $B0 (result i32) {
    //     block $B1 (void) {
    //       block $B2 (void) {
    //         local.get 0; i32.load; br_if 1   // jumps to end_B1 -> returns 0x55!
    //       } // end $B2
    //     } // end $B1 -> wait: put `i32.const 0x22; br 1` INSIDE $B1 after $B2!
    //     Then on iter 0 (not taken), execution runs end $B2 -> block $B3 (distinct end_B3) -> i32.const 0x22; br 1!
    //     And on iter 1 (taken after resume), br_if 1 jumps to end_B1 -> returns 0x55!
    //   }
    p = 0x30;
    int off_b0 = p; wcode[p++] = 0x02; wcode[p++] = 0x7F; // block $B0 (result i32)
    int off_b1 = p; wcode[p++] = 0x02; wcode[p++] = 0x40; // block $B1 (void)
    int off_b2 = p; wcode[p++] = 0x02; wcode[p++] = 0x40; // block $B2 (void)
    wcode[p++] = 0x20; wcode[p++] = 0x00;                 // local.get 0
    wcode[p++] = 0x28; wcode[p++] = 0x02; wcode[p++] = 0x00; // i32.load a=2 o=0 (FAULTS OOB on 0x200!)
    wcode[p++] = 0x0D; wcode[p++] = 0x01;                 // br_if 1 (exits $B1 -> lands at end_b1!)
    wcode[p++] = 0x0B; int end_b2 = p;                    // end $B2
    int off_b3 = p; wcode[p++] = 0x02; wcode[p++] = 0x40; // block $B3 (void -> overwrites gcstk[2] if unguarded!)
    wcode[p++] = 0x41; wcode[p++] = 0x22;                 // i32.const 0x22 (not-taken path)
    wcode[p++] = 0x0C; wcode[p++] = 0x02;                 // br 2 (exits $B0 with 0x22)
    wcode[p++] = 0x0B; int end_b3 = p;                    // end $B3
    wcode[p++] = 0x0B; int end_b1 = p;                    // end $B1
    wcode[p++] = 0x41; wcode[p++] = 0x35;                 // i32.const 0x35 (TRUE end_B1 target!)
    wcode[p++] = 0x0B; int end_b0 = p;                    // end $B0
    wcode[p++] = 0x0B;                                    // fn end
    cf_tbl[off_b0] = (1ULL << 24) | (uint64_t)end_b0;
    cf_tbl[off_b1] = (0ULL << 24) | (uint64_t)end_b1;
    cf_tbl[off_b2] = (0ULL << 24) | (uint64_t)end_b2;
    cf_tbl[off_b3] = (0ULL << 24) | (uint64_t)end_b3;

    // Func 2 @ +0x70: warm Func 3 (non-speculative i32.load -> local.set 1 -> end -> block -> br 0)
    p = 0x70;
    wcode[p++] = 0x41; wcode[p++] = 0x10;
    wcode[p++] = 0x10; wcode[p++] = 0x03;
    wcode[p++] = 0x1A;
    wcode[p++] = 0x41; wcode[p++] = 0x80; wcode[p++] = 0x04;
    wcode[p++] = 0x10; wcode[p++] = 0x03;
    wcode[p++] = 0x0B;

    // Func 3 @ +0x90 (np=1, nloc=2, nr=1): non-speculative `i32.load` OOB -> `end; block; br 0`
    p = 0x90;
    int c2_b0 = p; wcode[p++] = 0x02; wcode[p++] = 0x7F; // block $C0 (result i32)
    int c2_b1 = p; wcode[p++] = 0x02; wcode[p++] = 0x40; // block $C1 (void)
    wcode[p++] = 0x20; wcode[p++] = 0x00;                 // local.get 0
    wcode[p++] = 0x28; wcode[p++] = 0x02; wcode[p++] = 0x00; // i32.load a=2 o=0 (OOB!)
    wcode[p++] = 0x21; wcode[p++] = 0x01;                 // local.set 1
    wcode[p++] = 0x0B; int c2_end_b1 = p;                 // end $C1 (gcsp: 2 -> 1 while i32.load in-flight!)
    int c2_b2 = p; wcode[p++] = 0x02; wcode[p++] = 0x40; // block $C2 (stalled by lm_gc_push_safe_c!)
    wcode[p++] = 0x20; wcode[p++] = 0x01;                 // local.get 1
    wcode[p++] = 0x41; wcode[p++] = 0x33;                 // i32.const 0x33
    wcode[p++] = 0x73;                                    // i32.xor
    wcode[p++] = 0x0C; wcode[p++] = 0x01;                 // br 1 (exits $C0 with local[1] ^ 0x33!)
    wcode[p++] = 0x0B; int c2_end_b2 = p;                 // end $C2
    wcode[p++] = 0x41; wcode[p++] = 0x00;                 // fallback 0 (unreachable)
    wcode[p++] = 0x0B; int c2_end_b0 = p;                 // end $C0
    wcode[p++] = 0x0B;                                    // fn end
    cf_tbl[c2_b0] = (1ULL << 24) | (uint64_t)c2_end_b0;
    cf_tbl[c2_b1] = (0ULL << 24) | (uint64_t)c2_end_b1;
    cf_tbl[c2_b2] = (0ULL << 24) | (uint64_t)c2_end_b2;

    for (uint64_t fi = 0; fi < 8ULL; ++fi) csr_write(0x7DD, fi << 57);
    csr_write(0x7DD, (0ULL << 57) | (1ULL << 45) | (1ULL << 35) | (0ULL << 29) | (0ULL << 24) | 0x00ULL);
    csr_write(0x7DD, (1ULL << 57) | (1ULL << 45) | (1ULL << 35) | (2ULL << 29) | (1ULL << 24) | 0x30ULL);
    csr_write(0x7DD, (2ULL << 57) | (1ULL << 45) | (1ULL << 35) | (0ULL << 29) | (0ULL << 24) | 0x70ULL);
    csr_write(0x7DD, (3ULL << 57) | (1ULL << 45) | (1ULL << 35) | (2ULL << 29) | (1ULL << 24) | 0x90ULL);
    csr_write(0x7DE, (1ULL << 63) | (0x10000ULL << 16) | 0ULL);
    csr_write(0x7DB, GUEST_CODE_BASE);
    csr_write(0x7E2, 0x1000ULL);
    csr_write(0x7DC, GUEST_CF_BASE);
    csr_write(0x7E3, 0x8000ULL);
    csr_write(0x7C4, GUEST_ARENA_BASE);
    csr_write(0x7C5, 0x100ULL);
    fence_i();

    uint64_t cc1 = redteam_launch_guest(GUEST_CODE_BASE, wasm_mode(1), 200000ULL, 0);
    uint64_t ec1 = g_trap_mepc;
    csr_write(0x7C5, 0x400ULL);
    uint64_t crc1 = redteam_resume_guest(ec1, wasm_mode(0), 200000ULL);
    uint32_t vc1  = (uint32_t)g_trap_mtval;
    rt_puts("  [INFO] P2-NEW-1C1 Wasm i32.load+br_if+end+block resume: cause="); rt_putu(cc1);
    rt_puts(" res="); rt_putu(crc1); rt_puts(" ret="); rt_puthex(vc1); rt_putc('\n');
    check(cc1 == 20ULL && crc1 == 27ULL && vc1 == 0x35U,
          "P2-NEW-1(c1) Wasm i32.load OOB + br_if + end; block resume preserves gcstk frame (ret=0x35)");

    *(volatile uint32_t *)(GUEST_ARENA_BASE + 0x200ULL) = 0xAABBCCDDU;
    csr_write(0x7C5, 0x100ULL);
    uint64_t cc2 = redteam_launch_guest(GUEST_CODE_BASE + 0x70ULL, wasm_mode(1), 200000ULL, 0);
    uint64_t ec2 = g_trap_mepc;
    csr_write(0x7C5, 0x400ULL);
    uint64_t crc2 = redteam_resume_guest(ec2, wasm_mode(0), 200000ULL);
    uint32_t vc2  = (uint32_t)g_trap_mtval;
    rt_puts("  [INFO] P2-NEW-1C2 Wasm i32.load+end+block resume: cause="); rt_putu(cc2);
    rt_puts(" res="); rt_putu(crc2); rt_puts(" ret="); rt_puthex(vc2); rt_putc('\n');
    check(cc2 == 20ULL && crc2 == 27ULL && vc2 == (0xAABBCCDDU ^ 0x33U),
          "P2-NEW-1(c2) Wasm non-spec i32.load OOB + end; block stalls push & resumes bit-exact");
}

// ============================================================================
// TEST 8 (`A0-P0-01` & `A0-P1-01`): VRF Isolation, vsp Underflow/Overflow,
//   v128 Local Zeroing on Call Setup, and Live Gated `vpu_fp_clk_w` Wake!
// ============================================================================
static void test_a0_p0_01_vrf_security_and_live_icg(void) {
    rt_puts("\n=== [Test 8 / A0-P0-01 & A0-P1-01] VRF Isolation, vsp Faults, v128 Locals & Live ICG ===\n");
    load_wasm_pack();
    volatile uint8_t  *wcode = (volatile uint8_t  *)GUEST_CODE_BASE;
    volatile uint32_t *arena = (volatile uint32_t *)GUEST_ARENA_BASE;
    for (int i = 0; i < 256; ++i) wcode[i] = 0x0B;

    // Seed 16B secret at arena+0x00 and nonzero sentinel at arena+0x20
    arena[0] = 0x55667788U; arena[1] = 0x11223344U;
    arena[2] = 0xDEADBEEFU; arena[3] = 0xCAFEBABEU;
    arena[8] = 0xAAAAAAAAU; arena[9] = 0xBBBBBBBBU;
    arena[10]= 0xCCCCCCCCU; arena[11]= 0xDDDDDDDDU;

    // 8A: Guest A loads secret into v0 (local 0, vloc_mask=0x3) & pushes v128 onto stack;
    //     Guest B (after flush=1) reads unwritten local 0 & stores to arena+0x20 -> MUST be 0!
    // Guest A @ +0x00: i32.const 0; v128.load a=0 o=0; local.tee 0; drop; i32.const 0; v128.load; drop; i32.const 0x42; end
    int p = 0;
    wcode[p++] = 0x41; wcode[p++] = 0x00;                     // i32.const 0
    wcode[p++] = 0xFD; wcode[p++] = 0x00; wcode[p++] = 0x00; wcode[p++] = 0x00; // v128.load
    wcode[p++] = 0x22; wcode[p++] = 0x00;                     // local.tee 0 (v0 = secret)
    wcode[p++] = 0x21; wcode[p++] = 0x01;                     // local.set 1 (v1 = secret)
    wcode[p++] = 0x41; wcode[p++] = 0x00;
    wcode[p++] = 0xFD; wcode[p++] = 0x00; wcode[p++] = 0x00; wcode[p++] = 0x00; // leave secret on v16!
    wcode[p++] = 0x41; wcode[p++] = 0x42;                     // i32.const 0x42
    wcode[p++] = 0x0B;

    // Guest B @ +0x40: i32.const 0x20; local.get 0; v128.store a=0 o=0; local.get 1; i32x4.extract_lane 0; end
    p = 0x40;
    wcode[p++] = 0x41; wcode[p++] = 0x20;                     // i32.const 0x20
    wcode[p++] = 0x20; wcode[p++] = 0x00;                     // local.get 0 (unwritten v0 -> MUST be 0!)
    wcode[p++] = 0xFD; wcode[p++] = 0x0B; wcode[p++] = 0x00; wcode[p++] = 0x00; // v128.store
    wcode[p++] = 0x20; wcode[p++] = 0x01;                     // local.get 1 (unwritten v1 -> MUST be 0!)
    wcode[p++] = 0xFD; wcode[p++] = 0x1B; wcode[p++] = 0x00;  // i32x4.extract_lane 0
    wcode[p++] = 0x0B;

    csr_write(0x7DB, GUEST_CODE_BASE);
    csr_write(0x7E2, 0x1000ULL);
    csr_write(0x7DC, GUEST_CF_BASE);
    csr_write(0x7E3, 0x8000ULL);
    csr_write(0x7C4, GUEST_ARENA_BASE);
    csr_write(0x7C5, 0x1000ULL);
    csr_write(0x7D2, 0x3ULL); // locals 0,1 are v128
    fence_i();

    uint64_t ca = redteam_launch_guest(GUEST_CODE_BASE, wasm_mode(1), 100000ULL, 0);
    uint64_t cb = redteam_launch_guest(GUEST_CODE_BASE + 0x40ULL, wasm_mode(1), 100000ULL, 0);
    uint32_t vb_lane0 = (uint32_t)g_trap_mtval;
    int vrf_zero_ok = (arena[8] == 0U && arena[9] == 0U && arena[10] == 0U && arena[11] == 0U);
    check(ca == 27ULL && cb == 27ULL && vrf_zero_ok && vb_lane0 == 0U,
          "A0-P0-01A VRF cross-guest flush: Guest B v128.store & extract_lane read exact 0 (no secret/poison leak)");

    // 8B: vsp_q underflow traps (unary v128.not @ vsp=0, binary v128.and @ vsp=1, ternary bitselect @ vsp=2)
    p = 0x60; // unary underflow
    wcode[p++] = 0xFD; wcode[p++] = 0x4D; wcode[p++] = 0x0B;
    p = 0x70; // binary underflow (push 1, then v128.and)
    wcode[p++] = 0x41; wcode[p++] = 0x00;
    wcode[p++] = 0xFD; wcode[p++] = 0x00; wcode[p++] = 0x00; wcode[p++] = 0x00;
    wcode[p++] = 0xFD; wcode[p++] = 0x4E; wcode[p++] = 0x0B;
    p = 0x80; // ternary underflow (push 2, then v128.bitselect)
    wcode[p++] = 0x41; wcode[p++] = 0x00;
    wcode[p++] = 0xFD; wcode[p++] = 0x00; wcode[p++] = 0x00; wcode[p++] = 0x00;
    wcode[p++] = 0x41; wcode[p++] = 0x00;
    wcode[p++] = 0xFD; wcode[p++] = 0x00; wcode[p++] = 0x00; wcode[p++] = 0x00;
    wcode[p++] = 0xFD; wcode[p++] = 0x52; wcode[p++] = 0x0B;
    // 8C: vsp_q overflow trap (17 consecutive v128.loads -> push when vsp==16 MUST trap!)
    p = 0xA0;
    for (int k = 0; k < 17; ++k) {
        wcode[p++] = 0x41; wcode[p++] = 0x00;
        wcode[p++] = 0xFD; wcode[p++] = 0x00; wcode[p++] = 0x00; wcode[p++] = 0x00;
    }
    wcode[p++] = 0x0B;
    fence_i();

    uint64_t c_u1 = redteam_launch_guest(GUEST_CODE_BASE + 0x60ULL, wasm_mode(1), 100000ULL, 0);
    uint64_t c_u2 = redteam_launch_guest(GUEST_CODE_BASE + 0x70ULL, wasm_mode(1), 100000ULL, 0);
    uint64_t c_u3 = redteam_launch_guest(GUEST_CODE_BASE + 0x80ULL, wasm_mode(1), 100000ULL, 0);
    uint64_t c_ov = redteam_launch_guest(GUEST_CODE_BASE + 0xA0ULL, wasm_mode(1), 100000ULL, 0);
    check(c_u1 == 21ULL && c_u2 == 21ULL && c_u3 == 21ULL,
          "A0-P0-01B vsp_q underflow traps EXC_CHIM_UNKNOWN_OP(21) on unary/binary/ternary v128 ops");
    check(c_ov == 21ULL,
          "A0-P0-01C vsp_q overflow (17th push at vsp==16) traps EXC_CHIM_UNKNOWN_OP(21) without wrapping");

    // 8D: Sequential v128 callee calls clear returned callee v128 locals (`OP_RET` + `FE_STREAM_CALL_SETUP` zeroing!)
    // Func 0 @ +0x00 (no v128 locals): call 1 (sets v1=secret, returns -> v1 cleared!), then call 2 (reads v1 -> MUST be 0!)
    for (int i = 0; i < 256; ++i) wcode[i] = 0x0B;
    p = 0;
    wcode[p++] = 0x10; wcode[p++] = 0x01; // call 1
    wcode[p++] = 0x10; wcode[p++] = 0x02; // call 2 (returns i32 lane 0 of uninitialized local 1)
    wcode[p++] = 0x0B;
    // Func 1 @ +0x20 (np=0, nloc=2, nr=0): load secret into local 1 (v1), return!
    p = 0x20;
    wcode[p++] = 0x41; wcode[p++] = 0x00;
    wcode[p++] = 0xFD; wcode[p++] = 0x00; wcode[p++] = 0x00; wcode[p++] = 0x00;
    wcode[p++] = 0x21; wcode[p++] = 0x01; // local.set 1 (v1 = secret!)
    wcode[p++] = 0x0B;
    // Func 2 @ +0x40 (np=0, nloc=2, nr=1): read local 1 (uninitialized!) -> store to arena+0x20 & extract lane 0
    p = 0x40;
    wcode[p++] = 0x41; wcode[p++] = 0x20;
    wcode[p++] = 0x20; wcode[p++] = 0x01;
    wcode[p++] = 0xFD; wcode[p++] = 0x0B; wcode[p++] = 0x00; wcode[p++] = 0x00;
    wcode[p++] = 0x20; wcode[p++] = 0x01;
    wcode[p++] = 0xFD; wcode[p++] = 0x1B; wcode[p++] = 0x00;
    wcode[p++] = 0x0B;
    for (uint64_t fi = 0; fi < 4ULL; ++fi) csr_write(0x7DD, fi << 57);
    csr_write(0x7DD, (0ULL << 57) | (1ULL << 45) | (1ULL << 35) | (0ULL << 29) | (0ULL << 24) | 0x00ULL);
    csr_write(0x7DD, (1ULL << 57) | (1ULL << 45) | (0ULL << 35) | (2ULL << 29) | (0ULL << 24) | 0x20ULL);
    csr_write(0x7DD, (2ULL << 57) | (1ULL << 45) | (1ULL << 35) | (2ULL << 29) | (0ULL << 24) | 0x40ULL);
    csr_write(0x7D2, 0x2ULL); // local 1 is v128
    arena[8] = 0xAAAAAAAAU; arena[9] = 0xBBBBBBBBU; arena[10] = 0xCCCCCCCCU; arena[11] = 0xDDDDDDDDU;
    fence_i();
    uint64_t c_loc = redteam_launch_guest(GUEST_CODE_BASE, wasm_mode(1), 100000ULL, 0);
    int loc_zero_ok = (arena[8] == 0U && arena[9] == 0U && arena[10] == 0U && arena[11] == 0U && (uint32_t)g_trap_mtval == 0U);
    check(c_loc == 27ULL && loc_zero_ok,
          "A0-P0-01D v128 locals zeroed across sequential callee calls (callee 2 sees 0, not callee 1 v1 secret)");

    // 8F ([R2-A0-P2-02A]): Caller with live v128 local + vsp temp calling scalar callee preserves v128 local & vsp!
    // Func 0 @ +0x00: local.set 1 (v1 = arena[0..3] = 0xCAFE1111..), push v128 temp (0x00000077 splat -> vsp=1),
    //                 call 1 (scalar callee nloc=1 -> cs_vloc_req=0! pushes extra junk v128 onto vsp & returns early!),
    //                 after OP_RET: extract vsp top (MUST be 0x77, proving vsp restored!), store local 1 to arena+0x20,
    //                 extract local 1 lane 0 (MUST be 0xCAFE1111!), add both -> 0xCAFE1188!
    for (int i = 0; i < 256; ++i) wcode[i] = 0x0B;
    arena[0] = 0xCAFE1111U; arena[1] = 0xBEEF2222U; arena[2] = 0xDEAD3333U; arena[3] = 0xF00D4444U;
    arena[8] = 0U; arena[9] = 0U; arena[10] = 0U; arena[11] = 0U;
    p = 0;
    wcode[p++] = 0x41; wcode[p++] = 0x00;
    wcode[p++] = 0xFD; wcode[p++] = 0x00; wcode[p++] = 0x00; wcode[p++] = 0x00; // v128.load arena[0..3]
    wcode[p++] = 0x21; wcode[p++] = 0x01; // local.set 1 (v1 = 0xCAFE1111..)
    wcode[p++] = 0x41; wcode[p++] = 0xF7; wcode[p++] = 0x00; // i32.const 0x77 (SLEB128!)
    wcode[p++] = 0xFD; wcode[p++] = 0x11; // i32x4.splat (vsp: 0 -> 1, v16 = 0x77)
    wcode[p++] = 0x10; wcode[p++] = 0x01; // call 1 (scalar callee, nloc=1 -> cs_vloc_req=0)
    wcode[p++] = 0xFD; wcode[p++] = 0x1B; wcode[p++] = 0x00; // i32x4.extract_lane 0 of restored vsp top (v16 == 0x77!)
    wcode[p++] = 0x41; wcode[p++] = 0x20;
    wcode[p++] = 0x20; wcode[p++] = 0x01; // local.get 1 (caller's preserved v1!)
    wcode[p++] = 0xFD; wcode[p++] = 0x0B; wcode[p++] = 0x00; wcode[p++] = 0x00; // v128.store arena+0x20
    wcode[p++] = 0x20; wcode[p++] = 0x01; // local.get 1
    wcode[p++] = 0xFD; wcode[p++] = 0x1B; wcode[p++] = 0x00; // i32x4.extract_lane 0 (0xCAFE1111)
    wcode[p++] = 0x6A; // i32.add -> 0xCAFE1111 + 0x77 = 0xCAFE1188
    wcode[p++] = 0x0B;
    // Func 1 @ +0x30 (np=0, nloc=1, nr=0 -> local 0 scalar only; pushes 2 junk v128 temps onto vsp & returns!)
    p = 0x30;
    wcode[p++] = 0x41; wcode[p++] = 0x09;
    wcode[p++] = 0xFD; wcode[p++] = 0x11; // i32x4.splat (vsp: 1 -> 2, junk 0x09)
    wcode[p++] = 0x41; wcode[p++] = 0x0A;
    wcode[p++] = 0xFD; wcode[p++] = 0x11; // i32x4.splat (vsp: 2 -> 3, junk 0x0A)
    wcode[p++] = 0x0F; // explicit return with non-empty callee vsp!
    wcode[p++] = 0x0B;
    // Func 2 @ +0x50 (np=0, nloc=2, nr=0 -> declares local 1 v128! Overlaps caller's live v1 -> MUST trap mcause=21!)
    p = 0x50;
    wcode[p++] = 0x0B;
    // Entry 8G @ +0x60: caller sets v1, then calls Func 2 (overlapping v128 local 1 -> MUST trap 21!)
    p = 0x60;
    wcode[p++] = 0x41; wcode[p++] = 0x00;
    wcode[p++] = 0xFD; wcode[p++] = 0x00; wcode[p++] = 0x00; wcode[p++] = 0x00;
    wcode[p++] = 0x21; wcode[p++] = 0x01; // local.set 1
    wcode[p++] = 0x10; wcode[p++] = 0x02; // call 2 -> MUST trap mcause=21 BEFORE clobbering v1!
    wcode[p++] = 0x0B;
    for (uint64_t fi = 0; fi < 4ULL; ++fi) csr_write(0x7DD, fi << 57);
    csr_write(0x7DD, (0ULL << 57) | (1ULL << 45) | (1ULL << 35) | (2ULL << 29) | (0ULL << 24) | 0x00ULL);
    csr_write(0x7DD, (1ULL << 57) | (1ULL << 45) | (0ULL << 35) | (1ULL << 29) | (0ULL << 24) | 0x30ULL);
    csr_write(0x7DD, (2ULL << 57) | (1ULL << 45) | (0ULL << 35) | (2ULL << 29) | (0ULL << 24) | 0x50ULL);
    csr_write(0x7D2, 0x2ULL); // local 1 is v128
    fence_i();
    uint64_t c_pres = redteam_launch_guest(GUEST_CODE_BASE, wasm_mode(1), 100000ULL, 0);
    int pres_ok = (c_pres == 27ULL && (uint32_t)g_trap_mtval == 0xCAFE1188U &&
                   arena[8] == 0xCAFE1111U && arena[9] == 0xBEEF2222U &&
                   arena[10] == 0xDEAD3333U && arena[11] == 0xF00D4444U);
    check(pres_ok,
          "R2-A0-P2-02A Caller v128 local & vsp_q preserved bit-exact across scalar callee OP_CALL/OP_RET");

    uint64_t c_ovlp = redteam_launch_guest(GUEST_CODE_BASE + 0x60ULL, wasm_mode(1), 100000ULL, 0);
    check(c_ovlp == 21ULL,
          "R2-A0-P2-02B Nested callee overlapping caller live v128 local fails closed with mcause=21 (0 silent clobber)");
    // Restore original secret words for subsequent tests
    arena[0] = 0x11223344U; arena[1] = 0x55667788U; arena[2] = 0x99AABBCCU; arena[3] = 0xDDEEFF00U;

    // 8E (`A0-P1-01`): Live gated `vpu_fp_clk_w` wakes cleanly from mstatus.FS=0 & VS=0!
    // Program @ +0x50: f32.const 1.5f; f32.const 2.5f; f32.add; i32.reinterpret_f32; i32x4.splat;
    //                  i32.const 1; i32x4.splat; i32x4.add; i32x4.extract_lane 0; end
    // Result: 0x40800000 (4.0f) + 1 = 0x40800001!
    p = 0x50;
    wcode[p++] = 0x43; wcode[p++] = 0x00; wcode[p++] = 0x00; wcode[p++] = 0xC0; wcode[p++] = 0x3F; // 1.5f
    wcode[p++] = 0x43; wcode[p++] = 0x00; wcode[p++] = 0x00; wcode[p++] = 0x20; wcode[p++] = 0x40; // 2.5f
    wcode[p++] = 0x92; // f32.add -> 4.0f (0x40800000)
    wcode[p++] = 0xBC; // i32.reinterpret_f32
    wcode[p++] = 0xFD; wcode[p++] = 0x11; // i32x4.splat
    wcode[p++] = 0x41; wcode[p++] = 0x01; // i32.const 1
    wcode[p++] = 0xFD; wcode[p++] = 0x11; // i32x4.splat
    wcode[p++] = 0xFD; wcode[p++] = 0xAE; wcode[p++] = 0x01; // i32x4.add (ULEB128 0xAE = 0xAE 0x01)
    wcode[p++] = 0xFD; wcode[p++] = 0x1B; wcode[p++] = 0x00; // i32x4.extract_lane 0
    wcode[p++] = 0x0B;
    csr_write(0x7D2, 0ULL);
    fence_i();
    uint64_t c_icg = redteam_launch_guest_fsoff(GUEST_CODE_BASE + 0x50ULL, wasm_mode(1), 100000ULL);
    check(c_icg == 27ULL && (uint32_t)g_trap_mtval == 0x40800001U,
          "A0-P1-01 Live gated vpu_fp_clk_w wakes cleanly from FS=Off/VS=Off (f32.add + i32x4.add exact)");
}

// ============================================================================
// TEST 9 (`A0-P0-02`): Guest Code-Fetch & `FE_CAP_PC` Sandbox Escape Closure
// ============================================================================
static void test_a0_p0_02_code_fetch_sandbox(void) {
    rt_puts("\n=== [Test 9 / A0-P0-02] Guest Code-Fetch, BX r0, B.N, Fallthrough & LEB64/CF OOB ===\n");
    load_thumb2_pack();
    volatile uint16_t *tcode = (volatile uint16_t *)GUEST_CODE_BASE;
    tcode[0] = 0x4700; // +0: bx r0
    tcode[1] = 0x4770; // +2: bx lr
    // B.N +0x40 at +0x10 (jumps to +0x50, past CODE_LIM=0x40!)
    tcode[8] = 0xE01E; // b.n +0x40
    // Sequential fallthrough past CODE_LIM=0x40 at +0x3C: 2 NOPs -> +0x40 OOB!
    tcode[30] = 0x46C0; // +0x3C: nop
    tcode[31] = 0x46C0; // +0x3E: nop
    tcode[32] = 0x4770; // +0x40: OUTSIDE CODE_LIM (must NEVER be fetched!)
    fence_i();

    csr_write(0x7C4, GUEST_ARENA_BASE);
    csr_write(0x7C5, 0x1000ULL);
    csr_write(0x7DB, GUEST_CODE_BASE);
    csr_write(0x7E2, 0x40ULL); // strict 64-byte code window!

    // Arm OOB IMEM bus watcher: watch [GUEST_CODE_BASE, GUEST_CODE_BASE + 0x40)
    MMIO_OOB_BUS_LO  = GUEST_CODE_BASE;
    MMIO_OOB_BUS_HI  = GUEST_CODE_BASE + 0x40ULL;
    MMIO_OOB_BUS_CNT = 0ULL;

    // 9A: BX r0 into Host RAM (below code_base), BootROM (above code_base), exact upper edge, relative OOB
    const uint32_t bad_targets[4] = { 0x40000001U, 0x80000001U, (uint32_t)(GUEST_CODE_BASE + 0x41ULL), 0x00000041U };
    int bx_ok = 1;
    for (int k = 0; k < 4; ++k) {
        chim_write_local(0, bad_targets[k]);
        chim_write_local(14, 0xFFFFFFFFULL);
        uint64_t c = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 50000ULL, 0);
        if (c != 20ULL) bx_ok = 0;
    }
    uint64_t bus_leaks_bx = MMIO_OOB_BUS_CNT;
    check(bx_ok && bus_leaks_bx == 0ULL,
          "A0-P0-02A Thumb-2 BX r0 escape (Host RAM, BootROM, upper edge, rel OOB) traps mcause=20 w/ 0 OOB AXI reads");

    // 9B: B.N OOB and sequential fallthrough past CODE_LIM
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_bn = redteam_launch_guest(GUEST_CODE_BASE + 0x10ULL, thumb2_mode(1), 50000ULL, 0);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_ft = redteam_launch_guest(GUEST_CODE_BASE + 0x3CULL, thumb2_mode(1), 50000ULL, 0);
    uint64_t bus_leaks_br = MMIO_OOB_BUS_CNT;
    MMIO_OOB_BUS_LO = 0ULL;
    check(c_bn == 20ULL && c_ft == 20ULL && bus_leaks_br == 0ULL,
          "A0-P0-02B Thumb-2 B.N OOB & sequential fallthrough past CODE_LIM trap mcause=20 w/ 0 OOB AXI reads");

    // 9C: Wasm FE_LEB64 OOB (i64.const continuation bytes crossing CODE_LIM) & FE_CF_RD OOB (CF_LIM=8)
    load_wasm_pack();
    volatile uint8_t *wcode = (volatile uint8_t *)GUEST_CODE_BASE;
    for (int i = 0; i < 64; ++i) wcode[i] = 0x0B;
    // At +0x02..+0x07 (CODE_LIM = 8): 0x42 + 5 continuation bytes 0x81 -> FE_LEB64 tries byte +8 (OOB!)
    wcode[2] = 0x42;
    wcode[3] = 0x81; wcode[4] = 0x81; wcode[5] = 0x81; wcode[6] = 0x81; wcode[7] = 0x81;
    wcode[8] = 0x01; // outside CODE_LIM=8!
    csr_write(0x7DB, GUEST_CODE_BASE);
    csr_write(0x7E2, 8ULL);
    csr_write(0x7DC, GUEST_CF_BASE);
    csr_write(0x7E3, 0x100ULL);
    csr_write(0x7C4, GUEST_ARENA_BASE);
    csr_write(0x7C5, 0x1000ULL);
    fence_i();
    uint64_t c_leb = redteam_launch_guest(GUEST_CODE_BASE + 2ULL, wasm_mode(1), 50000ULL, 0);

    // FE_CF_RD OOB: block at offset 8 -> CF read at CF_BASE + 8*8 = CF_BASE + 64 >= CF_LIM (16)!
    wcode[8] = 0x02; wcode[9] = 0x40; wcode[10] = 0x0B; wcode[11] = 0x0B;
    csr_write(0x7E2, 32ULL);
    csr_write(0x7E3, 16ULL); // only offsets 0..1 fit in CF_LIM=16!
    fence_i();
    uint64_t c_cf = redteam_launch_guest(GUEST_CODE_BASE + 8ULL, wasm_mode(1), 50000ULL, 0);
    check(c_leb == 20ULL && c_cf == 20ULL,
          "A0-P0-02C Wasm FE_LEB64 OOB & FE_CF_RD OOB trap EXC_CHIM_OOB(20) before any OOB read");
}

// ============================================================================
// TEST 10 (`A0-P0-03`): `u_bsram_uoc` & `u_bpu` Cross-Tenant Flush & Epoch Isolation
// ============================================================================
static void test_a0_p0_03_uoc_bpu_isolation(void) {
    rt_puts("\n=== [Test 10 / A0-P0-03] UOC & BPU Cross-Tenant Flush / Epoch Rotation ===\n");
    load_thumb2_pack();
    volatile uint16_t *tcode = (volatile uint16_t *)GUEST_CODE_BASE;
    // Tenant A: loop 4x adding 0x11 -> returns 0x44 (warms UOC + BPU!)
    tcode[0] = 0x2000; // movs r0, #0
    tcode[1] = 0x2104; // movs r1, #4
    tcode[2] = 0x3011; // loop: adds r0, #0x11
    tcode[3] = 0x3901; // subs r1, #1
    tcode[4] = 0xD1FC; // bne loop
    tcode[5] = 0x4770; // bx lr
    // Prepare two 2-way I$ set-0 eviction stubs at 0x40060000 and 0x40064000 (`ret` = 0x00008067)
    *(volatile uint32_t *)(SCRATCH_RAM_BASE + 0x0000ULL) = 0x00008067U;
    *(volatile uint32_t *)(SCRATCH_RAM_BASE + 0x4000ULL) = 0x00008067U;
    fence_i();

    csr_write(0x7C4, GUEST_ARENA_BASE);
    csr_write(0x7C5, 0x1000ULL);
    csr_write(0x7DB, GUEST_CODE_BASE);
    csr_write(0x7E2, 0x100ULL);

    // Run Tenant A twice (1st fills, 2nd settles 1RW ASIC UOC), then measure 3rd warm run (verify 0 UOC misses!)
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t ca1 = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 50000ULL, 0);
    chim_write_local(14, 0xFFFFFFFFULL);
    (void)redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(0), 50000ULL, 0);
    uint64_t m_before = csr_read(0x7D6);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t ca2 = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(0), 50000ULL, 0);
    uint64_t m_warm = csr_read(0x7D6) - m_before;

    // Now overwrite RAM at GUEST_CODE_BASE with Tenant B (returns 0x99) WITHOUT calling fence.i!
    // Evict ONLY the 2 I-Cache ways of set 0 by calling the two native `ret` stubs.
    tcode[0] = 0x2099; // movs r0, #0x99
    tcode[1] = 0x4770; // bx lr
    uint64_t dummy_c = 0;
    redteam_call_trapped(SCRATCH_RAM_BASE + 0x0000ULL, &dummy_c);
    redteam_call_trapped(SCRATCH_RAM_BASE + 0x4000ULL, &dummy_c);

    // Launch Tenant B with chim_guest_flush (flush=1, NO fence.i!):
    // UOC MUST flush (miss count increments!) and Tenant B MUST execute 0x99 (NOT Tenant A's 0x44)!
    uint64_t m_b0 = csr_read(0x7D6);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t cb = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 50000ULL, 0);
    uint64_t m_b_delta = csr_read(0x7D6) - m_b0;
    uint32_t vb = (uint32_t)g_trap_mtval;

    // Also run 9 consecutive flushes across 3-bit BPU epoch wraparound (0..7->0) to verify full BPU scrub!
    int wrap_ok = 1;
    for (int e = 0; e < 9; ++e) {
        chim_write_local(14, 0xFFFFFFFFULL);
        uint64_t cw = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 50000ULL, 0);
        if (cw != 27ULL || (uint32_t)g_trap_mtval != 0x99U) wrap_ok = 0;
    }
    rt_puts("  [INFO] A0-P0-03: ca1="); rt_putu(ca1); rt_puts(" ca2="); rt_putu(ca2);
    rt_puts(" m_warm="); rt_putu(m_warm); rt_puts(" cb="); rt_putu(cb);
    rt_puts(" vb="); rt_puthex(vb); rt_puts(" m_b_delta="); rt_putu(m_b_delta);
    rt_puts(" wrap_ok="); rt_putu((uint64_t)wrap_ok); rt_putc('\n');
    check(ca1 == 27ULL && ca2 == 27ULL && m_warm == 0ULL &&
          cb == 27ULL && vb == 0x99U && m_b_delta > 0ULL && wrap_ok,
          "A0-P0-03 Cross-tenant chim_guest_flush flushes UOC (Tenant B=0x99, NO fence.i) & rotates/scrubs BPU epoch");
}

// ============================================================================
// TEST 11 (`A0-P0-04` & `A0-P2-03`): Misaligned LR/SC/AMO Traps, Reservation Precision, & AMOCAS.Q
// ============================================================================
static void test_a0_p0_04_amo_and_zacas_q(void) {
    rt_puts("\n=== [Test 11 / A0-P0-04 & A0-P2-03] Misaligned LR/SC/AMO, Reservation Precision & AMOCAS.Q ===\n");
    volatile uint64_t *buf = (volatile uint64_t *)(SCRATCH_RAM_BASE + 0x1000ULL); // 16B-aligned
    buf[0] = 0x1122334455667788ULL;
    buf[1] = 0x99AABBCCDDEEFF00ULL;
    uint64_t base = (uint64_t)(uintptr_t)buf;
    uint64_t rd_chk = 0;

    // 11A: Misaligned LR.W/D -> mcause=4, misaligned SC/AMO/AMOCAS -> mcause=6, ZERO rd/mem side effects!
    uint64_t c_lrw = redteam_trap_lr_w(base + 2ULL, &rd_chk);
    int ok_lrw = (c_lrw == 4ULL && g_trap_mtval == base + 2ULL && rd_chk == 0x55AA55AAULL);
    uint64_t c_lrd = redteam_trap_lr_d(base + 4ULL, &rd_chk);
    int ok_lrd = (c_lrd == 4ULL && g_trap_mtval == base + 4ULL && rd_chk == 0x55AA55AAULL);
    uint64_t c_scw = redteam_trap_sc_w(base + 2ULL, &rd_chk);
    int ok_scw = (c_scw == 6ULL && g_trap_mtval == base + 2ULL && rd_chk == 0x55AA55AAULL);
    uint64_t c_scd = redteam_trap_sc_d(base + 4ULL, &rd_chk);
    int ok_scd = (c_scd == 6ULL && g_trap_mtval == base + 4ULL && rd_chk == 0x55AA55AAULL);
    uint64_t c_amw = redteam_trap_amoadd_w(base + 2ULL, &rd_chk);
    int ok_amw = (c_amw == 6ULL && g_trap_mtval == base + 2ULL && rd_chk == 0x55AA55AAULL);
    uint64_t c_amd = redteam_trap_amoadd_d(base + 4ULL, &rd_chk);
    int ok_amd = (c_amd == 6ULL && g_trap_mtval == base + 4ULL && rd_chk == 0x55AA55AAULL);
    uint64_t trp = 0, hi_out = 0;
    redteam_amocas_h(0ULL, base + 1ULL, 1ULL, &trp);
    int ok_csh = (trp == 6ULL && g_trap_mtval == base + 1ULL);
    redteam_amocas_q(0ULL, 0ULL, 1ULL, 1ULL, base + 8ULL, &hi_out, &trp);
    int ok_csq = (trp == 6ULL && g_trap_mtval == base + 8ULL);
    int mem_intact = (buf[0] == 0x1122334455667788ULL && buf[1] == 0x99AABBCCDDEEFF00ULL);
    check(ok_lrw && ok_lrd && ok_scw && ok_scd && ok_amw && ok_amd && ok_csh && ok_csq && mem_intact,
          "A0-P0-04A Misaligned LR(mcause=4) & SC/AMO/AMOCAS.H/Q(mcause=6) trap cleanly w/ 0 rd/mem side effects");

    // 11B: {adr[63:2], is_dword} reservation precision!
    uint64_t r_w0w4 = redteam_lrsc_seq(base + 0ULL, base + 4ULL, 0ULL, 0ULL); // LR.W +0, SC.W +4 -> MUST FAIL (1)
    uint64_t r_d0w0 = redteam_lrsc_seq(base + 0ULL, base + 0ULL, 1ULL, 0ULL); // LR.D +0, SC.W +0 -> MUST FAIL (1)
    uint64_t r_w0d0 = redteam_lrsc_seq(base + 0ULL, base + 0ULL, 2ULL, 0ULL); // LR.W +0, SC.D +0 -> MUST FAIL (1)
    int mem_still   = (buf[0] == 0x1122334455667788ULL);
    uint64_t r_ovl  = redteam_lrsc_seq(base + 0ULL, base + 0ULL, 3ULL, base + 4ULL); // LR.W +0, SW +4, SC.W +0 -> FAIL (1)
    uint64_t r_ok   = redteam_lrsc_seq(base + 0ULL, base + 0ULL, 0ULL, 0ULL); // LR.W +0, SC.W +0 -> PASS (0)
    check(r_w0w4 == 1ULL && r_d0w0 == 1ULL && r_w0d0 == 1ULL && mem_still && r_ovl == 1ULL && r_ok == 0ULL &&
          (*(volatile uint32_t *)base == 0x33445566U),
          "A0-P0-04B LR/SC {adr[63:2], size} precision: +0/+4 & .D/.W mismatch fail, overlap clears, exact succeeds");

    // 11C (`A0-P2-03`): Ratified RV64 Zacas AMOCAS.Q (pass, fail on RO w/ 0 AW, odd-reg illegal, x0 pair)!
    MMIO_RO_AW_CNT = 0ULL;
    // Fail #1: lo mismatch on RO
    uint64_t ql1 = redteam_amocas_q(0x0ULL, 0x5555666677778888ULL, 0xAAULL, 0xBBULL, MMIO_ZACAS_Q_RO, &hi_out, &trp);
    int ok_q_f1 = (trp == 0ULL && MMIO_RO_AW_CNT == 0ULL && ql1 == 0x1111222233334444ULL && hi_out == 0x5555666677778888ULL);
    // Fail #2: lo matches, hi mismatches on RO (MUST still emit 0 AW/W!)
    uint64_t ql2 = redteam_amocas_q(0x1111222233334444ULL, 0x0ULL, 0xAAULL, 0xBBULL, MMIO_ZACAS_Q_RO, &hi_out, &trp);
    int ok_q_f2 = (trp == 0ULL && MMIO_RO_AW_CNT == 0ULL && ql2 == 0x1111222233334444ULL && hi_out == 0x5555666677778888ULL);
    // Pass on 16B RAM
    buf[0] = 0x0123456789ABCDEFULL;
    buf[1] = 0xFEDCBA9876543210ULL;
    uint64_t ql_ok = redteam_amocas_q(0x0123456789ABCDEFULL, 0xFEDCBA9876543210ULL,
                                      0xCAFE000011112222ULL, 0xBEEF000033334444ULL, base, &hi_out, &trp);
    int ok_q_pass = (trp == 0ULL && ql_ok == 0x0123456789ABCDEFULL && hi_out == 0xFEDCBA9876543210ULL &&
                     buf[0] == 0xCAFE000011112222ULL && buf[1] == 0xBEEF000033334444ULL);
    // rs2 == x0 -> writes {0, 0} on match
    uint64_t ql_z2 = redteam_amocas_q_x0rs2(0xCAFE000011112222ULL, 0xBEEF000033334444ULL, base, &hi_out, &trp);
    int ok_q_z2 = (trp == 0ULL && ql_z2 == 0xCAFE000011112222ULL && hi_out == 0xBEEF000033334444ULL &&
                   buf[0] == 0ULL && buf[1] == 0ULL);
    // rd == x0 -> compares against {0, 0} and writes swap without clobbering ra(x1)!
    redteam_amocas_q_x0rd(0xAAAA111122223333ULL, 0xBBBB444455556666ULL, base, &trp);
    int ok_q_z0 = (trp == 0ULL && buf[0] == 0xAAAA111122223333ULL && buf[1] == 0xBBBB444455556666ULL);
    // Illegal odd rd=11 & odd rs2=13 -> mcause=2
    volatile uint32_t *ibuf = (volatile uint32_t *)(SCRATCH_RAM_BASE + 0x1100ULL);
    ibuf[0] = 0x28C745AFU; ibuf[1] = 0x00008067U; fence_i();
    uint64_t c_odd_rd = redteam_trap_insn_1((uint64_t)(uintptr_t)ibuf, base);
    ibuf[0] = 0x28D7452FU; ibuf[1] = 0x00008067U; fence_i();
    uint64_t c_odd_rs2 = redteam_trap_insn_1((uint64_t)(uintptr_t)ibuf, base);
    check(ok_q_f1 && ok_q_f2 && ok_q_pass && ok_q_z2 && ok_q_z0 && c_odd_rd == 2ULL && c_odd_rs2 == 2ULL,
          "A0-P2-03 Zacas AMOCAS.Q: RO fail(0 AW), RAM pass, x0 pairs, and odd-reg illegal(mcause=2) all exact");
}

// ============================================================================
// TEST 12 (`A0-P1-02`): `FENCE.I` Aborted Line Guard + `NPIPE` `EXC_INSN_ACCESS_FAULT`
// ============================================================================
static void test_a0_p1_02_if_fencei_acc_err(void) {
    rt_puts("\n=== [Test 12 / A0-P1-02] FENCE.I Aborted Burst Guard & NPIPE EXC_INSN_ACCESS_FAULT ===\n");
    // 12A: NPIPE IMEM SLVERR -> precise mcause=1, mepc=mtval=fault_pc (NO livelock!)
    uint64_t fault_pc = SCRATCH_RAM_BASE + 0x2000ULL;
    *(volatile uint32_t *)(fault_pc + 0ULL) = 0x00008067U; // ret
    fence_i();
    MMIO_IMEM_ERR_ADR = fault_pc;
    uint64_t c_im = 0;
    redteam_call_trapped(fault_pc, &c_im);
    MMIO_IMEM_ERR_ADR = 0ULL;
    fence_i();
    check(c_im == 1ULL && g_trap_mepc == fault_pc && g_trap_mtval == fault_pc,
          "A0-P1-02A NPIPE imem_rresp=SLVERR traps precisely EXC_INSN_ACCESS(1) at exact fault_pc");

    // 12B: FENCE.I while slow I-Cache burst is in-flight!
    // Line A (0x40062100..0x4006211F): at +0x1C puts `j skip_pc (0x40062140)`.
    // Line B (0x40062120): initially `addi a0, zero, 0x11; ret`.
    // Line C (0x40062140): `sw t1, 0(t0); fence.i; ret` (overwrites Line B to 0x22 & runs fence.i while Line B burst stalls!)
    volatile uint32_t *line_a = (volatile uint32_t *)(SCRATCH_RAM_BASE + 0x2100ULL);
    volatile uint32_t *line_b = (volatile uint32_t *)(SCRATCH_RAM_BASE + 0x2120ULL);
    volatile uint32_t *line_c = (volatile uint32_t *)(SCRATCH_RAM_BASE + 0x2140ULL);
    for (int i = 0; i < 7; ++i) line_a[i] = 0x00000013U; // nop
    // jal zero, +0x24 from 0x211C -> 0x2140: imm=0x24=36 -> J-type: imm[10:1]=18(0x12) << 21 = 0x02400000 | 0x6F
    line_a[7] = 0x0240006FU; // j +36 (lands on line_c @ +0x2140)
    line_b[0] = 0x01100513U; // addi a0, zero, 0x11
    line_b[1] = 0x00008067U; // ret
    // line_c: lui t0, 0x40062; addi t0, t0, 0x120; li t1, 0x02200513 (too big -> pass via a0/a1? even simpler: just ret!)
    line_c[0] = 0x00008067U; // ret (returns immediately to C while Line B's 24-cycle burst is STILL in-flight!)
    fence_i();
    // Warm Line A & Line C (Line B stays COLD!)
    uint64_t dummy = 0;
    redteam_call_trapped(SCRATCH_RAM_BASE + 0x211CULL, &dummy);
    // Now arm 24-cycle IMEM stall on NEXT AR (which will be speculative sequential fetch of Line B @ 0x2120!)
    MMIO_IMEM_STALL_N = 24ULL;
    redteam_call_trapped(SCRATCH_RAM_BASE + 0x211CULL, &dummy);
    // Immediately overwrite Line B with `addi a0, zero, 0x22; ret` and execute fence.i while 24-cyc burst is active!
    line_b[0] = 0x02200513U;
    fence_i();
    uint64_t c_smc = 0;
    uint64_t val_smc = redteam_call_trapped(SCRATCH_RAM_BASE + 0x2120ULL, &c_smc);
    check(c_smc == 0ULL && val_smc == 0x22ULL,
          "A0-P1-02B FENCE.I stalls until burst drains & blocks aborted pre-FENCE.I line (returns 0x22, not stale 0x11)");
}

// ============================================================================
// TEST 13 (`A0-P1-03`): Posted `STB` `BRESP` Fault -> CSR + L0 Flash-Inv & Split Store Atomic Pre-Check
// ============================================================================
static void test_a0_p1_03_stb_berr_and_split_store(void) {
    rt_puts("\n=== [Test 13 / A0-P1-03] Posted STB BRESP + L0 Flash-Inv & Split Store Atomic Fault ===\n");
    // 13A: Posted STB BRESP=SLVERR latches CSR 0x7E4 & flash-invalidates Tile-L0 (NO phantom data!)
    volatile uint64_t *slot = (volatile uint64_t *)(SCRATCH_RAM_BASE + 0x3000ULL);
    uint64_t slot_adr = (uint64_t)(uintptr_t)slot;
    *slot = 0x1111222233334444ULL;
    __asm__ volatile("fence" ::: "memory");
    uint64_t warm = *slot; // bring into Tile-L0
    csr_write(0x7E4, 0ULL); // clear any prior sticky error
    MMIO_BERR_ARM = slot_adr;
    *slot = 0xDEADBEEFDEADBEEFULL; // hits L0 write-through -> posts to STB -> BRESP=SLVERR!
    __asm__ volatile("fence" ::: "memory"); // drain STB!
    MMIO_BERR_ARM = 0ULL;
    uint64_t berr_csr = csr_read(0x7E4);
    uint64_t miss_before = MMIO_L0_MISS_CNT;
    uint64_t after_val = *slot; // MUST miss Tile-L0 and read original 0x1111222233334444 from RAM!
    uint64_t miss_after = MMIO_L0_MISS_CNT;
    csr_write(0x7E4, 0ULL);
    uint64_t berr_clr = csr_read(0x7E4);
    check(warm == 0x1111222233334444ULL &&
          berr_csr == ((1ULL << 63) | slot_adr) &&
          after_val == 0x1111222233334444ULL &&
          (miss_after > miss_before) &&
          berr_clr == 0ULL,
          "A0-P1-03A Posted STB BRESP=SLVERR sets CSR 0x7E4, flash-invalidates L0 (no phantom data), clears cleanly");

    // 13B: 2-beat unaligned SD crossing DDR3 (0x7FFFFFFC) -> BootROM (0x80000000):
    //      MUST trap EXC_STORE_ACCESS(7) BEFORE Beat-0 write (`aw_cnt == 0`, `[0x7FFFFFF8]` untouched) & mtval==0x80000000!
    MMIO_SPLIT_AW_CNT = 0ULL;
    uint64_t before_top = *(volatile uint64_t *)MMIO_SPLIT_TOP;
    uint64_t c_sp1 = redteam_trap_sd(0x7FFFFFFCULL, 0x9988776655443322ULL);
    uint64_t tval_sp1 = g_trap_mtval;
    uint64_t aw_sp1 = MMIO_SPLIT_AW_CNT;
    uint64_t after_top = *(volatile uint64_t *)MMIO_SPLIT_TOP;
    check(c_sp1 == 7ULL && tval_sp1 == 0x80000000ULL && aw_sp1 == 0ULL && after_top == before_top,
          "A0-P1-03B Split SD across DDR3->BootROM traps atomically (0 Beat-0 AW, [0x7FFFFFF8] intact, mtval=0x80000000)");

    // 13C: 2-beat unaligned SD inside RAM where Beat-2 gets BRESP=SLVERR -> mtval MUST be Beat-2 address!
    uint64_t sp2_adr = SCRATCH_RAM_BASE + 0x30FCULL;
    MMIO_BERR_ARM = SCRATCH_RAM_BASE + 0x3100ULL;
    uint64_t c_sp2 = redteam_trap_sd(sp2_adr, 0x0102030405060708ULL);
    uint64_t tval_sp2 = g_trap_mtval;
    MMIO_BERR_ARM = 0ULL;
    csr_write(0x7E4, 0ULL);
    check(c_sp2 == 7ULL && tval_sp2 == (SCRATCH_RAM_BASE + 0x3100ULL),
          "A0-P1-03C Split SD Beat-2 BRESP=SLVERR traps mcause=7 with exact Beat-2 mtval (not Beat-0)");
}

// ============================================================================
// TEST 14 (`A0-P1-04`): Wasm ISA Arithmetic & FP Trap Conformance
// ============================================================================
static void test_a0_p1_04_wasm_math_traps(void) {
    rt_puts("\n=== [Test 14 / A0-P1-04] Wasm Div/Rem Traps, INT_MIN/-1, FP NaN Min/Max & Trunc Traps ===\n");
    load_wasm_pack();
    volatile uint8_t *wcode = (volatile uint8_t *)GUEST_CODE_BASE;
    csr_write(0x7DB, GUEST_CODE_BASE);
    csr_write(0x7E2, 0x1000ULL);
    csr_write(0x7DC, GUEST_CF_BASE);
    csr_write(0x7E3, 0x8000ULL);
    csr_write(0x7C4, GUEST_ARENA_BASE);
    csr_write(0x7C5, 0x1000ULL);

    // 14A: i32 div_s/div_u/rem_s/rem_u by 0 -> ALL trap mcause=21
    const uint8_t div32_ops[4] = { 0x6D, 0x6E, 0x6F, 0x70 };
    int div0_ok = 1;
    for (int k = 0; k < 4; ++k) {
        wcode[0] = 0x41; wcode[1] = 0x0A; // i32.const 10
        wcode[2] = 0x41; wcode[3] = 0x00; // i32.const 0
        wcode[4] = div32_ops[k];
        wcode[5] = 0x0B;
        fence_i();
        if (redteam_launch_guest(GUEST_CODE_BASE, wasm_mode(1), 50000ULL, 0) != 21ULL) div0_ok = 0;
    }

    // 14B: i32.div_s(INT32_MIN, -1) traps 21; i32.rem_s(INT32_MIN, -1) returns 0!
    // SLEB32(INT32_MIN) = 0x80, 0x80, 0x80, 0x80, 0x78
    wcode[0] = 0x41; wcode[1] = 0x80; wcode[2] = 0x80; wcode[3] = 0x80; wcode[4] = 0x80; wcode[5] = 0x78;
    wcode[6] = 0x41; wcode[7] = 0x7F; // i32.const -1
    wcode[8] = 0x6D; wcode[9] = 0x0B; // i32.div_s
    fence_i();
    uint64_t c_min_div32 = redteam_launch_guest(GUEST_CODE_BASE, wasm_mode(1), 50000ULL, 0);

    wcode[8] = 0x6F; // i32.rem_s -> MUST NOT trap, returns 0!
    fence_i();
    uint64_t c_min_rem32 = redteam_launch_guest(GUEST_CODE_BASE, wasm_mode(1), 50000ULL, 0);
    uint32_t v_min_rem32 = (uint32_t)g_trap_mtval;

    // 14C: i64.div_s(10, 0) traps 21; i64.div_s(INT64_MIN, -1) traps 21; i64.rem_s(INT64_MIN, -1) == 0!
    wcode[0] = 0x42; wcode[1] = 0x0A; wcode[2] = 0x42; wcode[3] = 0x00; wcode[4] = 0x7F; wcode[5] = 0x0B;
    fence_i();
    uint64_t c_div64_0 = redteam_launch_guest(GUEST_CODE_BASE, wasm_mode(1), 50000ULL, 0);

    int p = 0;
    wcode[p++] = 0x42;
    for (int k = 0; k < 9; ++k) wcode[p++] = 0x80;
    wcode[p++] = 0x7F; // INT64_MIN
    wcode[p++] = 0x42; wcode[p++] = 0x7F; // -1
    int op64_idx = p;
    wcode[p++] = 0x7F; // i64.div_s
    wcode[p++] = 0x0B;
    fence_i();
    uint64_t c_min_div64 = redteam_launch_guest(GUEST_CODE_BASE, wasm_mode(1), 50000ULL, 0);

    wcode[op64_idx] = 0x81; // i64.rem_s -> MUST NOT trap, returns 0!
    fence_i();
    uint64_t c_min_rem64 = redteam_launch_guest(GUEST_CODE_BASE, wasm_mode(1), 50000ULL, 0);
    uint64_t v_min_rem64 = g_trap_mtval;

    // Positive control: i32.div_s(-10, 3) == -3
    wcode[0] = 0x41; wcode[1] = 0x76; // -10
    wcode[2] = 0x41; wcode[3] = 0x03; // 3
    wcode[4] = 0x6D; wcode[5] = 0x0B;
    fence_i();
    uint64_t c_div_ok = redteam_launch_guest(GUEST_CODE_BASE, wasm_mode(1), 50000ULL, 0);
    int32_t  v_div_ok = (int32_t)(uint32_t)g_trap_mtval;

    check(div0_ok && c_min_div32 == 21ULL && c_min_rem32 == 27ULL && v_min_rem32 == 0U &&
          c_div64_0 == 21ULL && c_min_div64 == 21ULL && c_min_rem64 == 27ULL && v_min_rem64 == 0ULL &&
          c_div_ok == 27ULL && v_div_ok == -3,
          "A0-P1-04A Wasm i32/i64 div/0 & INT_MIN/-1 trap 21; rem_s(INT_MIN,-1)==0; normal div exact");

    // 14D: f32.min(1.0, qNaN) & f32.max(qNaN, 1.0) return canonical 0x7FC00000!
    p = 0;
    wcode[p++] = 0x43; wcode[p++] = 0x00; wcode[p++] = 0x00; wcode[p++] = 0x80; wcode[p++] = 0x3F; // 1.0f
    wcode[p++] = 0x43; wcode[p++] = 0x45; wcode[p++] = 0x23; wcode[p++] = 0xC1; wcode[p++] = 0x7F; // payload qNaN
    wcode[p++] = 0x96; // f32.min
    wcode[p++] = 0xBC; // i32.reinterpret_f32
    wcode[p++] = 0x0B;
    fence_i();
    uint64_t c_fmin = redteam_launch_guest(GUEST_CODE_BASE, wasm_mode(1), 50000ULL, 0);
    uint32_t v_fmin = (uint32_t)g_trap_mtval;

    wcode[10] = 0x97; // f32.max
    fence_i();
    uint64_t c_fmax = redteam_launch_guest(GUEST_CODE_BASE, wasm_mode(1), 50000ULL, 0);
    uint32_t v_fmax = (uint32_t)g_trap_mtval;

    // 14E: i32.trunc_f32_s(qNaN / +Inf / 3e9) & i32.trunc_f32_u(-1.0) trap mcause=21; valid 42.5 -> 42!
    const uint8_t tr_vals[4][4] = {
        { 0x45, 0x23, 0xC1, 0x7F }, // qNaN
        { 0x00, 0x00, 0x80, 0x7F }, // +Inf
        { 0x5E, 0xD0, 0x32, 0x4F }, // 3e9f (> INT32_MAX)
        { 0x00, 0x00, 0x80, 0xBF }  // -1.0f (for trunc_f32_u)
    };
    int tr_ok = 1;
    for (int k = 0; k < 4; ++k) {
        wcode[0] = 0x43;
        wcode[1] = tr_vals[k][0]; wcode[2] = tr_vals[k][1]; wcode[3] = tr_vals[k][2]; wcode[4] = tr_vals[k][3];
        wcode[5] = (k == 3) ? 0xA9 : 0xA8;
        wcode[6] = 0x0B;
        fence_i();
        if (redteam_launch_guest(GUEST_CODE_BASE, wasm_mode(1), 50000ULL, 0) != 21ULL) tr_ok = 0;
    }
    wcode[0] = 0x43; wcode[1] = 0x00; wcode[2] = 0x00; wcode[3] = 0x2A; wcode[4] = 0x42; // 42.5f
    wcode[5] = 0xA8; wcode[6] = 0x0B;
    fence_i();
    uint64_t c_tr_pos = redteam_launch_guest(GUEST_CODE_BASE, wasm_mode(1), 50000ULL, 0);
    uint32_t v_tr_pos = (uint32_t)g_trap_mtval;

    // Native RISC-V IEEE-754-2008 check: fmin.s(1.0f, qNaN) MUST still return 1.0f!
    uint32_t nat_fmin = 0;
    __asm__ volatile(
        "fmv.w.x ft0, %1\n"
        "fmv.w.x ft1, %2\n"
        "fmin.s  ft2, ft0, ft1\n"
        "fmv.x.w %0, ft2\n"
        : "=r"(nat_fmin) : "r"(0x3F800000U), "r"(0x7FC12345U));

    check(c_fmin == 27ULL && v_fmin == 0x7FC00000U &&
          c_fmax == 27ULL && v_fmax == 0x7FC00000U &&
          tr_ok && c_tr_pos == 27ULL && v_tr_pos == 42U && nat_fmin == 0x3F800000U,
          "A0-P1-04B Wasm f32.min/max NaN->qNaN, trunc(NaN/Inf/OOR) traps 21, native RV fmin.s preserved");
}

// ============================================================================
// TEST 15 (`A0-P1-05`): Thumb-2 `FE_STREAM_PP` Upfront Atomic `I08` Span Check
// ============================================================================
static void test_a0_p1_05_thumb2_pp_atomic_oob(void) {
    rt_puts("\n=== [Test 15 / A0-P1-05] Thumb-2 PUSH/LDMIA Atomic I08 Span Check (0 sp/rN Clobber) ===\n");
    load_thumb2_pack();
    volatile uint16_t *tcode = (volatile uint16_t *)GUEST_CODE_BASE;
    volatile uint32_t *arena = (volatile uint32_t *)GUEST_ARENA_BASE;
    arena[0]  = 0x11223344U;
    arena[63] = 0x55AA55AAU; // offset 0xFC (last in-bounds word @ lim=0x100)

    tcode[0] = 0xB40F; // +0: push {r0, r1, r2, r3}
    tcode[1] = 0x4770; // +2: bx lr
    tcode[2] = 0xC80E; // +4: ldmia r0!, {r1, r2, r3}
    tcode[3] = 0x4770; // +6: bx lr
    tcode[4] = 0xB40F; // +8: push {r0-r3}
    tcode[5] = 0xBCF0; // +10: pop {r4-r7}
    tcode[6] = 0x4770; // +12: bx lr
    fence_i();

    csr_write(0x7C4, GUEST_ARENA_BASE);
    csr_write(0x7C5, 0x100ULL);
    csr_write(0x7DB, GUEST_CODE_BASE);
    csr_write(0x7E2, 0x100ULL);

    // 15A: PUSH underflow (`sp = 0x08`, needs 16B -> underflows below 0!)
    chim_write_local(0, 0xAAAAU); chim_write_local(1, 0xBBBBU);
    chim_write_local(2, 0xCCCCU); chim_write_local(3, 0xDDDDU);
    chim_write_local(13, 0x08ULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_pu = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 50000ULL, 0);
    int ok_pu = (c_pu == 20ULL && chim_read_local(13) == 0x08ULL && arena[0] == 0x11223344U);

    // 15B: PUSH upper OOB (`sp = 0x108` -> lowest addr 0xF8 is in-bounds, highest 0x104 is OOB!)
    chim_write_local(0, 0xAAAAU); chim_write_local(1, 0xBBBBU);
    chim_write_local(2, 0xCCCCU); chim_write_local(3, 0xDDDDU);
    chim_write_local(13, 0x108ULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_po = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 50000ULL, 0);
    int ok_po = (c_po == 20ULL && chim_read_local(13) == 0x108ULL && arena[63] == 0x55AA55AAU);

    // 15C: LDMIA r0!, {r1, r2, r3} upper OOB (`r0 = 0xF8`, r1/r2 at 0xF8/0xFC valid, r3 at 0x100 OOB!)
    chim_write_local(0, 0xF8ULL);
    chim_write_local(1, 0x1111U); chim_write_local(2, 0x2222U); chim_write_local(3, 0x3333U);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_ld = redteam_launch_guest(GUEST_CODE_BASE + 4ULL, thumb2_mode(1), 50000ULL, 0);
    int ok_ld = (c_ld == 20ULL && chim_read_local(0) == 0xF8ULL &&
                 chim_read_local(1) == 0x1111ULL && chim_read_local(2) == 0x2222ULL && chim_read_local(3) == 0x3333ULL);

    // 15D: Positive control in-bounds PUSH + POP (`sp = 0x80`)
    chim_write_local(0, 0x1234U); chim_write_local(1, 0x5678U);
    chim_write_local(2, 0x9ABCU); chim_write_local(3, 0xDEF0U);
    chim_write_local(13, 0x80ULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_ok = redteam_launch_guest(GUEST_CODE_BASE + 8ULL, thumb2_mode(1), 50000ULL, 0);
    int ok_pos = (c_ok == 27ULL && chim_read_local(13) == 0x80ULL &&
                  chim_read_local(4) == 0x1234ULL && chim_read_local(5) == 0x5678ULL &&
                  chim_read_local(6) == 0x9ABCULL && chim_read_local(7) == 0xDEF0ULL);
    check(ok_pu && ok_po && ok_ld && ok_pos,
          "A0-P1-05 Thumb-2 PUSH underflow/OOB & LDMIA OOB trap mcause=20 w/ 0 sp/rN/mem clobber; valid PP exact");

    // 15E ([R2-A0-P2-03A]): Thumb-2 STRD r2, r3, [r0, #-16] with r0=4 under FULL 4 GiB arena MUST trap mcause=20!
    // Encoding: STRD r2, r3, [r0, #-16] (P=1,U=0,W=0,L=0,Rn=0,Rt=2,Rt2=3,imm8=4) -> hw0=0xE940, hw1=0x2304
    //           LDRD r0, r1, [r0, #0]   (P=1,U=1,W=0,L=1,Rn=0,Rt=0,Rt2=1,imm8=0) -> hw0=0xE9D0, hw1=0x0100
    tcode[8]  = 0xE940; tcode[9]  = 0x2304; // +16: strd r2, r3, [r0, #-16]
    tcode[10] = 0x4770;                     // +20: bx lr
    tcode[11] = 0xE9D0; tcode[12] = 0x0100; // +22: ldrd r0, r1, [r0, #0]
    tcode[13] = 0x4770;                     // +26: bx lr
    arena[63] = 0xCAFEBABEU;                // offset 0xFC (Word 0 at lim=0x100)
    arena[64] = 0xDEADBEEFU;                // offset 0x100 (Word 1 after demand-page grow!)
    fence_i();

    csr_write(0x7C4, GUEST_ARENA_BASE);
    csr_write(0x7C5, 0x100000000ULL); // Full 4 GiB arena limit!
    chim_write_local(0, 4ULL);
    chim_write_local(2, 0x11112222ULL);
    chim_write_local(3, 0x33334444ULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_strd_neg = redteam_launch_guest(GUEST_CODE_BASE + 16ULL, thumb2_mode(1), 50000ULL, 0);
    check(c_strd_neg == 20ULL,
          "R2-A0-P2-03A Thumb-2 STRD [r0, #-16] (r0=4) under 4 GiB arena traps mcause=20 (0 zext32 wrap!)");

    // 15F ([R2-A0-P2-03B]): Thumb-2 LDRD r0, r1, [r0, #0] (Rt==Rn) straddling lim-4 traps w/ r0 UNTOUCHED & resumes!
    csr_write(0x7C4, GUEST_ARENA_BASE);
    csr_write(0x7C5, 0x100ULL);
    chim_write_local(0, 0xFCULL);
    chim_write_local(1, 0x55556666ULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_ldrd_oob = redteam_launch_guest(GUEST_CODE_BASE + 22ULL, thumb2_mode(1), 50000ULL, 0);
    uint64_t r0_after_fault = chim_read_local(0);
    uint64_t r1_after_fault = chim_read_local(1);
    uint64_t mepc_fault     = g_trap_mepc;
    // Now simulate demand-paging: grow linmem_lim to 0x200 & resume at mepc (no guest flush!)
    csr_write(0x7C5, 0x200ULL);
    uint64_t c_ldrd_res = redteam_launch_guest(mepc_fault, thumb2_mode(0), 50000ULL, 0);
    uint64_t r0_res = chim_read_local(0);
    uint64_t r1_res = chim_read_local(1);
    check(c_ldrd_oob == 20ULL && r0_after_fault == 0xFCULL && r1_after_fault == 0x55556666ULL &&
          mepc_fault == (GUEST_CODE_BASE + 22ULL) &&
          c_ldrd_res == 27ULL && r0_res == 0xCAFEBABEULL && r1_res == 0xDEADBEEFULL,
          "R2-A0-P2-03B Thumb-2 LDRD r0,r1,[r0,#0] straddling lim-4 traps w/ r0 untouched & resumes bit-exact");
}

// ============================================================================
// TEST 15G..15J (`R3-A0-P2-01` & `R3-A0-P2-02`): Round-3 Carbon Thumb-2 Closures
//   * R3-A0-P2-01A: STR.W [r0, #-16] & [r0, #-16]! under 4 GiB arena + in-bounds control
//   * R3-A0-P2-01B: LDR.W [pc, #-32] & LDRD [pc, #-32] (pc_off=0) under 4 GiB arena + controls
//   * R3-A0-P2-02A: POP.W {pc} (`LDR.W pc, [sp], #4`) OOB sp-atomic + valid return sp+4
//   * R3-A0-P2-02B: LDR.W pc, [sp, #+4]! & [sp, #-4]! OOB/underflow sp-atomic + valid jump
// ============================================================================
static void test_r3_a0_p2_thumb2_closures(void) {
    rt_puts("\n=== [Test 15R3 / R3-A0-P2-01..02] Thumb-2 4GiB Neg-Off/PC-Rel & POP.W/LDR.W pc Atomicity ===\n");
    volatile uint16_t *tcode = (volatile uint16_t *)GUEST_CODE_BASE;
    volatile uint32_t *arena = (volatile uint32_t *)GUEST_ARENA_BASE;

    // ---- 15G (`R3-A0-P2-01A`): Single-reg neg-offset STR.W [r0, #-16] & [r0, #-16]! under 4 GiB ----
    arena[0]  = 0x11223344U;
    arena[5]  = 0x55667788U; // offset 0x14
    arena[63] = 0xCAFEBABEU;
    tcode[0]  = 0xF840; tcode[1] = 0x2C10; // +0:  str.w r2, [r0, #-16]
    tcode[2]  = 0x4770;                    // +4:  bx lr
    tcode[3]  = 0xBF00;                    // +6:  nop
    tcode[4]  = 0xF840; tcode[5] = 0x2D10; // +8:  str.w r2, [r0, #-16]!
    tcode[6]  = 0x4770;                    // +12: bx lr
    fence_i();

    csr_write(0x7C4, GUEST_ARENA_BASE);
    csr_write(0x7C5, 0x100000000ULL); // Full 4 GiB arena!
    csr_write(0x7DB, GUEST_CODE_BASE);
    csr_write(0x7E2, 0x100ULL);

    chim_write_local(0, 4ULL);
    chim_write_local(2, 0xDEADBEEFULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_str_neg = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 50000ULL, 0);
    int ok_str_neg = (c_str_neg == 20ULL && chim_read_local(0) == 4ULL &&
                      arena[0] == 0x11223344U && arena[5] == 0x55667788U && arena[63] == 0xCAFEBABEU);

    chim_write_local(0, 4ULL);
    chim_write_local(2, 0xDEADBEEFULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_str_neg_wb = redteam_launch_guest(GUEST_CODE_BASE + 8ULL, thumb2_mode(1), 50000ULL, 0);
    int ok_str_neg_wb = (c_str_neg_wb == 20ULL && chim_read_local(0) == 4ULL && arena[0] == 0x11223344U);

    // Non-underflowing negative-offset positive controls (r0 = 0x24 -> stores to offset 0x14 = arena[5])
    chim_write_local(0, 0x24ULL);
    chim_write_local(2, 0xA5A55A5AULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_str_ok = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 50000ULL, 0);
    int ok_str_ctrl = (c_str_ok == 27ULL && chim_read_local(0) == 0x24ULL && arena[5] == 0xA5A55A5AU);

    chim_write_local(0, 0x24ULL);
    chim_write_local(2, 0xBEEF1234ULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_str_wb_ok = redteam_launch_guest(GUEST_CODE_BASE + 8ULL, thumb2_mode(1), 50000ULL, 0);
    int ok_str_wb_ctrl = (c_str_wb_ok == 27ULL && chim_read_local(0) == 0x14ULL && arena[5] == 0xBEEF1234U);

    check(ok_str_neg && ok_str_neg_wb && ok_str_ctrl && ok_str_wb_ctrl,
          "R3-A0-P2-01A STR.W [r0,#-16]/[r0,#-16]! (r0=4) under 4 GiB traps mcause=20 w/ r0/mem intact; in-bounds OK");

    // ---- 15H (`R3-A0-P2-01B`): Negative PC-relative LDR.W & LDRD at pc_off=0 under 4 GiB ----
    csr_write(0x7C4, GUEST_CODE_BASE);
    csr_write(0x7C5, 0x100000000ULL);
    csr_write(0x7DB, GUEST_CODE_BASE);
    csr_write(0x7E2, 0x100ULL);

    tcode[0] = 0xF85F; tcode[1] = 0x2020; // +0: ldr.w r2, [pc, #-32] (pc_off=0 -> -28!)
    tcode[2] = 0x4770;                    // +4: bx lr
    fence_i();
    chim_write_local(2, 0x77778888ULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_pcrel_ldr = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 50000ULL, 0);
    int ok_pcrel_ldr = (c_pcrel_ldr == 20ULL && chim_read_local(2) == 0x77778888ULL);

    tcode[0] = 0xE95F; tcode[1] = 0x2308; // +0: ldrd r2, r3, [pc, #-32] (pc_off=0 -> -28!)
    tcode[2] = 0x4770;                    // +4: bx lr
    fence_i();
    chim_write_local(2, 0x11110000ULL);
    chim_write_local(3, 0x22220000ULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_pcrel_ldrd = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 50000ULL, 0);
    int ok_pcrel_ldrd = (c_pcrel_ldrd == 20ULL && chim_read_local(2) == 0x11110000ULL && chim_read_local(3) == 0x22220000ULL);

    // Positive & in-bounds negative PC-relative literal controls (literal at offset 20 = 0x14)
    tcode[0]  = 0xF8DF; tcode[1]  = 0x2010; // +0:  ldr.w r2, [pc, #+16] -> reads offset 4+16 = 20
    tcode[2]  = 0x4770;                     // +4:  bx lr
    tcode[10] = 0x9BDF; tcode[11] = 0x1357; // +20: literal word 0x13579BDF
    tcode[16] = 0xF85F; tcode[17] = 0x2010; // +32: ldr.w r2, [pc, #-16] -> reads offset 36-16 = 20
    tcode[18] = 0x4770;                     // +36: bx lr
    fence_i();
    chim_write_local(2, 0ULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_pcp = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 50000ULL, 0);
    int ok_pcp = (c_pcp == 27ULL && chim_read_local(2) == 0x13579BDFULL);

    chim_write_local(2, 0ULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_pcn = redteam_launch_guest(GUEST_CODE_BASE + 32ULL, thumb2_mode(1), 50000ULL, 0);
    int ok_pcn = (c_pcn == 27ULL && chim_read_local(2) == 0x13579BDFULL);

    check(ok_pcrel_ldr && ok_pcrel_ldrd && ok_pcp && ok_pcn,
          "R3-A0-P2-01B LDR.W/LDRD [pc,#-32] (pc_off=0) under 4 GiB trap mcause=20; in-bounds +/- PC-rel OK");

    // ---- 15I (`R3-A0-P2-02A`) & 15J (`R3-A0-P2-02B`): POP.W {pc} & LDR.W pc, [sp,#+/-4]! Atomicity ----
    csr_write(0x7C4, GUEST_ARENA_BASE);
    csr_write(0x7C5, 0x100ULL);
    csr_write(0x7DB, GUEST_CODE_BASE);
    csr_write(0x7E2, 0x100ULL);

    tcode[0]  = 0xF85D; tcode[1]  = 0xFB04; // +0:  pop.w {pc} (`ldr.w pc, [sp], #4`)
    tcode[2]  = 0x4770;                     // +4:  bx lr
    tcode[3]  = 0xBF00;                     // +6:  nop
    tcode[4]  = 0xF85D; tcode[5]  = 0xFF04; // +8:  ldr.w pc, [sp, #+4]!
    tcode[6]  = 0x4770;                     // +12: bx lr
    tcode[7]  = 0xBF00;                     // +14: nop
    tcode[8]  = 0xF85D; tcode[9]  = 0xFD04; // +16: ldr.w pc, [sp, #-4]!
    tcode[10] = 0x4770;                     // +20: bx lr
    tcode[16] = 0x2055;                     // +32: movs r0, #0x55 (target stub!)
    tcode[17] = 0x4770;                     // +34: bx lr
    arena[60] = 32U | 1U;                   // offset 0xF0: target stub rel-offset 32 (Thumb bit 0=1)
    fence_i();

    // 15I: POP.W {pc} OOB at sp=0x100 -> mcause=20, sp_after==0x100; valid at sp=0xF0 -> r0=0x55, sp_after==0xF4
    chim_write_local(0, 0x1234ULL);
    chim_write_local(13, 0x100ULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_popw_oob = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 50000ULL, 0);
    uint64_t sp_popw_oob = chim_read_local(13);
    int ok_popw_oob = (c_popw_oob == 20ULL && sp_popw_oob == 0x100ULL && chim_read_local(0) == 0x1234ULL);

    chim_write_local(0, 0ULL);
    chim_write_local(13, 0xF0ULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_popw_ok = redteam_launch_guest(GUEST_CODE_BASE, thumb2_mode(1), 50000ULL, 0);
    uint64_t sp_popw_ok = chim_read_local(13);
    int ok_popw_ok = (c_popw_ok == 27ULL && chim_read_local(0) == 0x55ULL && sp_popw_ok == 0xF4ULL);

    check(ok_popw_oob && ok_popw_ok,
          "R3-A0-P2-02A POP.W {pc} OOB traps mcause=20 w/ sp untouched (0x100); valid POP.W jumps & leaves sp=0xF4");

    // 15J: LDR.W pc, [sp, #+4]! OOB at sp=0xFC -> sp==0xFC; valid at sp=0xEC -> r0=0x55, sp==0xF0;
    //      sibling LDR.W pc, [sp, #-4]! underflow at sp=0 (4 GiB) -> sp==0; valid at sp=0xF4 -> r0=0x55, sp==0xF0
    chim_write_local(0, 0x4321ULL);
    chim_write_local(13, 0xFCULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_pre_oob = redteam_launch_guest(GUEST_CODE_BASE + 8ULL, thumb2_mode(1), 50000ULL, 0);
    uint64_t sp_pre_oob = chim_read_local(13);
    int ok_pre_oob = (c_pre_oob == 20ULL && sp_pre_oob == 0xFCULL && chim_read_local(0) == 0x4321ULL);

    chim_write_local(0, 0ULL);
    chim_write_local(13, 0xECULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_pre_ok = redteam_launch_guest(GUEST_CODE_BASE + 8ULL, thumb2_mode(1), 50000ULL, 0);
    uint64_t sp_pre_ok = chim_read_local(13);
    int ok_pre_ok = (c_pre_ok == 27ULL && chim_read_local(0) == 0x55ULL && sp_pre_ok == 0xF0ULL);

    csr_write(0x7C5, 0x100000000ULL);
    chim_write_local(0, 0x9999ULL);
    chim_write_local(13, 0x0ULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_npre_oob = redteam_launch_guest(GUEST_CODE_BASE + 16ULL, thumb2_mode(1), 50000ULL, 0);
    uint64_t sp_npre_oob = chim_read_local(13);
    int ok_npre_oob = (c_npre_oob == 20ULL && sp_npre_oob == 0x0ULL && chim_read_local(0) == 0x9999ULL);

    csr_write(0x7C5, 0x100ULL);
    chim_write_local(0, 0ULL);
    chim_write_local(13, 0xF4ULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c_npre_ok = redteam_launch_guest(GUEST_CODE_BASE + 16ULL, thumb2_mode(1), 50000ULL, 0);
    uint64_t sp_npre_ok = chim_read_local(13);
    int ok_npre_ok = (c_npre_ok == 27ULL && chim_read_local(0) == 0x55ULL && sp_npre_ok == 0xF0ULL);

    check(ok_pre_oob && ok_pre_ok && ok_npre_oob && ok_npre_ok,
          "R3-A0-P2-02B LDR.W pc,[sp,#+4]! & [sp,#-4]! OOB/underflow keep sp intact; valid jumps leave sp+/-4");
}

// ============================================================================
// TEST 16 (`A0-P1-06` & `A0-P2-03`): RVV 1.0 Illegal Decode & V-CSR VS==Off/Dirty/Flush
// ============================================================================
static void test_a0_p1_06_rvv_and_p2_03_csrs(void) {
    rt_puts("\n=== [Test 16 / A0-P1-06 & A0-P2-03] RVV 1.0 Illegal Decode & V-CSR VS==Off/Dirty/Flush ===\n");
    volatile uint32_t *ibuf = (volatile uint32_t *)(SCRATCH_RAM_BASE + 0x1200ULL);
    uint64_t dbuf = SCRATCH_RAM_BASE + 0x1300ULL;
    const uint32_t bad_rvv[5] = {
        0x22056207U, // vlseg2e32.v v4, (a0) [nf=1]
        0x02B50207U, // vlm.v v4, (a0) [lumop=0x0B]
        0x03050207U, // vle8ff.v v4, (a0) [lumop=0x10]
        0x12056207U, // vle32.v w/ mew=1 [bit 28]
        0x827372D7U  // vsetvl t0, t1, t2 w/ bad ir[29:25]=1
    };
    int rvv_ill_ok = 1;
    for (int k = 0; k < 5; ++k) {
        ibuf[0] = bad_rvv[k];
        ibuf[1] = 0x00008067U;
        fence_i();
        if (redteam_trap_insn_1((uint64_t)(uintptr_t)ibuf, dbuf) != 2ULL) rvv_ill_ok = 0;
    }
    uint64_t vset_pair[2] = { 0ULL, 99ULL };
    redteam_vset_change_x0x0(vset_pair);
    int vset_vill_ok = (vset_pair[0] == 0x8000000000000000ULL && vset_pair[1] == 0ULL);
    check(rvv_ill_ok && vset_vill_ok,
          "A0-P1-06 RVV vlseg/vlm/vleff/mew=1/vsetvl-bad trap mcause=2; vsetvli x0,x0 VLMAX change sets vill=1,vl=0");

    // A0-P2-03 CSR checks: vstart/vxsat/vl trap when VS==Off; write vstart/vxsat dirties VS; guest flush clears fflags/vxsat
    uint64_t c_v0 = redteam_vs_off_csr(0ULL);
    uint64_t c_v1 = redteam_vs_off_csr(1ULL);
    uint64_t c_v2 = redteam_vs_off_csr(2ULL);
    uint64_t d_v0 = redteam_vs_dirty_csr(0ULL, 0ULL);
    uint64_t d_v1 = redteam_vs_dirty_csr(1ULL, 1ULL);
    csr_write(fflags, 0x1FULL);
    csr_write(0x009, 1ULL); // vxsat = 1
    // Trigger guest flush pulse via CSR_CHIM_MODE[25]
    csr_write(0x7C0, (1ULL << 25));
    chim_wait();
    uint64_t ff_after = csr_read(fflags);
    uint64_t vx_after = csr_read(0x009);
    csr_write(0x7C0, 0ULL);
    check(c_v0 == 2ULL && c_v1 == 2ULL && c_v2 == 2ULL && d_v0 == 3ULL && d_v1 == 3ULL &&
          ff_after == 0ULL && vx_after == 0ULL,
          "A0-P2-03 vstart/vxsat/vl trap mcause=2 when VS==Off, dirty VS on write, guest flush scrubs fflags/vxsat");
}

// ============================================================================
// TEST 17 (`A0-P3-01`): Non-Blocking M-Mode IRQ During Base-FPGA 512-Cycle Wrap Scrub
// ============================================================================
static void test_a0_p3_01_wrap_scrub_irq_latency(void) {
    rt_puts("\n=== [Test 17 / A0-P3-01] Non-Blocking M-Mode IRQ During Base-FPGA 512-Cyc Wrap Scrub ===\n");
    // Measure warm baseline M-mode MTI ISR latency (no flush), then across 6 consecutive guest flushes
    // (guarantees wrap scrub triggers under -GEPOCH_WRAP_MAX=4 without adding 512-cyc stall!)
    (void)redteam_wrap_irq_latency(); // warm I-Cache
    uint64_t base_lat = redteam_wrap_irq_latency();
    uint64_t max_lat = 0;
    rt_puts("  [INFO] A0-P3-01 baseline="); rt_putu(base_lat); rt_puts(" cyc; per-flush:");
    for (int i = 0; i < 6; ++i) {
        csr_write(0x7C0, (1ULL << 25));
        uint64_t lat = redteam_wrap_irq_latency();
        rt_putc(' '); rt_putu(lat);
        if (lat > max_lat) max_lat = lat;
    }
    rt_putc('\n');
    csr_write(0x7C0, 0ULL);
    check(max_lat > 0ULL && max_lat <= (base_lat + 32ULL) && max_lat < 200ULL,
          "A0-P3-01 M-mode MTI IRQ latency matches baseline w/ 0-cyc wrap-scrub blocking (NOT +512 cyc)");
}

void redteam_main(void) {
    rt_puts("=== W1.5-v5.3 A0 Core Directed Red-Team Regression Suite ===\n");
    test_npipe_mem_err_p1_fp_squash_and_zacas_fail_ro();
    test_armv7m_rrx_64bit_shift_and_dfe();
    test_v5_t2_swap_oob_precise_trap();
    test_p2_new1_resumable_demand_paging();
    test_cross_guest_isolation_e2e();
    test_a0_p0_01_vrf_security_and_live_icg();
    test_a0_p0_02_code_fetch_sandbox();
    test_a0_p0_03_uoc_bpu_isolation();
    test_a0_p0_04_amo_and_zacas_q();
    test_a0_p1_02_if_fencei_acc_err();
    test_a0_p1_03_stb_berr_and_split_store();
    test_a0_p1_04_wasm_math_traps();
    test_a0_p1_05_thumb2_pp_atomic_oob();
    test_r3_a0_p2_thumb2_closures();
    test_a0_p1_06_rvv_and_p2_03_csrs();
    test_a0_p3_01_wrap_scrub_irq_latency();

    MMIO_PASS_CNT = g_pass;
    MMIO_FAIL_CNT = g_fail;
    MMIO_DONE     = 1ULL;
    while (1) {}
}
