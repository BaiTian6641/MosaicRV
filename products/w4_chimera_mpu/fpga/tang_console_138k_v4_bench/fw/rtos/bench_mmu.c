// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// bench_mmu.c -- W1.5 (Lake Wingra) v5.5 Live Hardware Micro-MMU (Sv39/Svade/
// Svpbmt/PMP), 16 KiB PIPT L1D Cache, and Multi-Tier Memory Verification CLI
// (`mmubench`).
//
// Runs cleanly in BOTH Verilator `sim-fast` AND live on physical Tang Console
// 138K (`GW5AST-LV138B`) silicon from inside FreeRTOS Task 2:
//   (a) Bare vs Sv39 (4 KiB & 2 MiB superpages) across real W25Q64 XIP Flash
//       (0x2000_0000), real 64 KiB On-Chip BSRAM Main SRAM (0x3000_0000 via
//       FPGA_PSRAM_ON_OCSRAM=1, honestly disclosed as on-chip BSRAM SRAM on
//       Tang 138K), and real 1 GiB DDR3 SDRAM (0x4000_0000), plus Bare vs
//       Sv39 pointer-chase working-set sweep.
//   (b) Fixed-VA ARM Cortex-M Thumb-2 relocation (VA 0x0800_0000 -> W25Q64
//       XIP Flash R+X W=0, VA 0x2000_0000 -> 64 KiB On-Chip SRAM R+W X=0)
//       executing live Fib(25) & BSort32 + verifying W^X store trap mcause=15.
//   (c) Hardware fault containment & Svpbmt bypass: Svade A/D faults
//       (mcause=12/13/15), W^X, non-canonical VA traps, SUM/MXR/MPRV, PMP
//       (mcause=1/5/7), ASID + G + SFENCE.VMA (all 4 forms), Svpbmt NC/IO
//       bypassing Tile-L0 & 16 KiB L1D, and zero transient data / zero
//       Tile-L0/L1D allocation on RV64 & Chimera-Nano faults.
//   (d) Live hardware Cache & MMU PMU summary (Tile-L0, 16 KiB L1D, 32 KiB
//       L1I, 32 KiB XIP$, 16-entry TLB + uITLB/uDTLB hit rates & walks).
// ============================================================================

#include "soc_regs.h"
#include "rtos.h"
#include "../wasm_3d/wasm_payloads.h"
#include "../thumb2/thumb2_payloads.h"
#include "bare_include/string.h"

// ============================================================================
// 1. Minimal Trap Catcher & Uncached BRAM Trampoline Frame (.bss @ 0x8000_xxxx)
//    Using BRAM (uncached by Tile-L0 & L1D) instead of FreeRTOS Task 2's DDR3
//    stack guarantees ZERO spurious L0/L1D PMU counts from the wrapper itself!
// ============================================================================
volatile uint64_t g_mmu_resume_pc   = 0ULL;
volatile uint64_t g_mmu_resume_sp   = 0ULL;
volatile uint64_t g_mmu_trap_a1     = 0ULL;
volatile uint64_t g_mmu_trap_a2     = 0ULL;
volatile uint64_t g_mmu_last_mcause = 0ULL;
volatile uint64_t g_mmu_last_mtval  = 0ULL;
volatile uint64_t g_mmu_tramp_frame[20];
volatile uint64_t g_mmu_pmu_pre[5];
volatile uint64_t g_mmu_pmu_delta[5]; // [0]=l0_h, [1]=l0_m, [2]=l1d_h, [3]=l1d_m, [4]=mmu_walks

extern void     mmubench_trap_handler(void);
extern uint64_t mmubench_run_priv_asm(uint64_t fn_va, uint64_t arg0, uint64_t arg1,
                                      uint64_t arg2, uint64_t mstatus_val,
                                      uint64_t *tval_out, uint64_t *ret_a1_out,
                                      uint64_t *ret_a2_out);
extern uint64_t mmubench_launch_chimera_priv_asm(uint64_t guest_pc, uint64_t mode_val,
                                                 uint64_t wdt_quota, uint64_t mstatus_val,
                                                 uint64_t *tval_out);
extern uint64_t mmubench_mprv_load64_asm(uint64_t va, uint64_t mstatus_mprv,
                                         uint64_t *val_out, uint64_t *tval_out);
extern uint64_t mmubench_m_load64_guarded_asm(uint64_t addr, uint64_t *val_out);

extern const uint8_t mmubench_scode_page[];
extern void     mmubench_s_load64(void);
extern void     mmubench_s_load64_dep(void);
extern void     mmubench_s_store64(void);
extern void     mmubench_s_loop_load64(void);
extern void     mmubench_s_exec_ok(void);
extern uint64_t mmubench_ptr_chase_asm(uint64_t head, uint64_t steps, uint64_t exit_ecall);

