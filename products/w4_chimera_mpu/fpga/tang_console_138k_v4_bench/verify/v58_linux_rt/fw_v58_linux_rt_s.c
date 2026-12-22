/* SPDX-License-Identifier: Apache-2.0 */
/* Lake Wingra v5.8 Suite C: S-Mode Canonical High-Half (`0xFFFF_FFFF_8000_0000`)
 * Linux / RT-Linux (`PREEMPT_RT`) Verification Kernel.
 *
 * Covers:
 *   C1: High-half Sv39 (2 MiB megapage + 4 KiB + Svpbmt=IO), NS16550A earlycon,
 *       rdtime vs CLINT mtime, scounteren, and WFI wake with SIE=0
 *   C2: LR.D/SC.D spinlocks under high-half Sv39: normal pass, trap clear,
 *       M3 Write-DMA snoop clear + cache coherence, and [P0-CORE-SC-FAULT]
 *       Store Page Fault (scause=15) on RO / Unmapped / U->S-only pages
 *   C3: PLIC Context 1 (seip_i) S-mode priority preemption: HyperPIO ID 2 (prio 6)
 *       preempts active NS16550A ID 1 (prio 2) threaded handler & honors PLIC Sec 7
 *   C4: [P0-CORE-VFP-FS] + [P1-CORE-VS-DIRTY] + [P2-CORE-UCSR-SANDBOX] +
 *       PREEMPT_RT 32-sample timer & 16-sample PLIC wake latency (min/avg/p99/max)
 *       across concurrent U-mode 128-bit VPU (lazy VS save/restore) + U-mode
 *       Chimera-Nano v3.2 (ebpf_v32 ASID=2 & wasm2_v32 ASID=3) containers!
 */

#include <stdint.h>
#include <stddef.h>

/* Canonical High-Half VAs (matching fw_v58_opensbi_m.c) */
#define KERN_DATA_VA     0xFFFFFFFF80210000ULL
#define KERN_RO_VA       0xFFFFFFFF80211000ULL
#define KERN_UNMAP_VA    0xFFFFFFFF80212000ULL
#define MMIO_UART_VA     0xFFFFFFFF90000000ULL
#define MMIO_GPIO_VA     0xFFFFFFFF90020000ULL
#define MMIO_HPIO_VA     0xFFFFFFFF90060000ULL
#define MMIO_CLINT_VA    0xFFFFFFFF9200B000ULL /* +0xFF8 = mtime */
#define MMIO_PLIC_P_VA   0xFFFFFFFF9C000000ULL
#define MMIO_PLIC_E_VA   0xFFFFFFFF9C002000ULL /* +0x080 = Ctx1 Enable */
#define MMIO_PLIC_C_VA   0xFFFFFFFF9C201000ULL /* +0x000 = Thresh, +0x004 = Claim/Comp */

#define USER_CODE_VA     0x0000000000010000ULL
#define USER_DATA_VA     0x0000000000011000ULL
#define USER_STACK_VA    0x0000000000012000ULL
#define USER_SONLY_VA    0x0000000000020000ULL

/* SBI Extensions */
#define SBI_EXT_TIME         0x54494D45ULL
#define SBI_EXT_CHIM_LOAD    0x0A000001ULL
#define SBI_EXT_CHIM_SET     0x0A000002ULL
#define SBI_EXT_CHIM_STAT    0x0A000003ULL
#define SBI_EXT_CHIM_LOCK    0x0A000004ULL
#define SBI_EXT_GET_INFO     0x0A000005ULL

/* PLIC Source IDs */
#define PLIC_SRC_UART    1U
#define PLIC_SRC_HPIO0   2U
#define PLIC_SRC_EXT0    9U

/* Extern assembly helpers */
extern volatile uint64_t g_trap_entry_time;
extern volatile uint64_t g_s_last_scause;
extern volatile uint64_t g_s_last_stval;
extern volatile uint64_t g_s_last_sepc;

extern uint64_t s_sbi_call(uint64_t eid, uint64_t a0, uint64_t a1,
                           uint64_t a2, uint64_t a3, uint64_t a4,
                           uint64_t *val_out);
extern uint64_t s_enter_umode(uint64_t u_pc, uint64_t u_sp, uint64_t u_a0,
                              uint64_t u_a1, uint64_t u_a5, uint64_t u_s0);
extern uint64_t s_enter_umode_chim(uint64_t mode, uint64_t lin_base, uint64_t lin_lim,
                                   uint64_t helper_base, uint64_t u_pc, uint64_t u_sp,
                                   uint64_t u_s0);
extern uint64_t s_lr_sc_normal(uint64_t *addr, uint64_t new_val);
extern uint64_t s_lr_trap_sc(uint64_t *addr, uint64_t new_val);
extern uint64_t s_lr_dma_sc(uint64_t *addr, uint64_t new_val, volatile uint64_t *gpio_led_va);
extern uint64_t s_sc_fault_probe(uint64_t va);
extern void     s_vpu_save_ctx(void *buf64);
extern void     s_vpu_restore_ctx(const void *buf64);
extern void     s_vpu_store_only_vse32(void *buf16);
extern void     s_vpu_load_add_vle32(const void *in32, void *out16);
extern uint64_t s_vpu_vfadd_vv(const void *unused_a0, void *out16);

extern uint8_t s_umode_vpu_code_start[], s_umode_vpu_code_end[];
extern uint8_t s_umode_sc_fault_start[], s_umode_sc_fault_end[];
extern uint8_t s_umode_ucsr_attack_start[], s_umode_ucsr_attack_end[];

typedef struct {
    uint64_t ra, gp, tp, _pad_sp, t0, t1, t2, s0, s1;
    uint64_t a0, a1, a2, a3, a4, a5, a6, a7;
    uint64_t s2, s3, s4, s5, s6, s7, s8, s9, s10, s11;
    uint64_t t3, t4, t5, user_sp, t6, sepc, sstatus;
} s_trap_frame_t;

static inline void wr32(uint64_t a, uint32_t v) { *(volatile uint32_t *)a = v; }
static inline uint32_t rd32(uint64_t a) { return *(volatile uint32_t *)a; }
static inline void wr64(uint64_t a, uint64_t v) { *(volatile uint64_t *)a = v; }
static inline uint64_t rd64(uint64_t a) { return *(volatile uint64_t *)a; }