__asm__(
".section .text.mmubench_tramp, \"ax\"\n"
".align 2\n"
".global mmubench_trap_handler\n"
"mmubench_trap_handler:\n"
"    /* Exit Chimera guest mode and clear MPRV FIRST so M-mode stores use Bare PA! */\n"
"    csrw 0x7C0, zero\n"
"    li   t0, (1 << 17)\n"
"    csrc mstatus, t0\n"
"    /* Preserve live a1 & a2 BEFORE reading CSRs (proves zero transient data on fault!) */\n"
"    la   t0, g_mmu_trap_a1\n"
"    sd   a1, 0(t0)\n"
"    la   t0, g_mmu_trap_a2\n"
"    sd   a2, 0(t0)\n"
"    csrr a0, mcause\n"
"    csrr a1, mtval\n"
"    la   t0, g_mmu_last_mcause\n"
"    sd   a0, 0(t0)\n"
"    la   t0, g_mmu_last_mtval\n"
"    sd   a1, 0(t0)\n"
"    la   t1, g_mmu_resume_pc\n"
"    ld   t0, 0(t1)\n"
"    beqz t0, .Lmmubench_trap_hang\n"
"    sd   zero, 0(t1)\n"
"    la   t1, g_mmu_resume_sp\n"
"    ld   sp, 0(t1)\n"
"    jr   t0\n"
".Lmmubench_trap_hang:\n"
"    wfi\n"
"    j    .Lmmubench_trap_hang\n"
"\n"
".align 2\n"
".global mmubench_run_priv_asm\n"
"mmubench_run_priv_asm:\n"
"    la   t0, g_mmu_tramp_frame\n"
"    sd   ra,   0(t0)\n"
"    sd   s0,   8(t0)\n"
"    sd   s1,  16(t0)\n"
"    sd   s2,  24(t0)\n"
"    sd   s3,  32(t0)\n"
"    sd   s4,  40(t0)\n"
"    sd   s5,  48(t0)\n"
"    sd   s6,  56(t0)\n"
"    sd   s7,  64(t0)\n"
"    sd   s8,  72(t0)\n"
"    sd   s9,  80(t0)\n"
"    sd   s10, 88(t0)\n"
"    sd   s11, 96(t0)\n"
"    sd   a5, 104(t0)\n"
"    sd   a6, 112(t0)\n"
"    sd   a7, 120(t0)\n"
"    la   t0, .Lmmubench_priv_resume\n"
"    la   t1, g_mmu_resume_pc\n"
"    sd   t0, 0(t1)\n"
"    la   t1, g_mmu_resume_sp\n"
"    sd   sp, 0(t1)\n"
"    /* Snapshot L0/L1D/MMU PMUs in BRAM immediately before mret (0 DDR3 stack noise!) */\n"
"    li   t0, 0x10050000\n"
"    la   t1, g_mmu_pmu_pre\n"
"    ld   t2, 0x08(t0)\n"
"    sd   t2,  0(t1)\n"
"    ld   t2, 0x10(t0)\n"
"    sd   t2,  8(t1)\n"
"    ld   t2, 0x28(t0)\n"
"    sd   t2, 16(t1)\n"
"    ld   t2, 0x30(t0)\n"
"    sd   t2, 24(t1)\n"
"    ld   t2, 0xD8(t0)\n"
"    sd   t2, 32(t1)\n"
"    csrw mepc, a0\n"
"    csrw mstatus, a4\n"
"    mv   a0, a1\n"
"    mv   a1, a2\n"
"    mv   a2, a3\n"
"    mret\n"
".Lmmubench_priv_resume:\n"
"    /* Capture exact PMU deltas into BRAM BEFORE touching any caller DDR3 stack ptrs! */\n"
"    li   t0, 0x10050000\n"
"    la   t1, g_mmu_pmu_pre\n"
"    la   t3, g_mmu_pmu_delta\n"
"    ld   t2, 0x08(t0); ld t4,  0(t1); sub t2, t2, t4; sd t2,  0(t3)\n"
"    ld   t2, 0x10(t0); ld t4,  8(t1); sub t2, t2, t4; sd t2,  8(t3)\n"
"    ld   t2, 0x28(t0); ld t4, 16(t1); sub t2, t2, t4; sd t2, 16(t3)\n"
"    ld   t2, 0x30(t0); ld t4, 24(t1); sub t2, t2, t4; sd t2, 24(t3)\n"
"    ld   t2, 0xD8(t0); ld t4, 32(t1); sub t2, t2, t4; sd t2, 32(t3)\n"
"    la   t3, g_mmu_tramp_frame\n"
"    ld   t0, 104(t3)\n"
"    beqz t0, 1f\n"
"    sd   a1, 0(t0)\n"
"1:\n"
"    ld   t0, 112(t3)\n"
"    beqz t0, 2f\n"
"    la   t1, g_mmu_trap_a1\n"
"    ld   t2, 0(t1)\n"
"    sd   t2, 0(t0)\n"
"2:\n"
"    ld   t0, 120(t3)\n"
"    beqz t0, 3f\n"
"    la   t1, g_mmu_trap_a2\n"
"    ld   t2, 0(t1)\n"
"    sd   t2, 0(t0)\n"
"3:\n"
"    ld   ra,   0(t3)\n"
"    ld   s0,   8(t3)\n"
"    ld   s1,  16(t3)\n"
"    ld   s2,  24(t3)\n"
"    ld   s3,  32(t3)\n"
"    ld   s4,  40(t3)\n"
"    ld   s5,  48(t3)\n"
"    ld   s6,  56(t3)\n"
"    ld   s7,  64(t3)\n"
"    ld   s8,  72(t3)\n"
"    ld   s9,  80(t3)\n"
"    ld   s10, 88(t3)\n"
"    ld   s11, 96(t3)\n"
"    ret\n"
"\n"
".align 2\n"
".global mmubench_launch_chimera_priv_asm\n"
"mmubench_launch_chimera_priv_asm:\n"
"    la   t0, g_mmu_tramp_frame\n"
"    sd   ra,   0(t0)\n"
"    sd   s0,   8(t0)\n"
"    sd   s1,  16(t0)\n"
"    sd   s2,  24(t0)\n"
"    sd   s3,  32(t0)\n"
"    sd   s4,  40(t0)\n"
"    sd   s5,  48(t0)\n"
"    sd   s6,  56(t0)\n"
"    sd   s7,  64(t0)\n"
"    sd   s8,  72(t0)\n"
"    sd   s9,  80(t0)\n"
"    sd   s10, 88(t0)\n"
"    sd   s11, 96(t0)\n"
"    sd   a4, 104(t0)\n"
"    la   t0, .Lmmubench_chim_resume\n"
"    la   t1, g_mmu_resume_pc\n"
"    sd   t0, 0(t1)\n"
"    la   t1, g_mmu_resume_sp\n"
"    sd   sp, 0(t1)\n"
"    li   t0, 0x10050000\n"
"    la   t1, g_mmu_pmu_pre\n"
"    ld   t2, 0x08(t0)\n"
"    sd   t2,  0(t1)\n"
"    ld   t2, 0x10(t0)\n"
"    sd   t2,  8(t1)\n"
"    ld   t2, 0x28(t0)\n"
"    sd   t2, 16(t1)\n"
"    ld   t2, 0x30(t0)\n"
"    sd   t2, 24(t1)\n"
"    ld   t2, 0xD8(t0)\n"
"    sd   t2, 32(t1)\n"
"    csrw 0x7C6, a2\n"
"    csrw 0x7C0, a1\n"
"    csrw mepc, a0\n"
"    csrw mstatus, a3\n"
"    mret\n"
".Lmmubench_chim_resume:\n"
"    li   t0, 0x10050000\n"
"    la   t1, g_mmu_pmu_pre\n"
"    la   t3, g_mmu_pmu_delta\n"
"    ld   t2, 0x08(t0); ld t4,  0(t1); sub t2, t2, t4; sd t2,  0(t3)\n"
"    ld   t2, 0x10(t0); ld t4,  8(t1); sub t2, t2, t4; sd t2,  8(t3)\n"
"    ld   t2, 0x28(t0); ld t4, 16(t1); sub t2, t2, t4; sd t2, 16(t3)\n"
"    ld   t2, 0x30(t0); ld t4, 24(t1); sub t2, t2, t4; sd t2, 24(t3)\n"
"    ld   t2, 0xD8(t0); ld t4, 32(t1); sub t2, t2, t4; sd t2, 32(t3)\n"
"    la   t3, g_mmu_tramp_frame\n"
"    ld   t0, 104(t3)\n"
"    beqz t0, 1f\n"
"    sd   a1, 0(t0)\n"
"1:\n"
"    ld   ra,   0(t3)\n"
"    ld   s0,   8(t3)\n"
"    ld   s1,  16(t3)\n"
"    ld   s2,  24(t3)\n"
"    ld   s3,  32(t3)\n"
"    ld   s4,  40(t3)\n"
"    ld   s5,  48(t3)\n"
"    ld   s6,  56(t3)\n"
"    ld   s7,  64(t3)\n"
"    ld   s8,  72(t3)\n"
"    ld   s9,  80(t3)\n"
"    ld   s10, 88(t3)\n"
"    ld   s11, 96(t3)\n"
"    ret\n"
"\n"
".align 2\n"
".global mmubench_mprv_load64_asm\n"
"mmubench_mprv_load64_asm:\n"
"    la   t0, g_mmu_tramp_frame\n"
"    sd   ra,  0(t0)\n"
"    sd   s0,  8(t0)\n"
"    sd   s1, 16(t0)\n"
"    sd   a2, 24(t0)\n"
"    sd   a3, 32(t0)\n"
"    csrr s0, mstatus\n"
"    la   t0, .Lmmubench_mprv_trap\n"
"    la   t1, g_mmu_resume_pc\n"
"    sd   t0, 0(t1)\n"
"    la   t1, g_mmu_resume_sp\n"
"    sd   sp, 0(t1)\n"
"    csrw mstatus, a1\n"
"    ld   s1, 0(a0)\n"
"    csrw mstatus, s0\n"
"    la   t1, g_mmu_resume_pc\n"
"    sd   zero, 0(t1)\n"
"    la   t3, g_mmu_tramp_frame\n"
"    ld   t0, 24(t3)\n"
"    beqz t0, 1f\n"
"    sd   s1, 0(t0)\n"
"1:\n"
"    li   a0, 0\n"
"    j    .Lmmubench_mprv_done\n"
".Lmmubench_mprv_trap:\n"
"    csrw mstatus, s0\n"
"    la   t3, g_mmu_tramp_frame\n"
"    ld   t0, 32(t3)\n"
"    beqz t0, .Lmmubench_mprv_done\n"
"    sd   a1, 0(t0)\n"
".Lmmubench_mprv_done:\n"
"    la   t3, g_mmu_tramp_frame\n"
"    ld   ra,  0(t3)\n"
"    ld   s0,  8(t3)\n"
"    ld   s1, 16(t3)\n"
"    ret\n"
"\n"
".align 2\n"
".global mmubench_m_load64_guarded_asm\n"
"mmubench_m_load64_guarded_asm:\n"
"    la   t0, g_mmu_tramp_frame\n"
"    sd   ra, 0(t0)\n"
"    sd   a1, 8(t0)\n"
"    la   t0, .Lmmubench_mld_trap\n"
"    la   t1, g_mmu_resume_pc\n"
"    sd   t0, 0(t1)\n"
"    la   t1, g_mmu_resume_sp\n"
"    sd   sp, 0(t1)\n"
"    ld   t2, 0(a0)\n"
"    la   t1, g_mmu_resume_pc\n"
"    sd   zero, 0(t1)\n"
"    la   t3, g_mmu_tramp_frame\n"
"    ld   t0, 8(t3)\n"
"    beqz t0, 1f\n"
"    sd   t2, 0(t0)\n"
"1:\n"
"    li   a0, 0\n"
"    j    .Lmmubench_mld_done\n"
".Lmmubench_mld_trap:\n"
".Lmmubench_mld_done:\n"
"    la   t3, g_mmu_tramp_frame\n"
"    ld   ra, 0(t3)\n"
"    ret\n"
"\n"
"/* 4 KiB-aligned S-mode code page living directly in real W25Q64 XIP Flash! */\n"
".section .text.mmubench_scode, \"ax\"\n"
".balign 4096\n"
".global mmubench_scode_page\n"
".global mmubench_s_load64\n"
".global mmubench_s_load64_dep\n"
".global mmubench_s_store64\n"
".global mmubench_s_loop_load64\n"
".global mmubench_s_exec_ok\n"
".global mmubench_ptr_chase_asm\n"
"mmubench_scode_page:\n"
"mmubench_s_load64:\n"
"    ld   a1, 0(a0)\n"
"    ecall\n"
".align 4\n"
"mmubench_s_load64_dep:\n"
"    ld   a1, 0(a0)\n"
"    add  a2, a1, a1\n"
"    ecall\n"
".align 4\n"
"mmubench_s_store64:\n"
"    sd   a1, 0(a0)\n"
"    fence rw, rw\n"
"    li   a1, 1\n"
"    ecall\n"
".align 4\n"
"mmubench_s_loop_load64:\n"
"    li   t0, 0\n"
"    mv   t1, a1\n"
"1:\n"
"    beqz t1, 2f\n"
"    ld   t2, 0(a0)\n"
"    xor  t0, t0, t2\n"
"    addi t1, t1, -1\n"
"    j    1b\n"
"2:\n"
"    mv   a1, t0\n"
"    ecall\n"
".align 4\n"
"mmubench_s_exec_ok:\n"
"    li   a1, 0x55AA1234\n"
"    ecall\n"
".align 4\n"
"mmubench_ptr_chase_asm:\n"
"    srli t0, a1, 3\n"
"    mv   t1, a0\n"
"    csrr t2, cycle\n"
"3:\n"
"    beqz t0, 4f\n"
"    ld   t1, 0(t1)\n"
"    ld   t1, 0(t1)\n"
"    ld   t1, 0(t1)\n"
"    ld   t1, 0(t1)\n"
"    ld   t1, 0(t1)\n"
"    ld   t1, 0(t1)\n"
"    ld   t1, 0(t1)\n"
"    ld   t1, 0(t1)\n"
"    addi t0, t0, -1\n"
"    j    3b\n"
"4:\n"
"    csrr t3, cycle\n"
"    sub  a1, t3, t2\n"
"    beqz a2, 5f\n"
"    ecall\n"
"5:\n"
"    mv   a0, a1\n"
"    ret\n"
);

// ============================================================================
// 2. 4 KiB-Aligned Guest Code Pages Directly in Real W25Q64 XIP Flash (.rodata)
// ============================================================================
typedef struct {
    uint16_t t2_str_probe[4]; // str r1, [r0, #0]; bx lr
    uint8_t  pad0[56];
    uint8_t  wasm_probe_load[64];
    uint8_t  wasm_probe_store[64];
} mmubench_xip_guest_page_t;

static const mmubench_xip_guest_page_t g_mmubench_xip_guest_page
    __attribute__((aligned(4096), used)) = {
    .t2_str_probe = { 0x6001U, 0x4770U, 0x0000U, 0x0000U },
    .pad0 = { 0 },
    .wasm_probe_load = {
        0x20, 0x00,             // local.get 0 (addr)
        0x28, 0x02, 0x00,       // i32.load align=2 off=0
        0x21, 0x01,             // local.set 1
        0x20, 0x01,             // local.get 1
        0x20, 0x01,             // local.get 1
        0x6A,                   // i32.add
        0x21, 0x02,             // local.set 2
        0x20, 0x02,             // local.get 2
        0x0B                    // end
    },
    .wasm_probe_store = {
        0x20, 0x00,             // local.get 0 (addr)
        0x20, 0x01,             // local.get 1 (val)
        0x36, 0x02, 0x00,       // i32.store align=2 off=0
        0x41, 0x01,             // i32.const 1
        0x0B                    // end
    }
};

// ============================================================================
// 3. Sv39 Page-Table Builder & CSR Helpers
// ============================================================================
#define MMU_OCSRAM_PA_BASE  0x30000000ULL
#define MMU_DDR_FALLBACK_PA 0x40180000ULL
#define MMU_DDR_SCRATCH_PA  0x40100000ULL // Inside DDR_CACHEBENCH_BASE (1 MiB)
#define MMU_PT_POOL_MAX     8U            // 8 x 4 KiB = 32 KiB PT pool

#define PTE_V (1ULL << 0)
#define PTE_R (1ULL << 1)
#define PTE_W (1ULL << 2)
#define PTE_X (1ULL << 3)
#define PTE_U (1ULL << 4)
#define PTE_G (1ULL << 5)
#define PTE_A (1ULL << 6)
#define PTE_D (1ULL << 7)

#define PBMT_PMA 0ULL
#define PBMT_NC  1ULL
#define PBMT_IO  2ULL

// MSTATUS flags for S-mode probes (MIE=0, MPIE=0 so FreeRTOS tick never fires mid-Sv39!)
#define MMU_MS_MPP_S   (1ULL << 11)
#define MMU_MS_FS_VS   ((1ULL << 13) | (1ULL << 9))
#define MMU_MS_MPRV    (1ULL << 17)
#define MMU_MS_SUM     (1ULL << 18)
#define MMU_MS_MXR     (1ULL << 19)

static inline void sfence_all(void) {
    __asm__ volatile("sfence.vma zero, zero" ::: "memory");
}
static inline void sfence_va(uint64_t va) {
    __asm__ volatile("sfence.vma %0, zero" :: "r"(va) : "memory");
}
static inline void sfence_asid(uint64_t asid) {
    __asm__ volatile("sfence.vma zero, %0" :: "r"(asid) : "memory");
}
static inline void sfence_va_asid(uint64_t va, uint64_t asid) {
    __asm__ volatile("sfence.vma %0, %1" :: "r"(va), "r"(asid) : "memory");
}
static inline void fence_rw(void) {
    __asm__ volatile("fence rw, rw" ::: "memory");
}
static inline void mmu_wait4(void) {
    __asm__ volatile("nop; nop; nop; nop;");
}

typedef struct {
    uint64_t pt_base_pa;
    uint32_t pt_used;
    uint64_t saved_mtvec;
    uint64_t saved_mie;
    uint64_t saved_mstatus;
    uint64_t saved_mcounteren;
    uint64_t saved_menvcfg;
    uint64_t saved_pmpcfg0;
    uint64_t saved_pmpaddr[8];
    uint64_t saved_l0_ctrl;
    uint32_t saved_l2_lat;
} mmubench_ctx_t;

static void mmu_pt_reset(mmubench_ctx_t *ctx) {
    ctx->pt_used = 0U;
}

static uint64_t mmu_pt_alloc(mmubench_ctx_t *ctx) {
    if (ctx->pt_used >= MMU_PT_POOL_MAX) return 0ULL;
    uint64_t pa = ctx->pt_base_pa + ((uint64_t)ctx->pt_used << 12);
    ctx->pt_used += 1U;
    volatile uint64_t *p = (volatile uint64_t *)(uintptr_t)pa;
    for (int i = 0; i < 512; ++i) p[i] = 0ULL;
    return pa;
}

static inline uint64_t mmu_make_pte(uint64_t pa, uint64_t flags, uint64_t pbmt) {
    return ((pbmt & 3ULL) << 61) | (((pa >> 12) & ((1ULL << 44) - 1ULL)) << 10) | flags;
}

static inline uint64_t mmu_make_satp(uint16_t asid, uint64_t root_pa) {
    return (8ULL << 60) | ((uint64_t)asid << 44) | ((root_pa >> 12) & ((1ULL << 44) - 1ULL));
}

static void mmu_pt_map_2m(mmubench_ctx_t *ctx, uint64_t root_pa,
                          uint64_t va, uint64_t pa, uint64_t flags, uint64_t pbmt) {
    uint64_t vpn2 = (va >> 30) & 0x1FFULL;
    uint64_t vpn1 = (va >> 21) & 0x1FFULL;
    volatile uint64_t *l2 = (volatile uint64_t *)(uintptr_t)root_pa;
    uint64_t l1_pa;
    if ((l2[vpn2] & PTE_V) == 0ULL) {
        l1_pa = mmu_pt_alloc(ctx);
        l2[vpn2] = mmu_make_pte(l1_pa, PTE_V, 0ULL);
    } else {
        l1_pa = ((l2[vpn2] >> 10) & ((1ULL << 44) - 1ULL)) << 12;
    }
    volatile uint64_t *l1 = (volatile uint64_t *)(uintptr_t)l1_pa;
    l1[vpn1] = mmu_make_pte(pa & ~0x1FFFFFULL, flags, pbmt);
}

static void mmu_pt_map_4k(mmubench_ctx_t *ctx, uint64_t root_pa,
                          uint64_t va, uint64_t pa, uint64_t flags, uint64_t pbmt) {
    uint64_t vpn2 = (va >> 30) & 0x1FFULL;
    uint64_t vpn1 = (va >> 21) & 0x1FFULL;
    uint64_t vpn0 = (va >> 12) & 0x1FFULL;
    volatile uint64_t *l2 = (volatile uint64_t *)(uintptr_t)root_pa;
    uint64_t l1_pa;
    if ((l2[vpn2] & PTE_V) == 0ULL) {
        l1_pa = mmu_pt_alloc(ctx);
        l2[vpn2] = mmu_make_pte(l1_pa, PTE_V, 0ULL);
    } else {
        l1_pa = ((l2[vpn2] >> 10) & ((1ULL << 44) - 1ULL)) << 12;
    }
    volatile uint64_t *l1 = (volatile uint64_t *)(uintptr_t)l1_pa;
    uint64_t l0_pa;
    if ((l1[vpn1] & PTE_V) == 0ULL) {
        l0_pa = mmu_pt_alloc(ctx);
        l1[vpn1] = mmu_make_pte(l0_pa, PTE_V, 0ULL);
    } else {
        l0_pa = ((l1[vpn1] >> 10) & ((1ULL << 44) - 1ULL)) << 12;
    }
    volatile uint64_t *l0 = (volatile uint64_t *)(uintptr_t)l0_pa;
    l0[vpn0] = mmu_make_pte(pa & ~0xFFFULL, flags, pbmt);
}

static void mmu_set_pmp_allow_all(void) {
    csr_write(0x3A0, 0ULL);
    csr_write(0x3B7, 0x003FFFFFFFFFFFFFULL);
    csr_write(0x3A0, 0x1FULL << 56);
    sfence_all();
}

static void mmu_set_gloc(uint64_t idx, uint64_t val) {
    csr_write(0x7C8, idx);
    csr_write(0x7C9, val);
    mmu_wait4();
}

static uint64_t mmu_get_gloc(uint64_t idx) {
    csr_write(0x7C8, idx);
    mmu_wait4();
    return csr_read(0x7C9);
}

// Guarded critical section around S-mode / trap-generating probes:
// Masks IRQs and temporarily points mtvec at mmubench_trap_handler, then
// restores satp=0, mtvec, and MIE cleanly right after!
static void mmu_trap_enter(mmubench_ctx_t *ctx) {
    __asm__ volatile("csrrci %0, mstatus, 8" : "=r"(ctx->saved_mstatus));
    ctx->saved_mie   = csr_read(mie);
    ctx->saved_mtvec = csr_read(mtvec);
    csr_write(mie, 0ULL);
    csr_write(mtvec, (uint64_t)(uintptr_t)&mmubench_trap_handler);
}

static void mmu_trap_leave(mmubench_ctx_t *ctx) {
    csr_write(satp, 0ULL);
    sfence_all();
    csr_write(mtvec, ctx->saved_mtvec);
    csr_write(mie, ctx->saved_mie);
    if (ctx->saved_mstatus & 8ULL) {
        __asm__ volatile("csrsi mstatus, 8");
    }
}

static void mmu_build_ptr_ring(uint64_t va_base, uint64_t pa_base, uint32_t ws_bytes) {
    uint32_t n_lines = ws_bytes >> 6; // 64B cache-line stride
    if (n_lines < 2U) n_lines = 2U;
    uint32_t step = (n_lines > 7U) ? ((n_lines * 5U) / 8U) : 1U;
    step |= 1U;
    for (;;) {
        uint32_t a = step, b = n_lines;
        while (b) { uint32_t t = a % b; a = b; b = t; }
        if (a == 1U) break;
        step += 2U;
        if (step >= n_lines) { step = 1U; break; }
    }
    uint32_t cur = 0U;
    for (uint32_t i = 0; i < n_lines; ++i) {
        uint32_t nxt = (cur + step) % n_lines;
        *(volatile uint64_t *)(uintptr_t)(pa_base + ((uint64_t)cur << 6)) =
            va_base + ((uint64_t)nxt << 6);
        cur = nxt;
    }
    fence_rw();
}

static void con_put_pct_x10(uint64_t hits, uint64_t misses) {
    uint64_t tot = hits + misses;
    if (tot == 0ULL) { con_puts("N/A"); return; }
    uint64_t x10 = (hits * 1000ULL) / tot;
    con_put_u64(x10 / 10ULL);
    con_putc('.');
    con_put_u64(x10 % 10ULL);
    con_putc('%');
}

static void emit_mmu_chk(const char *name, int ok, uint64_t d0, uint64_t d1,
                         int *pass_cnt, int *fail_cnt) {
    if (ok) (*pass_cnt)++; else (*fail_cnt)++;
    con_puts("[MMUBENCH_CHK] name="); con_puts(name);
    con_puts(" status="); con_puts(ok ? "PASS" : "FAIL");
    con_puts(" d0=0x"); con_put_hex(d0, 16);
    con_puts(" d1=0x"); con_put_hex(d1, 16);
    con_puts("\n");
}