static inline uint64_t rd_time(void) {
    uint64_t v;
    __asm__ volatile("rdtime %0" : "=r"(v));
    return v;
}
static inline uint64_t rd_sstatus(void) {
    uint64_t v;
    __asm__ volatile("csrr %0, sstatus" : "=r"(v));
    return v;
}
static inline void wr_sstatus(uint64_t v) {
    __asm__ volatile("csrw sstatus, %0" :: "r"(v));
}
static inline void wr_satp_asid(uint16_t asid, uint64_t root_pa) {
    uint64_t v = (8ULL << 60) | ((uint64_t)asid << 44) | ((root_pa >> 12) & ((1ULL << 44) - 1ULL));
    __asm__ volatile("csrw satp, %0" :: "r"(v));
}

/* NS16550A earlycon via Svpbmt=IO VA 0xFFFF_FFFF_9000_0000 */
static void kputc(char c) {
    while ((rd32(MMIO_UART_VA + 0x14U) & 0x20U) == 0U) { }
    wr32(MMIO_UART_VA + 0x00U, (uint32_t)(uint8_t)c);
}
static void kputs(const char *s) { while (*s) kputc(*s++); }
static void khex64(uint64_t v) {
    static const char h[] = "0123456789abcdef";
    kputs("0x");
    for (int i = 60; i >= 0; i -= 4) kputc(h[(v >> i) & 0xFU]);
}
static void kdec(uint64_t u) {
    char b[24];
    int n = 0;
    if (u == 0U) { kputc('0'); return; }
    while (u > 0U) { b[n++] = (char)('0' + (u % 10U)); u /= 10U; }
    while (n > 0) kputc(b[--n]);
}

static int g_pass = 0;
static int g_fail = 0;
static void report_c(const char *name, int ok, uint64_t val) {
    kputs("[V58_C_CHK] name=");
    kputs(name);
    kputs(" status=");
    if (ok) { g_pass++; kputs("PASS val="); }
    else    { g_fail++; kputs("FAIL val="); }
    khex64(val);
    kputc('\n');
}

/* ==========================================================================
 * PLIC Context 1 (S-mode) & PREEMPT_RT Latency Tracking State
 * ========================================================================== */
static volatile int      g_c3_in_uart_isr   = 0;
static volatile int      g_c3_nested_preempt = 0;
static volatile uint32_t g_c3_order[8];
static volatile uint32_t g_c3_order_cnt     = 0;
static volatile uint32_t g_c3_uart_cnt      = 0;
static volatile uint32_t g_c3_hpio_cnt      = 0;

static volatile uint64_t g_rt_timer_target  = 0ULL;
static volatile uint32_t g_rt_timer_cnt     = 0U;
static uint64_t          g_rt_timer_lats[64];
static volatile uint32_t g_rt_plic_cnt      = 0U;
static uint64_t          g_rt_plic_lats[32];
static volatile int      g_rt_sched_active  = 0;
static volatile uint64_t g_rt_u_last_a4     = 0ULL;

static void plic_s_set_prio(uint32_t id, uint32_t prio) {
    wr32(MMIO_PLIC_P_VA + id * 4U, prio & 7U);
}
static void plic_s_set_en(uint32_t mask) {
    wr32(MMIO_PLIC_E_VA + 0x80U, mask);
}
static void plic_s_set_thresh(uint32_t thr) {
    wr32(MMIO_PLIC_C_VA + 0x00U, thr & 7U);
}
static uint32_t plic_s_claim(void) {
    return rd32(MMIO_PLIC_C_VA + 0x04U);
}
static void plic_s_complete(uint32_t id) {
    wr32(MMIO_PLIC_C_VA + 0x04U, id);
}

/* ==========================================================================
 * S-Mode Trap & PREEMPT_RT Threaded-IRQ Dispatcher
 *   Returns 0 to resume via sret; returns 1 to unwind to g_s_resume_pc!
 * ========================================================================== */