// ============================================================================
// 4. Main `mmubench` Suite Entry (`run_mmubench_suite`)
// ============================================================================
void run_mmubench_suite(void) {
    uint64_t cfg = SOC_MEM_CFG;
    uint32_t cfg_mmu     = (uint32_t)((cfg >> 0) & 1ULL);
    uint32_t cfg_pmp     = (uint32_t)((cfg >> 1) & 1ULL);
    uint32_t cfg_l1d     = (uint32_t)((cfg >> 2) & 1ULL);
    uint32_t cfg_use_oc  = (uint32_t)((cfg >> 3) & 1ULL);
    uint32_t cfg_ocsram  = (uint32_t)((cfg >> 4) & 1ULL);
    uint32_t cfg_sram_kb = (uint32_t)((cfg >> 16) & 0xFFFFULL);

    con_puts("\n====================================================================\n");
    con_puts(" W1.5-v5.5 LIVE HARDWARE MICRO-MMU (Sv39/Svade/Svpbmt/PMP) & L1D SUITE\n");
    con_puts("====================================================================\n");
    con_puts("[MMUBENCH_CFG] mmu="); con_put_u64(cfg_mmu);
    con_puts(" pmp="); con_put_u64(cfg_pmp);
    con_puts(" l1d="); con_put_u64(cfg_l1d);
    con_puts(" use_onchip_sram="); con_put_u64(cfg_use_oc);
    con_puts(" fpga_ocsram="); con_put_u64(cfg_ocsram);
    con_puts(" main_sram_kb="); con_put_u64(cfg_sram_kb);
    con_puts(" backing=");
    con_puts(cfg_ocsram
             ? "onchip_bsram_sram_64k_0x30000000 (on-chip BSRAM SRAM on Tang 138K)"
             : "ddr3_fallback_0x40180000");
    con_puts("\n");

    if (!cfg_mmu) {
        con_puts("[MMUBENCH SUMMARY] MMU_EN=0 skipped PASS\n");
        return;
    }

    mmubench_ctx_t ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.pt_base_pa       = cfg_ocsram ? MMU_OCSRAM_PA_BASE : MMU_DDR_FALLBACK_PA;
    ctx.saved_mcounteren = csr_read(0x306);
    ctx.saved_menvcfg    = csr_read(0x30A);
    ctx.saved_l0_ctrl    = L0_CTRL;
    ctx.saved_l2_lat     = l2_get_lat();
    if (cfg_pmp) {
        ctx.saved_pmpcfg0    = csr_read(0x3A0);
        ctx.saved_pmpaddr[0] = csr_read(0x3B0);
        ctx.saved_pmpaddr[1] = csr_read(0x3B1);
        ctx.saved_pmpaddr[2] = csr_read(0x3B2);
        ctx.saved_pmpaddr[3] = csr_read(0x3B3);
        ctx.saved_pmpaddr[4] = csr_read(0x3B4);
        ctx.saved_pmpaddr[5] = csr_read(0x3B5);
        ctx.saved_pmpaddr[6] = csr_read(0x3B6);
        ctx.saved_pmpaddr[7] = csr_read(0x3B7);
    }

    // Physical backing addresses:
    //   PT pool:     ctx.pt_base_pa + 0x0000..0x7FFF (32 KiB)
    //   SRAM data:   ctx.pt_base_pa + 0x8000..0xFFFF (32 KiB: real 64 KiB On-Chip BSRAM SRAM when fpga_ocsram=1!)
    //   DDR3 data:   0x4010_0000..0x4017_FFFF (512 KiB safe scratch inside DDR_CACHEBENCH_BASE)
    //   Flash XIP:   0x2060_0000 (MRV4 header) & 4 KiB-aligned code/guest pages in real W25Q64 Flash!
    const uint64_t sram_data_pa = ctx.pt_base_pa + 0x8000ULL;
    const uint64_t ddr_data_pa  = MMU_DDR_SCRATCH_PA;
    const uint64_t flash_hdr_pa = XIP_FW_BASE; // 0x2060_0000 (2 MiB aligned, real W25Q64 XIP Flash!)

    // S-mode helper code page mapped at non-identity VA 0x1000_0000 (in real W25Q64 XIP Flash!)
    const uint64_t VA_SCODE_BASE = 0x10000000ULL;
    const uint64_t PA_SCODE_BASE = (uint64_t)(uintptr_t)mmubench_scode_page;
    const uint64_t VA_S_LOAD64   = VA_SCODE_BASE + ((uint64_t)(uintptr_t)mmubench_s_load64      - PA_SCODE_BASE);
    const uint64_t VA_S_LD_DEP   = VA_SCODE_BASE + ((uint64_t)(uintptr_t)mmubench_s_load64_dep  - PA_SCODE_BASE);
    const uint64_t VA_S_STORE64  = VA_SCODE_BASE + ((uint64_t)(uintptr_t)mmubench_s_store64     - PA_SCODE_BASE);
    const uint64_t VA_S_LPLOOP   = VA_SCODE_BASE + ((uint64_t)(uintptr_t)mmubench_s_loop_load64 - PA_SCODE_BASE);
    const uint64_t VA_S_EXEC_OK  = VA_SCODE_BASE + ((uint64_t)(uintptr_t)mmubench_s_exec_ok     - PA_SCODE_BASE);
    const uint64_t VA_S_CHASE    = VA_SCODE_BASE + ((uint64_t)(uintptr_t)mmubench_ptr_chase_asm - PA_SCODE_BASE);

    // Allow S/U mode cycle/time/instret CSRs, enable Svpbmt (menvcfg.PBMTE = bit 62), allow-all PMP
    csr_write(0x306, 7ULL);
    csr_write(0x30A, 1ULL << 62);
    if (cfg_pmp) mmu_set_pmp_allow_all();

    // Ensure Tile-L0 + L1D + L2 are enabled & take initial PMU baselines
    uint32_t ddr_lat = l2_is_real_ddr3() ? 0U : 16U;
    l2_set_cfg(1U, ctx.saved_l2_lat, 0U);
    L0_CTRL = l0_make_ctrl(1U, 1U, ddr_lat, 3U, 0U);
    for (volatile int d = 0; d < 16; ++d) {}

    uint64_t pmu_l0_h0   = L0_HITS,        pmu_l0_m0   = L0_MISSES;
    uint64_t pmu_l1d_h0  = L1D_PMU_HITS,   pmu_l1d_m0  = L1D_PMU_MISSES;
    uint64_t pmu_l1i_h0  = ICACHE_HITS,    pmu_l1i_m0  = ICACHE_MISSES;
    uint64_t pmu_xip_h0  = XIP_CACHE_HITS, pmu_xip_m0  = XIP_CACHE_MISSES;
    uint64_t pmu_mmu_h0  = MMU_PMU_HITS,   pmu_mmu_m0  = MMU_PMU_MISSES;
    uint64_t pmu_mmu_w0  = MMU_PMU_WALKS,  pmu_mmu_f0  = MMU_PMU_FAULTS;
    uint64_t pmu_sram_r0 = SRAM_PMU_RD,    pmu_sram_w0 = SRAM_PMU_WR, pmu_sram_o0 = SRAM_PMU_OOB;

    int pass_cnt = 0;
    int fail_cnt = 0;

    // ------------------------------------------------------------------------
    // CHECK 0: 64 KiB On-Chip BSRAM Main SRAM (0x3000_0000) R/W + OOB DECERR
    // ------------------------------------------------------------------------
    if (cfg_ocsram) {
        uint64_t r0 = SRAM_PMU_RD, w0 = SRAM_PMU_WR, o0 = SRAM_PMU_OOB;
        volatile uint64_t *oc = (volatile uint64_t *)(uintptr_t)sram_data_pa;
        oc[0] = 0x55AA300012345678ULL;
        oc[1] = 0xAA55300087654321ULL;
        fence_rw();
        // Flash-invalidate L0/L1D so read hits real On-Chip SRAM
        L0_CTRL = l0_make_ctrl(1U, 1U, ddr_lat, 3U, 0U);
        for (volatile int d = 0; d < 16; ++d) {}
        uint64_t v0 = oc[0], v1 = oc[1];
        uint64_t dummy = 0xDEADBEEFULL;
        mmu_trap_enter(&ctx);
        uint64_t c_oob = mmubench_m_load64_guarded_asm(MMU_OCSRAM_PA_BASE + 0x10000ULL, &dummy);
        mmu_trap_leave(&ctx);
        uint64_t dr = SRAM_PMU_RD - r0, dw = SRAM_PMU_WR - w0, doob = SRAM_PMU_OOB - o0;
        int ok0 = (v0 == 0x55AA300012345678ULL) && (v1 == 0xAA55300087654321ULL) &&
                  (c_oob == 5ULL) && (dr > 0ULL) && (dw > 0ULL) && (doob >= 1ULL);
        emit_mmu_chk("T0_OCSRAM64K_RW_AND_OOB_DECERR", ok0,
                     (c_oob << 32) | (doob & 0xFFFFFFFFULL), (dr << 32) | (dw & 0xFFFFFFFFULL),
                     &pass_cnt, &fail_cnt);
    }

    // ------------------------------------------------------------------------
    // CHECK 1: Bare vs Sv39 (4 KiB & 2 MiB Superpages) Across Real Flash XIP,
    //          Real 64 KiB On-Chip BSRAM SRAM, and Real DDR3 SDRAM!
    // ------------------------------------------------------------------------
    {
        uint64_t bare_flash = *(volatile uint64_t *)(uintptr_t)flash_hdr_pa;
        *(volatile uint64_t *)(uintptr_t)(sram_data_pa + 0x0000ULL) = 0x30008000CAFEBABEULL;
        *(volatile uint64_t *)(uintptr_t)(ddr_data_pa  + 0x0000ULL) = 0x40100000DEADBEEFULL;
        fence_rw();

        mmu_pt_reset(&ctx);
        uint64_t root = mmu_pt_alloc(&ctx);
        // S-mode code page in real W25Q64 XIP Flash
        mmu_pt_map_4k(&ctx, root, VA_SCODE_BASE, PA_SCODE_BASE, PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);
        // 4 KiB mappings across all 3 real physical memory tiers
        mmu_pt_map_4k(&ctx, root, 0x10001000ULL, flash_hdr_pa,  PTE_V|PTE_R|PTE_A, PBMT_PMA);
        mmu_pt_map_4k(&ctx, root, 0x10002000ULL, sram_data_pa,  PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);
        mmu_pt_map_4k(&ctx, root, 0x10003000ULL, ddr_data_pa,   PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);
        // 2 MiB superpage mappings across all 3 real physical memory tiers!
        mmu_pt_map_2m(&ctx, root, 0x22000000ULL, flash_hdr_pa,  PTE_V|PTE_R|PTE_A, PBMT_PMA);
        mmu_pt_map_2m(&ctx, root, 0x22200000ULL, ctx.pt_base_pa & ~0x1FFFFFULL,
                      PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);
        mmu_pt_map_2m(&ctx, root, 0x22400000ULL, 0x40000000ULL, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);
        fence_rw();

        uint64_t tv = 0, rv_f4 = 0, rv_s4 = 0, rv_d4 = 0, rv_f2 = 0, rv_s2 = 0, rv_d2 = 0;
        uint64_t c_f4, c_s4, c_d4, c_f2, c_s2, c_d2, c_sw, c_dw;
        uint64_t sram_off_2m = sram_data_pa - (ctx.pt_base_pa & ~0x1FFFFFULL);

        mmu_trap_enter(&ctx);
        csr_write(satp, mmu_make_satp(1U, root));
        sfence_all();
        c_f4 = mmubench_run_priv_asm(VA_S_LOAD64,  0x10001000ULL, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &rv_f4, NULL);
        c_s4 = mmubench_run_priv_asm(VA_S_LOAD64,  0x10002000ULL, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &rv_s4, NULL);
        c_d4 = mmubench_run_priv_asm(VA_S_LOAD64,  0x10003000ULL, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &rv_d4, NULL);
        c_f2 = mmubench_run_priv_asm(VA_S_LOAD64,  0x22000000ULL, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &rv_f2, NULL);
        c_s2 = mmubench_run_priv_asm(VA_S_LOAD64,  0x22200000ULL + sram_off_2m, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &rv_s2, NULL);
        c_d2 = mmubench_run_priv_asm(VA_S_LOAD64,  0x22500000ULL, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &rv_d2, NULL);
        // Write via 2 MiB superpages into SRAM & DDR3 and verify Bare PA sees exact writes!
        c_sw = mmubench_run_priv_asm(VA_S_STORE64, 0x22200000ULL + sram_off_2m + 8ULL, 0x5739000122223333ULL, 0,
                                     MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, NULL, NULL);
        c_dw = mmubench_run_priv_asm(VA_S_STORE64, 0x22500008ULL, 0x5739000244445555ULL, 0,
                                     MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, NULL, NULL);
        mmu_trap_leave(&ctx);

        uint64_t bare_sram_wr = *(volatile uint64_t *)(uintptr_t)(sram_data_pa + 8ULL);
        uint64_t bare_ddr_wr  = *(volatile uint64_t *)(uintptr_t)(ddr_data_pa + 8ULL);
        int ok1 = (c_f4 == 9ULL && rv_f4 == bare_flash && (uint32_t)bare_flash == 0x4D525634U) &&
                  (c_f2 == 9ULL && rv_f2 == bare_flash) &&
                  (c_s4 == 9ULL && rv_s4 == 0x30008000CAFEBABEULL) &&
                  (c_s2 == 9ULL && rv_s2 == 0x30008000CAFEBABEULL) &&
                  (c_d4 == 9ULL && rv_d4 == 0x40100000DEADBEEFULL) &&
                  (c_d2 == 9ULL && rv_d2 == 0x40100000DEADBEEFULL) &&
                  (c_sw == 9ULL && bare_sram_wr == 0x5739000122223333ULL) &&
                  (c_dw == 9ULL && bare_ddr_wr  == 0x5739000244445555ULL);
        emit_mmu_chk("T1_SV39_4K_2M_FLASH_SRAM_DDR3", ok1, bare_flash, bare_sram_wr, &pass_cnt, &fail_cnt);
    }

    // ------------------------------------------------------------------------
    // CHECK 2: Bare vs Sv39 Working-Set Latency & Hardware Cache/TLB Sweep
    //          (1 KiB L0, 8/12 KiB L1D, 24 KiB On-Chip SRAM, 64 KiB DDR3/L2)
    // ------------------------------------------------------------------------
    {
        typedef struct {
            const char *label;
            uint32_t    ws_bytes;
            int         use_ddr;
        } mmu_sweep_t;
        static const mmu_sweep_t sweeps[] = {
            { "1KiB_ddr3",   1024U, 1 },
            { "1KiB_sram",   1024U, 0 },
            { "8KiB_sram",   8192U, 0 },
            { "12KiB_sram", 12288U, 0 },
            { "24KiB_sram", 24576U, 0 },
            { "64KiB_ddr3", 65536U, 1 }
        };
#ifdef SIM_FAST_TIMING
        const uint32_t steps = 512U;
#else
        const uint32_t steps = 2048U;
#endif
        const uint64_t VA_SWEEP_SRAM = 0x10020000ULL;
        const uint64_t VA_SWEEP_DDR  = 0x10040000ULL;

        mmu_pt_reset(&ctx);
        uint64_t root = mmu_pt_alloc(&ctx);
        mmu_pt_map_4k(&ctx, root, VA_SCODE_BASE, PA_SCODE_BASE, PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);
        for (uint32_t p = 0; p < 8U; ++p) {
            mmu_pt_map_4k(&ctx, root, VA_SWEEP_SRAM + ((uint64_t)p << 12),
                          sram_data_pa + ((uint64_t)p << 12),
                          PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);
        }
        for (uint32_t p = 0; p < 16U; ++p) {
            mmu_pt_map_4k(&ctx, root, VA_SWEEP_DDR + ((uint64_t)p << 12),
                          ddr_data_pa + ((uint64_t)p << 12),
                          PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);
        }
        fence_rw();

        int sweep_ok = 1;
        for (uint32_t si = 0; si < (uint32_t)(sizeof(sweeps) / sizeof(sweeps[0])); ++si) {
            uint64_t pa_base = sweeps[si].use_ddr ? ddr_data_pa : sram_data_pa;
            uint64_t va_base = sweeps[si].use_ddr ? VA_SWEEP_DDR : VA_SWEEP_SRAM;
            uint32_t ws      = sweeps[si].ws_bytes;
            uint32_t warm    = ws >> 6;
            if (warm < 64U) warm = 64U;
            if (warm > 256U) warm = 256U;
            warm = (warm + 7U) & ~7U;

            for (int sv = 0; sv <= 1; ++sv) {
                uint64_t base_ptr = sv ? va_base : pa_base;
                mmu_build_ptr_ring(base_ptr, pa_base, ws);
                L0_CTRL = l0_make_ctrl(1U, 1U, ddr_lat, 3U, 0U);
                for (volatile int d = 0; d < 16; ++d) {}

                uint64_t tv = 0, cyc = 0, cause = 9ULL;
                uint64_t l0h0, l0m0, l1h0, l1m0, ich0, icm0, xh0, xm0, th0, tm0, tw0;
                uint64_t dl0h, dl0m, dl1h, dl1m, dich, dicm, dxh, dxm, dth, dtm, dtw;

                mmu_trap_enter(&ctx);
                if (sv) {
                    csr_write(satp, mmu_make_satp((uint16_t)(10U + si), root));
                    sfence_all();
                    (void)mmubench_run_priv_asm(VA_S_CHASE, base_ptr, warm, 1ULL,
                                                MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &cyc, NULL);
                } else {
                    (void)mmubench_ptr_chase_asm(base_ptr, warm, 0ULL);
                }
                l0h0 = L0_HITS;        l0m0 = L0_MISSES;
                l1h0 = L1D_PMU_HITS;   l1m0 = L1D_PMU_MISSES;
                ich0 = ICACHE_HITS;    icm0 = ICACHE_MISSES;
                xh0  = XIP_CACHE_HITS; xm0  = XIP_CACHE_MISSES;
                th0  = MMU_PMU_HITS;   tm0  = MMU_PMU_MISSES; tw0 = MMU_PMU_WALKS;

                if (sv) {
                    cause = mmubench_run_priv_asm(VA_S_CHASE, base_ptr, steps, 1ULL,
                                                  MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &cyc, NULL);
                    dl0h = g_mmu_pmu_delta[0]; dl0m = g_mmu_pmu_delta[1];
                    dl1h = g_mmu_pmu_delta[2]; dl1m = g_mmu_pmu_delta[3];
                    dtw  = g_mmu_pmu_delta[4];
                } else {
                    cyc  = mmubench_ptr_chase_asm(base_ptr, steps, 0ULL);
                    dl0h = L0_HITS      - l0h0; dl0m = L0_MISSES      - l0m0;
                    dl1h = L1D_PMU_HITS - l1h0; dl1m = L1D_PMU_MISSES - l1m0;
                    dtw  = MMU_PMU_WALKS - tw0;
                }

                dich = ICACHE_HITS    - ich0; dicm = ICACHE_MISSES  - icm0;
                dxh  = XIP_CACHE_HITS - xh0;  dxm  = XIP_CACHE_MISSES - xm0;
                dth  = MMU_PMU_HITS   - th0;  dtm  = MMU_PMU_MISSES - tm0;
                mmu_trap_leave(&ctx);

                if (cause != 9ULL || cyc == 0ULL) sweep_ok = 0;
                uint64_t cpl_x100 = (cyc * 100ULL) / (uint64_t)steps;
                con_puts("[MMUBENCH_SWEEP] mode="); con_puts(sv ? "sv39" : "bare");
                con_puts(" label="); con_puts(sweeps[si].label);
                con_puts(" ws="); con_put_u64(ws);
                con_puts(" steps="); con_put_u64(steps);
                con_puts(" cyc="); con_put_u64(cyc);
                con_puts(" cpl_x100="); con_put_u64(cpl_x100);
                con_puts(" l0_h="); con_put_u64(dl0h);  con_puts(" l0_m="); con_put_u64(dl0m);
                con_puts(" l1d_h="); con_put_u64(dl1h); con_puts(" l1d_m="); con_put_u64(dl1m);
                con_puts(" l1i_h="); con_put_u64(dich); con_puts(" l1i_m="); con_put_u64(dicm);
                con_puts(" xip_h="); con_put_u64(dxh);  con_puts(" xip_m="); con_put_u64(dxm);
                con_puts(" tlb_h="); con_put_u64(dth);  con_puts(" tlb_m="); con_put_u64(dtm);
                con_puts(" tlb_w="); con_put_u64(dtw);
                con_puts("\n");
            }
        }
        emit_mmu_chk("T2_BARE_VS_SV39_SWEEP", sweep_ok, (uint64_t)steps, (uint64_t)cfg_l1d,
                     &pass_cnt, &fail_cnt);
    }

    // ------------------------------------------------------------------------
    // CHECK 3: Fixed-VA ARM Cortex-M Thumb-2 Relocation from W25Q64 XIP Flash
    //   * ARM Fixed Flash VA 0x0800_0000 (R+X, W=0) -> Real W25Q64 XIP Flash!
    //   * ARM Fixed SRAM  VA 0x2000_0000 (R+W, X=0) -> 64 KiB On-Chip SRAM!
    //   * Executes live Thumb-2 Fib(25) & BSort32 + proves W^X store mcause=15!
    // ------------------------------------------------------------------------
    {
        uint32_t t2_flt = 0, t2_st = 0;
        int pk_rc = chimera_load_thumb2_pack(0, &t2_flt, &t2_st);

        mmu_pt_reset(&ctx);
        uint64_t root = mmu_pt_alloc(&ctx);
        uint64_t guest_xip_pa = (uint64_t)(uintptr_t)&g_mmubench_xip_guest_page;
        uint64_t fib_pa       = (uint64_t)(uintptr_t)g_t2_fib_bin;
        uint64_t bsort_pa     = (uint64_t)(uintptr_t)g_t2_bsort_bin;

        mmu_pt_map_4k(&ctx, root, VA_SCODE_BASE, PA_SCODE_BASE, PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);
        // ARM Cortex-M Fixed Flash VA 0x0800_0000..0x0800_4FFF (R+X, W=0!) -> Real W25Q64 XIP Flash
        mmu_pt_map_4k(&ctx, root, 0x08000000ULL, guest_xip_pa,                       PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);
        mmu_pt_map_4k(&ctx, root, 0x08001000ULL, fib_pa & ~0xFFFULL,                 PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);
        mmu_pt_map_4k(&ctx, root, 0x08002000ULL, (fib_pa + 0x1000ULL) & ~0xFFFULL,   PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);
        mmu_pt_map_4k(&ctx, root, 0x08003000ULL, bsort_pa & ~0xFFFULL,               PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);
        mmu_pt_map_4k(&ctx, root, 0x08004000ULL, (bsort_pa + 0x1000ULL) & ~0xFFFULL, PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);
        // ARM Cortex-M Fixed SRAM VA 0x2000_0000..0x2000_1FFF (R+W, X=0!) -> 64 KiB On-Chip SRAM!
        mmu_pt_map_4k(&ctx, root, 0x20000000ULL, sram_data_pa,          PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);
        mmu_pt_map_4k(&ctx, root, 0x20001000ULL, sram_data_pa + 0x1000ULL, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);

        // Seed 32 unsorted int32 elements in physical On-Chip SRAM (+0x100 -> ARM VA 0x2000_0100!)
        volatile int32_t *sa = (volatile int32_t *)(uintptr_t)(sram_data_pa + 0x100ULL);
        for (int32_t i = 0; i < 32; ++i) sa[i] = ((i * 113 + 29) % 199) - 99;
        fence_rw();

        uint64_t t2_mode = (0x12ULL << 8) | (0xFFULL << 16) | (1ULL << 24) | (1ULL << 25) | (1ULL << 28);
        uint64_t tv_fib = 0, tv_bs = 0, tv_wx1 = 0, tv_wx2 = 0;
        uint64_t c_fib = 0, c_bs = 0, c_wx1 = 0, c_wx2 = 0;

        mmu_trap_enter(&ctx);
        csr_write(satp, mmu_make_satp(20U, root));
        sfence_all();

        // ARM Fixed VAs in Chimera-Nano: LMBASE = 0x2000_0000 (SRAM), CBASE = 0x0800_0000 (Flash)
        csr_write(0x7C4, 0x20000000ULL);
        csr_write(0x7C5, 0x00002000ULL);
        csr_write(0x7DB, 0x08000000ULL);
        csr_write(0x7E2, 0x00005000ULL);
        csr_write(0x7DC, 0ULL);
        csr_write(0x7E3, 0ULL);
        fence_i();

        // 3A. Live Thumb-2 Fib(25) directly from W25Q64 XIP Flash at VA 0x0800_1xxx
        for (uint64_t i = 0; i < 16ULL; ++i) mmu_set_gloc(i, 0ULL);
        mmu_set_gloc(0, 24ULL);
        mmu_set_gloc(13, 0x1F00ULL);
        mmu_set_gloc(14, 0xFFFFFFFFULL);
        uint64_t fib_va = 0x08001000ULL + (fib_pa & 0xFFFULL);
        c_fib = mmubench_launch_chimera_priv_asm(fib_va, t2_mode, 5000000ULL,
                                                 MMU_MS_MPP_S|MMU_MS_FS_VS, &tv_fib);

        // 3B. Live Thumb-2 BSort32 directly from W25Q64 XIP Flash -> sorting ARM SRAM VA 0x2000_0100
        for (uint64_t i = 0; i < 16ULL; ++i) mmu_set_gloc(i, 0ULL);
        mmu_set_gloc(0, 0x0100ULL);
        mmu_set_gloc(1, 32ULL);
        mmu_set_gloc(13, 0x1F00ULL);
        mmu_set_gloc(14, 0xFFFFFFFFULL);
        uint64_t bsort_va = 0x08003000ULL + (bsort_pa & 0xFFFULL);
        c_bs = mmubench_launch_chimera_priv_asm(bsort_va, t2_mode, 5000000ULL,
                                                MMU_MS_MPP_S|MMU_MS_FS_VS, &tv_bs);

        // 3C. W^X store trap on VA 0x0800_0000 (W=0): BOTH RV64 S-mode AND Thumb-2 str trap mcause=15!
        c_wx1 = mmubench_run_priv_asm(VA_S_STORE64, 0x08000000ULL, 0xDEADBEEFULL, 0,
                                      MMU_MS_MPP_S|MMU_MS_FS_VS, &tv_wx1, NULL, NULL);
        csr_write(0x7C4, 0x08000000ULL);
        csr_write(0x7C5, 0x00001000ULL);
        mmu_set_gloc(0, 0ULL);
        mmu_set_gloc(1, 0xDEADBEEFULL);
        mmu_set_gloc(14, 0xFFFFFFFFULL);
        c_wx2 = mmubench_launch_chimera_priv_asm(0x08000000ULL, t2_mode, 100000ULL,
                                                 MMU_MS_MPP_S|MMU_MS_FS_VS, &tv_wx2);
        mmu_trap_leave(&ctx);

        int sorted_ok = 1;
        for (int i = 1; i < 32; ++i) {
            if (sa[i - 1] > sa[i]) sorted_ok = 0;
        }
        uint32_t r_fib = (uint32_t)tv_fib;
        uint32_t r_bs  = (uint32_t)tv_bs;
        int ok3 = (pk_rc == 0) &&
                  (c_fib == EXC_CHIM_GUEST_RET && r_fib == T2_GOLDEN_FIB25) &&
                  (c_bs  == EXC_CHIM_GUEST_RET && r_bs  == T2_GOLDEN_BSORT32 && sorted_ok) &&
                  (c_wx1 == 15ULL && tv_wx1 == 0x08000000ULL) &&
                  (c_wx2 == 15ULL && tv_wx2 == 0x08000000ULL);
        con_puts("[MMUBENCH_THUMB2_RELOC] va_flash=0x08000000 va_sram=0x20000000 fib25=0x");
        con_put_hex(r_fib, 8);
        con_puts(" bsort32=0x"); con_put_hex(r_bs, 8);
        con_puts(" sorted="); con_put_u64((uint64_t)sorted_ok);
        con_puts(" wx_rv64_mcause="); con_put_u64(c_wx1);
        con_puts(" wx_t2_mcause="); con_put_u64(c_wx2);
        con_puts("\n");
        emit_mmu_chk("T3_THUMB2_FIXED_VA_RELOC_WX", ok3,
                     ((uint64_t)r_fib << 32) | (uint64_t)r_bs, (c_wx1 << 8) | c_wx2,
                     &pass_cnt, &fail_cnt);
    }

    // ------------------------------------------------------------------------
    // CHECK 4: Hardware Fault Containment: Svade A/D (12/13/15), W^X,
    //          Non-Canonical VA (12/13/15), SUM/MXR/MPRV, & PMP (1/5/7)
    // ------------------------------------------------------------------------
    {
        mmu_pt_reset(&ctx);
        uint64_t root = mmu_pt_alloc(&ctx);
        mmu_pt_map_4k(&ctx, root, VA_SCODE_BASE, PA_SCODE_BASE,             PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);
        mmu_pt_map_4k(&ctx, root, 0x10001000ULL, sram_data_pa + 0x0000ULL,  PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);
        mmu_pt_map_4k(&ctx, root, 0x10002000ULL, sram_data_pa + 0x1000ULL,  PTE_V|PTE_R|PTE_W|PTE_U|PTE_A|PTE_D, PBMT_PMA);
        mmu_pt_map_4k(&ctx, root, 0x10003000ULL, sram_data_pa + 0x2000ULL,  PTE_V|PTE_X|PTE_A, PBMT_PMA);
        mmu_pt_map_4k(&ctx, root, 0x10004000ULL, sram_data_pa + 0x3000ULL,  PTE_V|PTE_R|PTE_W, PBMT_PMA);        // A=0
        mmu_pt_map_4k(&ctx, root, 0x10005000ULL, sram_data_pa + 0x3000ULL,  PTE_V|PTE_R|PTE_W|PTE_A, PBMT_PMA);  // D=0
        mmu_pt_map_4k(&ctx, root, 0x10006000ULL, PA_SCODE_BASE,             PTE_V|PTE_R|PTE_X, PBMT_PMA);        // A=0 fetch
        mmu_pt_map_4k(&ctx, root, 0x10007000ULL, PA_SCODE_BASE,             PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);  // W=0
        mmu_pt_map_4k(&ctx, root, 0x10008000ULL, sram_data_pa + 0x0000ULL,  PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA); // X=0
        // Map Svpbmt NC/IO/PMA test pages to DDR3 (0x4010_4000), which IS cached by BOTH Tile-L0 & 16 KiB L1D!
        mmu_pt_map_4k(&ctx, root, 0x10009000ULL, ddr_data_pa + 0x4000ULL,   PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_NC);
        mmu_pt_map_4k(&ctx, root, 0x1000A000ULL, ddr_data_pa + 0x4000ULL,   PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_IO);
        mmu_pt_map_4k(&ctx, root, 0x1000B000ULL, ddr_data_pa + 0x4000ULL,   PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);
        mmu_pt_map_4k(&ctx, root, 0x1000C000ULL, sram_data_pa + 0x5000ULL,  PTE_V|PTE_R|PTE_W|PTE_X|PTE_A|PTE_D, PBMT_PMA);

        *(volatile uint64_t *)(uintptr_t)(sram_data_pa + 0x0000ULL) = 0x1111222233334444ULL;
        *(volatile uint64_t *)(uintptr_t)(sram_data_pa + 0x1000ULL) = 0x5050111122223333ULL;
        *(volatile uint64_t *)(uintptr_t)(sram_data_pa + 0x2000ULL) = 0xA0A0444455556666ULL;
        *(volatile uint64_t *)(uintptr_t)(sram_data_pa + 0x3000ULL) = 0xB0B0777788889999ULL;
        *(volatile uint64_t *)(uintptr_t)(ddr_data_pa  + 0x4000ULL) = 0xC0C0AABBCCDDEEFFULL;
        *(volatile uint64_t *)(uintptr_t)(sram_data_pa + 0x5000ULL) = 0x0000007300000013ULL; // nop; ecall
        fence_rw();

        uint64_t tv = 0, rv = 0, a1_out = 0, a2_out = 0;
        uint64_t c_a0_f, c_a0_l, c_d0_s, c_wx_s, c_wx_x;
        uint64_t c_nc_f, c_nc_l, c_nc_s, tv_nc_l = 0;
        uint64_t c_sum0, c_sum1, rv_sum1 = 0, c_mxr0, c_mxr1, rv_mxr1 = 0, c_mprv, rv_mprv = 0;
        uint64_t c_pmp_x = 1ULL, c_pmp_r = 5ULL, c_pmp_w = 7ULL;
        uint64_t dl0_nc, dl1_nc, dl0_io, dl1_io, dl0_pma_h;
        uint64_t c_pbmt_nc, c_pbmt_io, c_pbmt_pma;
        uint64_t dl0_flt, dl1_flt, flt_a1 = 0, flt_a2 = 0, c_flt_dep;

        mmu_trap_enter(&ctx);
        csr_write(satp, mmu_make_satp(21U, root));
        sfence_all();

        // 4A. Svade A/D & W^X
        c_a0_f = mmubench_run_priv_asm(0x10006000ULL + (VA_S_EXEC_OK - VA_SCODE_BASE), 0, 0, 0,
                                       MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &rv, NULL);
        c_a0_l = mmubench_run_priv_asm(VA_S_LOAD64,  0x10004000ULL, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &rv, NULL);
        c_d0_s = mmubench_run_priv_asm(VA_S_STORE64, 0x10005000ULL, 0x1234ULL, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &rv, NULL);
        c_wx_s = mmubench_run_priv_asm(VA_S_STORE64, 0x10007000ULL, 0x1234ULL, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &rv, NULL);
        c_wx_x = mmubench_run_priv_asm(0x10008000ULL, 0, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &rv, NULL);

        // 4B. Non-canonical VA traps (bit 39 = 1, bit 38 = 0 -> 0x0000_0080_0000_0000)
        const uint64_t NONCANON_VA = 0x0000008000000000ULL;
        c_nc_f = mmubench_run_priv_asm(NONCANON_VA, 0, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &rv, NULL);
        c_nc_l = mmubench_run_priv_asm(VA_S_LOAD64,  NONCANON_VA, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv_nc_l, &rv, NULL);
        c_nc_s = mmubench_run_priv_asm(VA_S_STORE64, NONCANON_VA, 0x1234ULL, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &rv, NULL);

        // 4C. SUM / MXR / MPRV
        c_sum0 = mmubench_run_priv_asm(VA_S_LOAD64, 0x10002000ULL, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &rv, NULL);
        c_sum1 = mmubench_run_priv_asm(VA_S_LOAD64, 0x10002000ULL, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS|MMU_MS_SUM, &tv, &rv_sum1, NULL);
        c_mxr0 = mmubench_run_priv_asm(VA_S_LOAD64, 0x10003000ULL, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &rv, NULL);
        c_mxr1 = mmubench_run_priv_asm(VA_S_LOAD64, 0x10003000ULL, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS|MMU_MS_MXR, &tv, &rv_mxr1, NULL);
        c_mprv = mmubench_mprv_load64_asm(0x10001000ULL, MMU_MS_MPP_S|MMU_MS_MPRV|MMU_MS_FS_VS, &rv_mprv, &tv);

        // 4D. Svpbmt NC/IO bypassing BOTH Tile-L0 & 16 KiB L1D!
        L0_CTRL = l0_make_ctrl(1U, 1U, ddr_lat, 3U, 0U);
        for (volatile int d = 0; d < 16; ++d) {}
        c_pbmt_nc = mmubench_run_priv_asm(VA_S_LPLOOP, 0x10009000ULL, 16ULL, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &rv, NULL);
        dl0_nc = g_mmu_pmu_delta[0] + g_mmu_pmu_delta[1];
        dl1_nc = g_mmu_pmu_delta[2] + g_mmu_pmu_delta[3];

        c_pbmt_io = mmubench_run_priv_asm(VA_S_LPLOOP, 0x1000A000ULL, 16ULL, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &rv, NULL);
        dl0_io = g_mmu_pmu_delta[0] + g_mmu_pmu_delta[1];
        dl1_io = g_mmu_pmu_delta[2] + g_mmu_pmu_delta[3];

        c_pbmt_pma = mmubench_run_priv_asm(VA_S_LPLOOP, 0x1000B000ULL, 16ULL, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &rv, NULL);
        dl0_pma_h = g_mmu_pmu_delta[0];

        // 4E. Zero Transient Data & Zero Tile-L0/L1D Allocation on Svade A=0 Fault!
        L0_CTRL = l0_make_ctrl(1U, 1U, ddr_lat, 3U, 0U);
        for (volatile int d = 0; d < 16; ++d) {}
        c_flt_dep = mmubench_run_priv_asm(VA_S_LD_DEP, 0x10004000ULL, 0xCAFE0001ULL, 0xBEEF0002ULL,
                                          MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &a1_out, &a2_out);
        dl0_flt = g_mmu_pmu_delta[0] + g_mmu_pmu_delta[1];
        dl1_flt = g_mmu_pmu_delta[2] + g_mmu_pmu_delta[3];
        flt_a1 = a1_out;
        flt_a2 = a2_out;

        // 4F. PMP Enforcement (mcause=1, 5, 7) on Sv39-translated PA
        if (cfg_pmp) {
            uint64_t pmp_pa = sram_data_pa + 0x5000ULL;
            csr_write(0x3B0, pmp_pa >> 2);
            csr_write(0x3B1, (pmp_pa + 0x1000ULL) >> 2);
            csr_write(0x3B7, 0x003FFFFFFFFFFFFFULL);
            // TOR R+W (X=0) -> fetch fault mcause=1
            csr_write(0x3A0, ((0x08ULL | 0x03ULL) << 8) | (0x1FULL << 56));
            sfence_all();
            c_pmp_x = mmubench_run_priv_asm(0x1000C000ULL, 0, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &rv, NULL);
            // TOR R-only (W=0) -> store fault mcause=7
            csr_write(0x3A0, ((0x08ULL | 0x01ULL) << 8) | (0x1FULL << 56));
            sfence_all();
            c_pmp_w = mmubench_run_priv_asm(VA_S_STORE64, 0x1000C000ULL, 0x9999ULL, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &rv, NULL);
            // TOR NONE -> load fault mcause=5
            csr_write(0x3A0, (0x08ULL << 8) | (0x1FULL << 56));
            sfence_all();
            c_pmp_r = mmubench_run_priv_asm(VA_S_LOAD64, 0x1000C000ULL, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &rv, NULL);
            mmu_set_pmp_allow_all();
        }
        mmu_trap_leave(&ctx);

        int ok4a = (c_a0_f == 12ULL) && (c_a0_l == 13ULL) && (c_d0_s == 15ULL) &&
                   (c_wx_s == 15ULL) && (c_wx_x == 12ULL) &&
                   (c_nc_f == 12ULL) && (c_nc_l == 13ULL && tv_nc_l == NONCANON_VA) && (c_nc_s == 15ULL);
        int ok4b = (c_sum0 == 13ULL) && (c_sum1 == 9ULL && rv_sum1 == 0x5050111122223333ULL) &&
                   (c_mxr0 == 13ULL) && (c_mxr1 == 9ULL && rv_mxr1 == 0xA0A0444455556666ULL) &&
                   (c_mprv == 0ULL && rv_mprv == 0x1111222233334444ULL) &&
                   (c_pmp_x == 1ULL && c_pmp_r == 5ULL && c_pmp_w == 7ULL);
        int ok4c = (c_pbmt_nc == 9ULL && dl0_nc == 0ULL && dl1_nc == 0ULL) &&
                   (c_pbmt_io == 9ULL && dl0_io == 0ULL && dl1_io == 0ULL) &&
                   (c_pbmt_pma == 9ULL && dl0_pma_h >= 14ULL);
        int ok4d = (c_flt_dep == 13ULL) && (dl0_flt == 0ULL && dl1_flt == 0ULL) &&
                   (flt_a1 == 0xCAFE0001ULL && flt_a2 == 0xBEEF0002ULL);

        emit_mmu_chk("T4A_SVADE_AD_WX_NONCANON", ok4a,
                     (c_a0_f << 32) | (c_a0_l << 24) | (c_d0_s << 16) | (c_nc_l << 8) | c_nc_s,
                     tv_nc_l, &pass_cnt, &fail_cnt);
        emit_mmu_chk("T4B_SUM_MXR_MPRV_PMP", ok4b,
                     (c_sum0 << 24) | (c_mxr0 << 16) | (c_pmp_x << 8) | (c_pmp_r << 4) | c_pmp_w,
                     rv_mprv, &pass_cnt, &fail_cnt);
        emit_mmu_chk("T4C_SVPBMT_NC_IO_BYPASS", ok4c,
                     (dl0_nc << 24) | (dl1_nc << 16) | (dl0_io << 8) | dl1_io, dl0_pma_h,
                     &pass_cnt, &fail_cnt);
        emit_mmu_chk("T4D_RV64_FAULT_ZERO_TRANSIENT_ALLOC", ok4d,
                     (c_flt_dep << 32) | (dl0_flt << 16) | dl1_flt,
                     (flt_a1 << 32) | (flt_a2 & 0xFFFFFFFFULL), &pass_cnt, &fail_cnt);
    }

    // ------------------------------------------------------------------------
    // CHECK 5: ASID Isolation + Global (G=1) Persistence + SFENCE.VMA (4 Forms)
    // ------------------------------------------------------------------------
    {
        *(volatile uint64_t *)(uintptr_t)(sram_data_pa + 0x0000ULL) = 0xAAAA111122223333ULL; // ASID1 non-global
        *(volatile uint64_t *)(uintptr_t)(sram_data_pa + 0x1000ULL) = 0xBBBB444455556666ULL; // ASID2 non-global
        *(volatile uint64_t *)(uintptr_t)(sram_data_pa + 0x2000ULL) = 0x6666111122223333ULL; // Global v1
        *(volatile uint64_t *)(uintptr_t)(sram_data_pa + 0x3000ULL) = 0x7777444455556666ULL; // Global v2
        fence_rw();

        // Both roots fit in 6 pages total (3 each: L2 + L1 + L0 since 0x1000_xxxx share vpn2=0, vpn1=128!)
        mmu_pt_reset(&ctx);
        uint64_t root1 = mmu_pt_alloc(&ctx);
        mmu_pt_map_4k(&ctx, root1, VA_SCODE_BASE, PA_SCODE_BASE,            PTE_V|PTE_R|PTE_X|PTE_G|PTE_A, PBMT_PMA);
        mmu_pt_map_4k(&ctx, root1, 0x10001000ULL, sram_data_pa + 0x0000ULL, PTE_V|PTE_R|PTE_A, PBMT_PMA);       // G=0
        mmu_pt_map_4k(&ctx, root1, 0x10002000ULL, sram_data_pa + 0x2000ULL, PTE_V|PTE_R|PTE_G|PTE_A, PBMT_PMA); // G=1

        uint64_t root2 = mmu_pt_alloc(&ctx);
        mmu_pt_map_4k(&ctx, root2, VA_SCODE_BASE, PA_SCODE_BASE,            PTE_V|PTE_R|PTE_X|PTE_G|PTE_A, PBMT_PMA);
        mmu_pt_map_4k(&ctx, root2, 0x10001000ULL, sram_data_pa + 0x1000ULL, PTE_V|PTE_R|PTE_A, PBMT_PMA);       // G=0
        mmu_pt_map_4k(&ctx, root2, 0x10002000ULL, sram_data_pa + 0x3000ULL, PTE_V|PTE_R|PTE_G|PTE_A, PBMT_PMA); // G=1
        fence_rw();

        uint64_t tv = 0;
        uint64_t v_a1 = 0, v_g1 = 0, v_a2 = 0, v_g2_cached = 0, v_a1_back = 0;
        uint64_t v_g2_after_asid_fence = 0, v_g2_after_va_fence = 0;
        uint64_t w_back_delta = 0;

        mmu_trap_enter(&ctx);
        sfence_all();
        // 1. ASID=1: warm non-global & global entries into 16-entry TLB
        csr_write(satp, mmu_make_satp(1U, root1));
        (void)mmubench_run_priv_asm(VA_S_LOAD64, 0x10001000ULL, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &v_a1, NULL);
        (void)mmubench_run_priv_asm(VA_S_LOAD64, 0x10002000ULL, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &v_g1, NULL);

        // 2. Switch to ASID=2 WITHOUT sfence.vma:
        //    non-global VA 0x1000_1000 -> ASID=2 value (0xBBBB...);
        //    global VA 0x1000_2000 (G=1) -> hits global TLB entry from ASID=1 (0x6666...)!
        csr_write(satp, mmu_make_satp(2U, root2));
        (void)mmubench_run_priv_asm(VA_S_LOAD64, 0x10001000ULL, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &v_a2, NULL);
        (void)mmubench_run_priv_asm(VA_S_LOAD64, 0x10002000ULL, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &v_g2_cached, NULL);

        // 3. Switch back to ASID=1 WITHOUT sfence.vma: hits main TLB with 0 walks!
        uint64_t wb0 = MMU_PMU_WALKS;
        csr_write(satp, mmu_make_satp(1U, root1));
        (void)mmubench_run_priv_asm(VA_S_LOAD64, 0x10001000ULL, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &v_a1_back, NULL);
        w_back_delta = MMU_PMU_WALKS - wb0;

        // 4. Switch to ASID=2 and run `sfence.vma zero, asid=2` (flushes ASID=2 non-global, keeps G=1!)
        csr_write(satp, mmu_make_satp(2U, root2));
        sfence_asid(2ULL);
        (void)mmubench_run_priv_asm(VA_S_LOAD64, 0x10002000ULL, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &v_g2_after_asid_fence, NULL);

        // 5. Run `sfence.vma va=0x10002000, zero` (invalidates G=1 too!) -> now fetches fresh 0x7777...
        sfence_va(0x10002000ULL);
        (void)mmubench_run_priv_asm(VA_S_LOAD64, 0x10002000ULL, 0, 0, MMU_MS_MPP_S|MMU_MS_FS_VS, &tv, &v_g2_after_va_fence, NULL);

        // 6. Exercise 4th form `sfence.vma va, asid` + full `sfence.vma zero, zero`
        sfence_va_asid(0x10001000ULL, 2ULL);
        sfence_all();
        mmu_trap_leave(&ctx);

        int ok5 = (v_a1 == 0xAAAA111122223333ULL) &&
                  (v_g1 == 0x6666111122223333ULL) &&
                  (v_a2 == 0xBBBB444455556666ULL) &&
                  (v_g2_cached == 0x6666111122223333ULL) &&
                  (v_a1_back == 0xAAAA111122223333ULL && w_back_delta == 0ULL) &&
                  (v_g2_after_asid_fence == 0x6666111122223333ULL) &&
                  (v_g2_after_va_fence == 0x7777444455556666ULL);
        emit_mmu_chk("T5_ASID_GLOBAL_SFENCE_4FORMS", ok5,
                     (v_g2_cached >> 32) | ((v_g2_after_va_fence >> 32) << 32), w_back_delta,
                     &pass_cnt, &fail_cnt);
    }

    // ------------------------------------------------------------------------
    // CHECK 6: Chimera-Nano Wasm 66-Bit OOB -> Sv39 Unmapped Guard Page
    //          (Strict Priority + Zero Transient Data + Zero L0/L1D Alloc!)
    // ------------------------------------------------------------------------
    {
        uint32_t w_flt = 0, w_st = 0;
        int pk_rc = chimera_load_pack(0, &w_flt, &w_st);

        mmu_pt_reset(&ctx);
        uint64_t root = mmu_pt_alloc(&ctx);
        uint64_t guest_xip_pa = (uint64_t)(uintptr_t)&g_mmubench_xip_guest_page;
        mmu_pt_map_4k(&ctx, root, 0x10000000ULL, guest_xip_pa, PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);
        // Map 1 valid 4 KiB Wasm linear-memory page at VA 0x5000_0000; leave 0x5000_1000 UNMAPPED!
        mmu_pt_map_4k(&ctx, root, 0x50000000ULL, sram_data_pa, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_PMA);
        *(volatile uint32_t *)(uintptr_t)sram_data_pa = 0x12345678U;
        fence_rw();

        uint64_t w_mode_cold = (3ULL << 8) | ((uint64_t)CHIMERA_COND_POP_OP << 16) | (1ULL << 24) | (1ULL << 25);
        uint64_t w_mode_warm = (3ULL << 8) | ((uint64_t)CHIMERA_COND_POP_OP << 16);
        uint64_t probe_ld_va = 0x10000000ULL + (uint64_t)offsetof(mmubench_xip_guest_page_t, wasm_probe_load);
        uint64_t probe_st_va = 0x10000000ULL + (uint64_t)offsetof(mmubench_xip_guest_page_t, wasm_probe_store);
        uint64_t tv = 0, tv_grd_ld = 0, tv_grd_st = 0;
        uint64_t c_warm = 0, c_oob = 0, c_grd_ld = 0, c_grd_st = 0;
        uint64_t oob_dw = 0, oob_dl0 = 0, oob_dl1 = 0, grd_dl0 = 0, grd_dl1 = 0;
        uint32_t oob_l1 = 0, oob_l2 = 0, grd_l1 = 0, grd_l2 = 0;

        mmu_trap_enter(&ctx);
        csr_write(satp, mmu_make_satp(22U, root));
        sfence_all();

        csr_write(0x7C4, 0x50000000ULL);
        csr_write(0x7C5, 0x00001000ULL); // 4 KiB guest limit
        csr_write(0x7DB, 0x10000000ULL);
        csr_write(0x7E2, 0x00001000ULL);
        csr_write(0x7DC, 0x50000000ULL);
        csr_write(0x7E3, 0x00001000ULL);
        csr_write(0x7D2, 0ULL);
        csr_write(0x7DE, (1ULL << 63) | (0x1000ULL << 16));
        fence_i();

        // Warm UOC + uITLB on valid offset 0
        mmu_set_gloc(0, 0ULL); mmu_set_gloc(1, 0xCAFE0001ULL); mmu_set_gloc(2, 0xBEEF0002ULL);
        c_warm = mmubench_launch_chimera_priv_asm(probe_ld_va, w_mode_cold, 1000000ULL,
                                                  MMU_MS_MPP_S|MMU_MS_FS_VS, &tv);

        // 6A. 66-bit OOB (offset 0x1000 == LMLIM) traps mcause=20 BEFORE Sv39 walk/alloc!
        mmu_set_gloc(0, 0x1000ULL); mmu_set_gloc(1, 0xCAFE0001ULL); mmu_set_gloc(2, 0xBEEF0002ULL);
        c_oob = mmubench_launch_chimera_priv_asm(probe_ld_va, w_mode_warm, 1000000ULL,
                                                 MMU_MS_MPP_S|MMU_MS_FS_VS, &tv);
        oob_dw  = g_mmu_pmu_delta[4];
        oob_dl0 = g_mmu_pmu_delta[0] + g_mmu_pmu_delta[1];
        oob_dl1 = g_mmu_pmu_delta[2] + g_mmu_pmu_delta[3];
        oob_l1  = (uint32_t)mmu_get_gloc(1);
        oob_l2  = (uint32_t)mmu_get_gloc(2);

        // 6B. Raise LMLIM to 0x2000 so offset 0x1000 passes I08 -> hits unmapped Sv39 guard page 0x5000_1000!
        csr_write(0x7C5, 0x00002000ULL);
        mmu_set_gloc(0, 0x1000ULL); mmu_set_gloc(1, 0xCAFE0001ULL); mmu_set_gloc(2, 0xBEEF0002ULL);
        c_grd_ld = mmubench_launch_chimera_priv_asm(probe_ld_va, w_mode_warm, 1000000ULL,
                                                    MMU_MS_MPP_S|MMU_MS_FS_VS, &tv_grd_ld);
        grd_dl0 = g_mmu_pmu_delta[0] + g_mmu_pmu_delta[1];
        grd_dl1 = g_mmu_pmu_delta[2] + g_mmu_pmu_delta[3];
        grd_l1  = (uint32_t)mmu_get_gloc(1);
        grd_l2  = (uint32_t)mmu_get_gloc(2);

        mmu_set_gloc(0, 0x1000ULL); mmu_set_gloc(1, 0xDEADBEEFULL);
        c_grd_st = mmubench_launch_chimera_priv_asm(probe_st_va, w_mode_cold, 1000000ULL,
                                                    MMU_MS_MPP_S|MMU_MS_FS_VS, &tv_grd_st);
        mmu_trap_leave(&ctx);

        int ok6 = (pk_rc == 0) && (c_warm == EXC_CHIM_GUEST_RET) &&
                  (c_oob == EXC_CHIM_OOB && oob_dw == 0ULL && oob_dl0 == 0ULL && oob_dl1 == 0ULL &&
                   oob_l1 == 0xCAFE0001U && oob_l2 == 0xBEEF0002U) &&
                  (c_grd_ld == 13ULL && tv_grd_ld == 0x50001000ULL &&
                   c_grd_st == 15ULL && tv_grd_st == 0x50001000ULL &&
                   grd_dl0 == 0ULL && grd_dl1 == 0ULL &&
                   grd_l1 == 0xCAFE0001U && grd_l2 == 0xBEEF0002U);
        emit_mmu_chk("T6_CHIMERA_OOB_AND_SV39_GUARD_ZERO_ALLOC", ok6,
                     (c_oob << 16) | (c_grd_ld << 8) | c_grd_st,
                     (oob_dw << 32) | (grd_dl0 << 16) | grd_dl1, &pass_cnt, &fail_cnt);
    }

    // ------------------------------------------------------------------------
    // 5. Restore All Hardware CSRs, L0/L2 State, & Live 3D Wasm Demo Payloads
    // ------------------------------------------------------------------------
    csr_write(satp, 0ULL);
    sfence_all();
    csr_write(0x306, ctx.saved_mcounteren);
    csr_write(0x30A, ctx.saved_menvcfg);
    if (cfg_pmp) {
        csr_write(0x3A0, 0ULL);
        csr_write(0x3B0, ctx.saved_pmpaddr[0]);
        csr_write(0x3B1, ctx.saved_pmpaddr[1]);
        csr_write(0x3B2, ctx.saved_pmpaddr[2]);
        csr_write(0x3B3, ctx.saved_pmpaddr[3]);
        csr_write(0x3B4, ctx.saved_pmpaddr[4]);
        csr_write(0x3B5, ctx.saved_pmpaddr[5]);
        csr_write(0x3B6, ctx.saved_pmpaddr[6]);
        csr_write(0x3B7, ctx.saved_pmpaddr[7]);
        csr_write(0x3A0, ctx.saved_pmpcfg0);
        sfence_all();
    }
    l2_set_cfg(1U, ctx.saved_l2_lat, 0U);
    L0_CTRL = (ctx.saved_l0_ctrl & 0x000F3F05ULL) | (1ULL << 1);
    for (volatile int d = 0; d < 16; ++d) {}

    // Snapshot live hardware PMU deltas across entire mmubench run!
    uint64_t dl0_h   = L0_HITS        - pmu_l0_h0;
    uint64_t dl0_m   = L0_MISSES      - pmu_l0_m0;
    uint64_t dl1d_h  = L1D_PMU_HITS   - pmu_l1d_h0;
    uint64_t dl1d_m  = L1D_PMU_MISSES - pmu_l1d_m0;
    uint64_t dl1i_h  = ICACHE_HITS    - pmu_l1i_h0;
    uint64_t dl1i_m  = ICACHE_MISSES  - pmu_l1i_m0;
    uint64_t dxip_h  = XIP_CACHE_HITS - pmu_xip_h0;
    uint64_t dxip_m  = XIP_CACHE_MISSES - pmu_xip_m0;
    uint64_t dmmu_h  = MMU_PMU_HITS   - pmu_mmu_h0;
    uint64_t dmmu_m  = MMU_PMU_MISSES - pmu_mmu_m0;
    uint64_t dmmu_w  = MMU_PMU_WALKS  - pmu_mmu_w0;
    uint64_t dmmu_f  = MMU_PMU_FAULTS - pmu_mmu_f0;
    uint64_t dsram_r = SRAM_PMU_RD    - pmu_sram_r0;
    uint64_t dsram_w = SRAM_PMU_WR    - pmu_sram_w0;
    uint64_t dsram_o = SRAM_PMU_OOB   - pmu_sram_o0;

    // Restore 3D Wasm pack, stage payloads, & verify canaries intact!
    chimera_stage_payloads();
    {
        uint32_t rf = 0, rs = 0;
        (void)chimera_load_pack(0, &rf, &rs);
    }
    uint32_t bad_can = container_verify_canaries();
    if (bad_can != 0U) {
        container_init_canaries();
        fail_cnt++;
    }

    con_puts("[MMUBENCH_PMU] L0_2K="); con_put_u64(dl0_h); con_putc('/'); con_put_u64(dl0_h + dl0_m);
    con_puts(" ("); con_put_pct_x10(dl0_h, dl0_m); con_puts(")");
    con_puts(" L1D_16K="); con_put_u64(dl1d_h); con_putc('/'); con_put_u64(dl1d_h + dl1d_m);
    con_puts(" ("); con_put_pct_x10(dl1d_h, dl1d_m); con_puts(")");
    con_puts(" L1I_32K="); con_put_u64(dl1i_h); con_putc('/'); con_put_u64(dl1i_h + dl1i_m);
    con_puts(" ("); con_put_pct_x10(dl1i_h, dl1i_m); con_puts(")\n");

    con_puts("[MMUBENCH_PMU2] XIP_32K="); con_put_u64(dxip_h); con_putc('/'); con_put_u64(dxip_h + dxip_m);
    con_puts(" ("); con_put_pct_x10(dxip_h, dxip_m); con_puts(")");
    con_puts(" TLB_16E="); con_put_u64(dmmu_h); con_putc('/'); con_put_u64(dmmu_h + dmmu_m);
    con_puts(" ("); con_put_pct_x10(dmmu_h, dmmu_m); con_puts(")");
    con_puts(" walks="); con_put_u64(dmmu_w);
    con_puts(" faults="); con_put_u64(dmmu_f);
    con_puts(" sram_rd="); con_put_u64(dsram_r);
    con_puts(" sram_wr="); con_put_u64(dsram_w);
    con_puts(" sram_oob="); con_put_u64(dsram_o);
    con_puts("\n");

    con_puts("[MMUBENCH SUMMARY] pass="); con_put_u64((uint64_t)pass_cnt);
    con_puts(" fail="); con_put_u64((uint64_t)fail_cnt);
    con_puts(" canary_corrupt="); con_put_u64(bad_can);
    con_puts((fail_cnt == 0 && bad_can == 0U) ? " PASS\n" : " FAIL\n");
    con_puts("====================================================================\n");
}