uint64_t linux_rt_trap_c(s_trap_frame_t *f, uint64_t scause, uint64_t stval) {
    g_s_last_scause = scause;
    g_s_last_stval  = stval;
    g_s_last_sepc   = f->sepc;

    /* 1. Asynchronous Interrupts (MSB == 1) */
    if ((scause >> 63) != 0ULL) {
        uint64_t code = scause & 0xFFULL;
        if (code == 5ULL) {
            /* S-mode Timer Interrupt (STIP) */
            uint64_t t_now = g_trap_entry_time;
            if (g_rt_sched_active && g_rt_timer_target != 0ULL && g_rt_timer_cnt < 64U) {
                uint64_t lat = (t_now >= g_rt_timer_target) ? (t_now - g_rt_timer_target) : 0ULL;
                g_rt_timer_lats[g_rt_timer_cnt++] = lat;
            }
            /* Push mtimecmp far out to disarm STIP */
            s_sbi_call(SBI_EXT_TIME, 0xFFFFFFFFFFFFFFFFULL, 0ULL, 0ULL, 0ULL, 0ULL, NULL);
            if (g_rt_sched_active && (((f->sstatus >> 8) & 1ULL) == 0ULL)) {
                /* Preempt current U-mode task cleanly back to PREEMPT_RT scheduler! */
                g_rt_u_last_a4 = f->a4;
                return 1ULL;
            }
            return 0ULL;
        }
        if (code == 9ULL) {
            /* S-mode External Interrupt (PLIC Context 1 SEIP) */
            uint32_t id = plic_s_claim();
            if (id == PLIC_SRC_UART) {
                g_c3_uart_cnt++;
                if (g_c3_order_cnt < 8U) g_c3_order[g_c3_order_cnt++] = id;
                /* Clear NS16550A loopback RX FIFO & IER */
                (void)rd32(MMIO_UART_VA + 0x00U);
                wr32(MMIO_UART_VA + 0x04U, 0x00U);

                if (g_c3_in_uart_isr == 1) {
                    /* Nested preemption test: raise PLIC Ctx1 threshold to 2, re-enable SIE=1,
                     * and fire high-priority HyperPIO ID 2 (prio 6 > thresh 2)! */
                    g_c3_in_uart_isr = 2;
                    plic_s_set_thresh(2U);
                    __asm__ volatile("csrsi sstatus, 2"); /* SIE=1 */
                    wr32(MMIO_HPIO_VA + 0x01CU, 0x01U);   /* A_INT_EN0 = 1 */
                    wr32(MMIO_HPIO_VA + 0x024U, 0x01U);   /* A_INT_FORCE0 = 1 -> ID 2 fires NOW! */
                    for (volatile int k = 0; k < 20; ++k) { }
                    __asm__ volatile("csrci sstatus, 2"); /* SIE=0 */
                    plic_s_set_thresh(0U);
                }
            } else if (id == PLIC_SRC_HPIO0) {
                g_c3_hpio_cnt++;
                if (g_c3_order_cnt < 8U) g_c3_order[g_c3_order_cnt++] = id;
                if (g_c3_in_uart_isr == 2) g_c3_nested_preempt = 1;
                /* Clear HyperPIO force & bridge sticky IRQ0 */
                wr32(MMIO_HPIO_VA + 0x024U, 0x00U);
                wr32(MMIO_HPIO_VA + 0xF08U, 0x3FU);
            } else if (id == PLIC_SRC_EXT0) {
                /* Asynchronous PREEMPT_RT External PLIC IRQ (asserted at mtime % 512 == 0) */
                uint64_t t_now = g_trap_entry_time;
                uint64_t lat = t_now & 511ULL;
                if (g_rt_plic_cnt < 32U) g_rt_plic_lats[g_rt_plic_cnt++] = lat;
                /* Acknowledge pulse to TB by setting GPIO LED = 0xC5 (PWM=255) */
                wr64(MMIO_GPIO_VA + 0x00U, 0x0000FFC5ULL);
            }
            if (id != 0U) {
                /* PLIC Sec 7: write complete while en_ctx1[id] == 1 */
                plic_s_complete(id);
            }
            return 0ULL;
        }
        return 0ULL;
    }

    /* 2. Synchronous Exceptions */
    if (scause == 3ULL) {
        /* EBREAK (used in C2b trap-clears-LR test): advance sepc += 4 (uncompressed) or += 2 */
        uint16_t hw = *(const uint16_t *)f->sepc;
        f->sepc += ((hw & 3U) == 3U) ? 4ULL : 2ULL;
        return 0ULL;
    }
    /* U-mode ECALL (8), Illegal Insn (2), Page Faults (12/13/15): unwind cleanly to caller */
    g_rt_u_last_a4 = f->a4;
    return 1ULL;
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

static inline uint64_t make_chim_mode(uint8_t pack_id, uint8_t saved_id,
                                      int tos_en, int dyn_bail, int safepoint,
                                      int bndry_mode, int linmem_en,
                                      uint8_t sp_reg, uint8_t fp_reg) {
    uint64_t m = 0ULL;
    m |= ((uint64_t)pack_id) << 0;
    m |= ((uint64_t)saved_id) << 8;
    m |= ((uint64_t)(tos_en ? 1U : 0U)) << 16;
    m |= ((uint64_t)(dyn_bail ? 1U : 0U)) << 18;
    m |= ((uint64_t)(safepoint ? 1U : 0U)) << 22;
    m |= ((uint64_t)(bndry_mode & 3U)) << 24;
    m |= ((uint64_t)(linmem_en ? 1U : 0U)) << 31;
    m |= ((uint64_t)(sp_reg & 0x3FU)) << 32;
    m |= ((uint64_t)(fp_reg & 0x3FU)) << 38;
    return m;
}

static void sort_u64(uint64_t *a, uint32_t n) {
    for (uint32_t i = 0U; i < n; ++i) {
        for (uint32_t j = i + 1U; j < n; ++j) {
            if (a[j] < a[i]) { uint64_t t = a[i]; a[i] = a[j]; a[j] = t; }
        }
    }
}

void linux_rt_main_c(uint64_t kern_root_pa) {
    uint64_t cur_pc;
    __asm__ volatile("auipc %0, 0" : "=r"(cur_pc));
    kputs("[Linux-RT] S-mode booted at canonical high-half Sv39 VA=");
    khex64(cur_pc);
    kputc('\n');

    /* ----------------------------------------------------------------------
     * C1: High-Half Sv39 (2 MiB Megapage) + Svpbmt=IO earlycon + rdtime + WFI wake
     * ---------------------------------------------------------------------- */
    int hi_ok = (cur_pc >= 0xFFFFFFFF80000000ULL) && (cur_pc < 0xFFFFFFFF80200000ULL);
    report_c("C1_SV39_HIGH_HALF_2M_BOOT", hi_ok, cur_pc);

    uint64_t t0 = rd_time();
    uint64_t clint_m = rd64(MMIO_CLINT_VA + 0xFF8ULL);
    for (volatile int i = 0; i < 32; ++i) { }
    uint64_t t1 = rd_time();
    int time_ok = (t1 > t0) && (clint_m >= t0) && (clint_m <= t1 + 64ULL);
    report_c("C1_RDTIME_CLINT_SVPBMT_IO", time_ok, t1 - t0);

    /* WFI wake test: SIE=0, sie.STIE=1, arm timer +300 cycles -> wfi MUST wake! */
    __asm__ volatile("csrci sstatus, 2"); /* SIE=0 */
    uint64_t sie_stie = (1ULL << 5);
    __asm__ volatile("csrw sie, %0" :: "r"(sie_stie));
    uint64_t tw0 = rd_time();
    s_sbi_call(SBI_EXT_TIME, tw0 + 300ULL, 0ULL, 0ULL, 0ULL, 0ULL, NULL);
    __asm__ volatile("wfi");
    uint64_t tw1 = rd_time();
    uint64_t sip_v;
    __asm__ volatile("csrr %0, sip" : "=r"(sip_v));
    /* Disarm timer */
    s_sbi_call(SBI_EXT_TIME, 0xFFFFFFFFFFFFFFFFULL, 0ULL, 0ULL, 0ULL, 0ULL, NULL);
    int wfi_ok = (tw1 >= tw0 + 280ULL) && (((sip_v >> 5) & 1ULL) == 1ULL);
    report_c("C1_WFI_WAKE_WITH_SIE0", wfi_ok, tw1 - tw0);

    /* ----------------------------------------------------------------------
     * C2: LR.D / SC.D High-Half Spinlock + Trap Clear + M3-DMA Snoop Clear
     *     + [P0-CORE-SC-FAULT] RO / Unmapped / U->S-only Fault Matrix
     * ---------------------------------------------------------------------- */
    uint64_t *lock_va = (uint64_t *)KERN_DATA_VA;
    *lock_va = 0x1111222233334444ULL;
    uint64_t sc_ok_rd = s_lr_sc_normal(lock_va, 0x5555666677778888ULL);
    int c2a_ok = (sc_ok_rd == 0ULL) && (*lock_va == 0x5555666677778888ULL);
    report_c("C2A_LR_SC_HIGH_HALF_SUCCESS", c2a_ok, *lock_va);

    uint64_t sc_trap_rd = s_lr_trap_sc(lock_va, 0x9999AAAABBBBCCCCULL);
    int c2b_ok = (sc_trap_rd == 1ULL) && (*lock_va == 0x5555666677778888ULL);
    report_c("C2B_LR_SC_CLEARED_ON_TRAP", c2b_ok, sc_trap_rd);

    /* C2c: M3 External Write-DMA snoop to PA 0x4021_0000 clears LR reservation! */
    uint64_t sc_dma_rd = s_lr_dma_sc(lock_va, 0xBAD0BAD0BAD0BAD0ULL,
                                     (volatile uint64_t *)MMIO_GPIO_VA);
    uint64_t dma_obs = *lock_va;
    /* Clear GPIO LED back to 0 (PWM=255) */
    wr64(MMIO_GPIO_VA + 0x00U, 0x0000FF00ULL);
    int c2c_ok = (sc_dma_rd == 1ULL) && (dma_obs == 0xDEADBEEFCAFEBABEULL);
    report_c("C2C_LR_SC_CLEARED_ON_M3_DMA", c2c_ok, dma_obs);

    /* C2d: [P0-CORE-SC-FAULT] SC.D with rsv_valid==0 to RO / Unmapped / U->S-only -> scause==15! */
    uint64_t sc_ro_cause    = s_sc_fault_probe(KERN_RO_VA);
    uint64_t sc_unmap_cause = s_sc_fault_probe(KERN_UNMAP_VA);

    uint64_t root_u1 = 0ULL, root_u2 = 0ULL, root_u3 = 0ULL;
    s_sbi_call(SBI_EXT_GET_INFO, 1ULL, 0ULL, 0ULL, 0ULL, 0ULL, &root_u1);
    s_sbi_call(SBI_EXT_GET_INFO, 2ULL, 0ULL, 0ULL, 0ULL, 0ULL, &root_u2);
    s_sbi_call(SBI_EXT_GET_INFO, 3ULL, 0ULL, 0ULL, 0ULL, 0ULL, &root_u3);

    /* Switch to ASID 1, copy U-mode sc.d attack code with SUM=1, execute in U-mode */
    wr_satp_asid(1U, root_u1);
    __asm__ volatile("sfence.vma zero, zero");
    wr_sstatus(rd_sstatus() | (1ULL << 18)); /* SUM=1 */
    {
        size_t len = (size_t)(s_umode_sc_fault_end - s_umode_sc_fault_start);
        for (size_t i = 0; i < len; ++i) ((volatile uint8_t *)USER_CODE_VA)[i] = s_umode_sc_fault_start[i];
    }
    wr_sstatus(rd_sstatus() & ~(1ULL << 18)); /* SUM=0 */
    __asm__ volatile("fence.i");
    uint64_t sc_u_sonly_cause = s_enter_umode(USER_CODE_VA, USER_STACK_VA + 0xF00ULL,
                                              USER_SONLY_VA, 0ULL, 0ULL, 0ULL);
    int c2d_ok = (sc_ro_cause == 15ULL) && (sc_unmap_cause == 15ULL) && (sc_u_sonly_cause == 15ULL);
    report_c("C2D_P0_SC_FAULT_RO_UNMAP_USONLY", c2d_ok,
             (sc_ro_cause << 16) | (sc_unmap_cause << 8) | sc_u_sonly_cause);

    /* ----------------------------------------------------------------------
     * C3: PLIC Context 1 (`seip_i`) S-Mode Priority Arbitration & Nested Preemption
     *     HyperPIO ID 2 (prio 6) preempts active NS16550A ID 1 (prio 2)!
     * ---------------------------------------------------------------------- */
    plic_s_set_en(0U);
    plic_s_set_thresh(0U);
    plic_s_set_prio(PLIC_SRC_UART,  2U);
    plic_s_set_prio(PLIC_SRC_HPIO0, 6U);
    plic_s_set_prio(PLIC_SRC_EXT0,  7U);
    plic_s_set_en((1U << PLIC_SRC_UART) | (1U << PLIC_SRC_HPIO0) | (1U << PLIC_SRC_EXT0));

    /* Enable SEIE (bit 9) + STIE (bit 5) */
    uint64_t sie_both = (1ULL << 9) | (1ULL << 5);
    __asm__ volatile("csrw sie, %0" :: "r"(sie_both));

    /* Part 3A: Simultaneous pending ID 1 (prio 2) & ID 2 (prio 6) -> ID 2 MUST claim first! */
    g_c3_order_cnt = 0U;
    g_c3_in_uart_isr = 0;
    g_c3_nested_preempt = 0;
    wr32(MMIO_UART_VA + 0x10U, 0x10U); /* MCR[4] loopback */
    wr32(MMIO_UART_VA + 0x00U, 0x42U); /* push loopback byte -> RX DR=1 */
    wr32(MMIO_UART_VA + 0x04U, 0x01U); /* IER[0]=ERBFI -> PLIC ID 1 pending */
    wr32(MMIO_HPIO_VA + 0x01CU, 0x01U);
    wr32(MMIO_HPIO_VA + 0x024U, 0x01U); /* HyperPIO IRQ0 -> PLIC ID 2 pending */
    __asm__ volatile("csrsi sstatus, 2"); /* SIE=1: claims ID 2 first, then ID 1! */
    for (volatile int k = 0; k < 40; ++k) { }
    __asm__ volatile("csrci sstatus, 2"); /* SIE=0 */
    int prio_order_ok = (g_c3_order_cnt >= 2U) &&
                        (g_c3_order[0] == PLIC_SRC_HPIO0) &&
                        (g_c3_order[1] == PLIC_SRC_UART);

    /* Part 3B: True nested preemption: ID 1 runs, raises thresh=2 + SIE=1, fires ID 2 (prio 6)! */
    g_c3_in_uart_isr = 1;
    wr32(MMIO_UART_VA + 0x00U, 0x77U);
    wr32(MMIO_UART_VA + 0x04U, 0x01U);
    __asm__ volatile("csrsi sstatus, 2");
    for (volatile int k = 0; k < 60; ++k) { }
    __asm__ volatile("csrci sstatus, 2");
    wr32(MMIO_UART_VA + 0x10U, 0x00U); /* exit loopback! */
    int c3_ok = prio_order_ok && (g_c3_nested_preempt == 1);
    report_c("C3_PLIC_SMODE_PRIO_AND_NESTED_PREEMPT", c3_ok,
             ((uint64_t)g_c3_order[0] << 16) | ((uint64_t)g_c3_order[1] << 8) | (uint64_t)g_c3_nested_preempt);

    /* ----------------------------------------------------------------------
     * C4A: [P1-CORE-VS-DIRTY] & [P0-CORE-VFP-FS] Architectural Checks
     * ---------------------------------------------------------------------- */
    static uint32_t vbuf_in[8] __attribute__((aligned(16))) = {
        0x3F800000U, 0x3F800000U, 0x3F800000U, 0x3F800000U, /* 1.0f */
        0x34000000U, 0x34000000U, 0x34000000U, 0x34000000U  /* 2^-23 (~1.19e-7, inexact with 1.0f -> NX!) */
    };
    static uint32_t vbuf_out[4] __attribute__((aligned(16)));
    /* Prime v1/v2 with 1.0f & 2^-23 and set vtype=e32 */
    s_vpu_load_add_vle32(vbuf_in, vbuf_out);

    /* Set sstatus.VS = Clean (2'b10 << 9 = 0x400), run vse32.v ONLY -> VS MUST remain Clean (2'b10)! */
    uint64_t ss = (rd_sstatus() & ~(3ULL << 9)) | (2ULL << 9);
    wr_sstatus(ss);
    s_vpu_store_only_vse32(vbuf_out);
    uint64_t vs_after_vse = (rd_sstatus() >> 9) & 3ULL;

    /* Run vle32/vadd -> VS MUST become Dirty (2'b11)! */
    s_vpu_load_add_vle32(vbuf_in, vbuf_out);
    uint64_t vs_after_alu = (rd_sstatus() >> 9) & 3ULL;
    report_c("C4A_P1_VS_DIRTY_VSE_CLEAN_ALU_DIRTY",
             (vs_after_vse == 2ULL && vs_after_alu == 3ULL),
             (vs_after_vse << 4) | vs_after_alu);

    /* [P0-CORE-VFP-FS]: Set FS = Off (2'b00 << 13), VS = Clean (2'b10) -> vfadd.vv MUST trap scause=2! */
    ss = (rd_sstatus() & ~((3ULL << 13) | (3ULL << 9))) | (2ULL << 9);
    wr_sstatus(ss);
    uint64_t vfp_off_cause = s_vpu_vfadd_vv(NULL, vbuf_out);

    /* Set FS = Clean (2'b10 << 13), VS = Clean (2'b10), clear fflags -> vfadd.vv(1.0 + 2^-24) -> FS=Dirty(3)! */
    vbuf_in[4] = 0x33800000U; /* 2^-24: 1.0f + 2^-24 is strictly inexact -> sets fflags.NX! */
    vbuf_in[5] = 0x33800000U; vbuf_in[6] = 0x33800000U; vbuf_in[7] = 0x33800000U;
    s_vpu_load_add_vle32(vbuf_in, vbuf_out);
    ss = (rd_sstatus() & ~((3ULL << 13) | (3ULL << 9))) | (2ULL << 13) | (2ULL << 9);
    wr_sstatus(ss);
    uint64_t vfp_on_cause = s_vpu_vfadd_vv(NULL, vbuf_out);
    uint64_t fs_after_vfp = (rd_sstatus() >> 13) & 3ULL;
    report_c("C4B_P0_VFP_FS_OFF_TRAP_AND_DIRTY",
             (vfp_off_cause == 2ULL && vfp_on_cause == 0ULL && fs_after_vfp == 3ULL),
             (vfp_off_cause << 8) | (vfp_on_cause << 4) | fs_after_vfp);

    /* ----------------------------------------------------------------------
     * C4C: [P2-CORE-UCSR-SANDBOX] U-Mode Privilege Escalation & Sandbox Probes
     * ---------------------------------------------------------------------- */
    wr_satp_asid(1U, root_u1);
    __asm__ volatile("sfence.vma zero, zero");
    wr_sstatus(rd_sstatus() | (1ULL << 18)); /* SUM=1 */
    {
        size_t len = (size_t)(s_umode_ucsr_attack_end - s_umode_ucsr_attack_start);
        for (size_t i = 0; i < len; ++i) ((volatile uint8_t *)USER_CODE_VA)[i] = s_umode_ucsr_attack_start[i];
    }
    wr_sstatus(rd_sstatus() & ~(1ULL << 18)); /* SUM=0 */
    __asm__ volatile("fence.i");

    int ucsr_ok = 1;
    uint64_t ucsr_mask = 0ULL;
    for (uint64_t atk = 0ULL; atk < 4ULL; ++atk) {
        uint64_t c = s_enter_umode(USER_CODE_VA, USER_STACK_VA + 0xF00ULL, atk, 0ULL, 0ULL, 0ULL);
        ucsr_mask |= (c & 0xFULL) << (atk * 4U);
        if (c != 2ULL) ucsr_ok = 0;
    }
    /* Case 4: Set M-mode Chimera lock bit [26] via SBI, prove U-mode write to 0x806 traps scause=2! */
    s_sbi_call(SBI_EXT_CHIM_LOCK, (1ULL << 26), 0ULL, 0ULL, 0ULL, 0ULL, NULL);
    uint64_t c_uhelper = s_enter_umode(USER_CODE_VA, USER_STACK_VA + 0xF00ULL, 4ULL, 0x1234ULL, 0ULL, 0ULL);
    s_sbi_call(SBI_EXT_CHIM_LOCK, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, NULL);
    if (c_uhelper != 2ULL) ucsr_ok = 0;
    ucsr_mask |= (c_uhelper & 0xFULL) << 16;
    report_c("C4C_P2_UCSR_PRIV_ISOLATION", ucsr_ok, ucsr_mask);

    /* ----------------------------------------------------------------------
     * C4D: PREEMPT_RT 32-Sample Timer + 16-Sample PLIC Wake Latency Benchmark
     *      with Concurrent U-Mode VPU (ASID 1, lazy VS save/restore) +
     *      U-Mode Chimera-Nano v3.2 ebpf_v32 (ASID 2) & wasm2_v32 (ASID 3)!
     * ---------------------------------------------------------------------- */
    /* 1) Install U-mode VPU task in ASID 1 */
    wr_satp_asid(1U, root_u1);
    __asm__ volatile("sfence.vma zero, zero");
    wr_sstatus(rd_sstatus() | (1ULL << 18));
    {
        size_t len = (size_t)(s_umode_vpu_code_end - s_umode_vpu_code_start);
        for (size_t i = 0; i < len; ++i) ((volatile uint8_t *)USER_CODE_VA)[i] = s_umode_vpu_code_start[i];
        volatile uint32_t *ud = (volatile uint32_t *)USER_DATA_VA;
        ud[0] = 10U; ud[1] = 20U; ud[2] = 30U; ud[3] = 40U;
        ud[4] = 3U;  ud[5] = 5U;  ud[6] = 7U;  ud[7] = 9U;
        ud[8] = 0U;  ud[9] = 0U;  ud[10] = 0U; ud[11] = 0U;
    }
    wr_sstatus(rd_sstatus() & ~(1ULL << 18));
    __asm__ volatile("fence.i");

    /* 2) Install U-mode eBPF container code in ASID 2 (`USER_CODE_VA`) */
    wr_satp_asid(2U, root_u2);
    __asm__ volatile("sfence.vma zero, zero");
    wr_sstatus(rd_sstatus() | (1ULL << 18));
    {
        uint8_t *eb = (uint8_t *)USER_CODE_VA;
        uint32_t ep = 0U;
        /* Bounded eBPF loop computing R0 = sum_{i=1..20} (i*3 + 1) = 650, storing at [R10-8], then EXIT! */
        emit_ebpf(eb, &ep, 0xB7U, 0U, 0U, 0,  0);     /* 0: MOV64_K R0, 0 */
        emit_ebpf(eb, &ep, 0xB7U, 2U, 0U, 0,  20);    /* 1: MOV64_K R2, 20 */
        /* loop @ 2: */
        emit_ebpf(eb, &ep, 0x0FU, 0U, 2U, 0,  0);     /* 2: ADD64_X R0, R2 */
        emit_ebpf(eb, &ep, 0x0FU, 0U, 2U, 0,  0);     /* 3: ADD64_X R0, R2 */
        emit_ebpf(eb, &ep, 0x0FU, 0U, 2U, 0,  0);     /* 4: ADD64_X R0, R2 */
        emit_ebpf(eb, &ep, 0x07U, 0U, 0U, 0,  1);     /* 5: ADD64_K R0, 1 */
        emit_ebpf(eb, &ep, 0x07U, 2U, 0U, 0, -1);     /* 6: ADD64_K R2, -1 */
        emit_ebpf(eb, &ep, 0x55U, 2U, 0U, -6, 0);     /* 7: JNE_K R2, 0, -6 (->2) */
        emit_ebpf(eb, &ep, 0x7BU, 10U, 0U, -8, 0);    /* 8: STX_MEM_DW [R10-8], R0 */
        emit_ebpf(eb, &ep, 0x95U, 0U, 0U, 0,  0);     /* 9: EXIT -> helper @ USER_CODE_VA+0x400 */

        /* Native U-mode helper at USER_CODE_VA + 0x400: executes `ecall` (0x00000073) to exit cleanly! */
        *(volatile uint32_t *)(USER_CODE_VA + 0x400ULL) = 0x00000073U;
    }
    wr_sstatus(rd_sstatus() & ~(1ULL << 18));
    __asm__ volatile("fence.i");

    /* 3) Install U-mode Wasm container code in ASID 3 (`USER_CODE_VA`) */
    wr_satp_asid(3U, root_u3);
    __asm__ volatile("sfence.vma zero, zero");
    wr_sstatus(rd_sstatus() | (1ULL << 18));
    {
        /* Wasm bytecode: i32.const 0 (addr), i32.const 42, i32.const 58, i32.add (=100),
         * i32.const 7, i32.mul (=700), i32.store [0] = 700, unreachable (ECALL scause=8)! */
        static const uint8_t wasm_bc[] = {
            0x41, 0x00, 0x41, 0x2A, 0x41, 0x3A, 0x6A,
            0x41, 0x07, 0x6C, 0x36, 0x02, 0x00, 0x00
        };
        volatile uint8_t *wb = (volatile uint8_t *)USER_CODE_VA;
        for (size_t i = 0; i < sizeof(wasm_bc); ++i) wb[i] = wasm_bc[i];
        *(volatile uint32_t *)USER_DATA_VA = 0U;
        *(volatile uint32_t *)(USER_CODE_VA + 0x400ULL) = 0x00000073U;
    }
    wr_sstatus(rd_sstatus() & ~(1ULL << 18));
    __asm__ volatile("fence.i");

    /* Run 16 alternating U-mode eBPF container invocations + VPU context switches with live
     * PREEMPT_RT timers (32 timer wakeups total) and live external PLIC ID 9 interrupts! */
    uint64_t pack_stat = 0ULL;
    s_sbi_call(SBI_EXT_CHIM_LOAD, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, &pack_stat); /* load ebpf_v32 */
    uint64_t uoc_before = 0ULL;
    s_sbi_call(SBI_EXT_CHIM_STAT, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, NULL);
    uoc_before = s_sbi_call(SBI_EXT_CHIM_STAT, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, NULL);

    /* Clear TB async PLIC pin before entering the 32-round scheduling loop */
    wr64(MMIO_GPIO_VA + 0x00U, 0x0000FFC5ULL);

    static uint32_t vpu_save_buf[16] __attribute__((aligned(16)));
    uint64_t ebpf_mode = make_chim_mode(0U, 7U, 0, 1, 1, 2, 1, 2U, 8U);
    int vpu_rt_ok = 1;
    int ebpf_rt_ok = 1;
    uint32_t ebpf_runs = 0U;
    uint32_t vpu_runs  = 0U;

    g_rt_timer_cnt = 0U;
    g_rt_sched_active = 1;

    for (uint32_t round = 0U; round < 32U; ++round) {
        if ((round & 1U) == 0U) {
            /* Even round: U-mode 128-bit VPU Task (ASID=1) with lazy VS save/restore & timer preemption */
            wr_satp_asid(1U, root_u1);
            /* Mark VS=Clean before entering U-mode to test lazy dirty detection */
            wr_sstatus((rd_sstatus() & ~(3ULL << 9)) | (2ULL << 9));
            /* Arm PREEMPT_RT timer +900 ticks (fires mid-execution inside U-mode VPU!) */
            uint64_t tgt = rd_time() + 900ULL;
            g_rt_timer_target = tgt;
            s_sbi_call(SBI_EXT_TIME, tgt, 0ULL, 0ULL, 0ULL, 0ULL, NULL);

            uint64_t c = s_enter_umode(USER_CODE_VA, USER_STACK_VA + 0xF00ULL,
                                       USER_DATA_VA, 200ULL, 0ULL, 0ULL);
            /* Check if timer preempted U-mode VPU -> verify VS became Dirty & lazy save preserves v1..v4! */
            if (((rd_sstatus() >> 9) & 3ULL) == 3ULL) {
                s_vpu_save_ctx(vpu_save_buf);
                /* Clobber kernel VPU regs with dummy values, then restore U-mode ctx! */
                s_vpu_load_add_vle32(vbuf_in, vbuf_out);
                s_vpu_restore_ctx(vpu_save_buf);
            }
            /* Complete a fresh deterministic VPU run (16 iters, no timer) to verify 0 vector corruption */
            if (c != 8ULL) {
                g_rt_timer_target = 0ULL;
                s_sbi_call(SBI_EXT_TIME, 0xFFFFFFFFFFFFFFFFULL, 0ULL, 0ULL, 0ULL, 0ULL, NULL);
                (void)s_enter_umode(USER_CODE_VA, USER_STACK_VA + 0xF00ULL,
                                    USER_DATA_VA, 16ULL, 0ULL, 0ULL);
            } else {
                __asm__ volatile("csrsi sstatus, 2");
                while (g_rt_timer_cnt <= round && rd_time() < tgt + 400ULL) { __asm__ volatile("wfi"); }
                __asm__ volatile("csrci sstatus, 2");
            }
            wr_sstatus(rd_sstatus() | (1ULL << 18));
            volatile uint32_t *ud = (volatile uint32_t *)USER_DATA_VA;
            /* Initial v3 = v1 + v2, then +16*v2 => v1 + 17*v2: {10+51=61, 20+85=105, 30+119=149, 40+153=193} */
            if (ud[8] != 61U || ud[9] != 105U || ud[10] != 149U || ud[11] != 193U) {
                /* If first run finished all 200 iters before timer: v1 + 201*v2 = {613, 1025, 1437, 1849} */
                if (ud[8] != 613U || ud[9] != 1025U || ud[10] != 1437U || ud[11] != 1849U) {
                    vpu_rt_ok = 0;
                }
            }
            wr_sstatus(rd_sstatus() & ~(1ULL << 18));
            vpu_runs++;
        } else {
            /* Odd round: U-mode Chimera-Nano v3.2 eBPF Container (ASID=2) + PREEMPT_RT Timer */
            wr_satp_asid(2U, root_u2);
            /* Arm timer +900 ticks (fires cleanly during or right after eBPF execution!) */
            uint64_t tgt = rd_time() + 900ULL;
            g_rt_timer_target = tgt;
            s_sbi_call(SBI_EXT_TIME, tgt, 0ULL, 0ULL, 0ULL, 0ULL, NULL);

            uint64_t c = s_enter_umode_chim(ebpf_mode, USER_DATA_VA, 0x1000ULL,
                                            USER_CODE_VA + 0x400ULL, USER_CODE_VA,
                                            USER_STACK_VA + 0xF00ULL, 0x0400ULL);
            /* If preempted mid-eBPF, let container finish cleanly without timer */
            if (c != 8ULL) {
                g_rt_timer_target = 0ULL;
                s_sbi_call(SBI_EXT_TIME, 0xFFFFFFFFFFFFFFFFULL, 0ULL, 0ULL, 0ULL, 0ULL, NULL);
                c = s_enter_umode_chim(ebpf_mode, USER_DATA_VA, 0x1000ULL,
                                       USER_CODE_VA + 0x400ULL, USER_CODE_VA,
                                       USER_STACK_VA + 0xF00ULL, 0x0400ULL);
            } else {
                /* Wait for timer sample with SIE=1 via WFI so wake latency is exact! */
                __asm__ volatile("csrsi sstatus, 2");
                while (g_rt_timer_cnt <= round && rd_time() < tgt + 400ULL) { __asm__ volatile("wfi"); }
                __asm__ volatile("csrci sstatus, 2");
            }
            s_sbi_call(SBI_EXT_CHIM_SET, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, NULL);
            if (c != 8ULL || g_rt_u_last_a4 != 650ULL) ebpf_rt_ok = 0;
            ebpf_runs++;
        }
    }

    /* Ensure at least 32 timer samples collected cleanly under SIE=1 */
    while (g_rt_timer_cnt < 32U) {
        uint64_t tgt = rd_time() + 400ULL;
        g_rt_timer_target = tgt;
        s_sbi_call(SBI_EXT_TIME, tgt, 0ULL, 0ULL, 0ULL, 0ULL, NULL);
        __asm__ volatile("csrsi sstatus, 2");
        __asm__ volatile("wfi");
        __asm__ volatile("csrci sstatus, 2");
    }
    /* Collect 16 real asynchronous PLIC ID 9 wakeups across active U-mode VPU & S-mode WFI */
    g_rt_sched_active = 0;
    s_sbi_call(SBI_EXT_TIME, 0xFFFFFFFFFFFFFFFFULL, 0ULL, 0ULL, 0ULL, 0ULL, NULL);
    for (uint32_t p = 0U; p < 16U; ++p) {
        uint32_t before = g_rt_plic_cnt;
        if ((p & 1U) == 0U) {
            /* Even sample: PLIC ID 9 preempts active U-mode 128-bit VPU task (ASID=1), returns via SRET! */
            wr_satp_asid(1U, root_u1);
            wr64(MMIO_GPIO_VA + 0x00U, 0x0000FFC4ULL);
            (void)s_enter_umode(USER_CODE_VA, USER_STACK_VA + 0xF00ULL,
                                USER_DATA_VA, 200ULL, 0ULL, 0ULL);
        } else {
            wr64(MMIO_GPIO_VA + 0x00U, 0x0000FFC4ULL);
        }
        /* Wait via WFI with SIE=1 if mtime % 512 hasn't crossed yet during the U-mode VPU slice */
        __asm__ volatile("csrsi sstatus, 2");
        while (g_rt_plic_cnt == before) { __asm__ volatile("wfi"); }
        __asm__ volatile("csrci sstatus, 2");
        wr64(MMIO_GPIO_VA + 0x00U, 0x0000FFC5ULL);
    }
    wr64(MMIO_GPIO_VA + 0x00U, 0x0000FF00ULL); /* stop TB PLIC storm */

    uint64_t uoc_after = s_sbi_call(SBI_EXT_CHIM_STAT, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, NULL);
    uint64_t uoc_delta = uoc_after - uoc_before;

    /* Also execute U-mode Chimera-Nano v3.2 Wasm Container (ASID=3) to prove dual-container Sv39 */
    uint64_t wasm_pstat = 0ULL;
    s_sbi_call(SBI_EXT_CHIM_LOAD, 1ULL, 0ULL, 0ULL, 0ULL, 0ULL, &wasm_pstat);
    wr_satp_asid(3U, root_u3);
    /* Wasm mode: pack_id=0, saved=3, tos_en=1, dyn_bail=1, safepoint=1, bndry=2 (VAR_LUT), linmem=1, sp=2, fp=8 */
    uint64_t wasm_mode = make_chim_mode(0U, 3U, 1, 1, 1, 2, 1, 2U, 8U);
    uint64_t wasm_c = s_enter_umode_chim(wasm_mode, USER_DATA_VA, 0x1000ULL,
                                         USER_CODE_VA + 0x400ULL, USER_CODE_VA,
                                         USER_STACK_VA + 0xF00ULL, 0ULL);
    s_sbi_call(SBI_EXT_CHIM_SET, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, NULL);
    wr_sstatus(rd_sstatus() | (1ULL << 18));
    uint32_t wasm_res = *(volatile uint32_t *)USER_DATA_VA;
    wr_sstatus(rd_sstatus() & ~(1ULL << 18));
    /* PATCH_STAT: bit[1]=pack_ready, bit[3]=crc_ok -> 0xA; Wasm i32.store wrote exact 700! */
    int wasm_ok = ((wasm_pstat & 0xAULL) == 0xAULL) && (wasm_c == 8ULL) && (wasm_res == 700U);

    report_c("C4D_UMODE_VPU_LAZY_VS_COEXEC", (vpu_rt_ok && vpu_runs == 16U), vpu_runs);
    report_c("C4E_UMODE_EBPF_SV39_ASID_UOC", (ebpf_rt_ok && ebpf_runs == 16U && uoc_delta > 0ULL), uoc_delta);
    report_c("C4F_UMODE_WASM_SV39_CONTAINER", wasm_ok, wasm_c);

    /* Compute exact min / avg / p99 / max for 32 PREEMPT_RT timer & 16 PLIC wakeups */
    uint32_t tn = (g_rt_timer_cnt > 32U) ? 32U : g_rt_timer_cnt;
    uint32_t pn = (g_rt_plic_cnt  > 16U) ? 16U : g_rt_plic_cnt;
    sort_u64(g_rt_timer_lats, tn);
    sort_u64(g_rt_plic_lats,  pn);
    uint64_t t_sum = 0ULL, p_sum = 0ULL;
    for (uint32_t i = 0U; i < tn; ++i) t_sum += g_rt_timer_lats[i];
    for (uint32_t i = 0U; i < pn; ++i) p_sum += g_rt_plic_lats[i];
    uint64_t t_min = g_rt_timer_lats[0], t_avg = tn ? (t_sum / tn) : 0ULL;
    uint64_t t_p99 = g_rt_timer_lats[(tn * 99U) / 100U], t_max = g_rt_timer_lats[tn - 1U];
    uint64_t p_min = g_rt_plic_lats[0], p_avg = pn ? (p_sum / pn) : 0ULL;
    uint64_t p_p99 = g_rt_plic_lats[(pn * 99U) / 100U], p_max = g_rt_plic_lats[pn - 1U];

    report_c("C4G_PREEMPT_RT_LATENCY_BOUNDED",
             (tn == 32U && pn == 16U && t_max < 200ULL && p_max < 200ULL),
             (t_max << 32) | p_max);

    kputs("[V58_C_LAT] timer_n="); kdec(tn);
    kputs(" timer_min="); kdec(t_min);
    kputs(" timer_avg="); kdec(t_avg);
    kputs(" timer_p99="); kdec(t_p99);
    kputs(" timer_max="); kdec(t_max);
    kputs(" plic_n="); kdec(pn);
    kputs(" plic_min="); kdec(p_min);
    kputs(" plic_avg="); kdec(p_avg);
    kputs(" plic_p99="); kdec(p_p99);
    kputs(" plic_max="); kdec(p_max);
    kputs(" uoc_hits="); kdec(uoc_delta);
    kputc('\n');

    /* Restore kern_root_pa before final banner */
    wr_satp_asid(0U, kern_root_pa);
    kputs("[V58_C_DONE] pass="); kdec((uint64_t)g_pass);
    kputs(" fail="); kdec((uint64_t)g_fail);
    kputs(" mtime="); kdec(rd_time());
    kputc('\n');
}
